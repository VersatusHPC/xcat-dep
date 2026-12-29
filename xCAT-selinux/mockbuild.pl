#!/usr/bin/perl
# xCAT-selinux/mockbuild.pl -- build the xCAT-selinux package of one release with mock. The chroot
# decides the release: the spec names the package after %{rhel} or %{suse_version}.
use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(basename);
use File::Copy qw(copy);
use File::Path qw(make_path remove_tree);
use FindBin qw($RealBin);
use Getopt::Long qw(GetOptions);
use lib "$RealBin/..", "$RealBin/../lib";
use MockBuildUtils qw(selinux_policy_floor_problem selinux_chroot_policy_problem);
use XCAT::BuildUtils qw(capture_command print_step require_command run_command);

my $pkg_dir   = abs_path($RealBin);
my $repo_root = abs_path("$pkg_dir/..");
my $spec_file = "$pkg_dir/xCAT-selinux.spec";

my $work_dir       = '/tmp/xCAT-selinux-mockbuild';
my $mock_cfg       = '';
my $package        = '';
my $policy         = '';
my $mock_uniqueext = '';
my $result_dir     = "$repo_root/build-output/xCAT-selinux";
my $log_dir        = "$repo_root/build-logs/xCAT-selinux";
my $build_timestamp;

GetOptions(
    'work-dir=s'        => \$work_dir,
    'mock-cfg=s'        => \$mock_cfg,
    'package=s'         => \$package,
    'policy=s'          => \$policy,
    'mock-uniqueext=s'  => \$mock_uniqueext,
    'result-dir=s'      => \$result_dir,
    'log-dir=s'         => \$log_dir,
    'build-timestamp=i' => \$build_timestamp,
) or die usage();

die "Run as root (current uid=$>)\n" if $> != 0;
die usage() if $mock_cfg eq '' || $package !~ /\AxCAT-selinux-\w+\z/;
require_command($_) for qw(mock rpm);

my $version = spec_version($spec_file);
my @uniqueext = $mock_uniqueext ne '' ? ('--uniqueext', $mock_uniqueext) : ();

my $epoch = $build_timestamp;
if (!defined $epoch) {
    $epoch = `git -C \Q$repo_root\E log -1 --format=%ct HEAD 2>/dev/null` // '';
    chomp $epoch;
    $epoch = time() if $epoch !~ /^\d+$/;
}
$ENV{SOURCE_DATE_EPOCH} = $epoch;

print_step('Configuration');
print "package:     $package\n";
print "version:     $version\n";
print "mock_cfg:    $mock_cfg\n";
print "policy:      " . ($policy ne '' ? $policy : '(not pinned)') . "\n";
print "work_dir:    $work_dir\n";
print "result_dir:  $result_dir\n";
print "log_dir:     $log_dir\n";

remove_tree($work_dir) if -d $work_dir;
make_path($work_dir, $result_dir, $log_dir);

my $det_cfg = "$work_dir/mock-deterministic.cfg";
open(my $cfg_fh, '>', $det_cfg) or die "Cannot write $det_cfg: $!\n";
print {$cfg_fh} "include('/etc/mock/${mock_cfg}.cfg')\n";
print {$cfg_fh} "config_opts['environment']['SOURCE_DATE_EPOCH'] = '$epoch'\n";
close($cfg_fh) or die "Cannot write $det_cfg: $!\n";
my @defines = map { ('--define', $_) }
    ('use_source_date_epoch_as_buildtime 1', 'clamp_mtime_to_source_date_epoch 1', '_buildhost xcat-build');

print_step('Build the SRPM with mock');
my $srpm_out = "$work_dir/srpm";
make_path($srpm_out);
run_mock('mock', '-r', $det_cfg, @uniqueext, '--buildsrpm', '--spec', $spec_file,
    '--sources', $pkg_dir, '--resultdir', $srpm_out, @defines);
my @srpms = glob("$srpm_out/$package-$version-*.src.rpm");
die "Expected one $package SRPM in $srpm_out, found " . scalar(@srpms) . "\n" if @srpms != 1;

print_step('Rebuild the RPM with mock');
my $rpm_out = "$work_dir/rpm";
make_path($rpm_out);
run_mock('mock', '-r', $det_cfg, @uniqueext, '--rebuild', $srpms[0], '--resultdir', $rpm_out, @defines);
my @main = glob("$rpm_out/$package-$version-*.noarch.rpm");
die "Expected one $package noarch RPM in $rpm_out, found " . scalar(@main) . "\n" if @main != 1;

print_step('Check the RPM');
my %payload = map { $_ => 1 } split(/\n/, capture_command('rpm', '-qpl', $main[0]));
die "xcat.pp.bz2 is missing from $main[0]\n"
    unless $payload{'/usr/share/selinux/packages/targeted/xcat.pp.bz2'};
# A chroot that resolved another selinux-policy-devel compiles a module whose floor locks out
# the nodes of an earlier minor.
my $pin = $policy ne '' ? $policy : undef;
my $installed = -f "$rpm_out/installed_pkgs.log" ? slurp("$rpm_out/installed_pkgs.log") : '';
for my $problem (selinux_chroot_policy_problem($installed, $pin),
    selinux_policy_floor_problem(capture_command('rpm', '-qp', '--requires', $main[0]), $pin)) {
    die "$package: $problem\n" if defined $problem;
}
print "Checked: $main[0]\n";

print_step('Collect the results');
for my $file ($main[0], $srpms[0]) {
    copy($file, $result_dir) or die "Failed to copy $file to $result_dir: $!\n";
    print "Copied: $result_dir/" . basename($file) . "\n";
}
for my $log (qw(build.log root.log state.log installed_pkgs.log)) {
    copy("$rpm_out/$log", "$log_dir/$log") if -f "$rpm_out/$log";
    copy("$srpm_out/$log", "$log_dir/srpm-$log") if -f "$srpm_out/$log";
}
print_step('Completed');
exit 0;

sub usage {
    return <<"USAGE";
Usage: $0 --mock-cfg NAME --package xCAT-selinux-<flavor> [options]
  --mock-cfg NAME          Mock config of the release to build for
  --package NAME           The package that config builds, e.g. xCAT-selinux-el9
  --policy VERSION-RELEASE The selinux-policy the package must be compiled against
  --work-dir PATH          Temporary work directory (default: $work_dir)
  --mock-uniqueext TEXT    mock --uniqueext suffix for concurrent builds
  --result-dir PATH        Output directory for the RPM and SRPM
  --log-dir PATH           Output directory for the mock logs
  --build-timestamp EPOCH  SOURCE_DATE_EPOCH for a reproducible build
USAGE
}

sub slurp {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "Cannot read $path: $!\n";
    local $/;
    return scalar <$fh>;
}

sub spec_version {
    my ($path) = @_;
    open(my $fh, '<', $path) or die "Cannot read $path: $!\n";
    while (my $line = <$fh>) {
        return $1 if $line =~ /^Version:\s*(\S+)/;
    }
    die "Could not parse Version from $path\n";
}

# mock exits 30 when its package manager failed, most often a transient mirror error: retry once.
sub run_mock {
    my (@command) = @_;
    my $ok = eval { run_command(@command) };
    return 1 if $ok;
    die $@ if $@ !~ /\(rc=30\)/;
    print "mock failed with rc=30 (package manager); retrying once\n";
    return run_command(@command);
}

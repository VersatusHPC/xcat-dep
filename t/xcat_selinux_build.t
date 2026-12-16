#!/usr/bin/env perl
use strict;
use warnings;

use FindBin qw($RealBin);
use File::Slurper qw(read_text);
use Test::More;

use lib $RealBin, "$RealBin/..", "$RealBin/../lib";
use MockBuildUtils qw(read_manifest);

# xCAT-selinux is compiled against the selinux-policy-devel of the build chroot,
# and requires at least that policy on the node. So each release is built in a
# chroot pinned to the first minor of the release, and each dep repository
# carries the package of its own release only.
my $root = "$RealBin/..";
my %manifest = read_manifest("$root/packages-manifest.conf");

my $plan  = MockBuildUtils->can('selinux_build');
my $floor = MockBuildUtils->can('selinux_policy_floor_problem');
ok($plan,  'MockBuildUtils decides how a target builds xCAT-selinux');
ok($floor, 'MockBuildUtils checks the policy floor of a built package');
$plan  ||= sub { undef };
$floor ||= sub { 'no check' };

my %policy = (
    8  => '3.14.1-61.el8',
    9  => '34.1.29-1.el9_0',
    10 => '40.13.26-1.el10',
);

# The packages a manifest section names with the xCAT-selinux prefix.
sub selinux_packages {
    my ($target) = @_;
    return [ sort grep { /^xCAT-selinux/ } keys %{ $manifest{$target} || {} } ];
}

my @el = grep { /\A(?:alma\+epel|rocky)-(\d+)-/ } sort keys %manifest;
cmp_ok(scalar(@el), '>=', 8, 'the manifest names the EL targets (' . scalar(@el) . ')');
foreach my $target (@el) {
    my ($rel) = $target =~ /-(\d+)-/;
    is_deeply(selinux_packages($target), ["xCAT-selinux-el$rel"],
        "$target requires the el$rel package and no other");
    foreach my $host (qw(x86_64 ppc64le)) {
        my $build = $plan->($target, $host) || {};
        is($build->{package}, "xCAT-selinux-el$rel", "$target on $host builds xCAT-selinux-el$rel");
        is($build->{mock_cfg}, "xcat-selinux-el$rel.0-$host",
            "... in the first-minor chroot of EL $rel for $host");
        is($build->{policy}, $policy{$rel}, "... against selinux-policy $policy{$rel}");
    }
}
is(eval { $plan->('alma+epel-9-x86_64', 's390x'); 1 }, undef,
    'a build host with no pinned chroot stops the build');

# Leap 16 builds in its own target chroot. Leap 15 and 42.3 ship no
# selinux-policy-devel, and no openEuler release builds the module.
is_deeply(selinux_packages('opensuse-leap-16.0-x86_64'), ['xCAT-selinux-leap16'],
    'Leap 16 requires the leap16 package');
my $leap = $plan->('opensuse-leap-16.0-x86_64', 'x86_64') || {};
is($leap->{package}, 'xCAT-selinux-leap16', 'Leap 16 builds xCAT-selinux-leap16');
is($leap->{mock_cfg}, 'opensuse-leap-16.0-x86_64-xcat', '... in the target chroot');
foreach my $target (grep { /\A(?:openeuler-|opensuse-leap-(?:15|42)\.)/ } sort keys %manifest) {
    is_deeply(selinux_packages($target), [], "$target requires no xCAT-selinux");
    is($plan->($target, 'x86_64'), undef, "$target builds no xCAT-selinux");
}

# The configuration installs the pinned policy and reads no repository that
# could replace it. dnf installs the exact NVR the chroot_setup_cmd names.
foreach my $rel (sort keys %policy) {
    foreach my $host (qw(x86_64 ppc64le)) {
        my $name = "xcat-selinux-el$rel.0-$host";
        my $path = "$root/mock-configs/$name.cfg";
        ok(-f $path, "mock-configs/$name.cfg exists") or next;
        my $cfg = read_text($path);
        like($cfg, qr/^config_opts\['root'\] = '\Q$name\E'$/m, "... and names its root $name");
        like($cfg, qr/^config_opts\['target_arch'\] = '\Q$host\E'$/m, "... and builds on $host");
        my ($setup) = $cfg =~ /^config_opts\['chroot_setup_cmd'\] = '([^']*)'$/m;
        is_deeply([ ($setup // '') =~ /\b(selinux-policy-devel\S*)/g ],
            ["selinux-policy-devel-$policy{$rel}"], "... and installs selinux-policy-devel-$policy{$rel}");
        like($cfg, qr/^config_opts\['update_before_build'\] = False$/m, '... and does not update it');
        my @urls = $cfg =~ /^baseurl=(\S+)$/mg;
        is(scalar(@urls), 2, '... from two repositories');
        is_deeply([ grep { !m{/$rel\.0(?:\.\d+)?/\w+/\Q$host\E/os/$} } @urls ], [],
            "... both of the $rel.0 tree for $host");
    }
}

# The built package requires the policy it was compiled against. That floor is
# the policy of the chroot, so it is what the build checks.
my $requires = "policycoreutils\nselinux-policy-targeted < 34\nselinux-policy-targeted >= 3.14.1-61.el8\n";
is($floor->($requires, '3.14.1-61.el8'), undef, 'a package built against the pinned policy passes');
like($floor->($requires, '3.14.1-73.el8') // '', qr/3\.14\.1-61\.el8.*3\.14\.1-73\.el8/,
    'a package built against another policy fails, and the message names both');
like($floor->("policycoreutils\n", '3.14.1-61.el8') // '', qr/no selinux-policy-targeted >= floor/,
    'a package with no floor fails');
is($floor->("selinux-policy-targeted >= 40.13.26\n", '40.13.26-1.el10'), undef,
    'the EL 10 floor carries the version of the pinned policy only');
is($floor->("selinux-policy-targeted >= 40.13.26-1.el10\n", undef), undef,
    'a target with no pinned policy is not checked');

# The floor carries no release on EL 10, so the build also reads the chroot.
my $chroot = MockBuildUtils->can('selinux_chroot_policy_problem') || sub { 'no check' };
my $installed = "selinux-policy-40.13.26-1.el10.noarch 1743175574 29242 installed\n"
    . "selinux-policy-devel-40.13.26-1.el10.noarch 1743175574 23816875 installed\n";
is($chroot->($installed, '40.13.26-1.el10'), undef, 'a chroot with the pinned selinux-policy-devel passes');
like($chroot->($installed, '40.13.26-3.el10') // '', qr/40\.13\.26-1\.el10.*40\.13\.26-3\.el10/,
    'a chroot with another release fails, and the message names both');
like($chroot->("bash-5.2.26-6.el10.x86_64 1 2 installed\n", '40.13.26-1.el10') // '',
    qr/no selinux-policy-devel/, 'a chroot with no selinux-policy-devel fails');

done_testing();

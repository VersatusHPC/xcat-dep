#!/usr/bin/perl
# The deb and the rpm must ship the same goconserver.service. The unit must stop the console
# helpers with the daemon: goconserver cannot adopt a helper after a restart, and systemd logs
# "Found left-over process" when the next start finds one in the control group.
use strict;
use warnings;
use Test::More;
use File::Slurper qw(read_text read_lines);
use FindBin qw($RealBin);

my $pkg      = "$RealBin/../goconserver";
my $rpm_unit = "$pkg/goconserver.service";

# debian/rules runs in the upstream source tree, where sbuild.pl copies debian/.
my ($src) = map { m{^\s*install\s.*?(?:\$\(CURDIR\)/)?(\S+)\s+\$\(CURDIR\)/debian/goconserver/lib/systemd/system/goconserver\.service\s*$} ? $1 : () }
  read_lines("$pkg/debian/rules");
ok(defined $src, 'debian/rules installs lib/systemd/system/goconserver.service')
  or done_testing(), exit;
like($src, qr{^debian/}, "the deb unit comes from the maintained debian/, not the upstream tree ($src)");

my $deb_unit = "$pkg/$src";
ok(-f $deb_unit, "$src exists in the package tree")
  or done_testing(), exit;
is(read_text($deb_unit), read_text($rpm_unit), 'the deb unit is the unit the rpm ships');

my @killmode = map { /^KillMode=(\S+)/ ? $1 : () } read_lines($rpm_unit);
ok(!grep({ $_ eq 'process' || $_ eq 'none' } @killmode),
   'a stop reaches every process in the unit control group (KillMode=' . join(',', @killmode) . ')');

done_testing();

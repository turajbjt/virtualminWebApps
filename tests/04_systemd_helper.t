#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use File::Basename;
use File::Temp qw(tempdir);

my $base_dir = dirname(__FILE__) . "/..";
unshift @INC, "$base_dir/lib";
require "SystemdHelper.pl";

plan tests => 17;

# 1. validate_service_name
ok(VirtualminWebApps::SystemdHelper::validate_service_name("navidrome-example.com"), "validate_service_name accepts standard name");
ok(VirtualminWebApps::SystemdHelper::validate_service_name("mattermost_test.service"), "validate_service_name accepts name with .service suffix");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name("../../evil.service"), "validate_service_name rejects path traversal");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name("test; rm -rf /"), "validate_service_name rejects shell metacharacters");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name("service|bash"), "validate_service_name rejects pipe character");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name(""), "validate_service_name rejects empty name");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name(undef), "validate_service_name handles undef safely");

# 2. create_service_unit security check
my ($ok, $err) = VirtualminWebApps::SystemdHelper::create_service_unit("../../etc/cron.d/pwn", "dummy");
ok(!$ok && $err =~ /Invalid or insecure/, "create_service_unit rejects path traversal in service name");

# 3. install_service_unit alias
($ok, $err) = VirtualminWebApps::SystemdHelper::install_service_unit("; evil_cmd", "dummy");
ok(!$ok && $err =~ /Invalid or insecure/, "install_service_unit alias rejects shell injection in service name");

# 4. Service action security check
my ($sok, $serr) = VirtualminWebApps::SystemdHelper::start_service("; reboot");
ok(!$sok && $serr =~ /Invalid service name/, "start_service rejects command injection in service name");

# 5. Hardened validate_service_name edge cases (.., leading hyphen, newline)
ok(!VirtualminWebApps::SystemdHelper::validate_service_name(".."), "validate_service_name rejects bare '..'");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name("foo..bar"), "validate_service_name rejects embedded '..'");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name("--now"), "validate_service_name rejects leading hyphen flag injection");
ok(!VirtualminWebApps::SystemdHelper::validate_service_name("valid-app\n"), "validate_service_name rejects trailing newline");

# 6. install_service_from_template validation & secret-mode locking
{
    my $tdir = tempdir(CLEANUP => 1);
    my $tpl = "$tdir/app.service";
    open(my $fh, '>', $tpl) or die $!;
    print $fh "[Unit]\nDescription=Test\n[Service]\nEnvironment=\"SECRET=\${SECRET}\"\nExecStart=/bin/true\n";
    close($fh);

    # Reject template directive injection via newline
    my ($tok, $terr) = VirtualminWebApps::SystemdHelper::install_service_from_template(
        "test-app", $tpl, { SECRET => "abc\nExecStart=/bin/evil" }
    );
    ok(!$tok && $terr =~ /control characters/, "install_service_from_template rejects directive injection via newline");

    # Write into isolated temp systemd dir and verify 0600 permissions when secrets are present
    no warnings 'once';
    local $VirtualminWebApps::SystemdHelper::SYSTEMD_SYSTEM_DIR = $tdir;
    my ($cok, $unit_path) = VirtualminWebApps::SystemdHelper::create_service_unit(
        "secret-app", "[Service]\nEnvironment=\"API_KEY=supersecret\"\nExecStart=/bin/true\n"
    );
    ok($cok && -f $unit_path, "create_service_unit writes unit file to configured systemd dir");
    my $mode = (stat($unit_path))[2] & 07777;
    is(sprintf("%04o", $mode), "0600", "create_service_unit locks unit containing secrets to 0600");
}

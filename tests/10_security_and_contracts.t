#!/usr/bin/env perl
# tests/10_security_and_contracts.t
# Verifies library call contracts, zero world-writable permissions, zero predictable /tmp paths,
# mandatory uninstall hooks, zero embedded secrets in systemd units, and unit hardening across all 110 apps.

use strict;
use warnings;
use Test::More;
use File::Basename;
use Cwd qw(abs_path);

my $base_dir = abs_path(dirname(__FILE__) . "/..");
my $lib_dir  = "$base_dir/lib";
my $apps_dir = "$base_dir/apps";

unshift @INC, $lib_dir;
for my $lib (sort glob("$lib_dir/*.pl")) {
    require $lib;
}

my @app_dirs  = sort glob("$apps_dir/*");
my @svc_files = sort glob("$apps_dir/*/*.service");

plan tests => (scalar(@app_dirs) * 4) + (scalar(@svc_files) * 3);

for my $app_dir (@app_dirs) {
    my $name = basename($app_dir);
    my $pl   = "$app_dir/$name.pl";

    open(my $fh, '<', $pl) or die "Cannot read $pl: $!";
    local $/;
    my $code = <$fh>;
    close($fh);

    # 1. Every VirtualminWebApps::*::sub() call must resolve to a real defined subroutine
    my @missing_calls;
    while ($code =~ /\b(VirtualminWebApps::\w+)::(\w+)\s*\(/g) {
        my ($pkg, $fn) = ($1, $2);
        if (!$pkg->can($fn)) {
            push @missing_calls, "${pkg}::${fn}";
        }
    }
    is(scalar(@missing_calls), 0, "[$name] All VirtualminWebApps::* library calls resolve" .
        (@missing_calls ? " (Missing: " . join(", ", @missing_calls) . ")" : ""));

    # 2. Zero world-writable permissions (0777 / 0666)
    my $has_world_writable = ($code =~ /chmod\s*\(\s*0?(?:777|666)\b/ || $code =~ /chmod\s+(?:-R\s+)?0?(?:777|666)\b/) ? 1 : 0;
    ok(!$has_world_writable, "[$name] Contains no world-writable chmod (0777/0666)");

    # 3. Zero predictable /tmp/ paths (CWE-377)
    my $has_pred_tmp = ($code =~ m{"/tmp/}) ? 1 : 0;
    ok(!$has_pred_tmp, "[$name] Uses create_secure_temp_dir instead of predictable /tmp paths");

    # 4. Mandatory uninstall hook defined
    ok($code =~ /sub\s+script_\Q$name\E_uninstall\b/, "[$name] Defines script_${name}_uninstall hook");
}

for my $svc (@svc_files) {
    open(my $sfh, '<', $svc) or die "Cannot read $svc: $!";
    local $/;
    my $sc = <$sfh>;
    close($sfh);

    my $ok_hardened = ($sc =~ /PrivateTmp=true/ && $sc =~ /ProtectKernelTunables=true/) ? 1 : 0;
    ok($ok_hardened, "[" . basename($svc) . "] Systemd unit includes baseline security hardening");

    my $has_embedded_secret = ($sc =~ /(?:PASSWORD|SECRET|MASTER_KEY|APP_KEY|AUTH_SECRET|ROOT_PASS|SERVER_PASS|SUPER_PASS)=/i) ? 1 : 0;
    ok(!$has_embedded_secret, "[" . basename($svc) . "] Systemd unit contains no embedded secrets (uses env file)");

    my $runs_as_root = ($sc =~ /^User=root\b/m) ? 1 : 0;
    ok(!$runs_as_root, "[" . basename($svc) . "] Systemd unit does not hardcode User=root");
}

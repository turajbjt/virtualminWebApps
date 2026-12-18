#!/usr/bin/env perl
use strict;
use warnings;
use Test::More;
use File::Basename;

use File::Temp qw(tempfile tempdir);

my $base_dir = dirname(__FILE__) . "/..";
unshift @INC, "$base_dir/lib";
require "Common.pl";

plan tests => 56;

# 1. Test URL scheme validation in download_url
{
    my ($ok, $err) = VirtualminWebApps::Common::download_url("file:///etc/passwd", "/tmp/test_download");
    ok(!$ok && $err =~ /Insecure URL scheme/, "download_url rejects file:// scheme");

    ($ok, $err) = VirtualminWebApps::Common::download_url("ftp://example.com/file.tar.gz", "/tmp/test_download");
    ok(!$ok && $err =~ /Insecure URL scheme/, "download_url rejects ftp:// scheme");

    ($ok, $err) = VirtualminWebApps::Common::download_url("http://example.com/file.tar.gz", "/tmp/test_download");
    ok(!$ok && $err =~ /Insecure URL scheme/, "download_url rejects plaintext http:// by default");
}

# 2. Test sanitize_path (PCI DSS Req 6.5.8 - Path Traversal Prevention)
{
    # Valid paths
    my ($clean, $err) = VirtualminWebApps::Common::sanitize_path("blog", 1);
    is($clean, "blog", "sanitize_path handles simple relative path");
    is($err, undef, "sanitize_path returns no error on valid path");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("/store/shop/", 1);
    is($clean, "store/shop", "sanitize_path trims leading and trailing slashes");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("", 1);
    is($clean, "", "sanitize_path allows empty path when allow_empty is true");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("", 0);
    ok(!$clean && $err, "sanitize_path rejects empty path when allow_empty is false");

    # Path traversal attempts
    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("../../etc/passwd", 1);
    ok(!$clean && $err =~ /Path traversal/, "sanitize_path rejects leading .. traversal");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("store/../../secret", 1);
    ok(!$clean && $err =~ /Path traversal/, "sanitize_path rejects embedded .. traversal");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("..", 1);
    ok(!$clean && $err =~ /Path traversal/, "sanitize_path rejects bare .. traversal");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("blog\\..\\evil", 1);
    ok(!$clean && $err =~ /Path traversal/, "sanitize_path rejects backslash traversal");

    # Poison null byte
    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("blog\0evil", 1);
    ok(!$clean && $err =~ /null byte/, "sanitize_path rejects poison null byte");

    # Command injection characters in path
    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("blog;rm -rf /", 1);
    ok(!$clean && $err =~ /invalid characters/, "sanitize_path rejects shell metacharacters");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("blog|cat /etc/shadow", 1);
    ok(!$clean && $err =~ /invalid characters/, "sanitize_path rejects pipe characters");

    ($clean, $err) = VirtualminWebApps::Common::sanitize_path("blog\$(whoami)", 1);
    ok(!$clean && $err =~ /invalid characters/, "sanitize_path rejects command substitution");
}

# 3. Test validate_port
{
    my ($ok, $err) = VirtualminWebApps::Common::validate_port(8080, 1024, 65535);
    ok($ok, "validate_port accepts valid port 8080");

    ($ok, $err) = VirtualminWebApps::Common::validate_port(1024, 1024, 65535);
    ok($ok, "validate_port accepts boundary port 1024");

    ($ok, $err) = VirtualminWebApps::Common::validate_port(65535, 1024, 65535);
    ok($ok, "validate_port accepts boundary port 65535");

    ($ok, $err) = VirtualminWebApps::Common::validate_port(80, 1024, 65535);
    ok(!$ok && $err =~ /out of bounds/, "validate_port rejects port below minimum");

    ($ok, $err) = VirtualminWebApps::Common::validate_port(70000, 1024, 65535);
    ok(!$ok && $err =~ /out of bounds/, "validate_port rejects port above maximum");

    ($ok, $err) = VirtualminWebApps::Common::validate_port("8080; reboot", 1024, 65535);
    ok(!$ok && $err =~ /numeric integer/, "validate_port rejects shell injection in port");

    ($ok, $err) = VirtualminWebApps::Common::validate_port("abc", 1024, 65535);
    ok(!$ok && $err =~ /numeric integer/, "validate_port rejects alphabetic port");

    ($ok, $err) = VirtualminWebApps::Common::validate_port("-1", 1024, 65535);
    ok(!$ok && $err =~ /numeric integer/, "validate_port rejects negative port");
}

# 4. Test validate_domain
{
    my ($ok, $err) = VirtualminWebApps::Common::validate_domain("example.com");
    ok($ok, "validate_domain accepts standard domain");

    ($ok, $err) = VirtualminWebApps::Common::validate_domain("sub.shop-store.co.uk");
    ok($ok, "validate_domain accepts subdomain with hyphen");

    ($ok, $err) = VirtualminWebApps::Common::validate_domain("example.com; rm -rf /");
    ok(!$ok && $err =~ /invalid characters/, "validate_domain rejects command injection");

    ($ok, $err) = VirtualminWebApps::Common::validate_domain("");
    ok(!$ok && $err =~ /must be specified/, "validate_domain rejects empty domain");
}

# 5. Test validate_identifier
{
    my ($ok, $err) = VirtualminWebApps::Common::validate_identifier("valid_db_user_123");
    ok($ok, "validate_identifier accepts alphanumeric and underscore");

    ($ok, $err) = VirtualminWebApps::Common::validate_identifier("user; DROP TABLE users--");
    ok(!$ok && $err =~ /invalid characters/, "validate_identifier rejects SQL injection in identifier");

    ($ok, $err) = VirtualminWebApps::Common::validate_identifier("user name");
    ok(!$ok && $err =~ /invalid characters/, "validate_identifier rejects spaces in identifier");
}

# 6. Test generate_random_key (PCI DSS Req 8.3.6)
{
    my $key1 = VirtualminWebApps::Common::generate_random_key(32);
    is(length($key1), 32, "generate_random_key produces expected 32-char length");

    my $key2 = VirtualminWebApps::Common::generate_random_key(8);
    is(length($key2), 16, "generate_random_key enforces 16-char PCI DSS minimum");

    isnt($key1, $key2, "generate_random_key produces distinct values");
    ok($key1 =~ /[A-Za-z0-9]/, "generate_random_key contains mixed character set");
}

# 7. Test get_arch
{
    my $arch = VirtualminWebApps::Common::get_arch();
    ok($arch && length($arch) > 0, "get_arch returns non-empty architecture ($arch)");
}

# 8. Test has_command
{
    ok(VirtualminWebApps::Common::has_command("perl"), "has_command detects 'perl'");
    ok(!VirtualminWebApps::Common::has_command("nonexistent_command_xyz_123"), "has_command fails on invalid command");
    ok(!VirtualminWebApps::Common::has_command("perl; reboot"), "has_command rejects command injection attempt");
    ok(!VirtualminWebApps::Common::has_command("-a"), "has_command rejects leading-hyphen option injection");
}

# 9. Test Perl trailing-newline bypass defense (\z anchors)
{
    my ($ok, $err) = VirtualminWebApps::Common::validate_port("8080\n", 1024, 65535);
    ok(!$ok, "validate_port rejects trailing newline bypass");

    ($ok, $err) = VirtualminWebApps::Common::validate_domain("example.com\n");
    ok(!$ok, "validate_domain rejects trailing newline bypass");

    ($ok, $err) = VirtualminWebApps::Common::validate_identifier("valid_db\n");
    ok(!$ok, "validate_identifier rejects trailing newline bypass");

    my ($clean, $perr) = VirtualminWebApps::Common::sanitize_path("blog\n", 1);
    ok(!defined($clean) && $perr, "sanitize_path rejects trailing newline");
}

# 10. Test random_password (shell/env/URL safe alphanumeric)
{
    my $pw = VirtualminWebApps::Common::random_password(24);
    is(length($pw), 24, "random_password produces exact requested length");
    ok($pw =~ /^[A-Za-z0-9]{24}\z/, "random_password produces shell/env-safe alphanumeric output");
}

# 11. Test write_file_contents, secure_file_permissions, and verify_checksum
{
    my $tdir = VirtualminWebApps::Common::create_secure_temp_dir("test_common");
    ok(-d $tdir, "create_secure_temp_dir creates isolated temp dir");

    my $tfile = "$tdir/secret.conf";
    my ($wok, $werr) = VirtualminWebApps::Common::write_file_contents($tfile, "hello world\n", 0600);
    ok($wok && !$werr, "write_file_contents writes file with mode 0600");

    my $mode = (stat($tfile))[2] & 07777;
    is(sprintf("%04o", $mode), "0600", "write_file_contents enforces 0600 file permissions");

    # Known SHA-256 of "hello world\n"
    my $good_sha = "a948904f2f0f479b8f8197694b30184b0d2ed1c1cd2a1ec0fb85d299a192a447";
    my ($cok, $cerr) = VirtualminWebApps::Common::verify_checksum($tfile, $good_sha);
    ok($cok && !$cerr, "verify_checksum accepts matching SHA-256 digest");

    my ($bok, $berr) = VirtualminWebApps::Common::verify_checksum($tfile, "0" x 64);
    ok(!$bok && $berr =~ /mismatch/, "verify_checksum rejects mismatched SHA-256 digest");

    ($bok, $berr) = VirtualminWebApps::Common::verify_checksum($tfile, "not-a-sha");
    ok(!$bok && $berr =~ /64-character/, "verify_checksum rejects malformed checksum input");

    # Symlink rejection
    my $link = "$tdir/evil_link";
    symlink($tfile, $link);
    my ($sok, $serr) = VirtualminWebApps::Common::secure_file_permissions($link, 0600);
    ok(!$sok && $serr =~ /symlink/, "secure_file_permissions refuses symlink targets");

    my ($lwok, $lwerr) = VirtualminWebApps::Common::write_file_contents($link, "x");
    ok(!$lwok && $lwerr =~ /symlink/, "write_file_contents refuses symlink targets");
}

# 12. Test check_php_version helper contract
{
    my ($pok, $perr) = VirtualminWebApps::Common::check_php_version("99.99");
    ok(!$pok && defined($perr), "check_php_version rejects impossibly high PHP version requirement");
    ok(VirtualminWebApps::Common->can('check_php_version'), "check_php_version helper is exported in Common.pl");
}

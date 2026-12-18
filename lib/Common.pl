# lib/Common.pl
# Shared utility functions and secure coding standards for Virtualmin custom web app installers
# Follows PCI DSS v4.0 secure development requirements (Req 6.5, 8.3, 3.4)
package VirtualminWebApps::Common;

use strict;
use warnings;
use Digest::SHA;
use File::Basename;
use File::Path qw(make_path remove_tree);
use File::Temp qw(tempdir);

# _run_cmd(@argv)
# Safely executes an external command without invoking a shell (prevents command injection)
sub _run_cmd
{
    my (@argv) = @_;
    my $pid = open(my $fh, '-|');
    if (!defined($pid)) {
        return (1, "Failed to fork command '$argv[0]': $!");
    }
    if ($pid == 0) {
        open(STDERR, '>&STDOUT');
        { exec { $argv[0] } @argv; }
        print "Failed to execute '$argv[0]': $!\n";
        exit 127;
    }
    my $out = do { local $/; <$fh> };
    $out = '' if !defined($out);
    close($fh);
    my $rc = $? >> 8;
    return ($rc, $out);
}

# download_url($url, $dest_file, [$timeout], [$allow_http])
# Securely downloads a file via curl or wget without shell interpolation.
# Enforces HTTPS-only (including across redirects) unless $allow_http is explicitly set.
sub download_url
{
    my ($url, $dest, $timeout, $allow_http) = @_;
    $timeout = 120 if !defined($timeout) || $timeout !~ /^\d+\z/ || $timeout < 1 || $timeout > 3600;

    return (0, "Insecure URL scheme rejected: URL must be specified.") if !defined($url) || $url eq '';
    return (0, "Insecure URL rejected: contains control characters.") if $url =~ /[\r\n\0]/;

    # Validate URL scheme to prevent arbitrary protocol injection (file://, gopher://, ftp://, etc.)
    if ($allow_http) {
        if ($url !~ m{^https?://}i) {
            return (0, "Insecure URL scheme rejected: only http and https are permitted.");
        }
    } else {
        if ($url !~ m{^https://}i) {
            return (0, "Insecure URL scheme rejected: only https is permitted.");
        }
    }

    return (0, "Destination path must be specified.") if !defined($dest) || $dest eq '' || $dest =~ /\0/;
    return (0, "Refusing to overwrite symlink destination: $dest") if -l $dest;

    my $dest_dir = dirname($dest);
    if (!-d $dest_dir) {
        make_path($dest_dir);
    }

    my @argv;
    if (&has_command('curl')) {
        my $protos = $allow_http ? '=http,https' : '=https';
        @argv = (
            'curl', '-f', '-s', '-S', '-L',
            '--proto', $protos,
            '--proto-redir', $protos,
            '--connect-timeout', '15',
            '--max-time', "$timeout",
            '-o', $dest,
            '--', $url,
        );
    }
    elsif (&has_command('wget')) {
        @argv = (
            'wget', '-q',
            "--timeout=$timeout",
            ($allow_http ? () : ('--https-only')),
            '-O', $dest,
            '--', $url,
        );
    }
    else {
        return (0, "Neither curl nor wget is available on this system.");
    }

    my ($rc, $out) = &_run_cmd(@argv);
    if ($rc != 0 || !-f $dest || -s $dest == 0) {
        unlink($dest) if -f $dest && !-l $dest;
        return (0, "Download failed from $url: $out");
    }

    return (1, undef);
}

# verify_checksum($file_path, $expected_sha256)
# Verifies SHA-256 digest of a downloaded file using constant-time comparison
sub verify_checksum
{
    my ($file, $expected) = @_;
    return (0, "File does not exist: " . (defined($file) ? $file : '')) if !defined($file) || !-f $file || -l $file;
    return (0, "Expected SHA-256 checksum must be a 64-character hex string.")
        if !defined($expected) || $expected !~ /^[a-fA-F0-9]{64}\z/;

    my $sha = Digest::SHA->new(256);
    eval { $sha->addfile($file); };
    return (0, "Failed to compute SHA-256 for $file: $@") if $@;

    my $actual = lc($sha->hexdigest());
    my $target = lc($expected);

    # Constant-time comparison to avoid timing side-channels
    my $diff = 0;
    for my $i (0 .. 63) {
        $diff |= ord(substr($actual, $i, 1)) ^ ord(substr($target, $i, 1));
    }

    if ($diff != 0) {
        return (0, "SHA-256 checksum mismatch for $file (expected $target, got $actual)");
    }

    return (1, undef);
}

# _validate_archive_entries(@entries)
# Prevents Zip Slip / Tar Slip path traversal attacks (CWE-22)
sub _validate_archive_entries
{
    my (@entries) = @_;
    for my $entry (@entries) {
        $entry =~ s/\r?\n\z//;
        next if $entry eq '';
        if ($entry =~ m{^/} || $entry =~ m{(?:^|[/\\])\.\.(?:[/\\]|\z)}) {
            return (0, "Unsafe archive entry rejected (path traversal): $entry");
        }
    }
    return (1, undef);
}

# extract_archive($archive_path, $dest_dir, [$strip_components])
# Extracts .tar.gz, .tgz, .tar.xz, .txz, .tar.bz2, .tbz2, .tar, .zip using safe list-form execution
# and pre-extraction Zip Slip / Tar Slip traversal validation.
sub extract_archive
{
    my ($archive, $dest_dir, $strip_components) = @_;
    $strip_components = 0 if !defined($strip_components) || $strip_components eq '';
    if ($strip_components !~ /^\d+\z/) {
        return (0, "Invalid strip_components value: must be a non-negative integer.");
    }

    if (!defined($archive) || !-f $archive) {
        return (0, "Archive not found: " . (defined($archive) ? $archive : ''));
    }

    make_path($dest_dir) if !-d $dest_dir;

    my (@list_argv, @extract_argv);
    if ($archive =~ /\.(tar\.gz|tgz)\z/i) {
        @list_argv    = ('tar', '-tzf', $archive);
        @extract_argv = ('tar', '-xzf', $archive, '--no-same-owner',
                         ($strip_components > 0 ? "--strip-components=$strip_components" : ()),
                         '-C', $dest_dir);
    }
    elsif ($archive =~ /\.(tar\.xz|txz)\z/i) {
        @list_argv    = ('tar', '-tJf', $archive);
        @extract_argv = ('tar', '-xJf', $archive, '--no-same-owner',
                         ($strip_components > 0 ? "--strip-components=$strip_components" : ()),
                         '-C', $dest_dir);
    }
    elsif ($archive =~ /\.(tar\.bz2|tbz2)\z/i) {
        @list_argv    = ('tar', '-tjf', $archive);
        @extract_argv = ('tar', '-xjf', $archive, '--no-same-owner',
                         ($strip_components > 0 ? "--strip-components=$strip_components" : ()),
                         '-C', $dest_dir);
    }
    elsif ($archive =~ /\.tar\z/i) {
        @list_argv    = ('tar', '-tf', $archive);
        @extract_argv = ('tar', '-xf', $archive, '--no-same-owner',
                         ($strip_components > 0 ? "--strip-components=$strip_components" : ()),
                         '-C', $dest_dir);
    }
    elsif ($archive =~ /\.zip\z/i) {
        if (!&has_command('unzip')) {
            return (0, "'unzip' command is required to extract $archive");
        }
        @list_argv    = ('unzip', '-Z1', '--', $archive);
        @extract_argv = ('unzip', '-q', '-o', '--', $archive, '-d', $dest_dir);
    }
    else {
        return (0, "Unsupported archive format for $archive");
    }

    my ($lrc, $lout) = &_run_cmd(@list_argv);
    if ($lrc == 0) {
        my ($vok, $verr) = &_validate_archive_entries(split /\n/, $lout);
        return (0, $verr) if !$vok;
    }

    my ($rc, $out) = &_run_cmd(@extract_argv);
    if ($rc != 0) {
        return (0, "Extraction failed: $out");
    }

    return (1, undef);
}

# set_ownership_recursive($path, $user, [$group])
# Recursively assigns file ownership with input validation on user and group (no shell invocation)
sub set_ownership_recursive
{
    my ($path, $user, $group) = @_;
    return (1, undef) if !defined($path) || !-e $path;
    return (0, "User must be specified") if !defined($user) || $user eq '';

    # Validate user and group exist in system passwd/group databases
    my @pw = getpwnam($user);
    return (0, "User $user not found") if !@pw;
    my $uid = $pw[2];

    my $gid;
    if (defined($group) && $group ne '') {
        my @gr = getgrnam($group);
        return (0, "Group $group not found") if !@gr;
        $gid = $gr[2];
    } else {
        $gid = $pw[3];
    }

    my ($rc, $out) = &_run_cmd('chown', '-R', '-h', '--', "$uid:$gid", $path);
    return ($rc == 0) ? (1, undef) : (0, $out);
}

# set_domain_ownership($d, $path)
# Convenience wrapper assigning recursive ownership to the Virtualmin domain user and group
sub set_domain_ownership
{
    my ($d, $path) = @_;
    return (0, "Domain hashref must be specified") if !ref($d) || ref($d) ne 'HASH';
    my $user  = $d->{'user'};
    my $group = $d->{'group'} || $user;
    return &set_ownership_recursive($path, $user, $group);
}

# write_file_contents($file_path, $content, [$mode])
# Safely writes contents to a file (refusing symlinks) with optional permission enforcement
sub write_file_contents
{
    my ($file, $content, $mode) = @_;
    return (0, "File path must be specified") if !defined($file) || $file eq '' || $file =~ /\0/;
    return (0, "Refusing to write through symlink: $file") if -l $file;

    my $dir = dirname($file);
    make_path($dir) if $dir && !-d $dir;

    open(my $fh, '>', $file) or return (0, "Cannot write to $file: $!");
    print $fh (defined($content) ? $content : '');
    close($fh) or return (0, "Failed closing $file: $!");

    if (defined($mode)) {
        chmod($mode, $file) or return (0, "Failed to chmod $file: $!");
    }

    return (1, undef);
}

# has_command($cmd_name)
# Checks if command binary exists and is executable in PATH (pure Perl, zero shell invocation)
sub has_command
{
    my ($cmd) = @_;
    return 0 if !defined($cmd) || $cmd eq '' || $cmd =~ /[^a-zA-Z0-9_\-\.]/ || $cmd =~ /\.\./ || $cmd =~ /^-/;

    my $path_env = $ENV{'PATH'} || '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin';
    for my $dir (split /:/, $path_env) {
        next if !defined($dir) || $dir eq '';
        my $candidate = "$dir/$cmd";
        return 1 if -f $candidate && -x $candidate;
    }
    return 0;
}

# get_arch()
# Returns normalized CPU architecture: amd64, arm64, armv7
sub get_arch
{
    my ($rc, $arch) = &_run_cmd('uname', '-m');
    chomp($arch);
    if ($arch =~ /^(x86_64|amd64)\z/i) {
        return "amd64";
    }
    elsif ($arch =~ /^(aarch64|arm64)\z/i) {
        return "arm64";
    }
    elsif ($arch =~ /^armv7/i) {
        return "armv7";
    }
    return $arch;
}

# _read_csprng_string($len, \@chars)
# Reads unbiased random characters from /dev/urandom using rejection sampling
sub _read_csprng_string
{
    my ($len, $chars_ref) = @_;
    my $pool_size = scalar(@$chars_ref);
    my $limit     = 256 - (256 % $pool_size);
    my $key       = '';

    if (-r "/dev/urandom" && open(my $ufh, "<:raw", "/dev/urandom")) {
        while (length($key) < $len) {
            my $need = ($len - length($key)) * 2;
            my $got = read($ufh, my $raw, $need);
            last if !$got;
            for my $b (unpack("C*", $raw)) {
                next if $b >= $limit; # Rejection sampling eliminates modulo bias
                $key .= $chars_ref->[$b % $pool_size];
                last if length($key) >= $len;
            }
        }
        close($ufh);
    }

    if (length($key) < $len) {
        die "Cryptographically secure random source (/dev/urandom) unavailable";
    }

    return $key;
}

# generate_random_key($length, [$charset])
# PCI DSS Compliant (Req 8.3.6) Cryptographically secure random secret / password generator
# Reads directly from /dev/urandom using unbiased rejection sampling
sub generate_random_key
{
    my ($len, $charset) = @_;
    $len = 32 if !defined($len) || $len !~ /^\d+\z/;
    $len = 16 if $len < 16; # Enforce PCI DSS minimum recommended credential length

    my @chars;
    if (defined($charset) && length($charset) > 0) {
        @chars = split //, $charset;
    } else {
        # Comprehensive character pool with upper, lower, digits, and safe symbols
        @chars = ('A'..'Z', 'a'..'z', '0'..'9', '!', '@', '#', '$', '%', '^', '*', '_', '-', '+', '=');
    }

    return &_read_csprng_string($len, \@chars);
}

# random_password($length)
# Generates a cryptographically secure, shell/URL/systemd-safe alphanumeric password/secret
sub random_password
{
    my ($len) = @_;
    $len = 24 if !defined($len) || $len !~ /^\d+\z/ || $len < 1;
    my @chars = ('A'..'Z', 'a'..'z', '0'..'9');
    return &_read_csprng_string($len, \@chars);
}

# sanitize_path($input_path, [$allow_empty])
# PCI DSS Req 6.5.8 - Path Traversal Prevention
# Validates relative directory paths, rejecting '..', null bytes, control chars, and non-whitelisted characters
sub sanitize_path
{
    my ($path, $allow_empty) = @_;
    $allow_empty = 1 if !defined($allow_empty);

    return ("", undef) if (!defined($path) || $path eq "") && $allow_empty;
    return (undef, "Path cannot be empty") if (!defined($path) || $path eq "") && !$allow_empty;

    # Reject null bytes and newlines (poison null byte attack CWE-626 / CRLF)
    if ($path =~ /[\0\r\n]/) {
        return (undef, "Path traversal or null byte injection detected.");
    }

    # Strip leading and trailing slashes
    $path =~ s/^\/+//;
    $path =~ s/\/+\z//;

    # Reject directory traversal attempts (.. or ./ or \.. or encoded dots)
    if ($path =~ m{(^|/)\.\.(/|\z)} || $path =~ m{\\\.\.} || $path =~ m{\.\./}) {
        return (undef, "Path traversal sequence ('..') detected in path: $path");
    }

    # Strict whitelist character check: alphanumeric, hyphens, underscores, forward slashes
    if ($path =~ /[^a-zA-Z0-9_\-\/]/) {
        return (undef, "Path contains invalid characters. Only alphanumeric, hyphens, underscores, and forward slashes are allowed.");
    }

    # Prevent consecutive slashes
    $path =~ s/\/+/\//g;

    return ($path, undef);
}

# validate_port($port, [$min], [$max])
# Strict numeric validation and range checking for TCP ports (uses \z to prevent newline bypass)
sub validate_port
{
    my ($port, $min, $max) = @_;
    $min = defined($min) ? $min : 1024;
    $max = defined($max) ? $max : 65535;

    return (0, "Port must be specified") if !defined($port) || $port eq "";

    # Reject non-numeric input including trailing newlines (prevents command / SQL injection)
    if ($port !~ /^\d+\z/) {
        return (0, "Invalid port '$port': Port must be a numeric integer.");
    }

    if ($port < $min || $port > $max) {
        return (0, "Port $port is out of bounds (must be between $min and $max).");
    }

    return (1, undef);
}

# validate_domain($dom)
# Validates domain names against RFC 1123 / RFC 952 hostname standards
sub validate_domain
{
    my ($dom) = @_;
    return (0, "Domain must be specified") if !defined($dom) || $dom eq "";

    if (length($dom) > 253) {
        return (0, "Domain name exceeds maximum RFC length of 253 characters.");
    }

    # Check valid characters and label lengths (\z rejects trailing newlines)
    if ($dom !~ /^[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?)*\z/) {
        return (0, "Domain name '$dom' contains invalid characters or malformed labels.");
    }

    return (1, undef);
}

# validate_identifier($name, [$max_len])
# Validates database names, database users, and service names to prevent SQL and shell injection
sub validate_identifier
{
    my ($name, $max_len) = @_;
    $max_len ||= 64;

    return (0, "Identifier must be specified") if !defined($name) || $name eq "";

    if (length($name) > $max_len) {
        return (0, "Identifier '$name' exceeds maximum length of $max_len characters.");
    }

    if ($name !~ /^[a-zA-Z0-9_]+\z/) {
        return (0, "Identifier '$name' contains invalid characters. Only alphanumeric characters and underscores are allowed.");
    }

    return (1, undef);
}

# create_secure_temp_dir($prefix, [$base_dir])
# PCI DSS Req 3.4 & CWE-377 - Creates an isolated temporary directory with mode 0700 to prevent symlink attacks
sub create_secure_temp_dir
{
    my ($prefix, $base_dir) = @_;
    $prefix = "vmin_app" if !defined($prefix) || $prefix eq '';
    $prefix =~ s/[^a-zA-Z0-9_\-]/_/g;
    $base_dir ||= "/tmp";

    my $template = "$base_dir/${prefix}_XXXXXX";
    my $dir = tempdir($template, CLEANUP => 1);
    chmod(0700, $dir);

    return $dir;
}

# secure_file_permissions($file_path, [$mode])
# PCI DSS Req 3.4 - Sets restricted permissions (0600 or 0640) on sensitive configuration files holding credentials
sub secure_file_permissions
{
    my ($file, $mode) = @_;
    $mode = defined($mode) ? $mode : 0600;
    return (0, "File does not exist: " . (defined($file) ? $file : '')) if !defined($file) || !-f $file;
    return (0, "Refusing to change permissions on symlink: $file") if -l $file;

    chmod($mode, $file) or return (0, "Failed to chmod $file: $!");
    return (1, undef);
}

# check_php_version($min_version, [@required_extensions])
# Verifies local PHP runtime meets minimum version (e.g. "8.2") and optional extension requirements.
# Returns (1, undef) when satisfied, or (0, $error_message) when unmet.
sub check_php_version
{
    my ($min_ver, @req_exts) = @_;
    $min_ver = '8.1' if !defined($min_ver) || $min_ver !~ /^\d+(?:\.\d+)*\z/;

    if (!&has_command('php')) {
        return (0, "PHP CLI binary ('php') was not found in PATH; PHP $min_ver or newer is required.");
    }

    my ($rc, $ver_out) = &_run_cmd('php', '-r', 'echo PHP_VERSION;');
    chomp($ver_out);
    if ($rc != 0 || $ver_out !~ /^(\d+)\.(\d+)/) {
        return (0, "Unable to determine installed PHP version (minimum required: PHP $min_ver).");
    }

    my @have = split /\./, $ver_out;
    my @need = split /\./, $min_ver;
    for my $i (0 .. $#need) {
        my $h = int($have[$i] || 0);
        my $n = int($need[$i] || 0);
        if ($h < $n) {
            return (0, "Installed PHP $ver_out is below the minimum required version PHP $min_ver.");
        }
        last if $h > $n;
    }

    if (@req_exts) {
        my ($erc, $ext_out) = &_run_cmd('php', '-m');
        if ($erc == 0) {
            my %loaded = map { lc($_) => 1 } grep { $_ ne '' && $_ !~ /^\[/ } split /\r?\n/, $ext_out;
            my @missing = grep { !$loaded{lc($_)} } @req_exts;
            if (@missing) {
                return (0, "Missing required PHP extension(s): " . join(", ", @missing));
            }
        }
    }

    return (1, undef);
}

1;

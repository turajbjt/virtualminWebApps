# lib/ProxyHelper.pl
# Automated Apache and Nginx reverse proxy configuration for Virtualmin domains
# Hardened against HTTP response splitting, config directive injection, path traversal, and SSRF
package VirtualminWebApps::ProxyHelper;

use strict;
use warnings;

BEGIN {
    require "Common.pl" if !defined(&VirtualminWebApps::Common::validate_port);
}

# _validate_proxy_path($path)
# Strict validation against CRLF, Apache/Nginx config directive injection, and path traversal
sub _validate_proxy_path
{
    my ($path) = @_;
    return (0, "Insecure path rejected: contains control characters.") if !defined($path) || $path =~ /[\r\n\0]/;
    return (0, "Insecure path rejected: contains path traversal.") if $path =~ /\.\./;

    $path = "/$path" if $path !~ /^\//;
    $path =~ s/\/+\z// if $path ne '/';
    $path = '/' if $path eq '';

    # Strict allowlist: only URL path-safe chars (no spaces, quotes, semicolons, braces, $, %, #)
    if ($path !~ m{^/[a-zA-Z0-9_\-\./]*\z}) {
        return (0, "Insecure path rejected: contains invalid configuration characters.");
    }

    return (1, $path);
}

# setup_reverse_proxy
# Supports both positional arguments ($d, $app_name, $port, $websocket, $path, $timeout)
# and named arguments (domain_name => ..., local_port => ..., app_name => ..., websocket => ..., path => ...)
sub setup_reverse_proxy
{
    my (@args) = @_;
    my ($d, $app_name, $port, $enable_websocket, $path, $timeout);

    if (@args == 1 && ref($args[0]) eq 'HASH') {
        my $opts = $args[0];
        $d = ref($opts->{'domain_name'}) ? $opts->{'domain_name'} : { 'dom' => $opts->{'domain_name'} };
        $d->{'proxy_pass_mode'} = $opts->{'webserver'} if $opts->{'webserver'};
        $app_name = $opts->{'app_name'} || 'app';
        $port = $opts->{'local_port'} || $opts->{'port'};
        $enable_websocket = $opts->{'websocket'} || 0;
        $path = $opts->{'path'} || '/';
        $timeout = $opts->{'timeout'};
    } elsif (@args > 1 && $args[0] =~ /^[a-zA-Z_]/ && !ref($args[0]) && (@args % 2 == 0)) {
        my %opts = @args;
        $d = ref($opts{'domain_name'}) ? $opts{'domain_name'} : { 'dom' => $opts{'domain_name'} };
        $d->{'proxy_pass_mode'} = $opts{'webserver'} if $opts{'webserver'};
        $app_name = $opts{'app_name'} || 'app';
        $port = $opts{'local_port'} || $opts{'port'};
        $enable_websocket = $opts{'websocket'} || 0;
        $path = $opts{'path'} || '/';
        $timeout = $opts{'timeout'};
    } else {
        ($d, $app_name, $port, $enable_websocket, $path, $timeout) = @args;
    }

    $app_name ||= 'app';
    $app_name =~ s/[^a-zA-Z0-9_]/_/g; # Sanitize block tag name

    $path ||= '/';
    my ($path_ok, $path_or_err) = &_validate_proxy_path($path);
    return (0, $path_or_err) if !$path_ok;
    $path = $path_or_err;

    # Validate port integer bounds
    my ($port_ok, $port_err) = VirtualminWebApps::Common::validate_port($port, 1024, 65535);
    return (0, "Invalid reverse proxy target port: $port_err") if !$port_ok;

    if (defined($timeout) && ($timeout !~ /^\d+\z/ || $timeout < 1 || $timeout > 86400)) {
        $timeout = undef;
    }

    my $ws = &detect_webserver($d);

    if ($ws eq 'apache') {
        return &setup_apache_proxy($d, $app_name, $port, $enable_websocket, $path, $timeout);
    }
    elsif ($ws eq 'nginx') {
        return &setup_nginx_proxy($d, $app_name, $port, $enable_websocket, $path, $timeout);
    }
    else {
        return (0, "Unknown or unsupported webserver for domain " . ($d->{'dom'} || 'unknown'));
    }
}

# setup_proxy_pass($d, $target_url, [\%opts])
# Loopback-only reverse proxy helper used by daemon/container installers.
# Enforces 127.0.0.1/localhost upstream target to prevent SSRF.
sub setup_proxy_pass
{
    my ($d, $target_url, $opts) = @_;
    $opts ||= {};
    return (0, "Target URL must be specified") if !defined($target_url) || $target_url eq '';

    if ($target_url !~ m{^https?://(?:127\.0\.0\.1|localhost):(\d+)(/.*)?\z}i) {
        return (0, "Insecure proxy target rejected: only local loopback (127.0.0.1/localhost) URLs are permitted.");
    }

    my $port = $1;
    my $path = $opts->{'path'} || $2 || '/';
    my $ws   = $opts->{'websocket'} ? 1 : 0;
    my $timeout = $opts->{'timeout'};

    my $app_name = $opts->{'app_name'};
    if (!$app_name) {
        # Derive deterministic block name from calling script if not supplied
        my (undef, $caller_file) = caller(0);
        if ($caller_file && $caller_file =~ m{([^/]+)\.pl\z}) {
            $app_name = $1;
        } else {
            $app_name = "app_$port";
        }
    }

    return &setup_reverse_proxy($d, $app_name, $port, $ws, $path, $timeout);
}

# add_reverse_proxy - alias to setup_reverse_proxy
sub add_reverse_proxy
{
    return &setup_reverse_proxy(@_);
}

# remove_reverse_proxy
# Supports both positional ($d, $app_name) and named arguments (domain_name => ..., app_name => ...)
sub remove_reverse_proxy
{
    my (@args) = @_;
    my ($d, $app_name);

    if (@args > 1 && $args[0] =~ /^[a-zA-Z_]/ && !ref($args[0]) && (@args % 2 == 0)) {
        my %opts = @args;
        $d = ref($opts{'domain_name'}) ? $opts{'domain_name'} : { 'dom' => $opts{'domain_name'} };
        $app_name = $opts{'app_name'} || 'app';
    } else {
        ($d, $app_name) = @args;
    }

    $app_name ||= 'app';
    $app_name =~ s/[^a-zA-Z0-9_]/_/g;

    my $webserver = &detect_webserver($d);

    if ($webserver eq 'apache') {
        return &remove_apache_proxy($d, $app_name);
    }
    elsif ($webserver eq 'nginx') {
        return &remove_nginx_proxy($d, $app_name);
    }
    return 1;
}

# detect_webserver($d)
sub detect_webserver
{
    my ($d) = @_;
    return 'apache' if !ref($d);
    if ($d->{'nginx'} || ($d->{'proxy_pass_mode'} && $d->{'proxy_pass_mode'} eq 'nginx')) {
        return 'nginx';
    }
    return 'apache';
}

# setup_apache_proxy
sub setup_apache_proxy
{
    my ($d, $app_name, $port, $enable_websocket, $path, $timeout) = @_;
    my $conf_file = &get_apache_conf_file($d);
    return (0, "Could not determine Apache configuration file for " . ($d->{'dom'} || 'unknown')) if !$conf_file || !-f $conf_file;

    # Read config
    my $content = &read_file_contents($conf_file);
    return (0, "Empty Apache configuration file: $conf_file") if !$content;

    # Remove existing block if present
    $content = &strip_block($content, $app_name);

    # Generate directive block
    my $block = "# BEGIN VIRTUALMIN WEBAPP: $app_name\n";
    $block   .= "ProxyPreserveHost On\n";
    $block   .= "ProxyRequests Off\n";
    $block   .= "ProxyTimeout $timeout\n" if defined($timeout);
    $block   .= "RequestHeader set X-Forwarded-Proto expr=%{REQUEST_SCHEME}\n";

    if ($enable_websocket) {
        $block .= "RewriteEngine On\n";
        $block .= "RewriteCond %{HTTP:Upgrade} =websocket [NC]\n";
        if ($path eq '/') {
            $block .= "RewriteRule ^/(.*)           ws://127.0.0.1:$port/\$1 [P,L]\n";
        } else {
            my $rel = $path;
            $rel =~ s/^\///;
            $block .= "RewriteRule ^/\Q$rel\E/(.*)    ws://127.0.0.1:$port/$rel/\$1 [P,L]\n";
        }
        $block .= "RewriteCond %{HTTP:Upgrade} !=websocket [NC]\n";
    }

    if ($path eq '/') {
        $block .= "ProxyPass / http://127.0.0.1:$port/\n";
        $block .= "ProxyPassReverse / http://127.0.0.1:$port/\n";
    }
    else {
        $block .= "ProxyPass $path http://127.0.0.1:$port$path\n";
        $block .= "ProxyPassReverse $path http://127.0.0.1:$port$path\n";
    }
    $block .= "# END VIRTUALMIN WEBAPP: $app_name\n";

    # Insert before </VirtualHost> in SSL (port 443) or standard (port 80) blocks
    if ($content =~ /<\/VirtualHost>/i) {
        $content =~ s/(<\/VirtualHost>)/$block$1/gi;
    } else {
        $content .= "\n$block\n";
    }

    if (!&write_file_contents($conf_file, $content)) {
        return (0, "Failed to write Apache configuration file: $conf_file");
    }
    &reload_webserver('apache');

    return (1, undef);
}

# remove_apache_proxy
sub remove_apache_proxy
{
    my ($d, $app_name) = @_;
    my $conf_file = &get_apache_conf_file($d);
    return 1 if !$conf_file || !-f $conf_file;

    my $content = &read_file_contents($conf_file);
    return 1 if !$content;
    my $new_content = &strip_block($content, $app_name);

    if ($new_content ne $content) {
        &write_file_contents($conf_file, $new_content);
        &reload_webserver('apache');
    }
    return 1;
}

# setup_nginx_proxy
sub setup_nginx_proxy
{
    my ($d, $app_name, $port, $enable_websocket, $path, $timeout) = @_;
    my $conf_file = &get_nginx_conf_file($d);
    return (0, "Could not determine Nginx configuration file for " . ($d->{'dom'} || 'unknown')) if !$conf_file || !-f $conf_file;

    my $content = &read_file_contents($conf_file);
    return (0, "Empty Nginx configuration file: $conf_file") if !$content;

    $content = &strip_block($content, $app_name);

    my $loc = ($path eq '/') ? '/' : "$path/";
    my $block = "# BEGIN VIRTUALMIN WEBAPP: $app_name\n";
    $block   .= "    location $loc {\n";
    $block   .= "        proxy_pass http://127.0.0.1:$port;\n";
    $block   .= "        proxy_set_header Host \$host;\n";
    $block   .= "        proxy_set_header X-Real-IP \$remote_addr;\n";
    $block   .= "        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;\n";
    $block   .= "        proxy_set_header X-Forwarded-Proto \$scheme;\n";
    if (defined($timeout)) {
        $block .= "        proxy_read_timeout ${timeout}s;\n";
        $block .= "        proxy_send_timeout ${timeout}s;\n";
    }

    if ($enable_websocket) {
        $block .= "        proxy_http_version 1.1;\n";
        $block .= "        proxy_set_header Upgrade \$http_upgrade;\n";
        $block .= "        proxy_set_header Connection \"upgrade\";\n";
    }

    $block .= "    }\n";
    $block .= "# END VIRTUALMIN WEBAPP: $app_name\n";

    # Insert inside server { ... } block
    if ($content =~ /(server\s*\{)/) {
        $content =~ s/(server\s*\{)/$1\n$block/;
    } else {
        $content .= "\n$block\n";
    }

    if (!&write_file_contents($conf_file, $content)) {
        return (0, "Failed to write Nginx configuration file: $conf_file");
    }
    &reload_webserver('nginx');

    return (1, undef);
}

# remove_nginx_proxy
sub remove_nginx_proxy
{
    my ($d, $app_name) = @_;
    my $conf_file = &get_nginx_conf_file($d);
    return 1 if !$conf_file || !-f $conf_file;

    my $content = &read_file_contents($conf_file);
    return 1 if !$content;
    my $new_content = &strip_block($content, $app_name);

    if ($new_content ne $content) {
        &write_file_contents($conf_file, $new_content);
        &reload_webserver('nginx');
    }
    return 1;
}

sub strip_block
{
    my ($text, $app_name) = @_;
    return $text if !defined($text) || !defined($app_name);
    $text =~ s/# BEGIN VIRTUALMIN WEBAPP: \Q$app_name\E.*?# END VIRTUALMIN WEBAPP: \Q$app_name\E\n?//gs;
    return $text;
}

sub get_apache_conf_file
{
    my ($d) = @_;
    return undef if !ref($d);
    return $d->{'apache_conf'} if $d->{'apache_conf'} && -f $d->{'apache_conf'} && !-l $d->{'apache_conf'};

    my $dom = $d->{'dom'} || '';
    my ($dom_ok) = VirtualminWebApps::Common::validate_domain($dom);
    return undef if !$dom_ok;

    my @candidates = (
        "/etc/apache2/sites-available/$dom.conf",
        "/etc/apache2/sites-enabled/$dom.conf",
        "/etc/httpd/conf.d/$dom.conf",
        "/etc/apache2/conf.d/$dom.conf"
    );
    foreach my $c (@candidates) {
        return $c if -f $c;
    }
    return undef;
}

sub get_nginx_conf_file
{
    my ($d) = @_;
    return undef if !ref($d);
    return $d->{'nginx_conf'} if $d->{'nginx_conf'} && -f $d->{'nginx_conf'} && !-l $d->{'nginx_conf'};

    my $dom = $d->{'dom'} || '';
    my ($dom_ok) = VirtualminWebApps::Common::validate_domain($dom);
    return undef if !$dom_ok;

    my @candidates = (
        "/etc/nginx/sites-available/$dom.conf",
        "/etc/nginx/sites-enabled/$dom.conf",
        "/etc/nginx/conf.d/$dom.conf"
    );
    foreach my $c (@candidates) {
        return $c if -f $c;
    }
    return undef;
}

sub reload_webserver
{
    my ($srv) = @_;
    if ($srv eq 'apache') {
        system("systemctl reload apache2 2>/dev/null || systemctl reload httpd 2>/dev/null");
    } elsif ($srv eq 'nginx') {
        system("systemctl reload nginx 2>/dev/null");
    }
}

sub read_file_contents
{
    my ($file) = @_;
    return undef if !defined($file) || !-f $file;
    open(my $fh, '<', $file) or return undef;
    local $/;
    my $content = <$fh>;
    close($fh);
    return $content;
}

sub write_file_contents
{
    my ($file, $content) = @_;
    return 0 if !defined($file) || $file eq '' || -l $file;
    open(my $fh, '>', $file) or return 0;
    print $fh $content;
    close($fh) or return 0;
    return 1;
}

1;

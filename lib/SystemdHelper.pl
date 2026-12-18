# lib/SystemdHelper.pl
# Systemd service unit management for daemon-based Virtualmin web applications
# Hardened against path traversal, option injection, template injection, and world-readable secrets
package VirtualminWebApps::SystemdHelper;

use strict;
use warnings;
use File::Path qw(make_path);

our $SYSTEMD_SYSTEM_DIR = "/etc/systemd/system";

# validate_service_name($service_name)
# Prevents path traversal ('..'), leading hyphen option injection, and trailing newline bypass
sub validate_service_name
{
    my ($name) = @_;
    return 0 if !defined($name) || $name eq "";
    return 0 if $name =~ /[\r\n\0]/;

    # Strip .service suffix for checking
    my $base = $name;
    $base =~ s/\.service\z//;

    return 0 if $base eq "" || length($base) > 200;
    return 0 if $base =~ /\.\./;
    return ($base =~ /^[a-zA-Z0-9][a-zA-Z0-9_\-\.]*\z/) ? 1 : 0;
}

# create_service_unit($service_name, $unit_content)
# Writes a .service file safely (0600 if unit embeds secrets, 0644 otherwise) and reloads systemd
sub create_service_unit
{
    my ($service_name, $content) = @_;
    if (!&validate_service_name($service_name)) {
        return (0, "Invalid or insecure service unit name: " . (defined($service_name) ? $service_name : ''));
    }

    $service_name .= ".service" if $service_name !~ /\.service\z/;

    my $file_path = "$SYSTEMD_SYSTEM_DIR/$service_name";
    return (0, "Refusing to overwrite symlink unit file: $file_path") if -l $file_path;

    open(my $fh, '>', $file_path) or return (0, "Cannot write to $file_path: $!");
    print $fh $content;
    close($fh) or return (0, "Failed closing $file_path: $!");

    # PCI DSS Req 3.4: Restrict unit permissions to 0600 if credentials/secrets are present
    my $has_secrets = (defined($content) && $content =~ /(?:PASSWORD|SECRET|TOKEN|MASTER_KEY|API_KEY|AUTH_KEY|SERVER_PASS|ROOT_PASSWORD)=/i) ? 1 : 0;
    chmod($has_secrets ? 0600 : 0644, $file_path);

    &systemctl("daemon-reload");

    return (1, $file_path);
}

# install_service_unit - alias to create_service_unit
sub install_service_unit
{
    return &create_service_unit(@_);
}

# install_service_from_template($service_name, $tpl_path, \%subs)
# Renders a systemd unit template with sanitized substitutions (blocking directive injection),
# writes the unit file, enables, and starts the service.
sub install_service_from_template
{
    my ($service_name, $tpl_path, $subs) = @_;

    if (!&validate_service_name($service_name)) {
        return (0, "Invalid or insecure service unit name: " . (defined($service_name) ? $service_name : ''));
    }
    if (!defined($tpl_path) || !-f $tpl_path) {
        return (0, "Service template not found: " . (defined($tpl_path) ? $tpl_path : ''));
    }
    $subs ||= {};
    return (0, "Substitutions must be a hash reference") if ref($subs) ne 'HASH';

    # Reject control characters / newlines in substitution values to prevent systemd directive injection
    for my $k (keys %$subs) {
        my $v = $subs->{$k};
        next if !defined($v);
        if ($v =~ /[\r\n\0]/) {
            return (0, "Insecure template substitution rejected for key '$k': contains control characters.");
        }
    }

    open(my $tfh, '<', $tpl_path) or return (0, "Cannot read template $tpl_path: $!");
    local $/;
    my $content = <$tfh>;
    close($tfh);

    for my $k (keys %$subs) {
        my $v = defined($subs->{$k}) ? $subs->{$k} : '';
        $content =~ s/\$\{\Q$k\E\}/$v/g;
        $content =~ s/%%\Q$k\E%%/$v/g;
        $content =~ s/%\Q$k\E%/$v/g;
    }

    my ($ok, $res) = &create_service_unit($service_name, $content);
    return (0, $res) if !$ok;

    my $unit = $service_name;
    $unit .= ".service" if $unit !~ /\.service\z/;
    &enable_service($unit);
    &start_service($unit);

    return (1, $res);
}

# remove_service_unit($service_name)
# Stops, disables, removes unit file and reloads systemd
sub remove_service_unit
{
    my ($service_name) = @_;
    if (!&validate_service_name($service_name)) {
        return (0, "Invalid or insecure service unit name: " . (defined($service_name) ? $service_name : ''));
    }

    $service_name .= ".service" if $service_name !~ /\.service\z/;

    &stop_service($service_name);
    &disable_service($service_name);

    my $file_path = "$SYSTEMD_SYSTEM_DIR/$service_name";
    if (-f $file_path && !-l $file_path) {
        unlink($file_path);
    }

    &systemctl("daemon-reload");
    return 1;
}

# start_service($service_name)
sub start_service
{
    my ($service_name) = @_;
    return (0, "Invalid service name") if !&validate_service_name($service_name);
    return &systemctl("start", "--", $service_name);
}

# stop_service($service_name)
sub stop_service
{
    my ($service_name) = @_;
    return (0, "Invalid service name") if !&validate_service_name($service_name);
    return &systemctl("stop", "--", $service_name);
}

# restart_service($service_name)
sub restart_service
{
    my ($service_name) = @_;
    return (0, "Invalid service name") if !&validate_service_name($service_name);
    return &systemctl("restart", "--", $service_name);
}

# enable_service($service_name)
sub enable_service
{
    my ($service_name) = @_;
    return (0, "Invalid service name") if !&validate_service_name($service_name);
    return &systemctl("enable", "--", $service_name);
}

# disable_service($service_name)
sub disable_service
{
    my ($service_name) = @_;
    return (0, "Invalid service name") if !&validate_service_name($service_name);
    return &systemctl("disable", "--", $service_name);
}

# is_service_active($service_name)
sub is_service_active
{
    my ($service_name) = @_;
    return 0 if !&validate_service_name($service_name);
    my ($rc, $out) = &systemctl("is-active", "--", $service_name);
    chomp($out);
    return ($rc == 0 && $out eq "active") ? 1 : 0;
}

# systemctl(@args)
# Safe list-form execution (zero shell interpolation)
sub systemctl
{
    my (@args) = @_;
    my $pid = open(my $fh, '-|');
    if (!defined($pid)) {
        return (1, "Failed to fork systemctl: $!");
    }
    if ($pid == 0) {
        open(STDERR, '>&STDOUT');
        { exec { 'systemctl' } 'systemctl', @args; }
        print "Failed to execute systemctl: $!\n";
        exit 127;
    }
    my $out = do { local $/; <$fh> };
    $out = '' if !defined($out);
    close($fh);
    my $rc = $? >> 8;
    return ($rc, $out);
}

1;

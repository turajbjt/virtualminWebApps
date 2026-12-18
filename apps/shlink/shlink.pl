# apps/shlink/shlink.pl
# Virtualmin Web App installer for Shlink URL Shortener
#

use strict;
use warnings;
use File::Basename;
use File::Path qw(make_path remove_tree);

use Cwd qw(abs_path);

# Include shared libraries
BEGIN {
    my $real_file = eval { abs_path(__FILE__) } || __FILE__;
    my $dir = dirname($real_file);
    unshift @INC, "$dir/lib" if -d "$dir/lib";
    unshift @INC, "$dir/../../lib" if -d "$dir/../../lib";
    unshift @INC, "$dir/../lib" if -d "$dir/../lib";
}

require "Common.pl";

sub script_shlink_desc
{
    return "Shlink - Self-Hosted URL Shortener";
}

sub script_shlink_uses
{
    return ( "php", "mysql" );
}

sub script_shlink_category
{
    return "Utilities";
}

sub script_shlink_author
{
    return "Alejandro Celaya & Shlink Contributors";
}

sub script_shlink_site
{
    return "https://shlink.io";
}

sub script_shlink_versions
{
    return ( "5.2.0" );
}

sub script_shlink_release
{
    return 1;
}

sub script_shlink_passmode
{
    return 0;
}

sub script_shlink_params
{
    my ($d) = @_;
    my $html = "";

    $html .= "<tr> <td><b>Install Subdirectory</b></td> <td>";
    $html .= "<input name=\"shlink_dir\" size=\"25\" value=\"shlink\"> ";
    $html .= "(Default: /shlink, leave empty for document root /)</td> </tr>";

    $html .= "<tr> <td><b>Database Name</b></td> <td>";
    $html .= "<input name=\"shlink_db\" size=\"25\" value=\"shlink\"> ";
    $html .= "(MySQL/MariaDB database for short links and analytics)</td> </tr>";

    return $html;
}

sub script_shlink_parse
{
    my ($d, $in) = @_;
    my $raw_dir = $in->{'shlink_dir'} || '';

    my ($clean_dir, $dir_err) = VirtualminWebApps::Common::sanitize_path($raw_dir, 1);
    return $dir_err if $dir_err;

    my $db = $in->{'shlink_db'} || 'shlink';
    if ($db =~ /[^a-zA-Z0-9_]/) {
        return "Database name contains invalid characters";
    }

    return { 'dir' => $clean_dir, 'db' => $db };
}

sub script_shlink_check
{
    my ($d, $ver, $textdb, $dir) = @_;

    if (!$d->{'php'}) {
        return "Shlink requires PHP to be enabled for $d->{'dom'}.";
    }

    if (!$d->{'mysql'}) {
        return "Shlink requires MySQL/MariaDB to be enabled for $d->{'dom'}.";
    }
    if (VirtualminWebApps::Common::has_command('php')) {
        my ($php_ok, $php_err) = VirtualminWebApps::Common::check_php_version("8.4", "intl", "pdo_mysql", "curl");
        return $php_err if !$php_ok;
    }

    return undef;
}

sub script_shlink_files
{
    my ($d, $ver, $opts) = @_;
    my $tag = ($ver eq 'latest') ? "5.2.0" : $ver;
    my $filename = "shlink${tag}_php8.4_dist.zip";
    return (
        {
            'name' => $filename,
            'url'  => "https://github.com/shlinkio/shlink/releases/download/v$tag/$filename"
        }
    );
}

sub script_shlink_install
{
    my ($d, $version, $opts) = @_;
    my $dom = $d->{'dom'};
    my $user = $d->{'user'};
    my $home = $d->{'home'};
    my $dir = $opts->{'dir'} || "shlink";
    my $db_name = $opts->{'db'} || "shlink";

    my $target_dir = "$home/public_html/$dir";
    $target_dir =~ s/\/$//;

    make_path($target_dir, { mode => 0755 });

    my $tag = ($version eq 'latest') ? "5.2.0" : $version;
    my $filename = "shlink${tag}_php8.4_dist.zip";
    my $url = "https://github.com/shlinkio/shlink/releases/download/v$tag/$filename";
    my $tmp_dir = VirtualminWebApps::Common::create_secure_temp_dir("shlink");
    my $archive = "$tmp_dir/$filename";

    my ($dok, $derr) = VirtualminWebApps::Common::download_url($url, $archive, 300);
    return (0, "Download failed: $derr") if !$dok;

    my ($eok, $eerr) = VirtualminWebApps::Common::extract_archive($archive, $target_dir);
    return (0, "Extraction failed: $eerr") if !$eok;

    VirtualminWebApps::Common::set_domain_ownership($d, $target_dir);

    return (1, "Shlink URL Shortener v$version successfully installed to $target_dir.");
}


sub script_shlink_uninstall
{
    my ($d, $ver, $opts) = @_;
    my $doc_root = $d->{'public_html'} || "$d->{'home'}/public_html";
    my $target_dir = $opts->{'dir'} ? "$doc_root/$opts->{'dir'}" : $doc_root;

    if ($opts->{'dir'} && -d $target_dir) {
        remove_tree($target_dir);
    }
    return 1;
}

1;

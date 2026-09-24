#!/usr/bin/perl
use warnings;
use strict;
use autodie;
#use Data::Dump qw(dump);

my $clone = $ARGV[0] || die "Usage: $0 /zamd/clone/koha*-2023-10-27\n";
die "$clone ERROR $!" unless -e $clone;
my $date = $1 if $clone =~ m/(\d\d\d\d-\d\d-\d\d)/;

warn "# clone $clone date $date\n";

sub append_to {
	my ($path,$what) = @_;
	my $full_path = "$clone/$path";
	my $fh;
	my $allready_done = 0;
	if ( ! -e $full_path ) {
		print "WARNING $full_path doesn't exists, skipping adding $what\n";
		open($fh, '>', $full_path);
	} else {
		open($fh, '<', $full_path);
		while(<$fh>) {
			$allready_done = 1 if m/\Q$what\E/;
		}
		close($fh);
	}
	if ( ! $allready_done ) {
		open($fh, '>>', $full_path);
		print $fh $what . "\n";
		close($fh);
		print "MODIFIED $full_path $what\n";
	}
}

foreach my $path ( qw(
	root/.bashrc
	home/dpavlin/.bashrc
) ) {

append_to $path => 'export http_proxy=http://193.198.212.255:8888';
append_to $path => 'export https_proxy=http://193.198.212.255:8888';
append_to $path => 'PS1="'.$date.' $PS1"';

}

sub comment_line {
	my ( $path, $pattern ) = @_;
	$path = "$clone/$path";
	open(my $i, '<', $path);
	open(my $o ,'>', $path . '.new');
	my @found;
	while(<$i>) {
		if ( m/$pattern/ && ! m/^#/ ) {
			print "# $path $pattern commented $_";
			push @found, $_;
			s/^/#/;
		}
		print $o $_;
	}
	close($i);
	close($o);
	if ( @found ) {
		warn "# $path modified\n";
		rename $path . '.new' => $path;
	}
	#warn "## comment_line $path $pattern =( @found )\n";
	return join("\n", @found);
}

# comment out nfs, cifs and block device filesystems in /etc/fstab
comment_line "/etc/fstab" => '(nfs|cifs|^/dev/[sv]d)';

# fix inittab for container: disable vt/serial gettys and enable console getty
if ( -e "$clone/etc/inittab" ) {
	comment_line "/etc/inittab" => '^[0-9]:[0-9]*:respawn:/sbin/getty';
	comment_line "/etc/inittab" => '^T[0-9]:[0-9]*:respawn:/sbin/getty';
	append_to    "/etc/inittab" => 'c1:2345:respawn:/sbin/getty --noclear 38400 console';
}

# Debian 8 (jessie) systemd v215 cannot boot under host cgroups v2.
# Switch to sysvinit which boots cleanly in container without cgroups.
if ( -e "$clone/etc/debian_version" ) {
	open(my $dfh, '<', "$clone/etc/debian_version");
	my $deb_ver = <$dfh> || '';
	close($dfh);
	if ( $deb_ver =~ /^8\./ ) {
		if ( -e "$clone/lib/systemd/systemd" && ! -e "$clone/lib/systemd/systemd.disabled" ) {
			warn "# Debian 8 ($deb_ver): disabling /lib/systemd/systemd to use sysvinit\n";
			rename "$clone/lib/systemd/systemd" => "$clone/lib/systemd/systemd.disabled";
		}
		if ( -e "$clone/lib/sysvinit/init" ) {
			warn "# Debian 8: pointing /sbin/init to /lib/sysvinit/init\n";
			unlink "$clone/sbin/init" if -l "$clone/sbin/init" || -e "$clone/sbin/init";
			symlink "/lib/sysvinit/init" => "$clone/sbin/init";
		}
	}
}

if ( comment_line "/etc/resolv.conf" => '^nameserver 193.198.212.8' ) {
	append_to    "/etc/resolv.conf" => 'nameserver 193.198.212.255';
}
if ( comment_line '/etc/resolv.conf' => '^nameserver 10.20.0.200' ) {
	append_to    "/etc/resolv.conf" => 'nameserver 10.21.0.254';
}

# disable IPv6 inside container so that our http ipv4 proxy works
#append_to '/etc/sysctl.conf' => 'net.ipv6.conf.all.disable_ipv6 = 1';

# TODO: add gw to autorized_keys

append_to '/etc/sudoers' => 'dpavlin ALL=(ALL) NOPASSWD: ALL';

# configure system-wide proxy in /etc/environment
foreach my $var (
	'http_proxy="http://193.198.212.255:8888"',
	'https_proxy="http://193.198.212.255:8888"',
	'no_proxy="localhost,127.0.0.1,*.ffzg.hr,*.ffzg.unizg.hr"',
) {
	append_to '/etc/environment' => $var;
}

# configure Apache envvars
if ( -e "$clone/etc/apache2/envvars" ) {
	append_to '/etc/apache2/envvars' => 'export http_proxy=http://193.198.212.255:8888';
	append_to '/etc/apache2/envvars' => 'export https_proxy=http://193.198.212.255:8888';
	append_to '/etc/apache2/envvars' => 'export no_proxy="localhost,127.0.0.1,*.ffzg.hr,*.ffzg.unizg.hr"';
}

# configure uwsgi vassals
if ( -e "$clone/etc/uwsgi-emperor/vassals-default.ini" ) {
	append_to '/etc/uwsgi-emperor/vassals-default.ini' => 'env = http_proxy=http://193.198.212.255:8888';
	append_to '/etc/uwsgi-emperor/vassals-default.ini' => 'env = https_proxy=http://193.198.212.255:8888';
	append_to '/etc/uwsgi-emperor/vassals-default.ini' => 'env = no_proxy=localhost,127.0.0.1,*.ffzg.hr,*.ffzg.unizg.hr';
}

# deploy global WordPress proxy helper via PHP auto_prepend_file
my $wp_proxy_php = "$clone/etc/php/wp-env-proxy.php";
if ( ! -d "$clone/etc/php" ) {
	mkdir "$clone/etc/php", 0755;
}
open(my $pfh, '>', $wp_proxy_php);
print $pfh <<'EOF';
<?php
// Global environment-to-WordPress proxy bridge
if (!defined('WP_PROXY_HOST')) {
    $proxy = getenv('http_proxy') ?: getenv('HTTP_PROXY')
          ?: getenv('https_proxy') ?: getenv('HTTPS_PROXY');

    if (!$proxy && file_exists('/etc/environment')) {
        $env = @parse_ini_file('/etc/environment');
        if (!empty($env['http_proxy'])) {
            $proxy = $env['http_proxy'];
        } elseif (!empty($env['https_proxy'])) {
            $proxy = $env['https_proxy'];
        }
    }

    if ($proxy) {
        $parts = parse_url($proxy);
        if (!empty($parts['host'])) {
            define('WP_PROXY_HOST', $parts['host']);
            define('WP_PROXY_PORT', !empty($parts['port']) ? (string)$parts['port'] : '8888');
            if (!empty($parts['user'])) {
                define('WP_PROXY_USERNAME', $parts['user']);
            }
            if (!empty($parts['pass'])) {
                define('WP_PROXY_PASSWORD', $parts['pass']);
            }
            if (!defined('WP_PROXY_BYPASS_HOSTS')) {
                $no_proxy = getenv('no_proxy') ?: getenv('NO_PROXY');
                if (!$no_proxy && !empty($env['no_proxy'])) {
                    $no_proxy = $env['no_proxy'];
                }
                define('WP_PROXY_BYPASS_HOSTS', $no_proxy ?: 'localhost, 127.0.0.1, *.ffzg.hr, *.ffzg.unizg.hr');
            }
        }
    }
}
EOF
close($pfh);
chmod 0644, $wp_proxy_php;
warn "# deployed $wp_proxy_php\n";

# enable in all PHP versions (PHP 5 on pauk, PHP 7.x on ws1/ws2/ws3)
my @mod_dirs = glob("$clone/etc/php/*/mods-available $clone/etc/php5/mods-available");
foreach my $mod_dir ( @mod_dirs ) {
	my $ini_file = "$mod_dir/wp-proxy.ini";
	open(my $ifh, '>', $ini_file);
	print $ifh "; Global WordPress proxy auto-configuration\nauto_prepend_file = /etc/php/wp-env-proxy.php\n";
	close($ifh);
	chmod 0644, $ini_file;
	warn "# configured $ini_file\n";

	# link into all conf.d directories for each SAPI (cli, embed, fpm, apache2)
	(my $php_base = $mod_dir) =~ s{/mods-available$}{};
	my @conf_dirs = glob("$php_base/*/conf.d");
	foreach my $conf_dir ( @conf_dirs ) {
		my $link = "$conf_dir/10-wp-proxy.ini";
		if ( ! -e $link && ! -l $link ) {
			symlink "../../mods-available/wp-proxy.ini" => $link;
			warn "# linked $link -> ../../mods-available/wp-proxy.ini\n";
		}
	}
}




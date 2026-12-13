#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-RelayRecipe.t - what every relay shares: its host key, where its
ban keys land, and the one directive of sshd that reads them

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};

use File::Temp();
use File::Slurper::Temp();
use File::Which();
use IPC::Run3();
use Time::HiRes();

use FindBin::libs;

use Provisioner::Cookbook();

# A relay that says nothing of its own.
package Bare::Relay {
    use parent qw{Provisioner::RelayRecipe};
    sub recipe_name { return 'barerelay' }
}

subtest 'a relay must say where its registrations are, and which ports a ban closes' => sub {
    my $must = qr/\ABare::Relay[ ]is[ ]a[ ]relay,[ ]so[ ]it[ ]must[ ]say/;
    like( exception { Bare::Relay->relay_dir },    qr/$must[ ]where/,         'the directory' );
    like( exception { Bare::Relay->banned_ports }, qr/$must[ ]which[ ]ports/, 'and the ports' );
};

subtest 'each relay has its own set of bans, and its own files on the guests behind it' => sub {
    is( Bare::Relay->ban_set,                        'barerelay-bans',                                 'the set is named for the recipe' );
    is( Bare::Relay->key_path('web.test.test'),      '/etc/fail2ban/barerelay/web.test.test.key.b64',  'so is the directory of the ban key on the guest' );
    is( Bare::Relay->host_key_path('web.test.test'), '/etc/fail2ban/barerelay/web.test.test.host.b64', 'and of the host key that it pins' );

    my $grant = { recipe => 'barerelay', guest => 'relay.test.test', client => 'web.test.test' };
    like( exception { Bare::Relay->issue_grant($grant) }, qr/must[ ]say[ ]what[ ]it[ ]issues/, 'a relay must say what it issues to a guest that registers' );

    my $relay = Test::MockModule->new( 'Bare::Relay', no_auto => 1 );
    $relay->define( registration_files => sub { return ( '/bogus/registration' => { issue => { guest => 'relay.test.test', command => 'bogus' } } ) } );
    my %file = Bare::Relay->issue_grant($grant);
    is_deeply( [ sort keys %file ], [qw{/bogus/registration /etc/fail2ban/barerelay/web.test.test.host.b64}], 'and the relay adds its host key to that' );
    is_deeply(
        $file{'/etc/fail2ban/barerelay/web.test.test.host.b64'}{issue},
        { guest => 'relay.test.test', command => 'base64 -w0 /etc/ssh/ssh_host_ed25519_key.pub' },
        'which it issues from its own public key'
    );
};

subtest 'a rebuilt relay keeps its registrations and the bans in force' => sub {
    my %relay = (
        nginxrelay => '/etc/nginx/nginxrelay.d',
        mailrelay  => '/etc/postfix/mailrelay.d',
    );
    foreach my $name ( sort keys %relay ) {
        my $recipe = Provisioner::Cookbook->load($name);
        my $dir    = $relay{$name};

        is_deeply( { $recipe->remote_files( '/bogus', 'relay.test.test' ) },   { "$dir/" => "$name.d/", "/var/lib/$name-bans/" => "$name-bans/" }, "$name salvages its registrations and its saved bans" );
        is_deeply( [ $recipe->remote_prepare( '/bogus', 'relay.test.test' ) ], ["/etc/ufw/after.init.d/$name-bans save"],                          'after the hook saves the bans in force' );
        is_deeply(
            { $recipe->restores( install_dir => '/bogus', domain => 'relay.test.test' ) },
            {
                $dir                  => { from => "/bogus/relay.test.test/$name.d",    owner => 'root:root' },
                "/var/lib/$name-bans" => { from => "/bogus/relay.test.test/$name-bans", owner => 'root:root', mode => '0700' },
            },
            'and puts both back where they came from'
        );
    }
};

subtest 'sshd reads the keys of every relay of the guest from one directive' => sub {
    my $nginxrelay = Provisioner::Cookbook->load('nginxrelay');
    my %opts       = $nginxrelay->enrich( modules => [qw{ubuntu nginx nginxrelay}] );
    is_deeply( $opts{relay_dirs}, ['/etc/nginx/nginxrelay.d'], 'the directory of each relay, and of nothing else on the guest' );
    is( $opts{ban_set}, 'nginxrelay-bans', 'with the set' );
    is_deeply( $opts{banned_ports}, [ 80, 4443 ], 'and the ports that a ban closes' );
    is( $opts{relay_dir}, '/etc/nginx/nginxrelay.d', 'and the directory where the hook of the bans finds the ports of the guests' );

    my %both = $nginxrelay->enrich( modules => [qw{ubuntu nginx nginxrelay mailrelay}] );
    is_deeply( $both{relay_dirs}, [qw{/etc/nginx/nginxrelay.d /etc/postfix/mailrelay.d}], 'and with two relays on the guest, sshd reads the keys of both' );
};

subtest 'a guest behind a relay bans through it with what the relay issued' => sub {
    is_deeply(
        Bare::Relay->ban_client( 'web.test.test', '192.0.2.5' ),
        {
            action      => 'barerelay-web.test.test',
            address     => '192.0.2.5',
            key_b64     => '/etc/fail2ban/barerelay/web.test.test.key.b64',
            key         => '/etc/fail2ban/barerelay/web.test.test.key',
            host_b64    => '/etc/fail2ban/barerelay/web.test.test.host.b64',
            known_hosts => '/etc/fail2ban/barerelay/web.test.test.known_hosts',
        },
        'an action named for the relay, and the key and the host key beside the files that the relay issued'
    );
};

subtest 'a secret that the relay issues is written into a directory of its own' => sub {
    is( $Provisioner::RelayRecipe::ISSUE_DIR, '/run/relay-issue', 'which is on the tmpfs of /run' );
    is_deeply(
        Bare::Relay->issue_by_file( { guest => 'relay.test.test', client => 'web.test.test' }, '/bogus/relay_client register web.test.test', 'key.b64' ),
        {
            guest   => 'relay.test.test',
            command => '/bogus/relay_client register web.test.test --key-file /run/relay-issue/barerelay-web.test.test.key.b64',
            file    => '/run/relay-issue/barerelay-web.test.test.key.b64',
        },
        'and the file is named for the relay, the client and the secret'
    );

    my $nginxrelay = Provisioner::Cookbook->load('nginxrelay');
    my %opts       = $nginxrelay->enrich( modules => [qw{ubuntu nginx nginxrelay}] );
    is( $opts{issue_dir}, '/run/relay-issue', 'the templates get the directory' );
    is( $opts{issue_age}, '1m',               'and how old a file there grows before the sweep removes it' );

    my %files = Bare::Relay->template_files;
    is( $files{'relay.issue.tmpfiles.tt'},      'relay-issue.conf',          'the relay installs a configuration of systemd-tmpfiles for the directory' );
    is( $files{'relay.issue-clean.service.tt'}, 'relay-issue-clean.service', 'a service that sweeps it' );
    is( $files{'relay.issue-clean.timer.tt'},   'relay-issue-clean.timer',   'and a timer that runs the sweep' );
    foreach my $name (qw{nginxrelay mailrelay}) {
        is_deeply( [ Provisioner::Cookbook->load($name)->tests ], [ 'relay.tt', "$name.tt" ], "$name runs the guest test of what every relay shares, and its own" );
    }
};

# systemd-tmpfiles reads the configuration as the relay does, here on a
# directory of the test, and with an age of a second, so as not to wait a
# minute.  systemd-tmpfiles takes the newest of the atime, the mtime and the
# ctime of a file as its age, and the ctime cannot be set back.
subtest 'the sweep removes a file older than the age, and keeps a newer one' => sub {
    my $tmpfiles = File::Which::which('systemd-tmpfiles');
    plan skip_all => 'no systemd-tmpfiles here to read the configuration' unless $tmpfiles;

    my $tmp    = File::Temp::tempdir( CLEANUP => 1 );
    my $dir    = "$tmp/relay-issue";
    my $recipe = Provisioner::Cookbook->load( 'nginxrelay', distro => 'ubuntu' )->new( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => '/bogus', distro => 'ubuntu', target_packager => 'deb' );
    File::Slurper::Temp::write_text( "$tmp/relay-issue.conf", $recipe->render_raw( 'files/relay.issue.tmpfiles.tt', issue_dir => $dir, issue_age => '1s' ) );

    my ( $out, $err );
  SKIP: {
        # The directory is root's, and only root can give it to root.
        skip 'only root can make the directory as the relay does; the guest test of relay asserts it there', 2 if $>;
        IPC::Run3::run3( [ $tmpfiles, '--create', "--prefix=$dir", "$tmp/relay-issue.conf" ], \undef, \$out, \$err );
        is( $? >> 8, 0, 'systemd-tmpfiles creates the directory' ) or diag $out, $err;
        is( ( stat $dir )[2] & oct 7777, oct 700, 'which only its owner can enter' );
    }
    mkdir( $dir, oct 700 ) or die "Cannot make $dir: $!" unless -d $dir;

    File::Slurper::Temp::write_text( "$dir/left.key.b64", 'not-a-secret' );
    Time::HiRes::sleep(2);
    File::Slurper::Temp::write_text( "$dir/issuing.key.b64", 'not-a-secret' );
    IPC::Run3::run3( [ $tmpfiles, '--clean', "--prefix=$dir", "$tmp/relay-issue.conf" ], \undef, \$out, \$err );
    is( $? >> 8, 0, 'systemd-tmpfiles sweeps the directory' ) or diag $out, $err;
    ok( !-e "$dir/left.key.b64",   'a file that a run left there is removed' );
    ok( -e "$dir/issuing.key.b64", 'and one that is younger than the age is kept, so a secret being issued is not swept' );
};

# systemd reads the units, because a unit that systemd ignores sweeps nothing.
subtest 'systemd takes the service and the timer of the sweep' => sub {
    my $analyze = File::Which::which('systemd-analyze');
    plan skip_all => 'no systemd-analyze here to read the units' unless $analyze;

    my $tmp    = File::Temp::tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'nginxrelay', distro => 'ubuntu' )->new( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => '/bogus', distro => 'ubuntu', target_packager => 'deb' );
    my %vars   = ( issue_dir => '/run/relay-issue', issue_age => '1m' );
    foreach my $unit (qw{service timer}) {
        File::Slurper::Temp::write_text( "$tmp/relay-issue-clean.$unit", $recipe->render_raw( "files/relay.issue-clean.$unit.tt", %vars ) );
    }
    IPC::Run3::run3( [ $analyze, 'verify', '--man=no', "$tmp/relay-issue-clean.timer", "$tmp/relay-issue-clean.service" ], \undef, \my $out, \my $err );
    is( $? >> 8, 0, 'systemd-analyze verify takes both' ) or diag $out, $err;
    like( $err // q{}, qr/\A\s*\z/, 'and says nothing about either' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

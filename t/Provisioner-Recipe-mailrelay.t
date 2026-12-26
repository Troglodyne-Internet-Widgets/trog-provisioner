#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-mailrelay.t - the login that a mail relay issues to
another guest, and where the relay listens

=cut

use Test::More;
use Test::NoWarnings;
use Test::MockModule qw{strict};

use FindBin::libs;

use Provisioner::Cookbook();
use Crypt::PK::RSA();
use MIME::Base64();

my $relay = Provisioner::Cookbook->load('mailrelay');

subtest 'a mail guest gets a login on the relay, and loses it' => sub {
    my %grant = ( recipe => 'mailrelay', guest => 'relay.test.test', client => 'web.test.test' );
    my %terms = (
        address   => '192.0.2.10',
        upstreams => { imaps => '192.0.2.10:10993', submissions => '192.0.2.10:10465', pop3s => '192.0.2.10:10995' },
        names     => [qw{web.test.test mail.web.test.test}],
    );
    is_deeply(
        { $relay->issue_grant( \%grant, %terms ) },
        {
            '/etc/postfix/mailrelay/web.test.test.password' => {
                issue => {
                    guest   => 'relay.test.test',
                    command => '/root/bin/relay_client mail register web.test.test 192.0.2.10 --key-file /run/relay-issue/mailrelay-web.test.test.password',
                    file    => '/run/relay-issue/mailrelay-web.test.test.password',
                },
                owner => 'root:root',
                mode  => '0600',
            },
            '/etc/fail2ban/mailrelay/web.test.test.key.b64' => {
                issue => {
                    guest   => 'relay.test.test',
                    command => '/root/bin/relay_client mail register-clients web.test.test 192.0.2.10 web.test.test mail.web.test.test --port 465=10465:mail.web.test.test,web.test.test --port 993=10993:mail.web.test.test,web.test.test --port 995=10995:mail.web.test.test,web.test.test --key-file /run/relay-issue/mailrelay-web.test.test.key.b64',
                    file    => '/run/relay-issue/mailrelay-web.test.test.key.b64',
                },
                owner => 'root:root',
                mode  => '0600',
            },
            '/etc/fail2ban/mailrelay/web.test.test.host.b64' => {
                issue => { guest => 'relay.test.test', command => 'base64 -w0 /etc/ssh/ssh_host_ed25519_key.pub' },
                owner => 'root:root',
                mode  => '0644',
            },
        },
        'relay_client mail registers the login and the route in, each secret goes to a file on the relay rather than out on stdout, the password lands where the mail recipe reads it, and the port of each service of the mail clients goes to the port where the guest takes it, beside the ban key and the host key of the relay'
    );
    is( $relay->password_path('web.test.test'), '/etc/postfix/mailrelay/web.test.test.password', 'which is the password path of the domain' );

    my %revocation = $relay->revoke_grant( \%grant );
    is( $revocation{command}, '/root/bin/relay_client mail release web.test.test', 'and bin/destroy removes it by the same script' );
    like( $revocation{stays}, qr/Run[ ]\Q$revocation{command}\E[ ]there/, 'and a relay that is not up is told the same command' );
};

subtest 'a guest that only sends gets a login, and no route in and no mail clients' => sub {
    my %grant  = ( recipe => 'mailrelay', guest => 'relay.test.test', client => 'web.test.test' );
    my %issued = $relay->issue_grant( \%grant );
    is_deeply(
        $issued{'/etc/postfix/mailrelay/web.test.test.password'}{issue},
        { guest => 'relay.test.test', command => '/root/bin/relay_client mail register web.test.test --key-file /run/relay-issue/mailrelay-web.test.test.password', file => '/run/relay-issue/mailrelay-web.test.test.password' },
        'relay_client mail registers the login with no address for the mail that comes in'
    );
    ok( !exists $issued{'/etc/fail2ban/mailrelay/web.test.test.key.b64'}, 'and registers no mail clients, which a guest that only sends does not have' );
};

subtest 'the relay listens at the address where the guests reach it, on its port' => sub {
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( main_addresses => sub { return { guests => '192.0.2.5' } } );
    my %config;
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $config{$domain} // {} } );
    $cookbook->redefine( host_of       => sub { return } );

    my %opts = $relay->enrich( domain => 'relay.test.test' );
    is( $opts{relay_address}, '192.0.2.5',       'the relay binds the address in the pool' );
    is( $opts{helo_name},     'relay.test.test', 'and it announces the name of its machine' );
    is_deeply( $opts{client_ports}, { imaps => 993, submissions => 465, pop3s => 995 }, 'the mail clients come in on the ports where TLS starts at once' );
    is_deeply( $opts{banned_ports}, [],                                                 'and no port of its own is banned, because the ports of the guests are, and 25 bans here' );
    is( $opts{port_rate_limit}, 64,               'at the limit of a port of mail' );
    is( $opts{ban_set},         'mailrelay-bans', 'in a set of its own' );

    my %pool = ( bins => { vpnclients => { cidr => '10.8.0.128/25', via => 'vpn.test.test' }, other => { cidr => '10.9.0.0/24' } } );
    %opts = $relay->enrich( domain => 'relay.test.test', ip_pool => \%pool );
    is_deeply( $opts{relay_from}, ['10.8.0.128/25'], 'only the bins that the VPN routes may reach the port of the relay, as nginx believes a PROXY header from them' );
    $config{'relay.test.test'} = { nginx => { proxy_from => ['192.0.2.0/28'] } };
    %opts = $relay->enrich( domain => 'relay.test.test', ip_pool => \%pool );
    is_deeply( $opts{relay_from}, ['192.0.2.0/28'], 'or the proxy_from that the nginx of the domain names' );

    $config{'relay.test.test'} = { mailrelay => { relay_port => 3587 } };
    is( $relay->relay_port_of('relay.test.test'), 3587, 'the port that the relay sets' );
    is( $relay->relay_port_of('other.test.test'), 2587, 'or the default' );
};

subtest 'the relay signs its own mail with a key of its own, and publishes it under its own name' => sub {
    my %files = $relay->guest_secrets( '/bogus', 'relay.test.test' );
    my $entry = $files{'/etc/opendkim/keys/relay.test.test/default.private'};
    is( $entry->{ref}, 'secret:mail/relay.test.test-dkim-key/password', 'the key comes from the store, under the name of the relay' ) or diag explain \%files;

    my $key     = Crypt::PK::RSA->new( \$entry->{generate}->() );
    my $public  = MIME::Base64::encode_base64( $key->export_key_der('public'), q{} );
    my $secrets = Test::MockModule->new('Trog::Secrets');
    $secrets->redefine( held => sub { my ( $class, $ref ) = @_; return $ref eq $entry->{ref} ? $key->export_key_pem('private') : undef } );

    my @records = $relay->dns_records( domain => 'relay.test.test' );
    is_deeply( [ map { $_->{name} } @records ], [qw{default._domainkey.relay.test.test mail._domainkey.relay.test.test}], 'one record for each selector, under the name of the relay' );
    is( scalar( grep { index( $_->{content}, "p=$public" ) >= 0 } @records ), 2, 'each with the public half of that key' ) or diag explain \@records;

    $secrets->redefine( held => sub { return } );
    is_deeply( [ $relay->dns_records( domain => 'relay.test.test' ) ], [], 'and none where the store holds no key' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

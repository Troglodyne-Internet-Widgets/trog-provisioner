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
use Net::CIDR();
use File::Temp();
use File::Slurper();
use IPC::Run3();

use FindBin::libs;

use Provisioner::Cookbook();
use Crypt::PK::RSA();
use MIME::Base64();

my $relay = Provisioner::Cookbook->load('mailrelay');

# A hypervisor, as pool_of of Provisioner::IPPool reads one, and a fleet that
# says which of them runs a guest.
package FakeHV {
    sub new               ( $class, %hv ) { return bless {%hv}, $class }
    sub manages_addresses ($self)         { return $self->{cloud} ? 1 : 0 }
    sub static_pools      ($self)         { return $self->{pools} // {} }
    sub address_nic       ($self)         { return $self->{nic} }
}

package FakeFleet {
    sub new     ( $class, %running ) { return bless {%running}, $class }
    sub hosting ( $self, $domain )   { return $self->{$domain} }
}

package main;

# What the commands of the fragment that name the ingress file of the relay
# leave there, run by the shell with the file moved into a directory of the test.
sub ingress_written ( $recipe, %build ) {
    my $dir      = File::Temp->newdir;
    my $ingress  = "$dir/mailrelay";
    my @commands = grep { index( $_, '/etc/ufw/ingress.d/mailrelay' ) >= 0 } Provisioner::Recipe->fragment_commands( $recipe->render_file( 'ubuntu/mailrelay.tt', %build ) );
    foreach my $command (@commands) {
        $command =~ s{/etc/ufw/ingress[.]d/mailrelay}{$ingress}g;
        IPC::Run3::run3( [ 'sh', '-c', $command ], \undef, \my $out, \my $err );
        die "The fragment failed: $command$out$err" if $?;
    }
    return -e $ingress ? File::Slurper::read_lines($ingress) : ();
}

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

    $config{'relay.test.test'} = { mailrelay => { relay_port => 3587 } };
    is( $relay->relay_port_of('relay.test.test'), 3587, 'the port that the relay sets' );
    is( $relay->relay_port_of('other.test.test'), 2587, 'or the default' );
};

subtest 'the guests behind the VPN server, and only they, may reach the port of the relay' => sub {

    # As in production: the relay is a client of vpn.test.test on a hypervisor
    # that gives its guests their addresses, and the guests that send through
    # it are behind that server, on the network of its hypervisor.
    my %config   = ( 'vpn.test.test' => { openvpn    => { subnet => '172.31.0.0' } } );
    my %global   = ( bins            => { vpnclients => { cidr   => '172.31.0.128/25', via => 'vpn.test.test' } } );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub ( $class, $domain, @ ) { return $config{$domain} // {} } );
    $cookbook->redefine( global_config => sub ( $class, $domain, @ ) { return { ip_pool => \%global } } );
    $cookbook->redefine( host_of       => sub { return } );
    my %held = ( 'relay.test.test' => { vpnclients => '172.31.0.130' } );
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( main_addresses => sub ($domain) { return $held{$domain} // {} } );
    my $fleet       = FakeFleet->new( 'vpn.test.test' => FakeHV->new( pools => { br0 => { cidr => '198.51.100.0/26' } }, nic => 'br0' ) );
    my $hypervisors = Test::MockModule->new('Trog::Hypervisors');
    $hypervisors->redefine( load => sub { return $fleet } );

    my $recipe = Provisioner::Cookbook->load('mailrelay')->new( hvconf => '/bogus/hypervisors.conf', template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => File::Temp->newdir, distro => 'ubuntu' );
    my %opts   = $recipe->enrich( domain => 'relay.test.test', ip_pool => Provisioner::IPPool::pool_of( FakeHV->new( cloud => 1 ), \%global ) );
    is( $opts{relay_address}, '172.31.0.130', 'the relay listens at its address in the tunnel' );
    is_deeply( $opts{relay_from}, [qw{172.31.0.0/24 198.51.100.0/27 198.51.100.32/27}], 'and takes connections from the VPN subnet and the networks that the server routes' );
    ok( Net::CIDR::cidrlookup( '198.51.100.8', @{ $opts{relay_from} } ), 'so a guest behind the server reaches the relay from its own address' );

    my %build = ( domain => 'relay.test.test', ip_pool => Provisioner::IPPool::pool_of( FakeHV->new( cloud => 1 ), \%global ), install_dir => '/bogus', script_dir => '/bogus/bin', user => 'bogus', admin_user => 'bogusadmin' );
    is_deeply( [ ingress_written( $recipe, %build ) ], $opts{relay_from}, 'the fragment writes those networks into the ingress file that ufw reads' );

    $held{'relay.test.test'} = { guests => '198.51.100.5' };
    %opts = Provisioner::Cookbook->load('mailrelay')->new( hvconf => '/bogus/hypervisors.conf' )->enrich( domain => 'relay.test.test', ip_pool => \%global );
    is_deeply( $opts{relay_from}, [], 'a relay that is no client of a VPN server limits nothing, because nothing says where its clients are' );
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

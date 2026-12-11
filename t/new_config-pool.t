#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

# The generator is loaded when the test runs rather than when it compiles, so
# perl sees each of its package variables named once here and calls that a typo.
no warnings qw{once};

=head1 NAME

t/new_config-pool.t - whether bin/new_config gives a guest an address out of the
pool, or leaves it to its lease on the NAT network

=cut

use FindBin;
use FindBin::libs;

# Never the installation's real configuration: what this asserts should not
# depend on which machine it runs on.
## no critic (CompileTime) -- setting it at compile time is the point.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

use Test::More;
use Test::MockModule qw{strict};
use Test::Fatal      qw{exception};
use Capture::Tiny    qw{capture_stdout};
use File::Slurper::Temp();
use YAML::XS();
use File::Temp();

use Provisioner::Cookbook();

File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAadminskey someadmin\n" );

require_ok("$FindBin::Bin/../bin/new_config") or die "could not require SUT: $@";

my $RECIPES = "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml";

# A hypervisor that does not give its guests their addresses, as libvirt does
# not, and that stops the run once the address of the guest is settled.  Its
# static adapters, with their pools, and its gateway are what its block would
# name.
{

    package PoolProbe::HV;
    sub configured_resolvers { return ('192.0.2.254') }
    sub configured_cache     { return }
    sub static_nics          { my ($self) = @_; return @{ $self->{nics} // [] } }
    sub address_nic          { my ($self) = @_; return ( $self->static_nics )[0] }

    sub static_pools {
        my ($self) = @_;
        return { map { $_ => $self->{pools}{$_} // {} } $self->static_nics };
    }
    sub nic_gateway       { my ($self) = @_; return $self->{gateway} }
    sub address_prefix    { my ( $self, $nic ) = @_; return $nic eq 'virbr1' ? 25 : 24 }
    sub name              { return 'hv1' }
    sub new               { my ( $class, %o ) = @_; return bless {%o}, $class }
    sub manages_addresses { return 0 }
    sub on_nat_network    { my ($self) = @_; return $self->{on_nat_network} }
    sub describe          { return 'hv1' }
    sub virbr_ip          { my ($self) = @_; return $self->{virbr_ip} // die "far enough\n" }
    sub guest_disks       { return ('vd*') }
}

# Runs the generator for vm.test.test on a hypervisor with the static adapters
# $nics and their $pools, which is or is not on its NAT network, with $bins as
# the bins of the ip_pool of _global.  Returns what it printed, what it died
# with, and each domain that assign was asked about, with the pool it was given
# and the bridge.  $recipes is the configuration of the domain, ntp alone
# unless it says otherwise, and $dryrun passes --dryrun.
sub generate (%args) {
    File::Slurper::Temp::write_text(
        $RECIPES,
        YAML::XS::Dump(
            {
                _base => {
                    _global => {
                        basedir => $args{dir} ? "$args{dir}/domains" : '/bogus/domains',
                        ( $args{dir} ? ( data_source => "$args{dir}/data" ) : () ),
                        transfer_user => 'someadmin',
                        admin_user    => 'someadmin',
                        admin_email   => 'bogus@test.test',
                        admin_gecos   => 'Test Test',
                        ( $args{bins} ? ( ip_pool => { bins => $args{bins} } ) : () ),
                    },
                },
                'vm.test.test' => $args{recipes} // { ntp => undef },
            }
        )
    );

    my @assigned;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( choose => sub { return PoolProbe::HV->new( on_nat_network => $args{on_nat_network}, nics => $args{nics}, pools => $args{pools}, gateway => '192.0.2.254', virbr_ip => $args{virbr_ip} ) } );
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( ensure_seeded => sub { return 0 } );
    $pool->redefine( assign        => sub ( $domain, $from, $bin = undef, $nic = undef ) { push @assigned, [ $domain, $from, $nic ]; return defined $nic ? '10.0.0.10' : '192.0.2.10' } );
    $pool->redefine( assignments   => sub { return {} } );

    Provisioner::Cookbook->forget();
    my $died;
    my $said = capture_stdout {
        $died = exception { Trog::Provisioner::Config::Generator::main( '--recipes', $RECIPES, '--skip_ssh', ( $args{dryrun} ? '--dryrun' : () ), 'vm.test.test' ) }
    };
    return ( $said, $died // q{}, \@assigned );
}

subtest 'a pool with addresses gives the guest one, as it always did' => sub {
    my %vpn   = ( vpnclients => { cidr => '10.8.0.128/25', via => 'vpn.test.test' } );
    my %pools = ( br0        => { cidr => ['192.0.2.0/24'] } );
    my ( undef, $died, $assigned ) = generate( nics => ['br0'], pools => \%pools, bins => \%vpn, on_nat_network => 0 );
    like( $died, qr/\Afar[ ]enough$/m, 'got past the address, on a hypervisor whose NAT network this machine is not on' );
    is_deeply(
        $assigned,
        [ [ 'vm.test.test', { cidr => ['192.0.2.0/24'], nics => \%pools, first_nic => 'br0', bins => \%vpn }, undef ] ],
        'out of the pool of its first static adapter, beside the bins of _global'
    );
};

subtest 'a client of a VPN gets its address from the server before its recipes render it' => sub {
    my @reserved;
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( reserve_client_address => sub ($domain) { push @reserved, $domain; return { vpnclients => '10.8.0.129' } } );

    my %vpn = ( vpnclients => { cidr => '10.8.0.128/25', via => 'vpn.test.test' } );
    my ( undef, $died ) = generate( nics => [], bins => \%vpn, on_nat_network => 1, recipes => { openvpnclient => { server => 'vpn.test.test', issue_from => 'vpn.test.test' } } );
    like( $died, qr/\Afar[ ]enough$/m, 'got past the addresses' ) or diag $died;
    is_deeply( \@reserved, ['vm.test.test'], 'and the server was asked to reserve one for the domain, also without a static adapter' );
};

subtest 'a guest gets an address on each of its static adapters' => sub {
    my %pools = ( br0 => { cidr => ['192.0.2.0/24'] }, virbr1 => { cidr => ['10.0.0.0/25'] } );
    my ( undef, $died, $assigned ) = generate( nics => [qw{br0 virbr1}], pools => \%pools, on_nat_network => 0 );
    like( $died, qr/\Afar[ ]enough$/m, 'got past the addresses' );
    is_deeply( [ map { $_->[2] } @$assigned ], [ undef, 'virbr1' ], 'the address of the guest, on the first, and then one on the other bridge' );
};

subtest 'a pool with no addresses leaves the guest to its lease' => sub {
    foreach my $case ( [ [], {}, 'no static adapter at all' ], [ ['br0'], { br0 => { addresses => [], cidr => q{} } }, 'a pool that names nothing' ] ) {
        my ( $nics, $pools, $which )    = @$case;
        my ( $said, $died,  $assigned ) = generate( nics => $nics, pools => $pools, on_nat_network => 1 );
        like( $died, qr/\Afar[ ]enough$/m, "got past the address, with $which" );
        is_deeply( $assigned, [], 'without asking the pool for one' );
        like( $said, qr/takes[ ]a[ ]lease[ ]on[ ]the[ ]NAT[ ]network[ ]of[ ]hv1/, 'and says where its address comes from' );
    }
};

subtest 'unless this machine could not reach that lease' => sub {
    my ( undef, $died, $assigned ) = generate( nics => [], on_nat_network => 0 );
    like( $died, qr/this[ ]machine[ ]is[ ]not[ ]on[ ]that[ ]network/,              'it is refused before anything is built' );
    like( $died, qr/Name[ ]static_nics,[ ]with[ ]ip_pool_NIC[ ]and[ ]gateway_NIC/, 'naming the fix' );
    is_deeply( $assigned, [], 'and the pool was not asked' );
};

# mail writes mail.DOMAIN into the zone as an A record at the address of the
# guest, and pdns writes the apex and ns1 there.  On a lease of the NAT network
# the configuration has no address, and the zone came out with an A record
# that named none, which breaks the zone.
subtest 'a domain whose recipes write its address is refused where it would have none' => sub {
    foreach my $recipe (qw{mail pdns}) {
        foreach my $dryrun ( 0, 1 ) {
            my $run = $dryrun ? 'with --dryrun' : 'without --dryrun';
            my ( $said, $died ) = generate( nics => [], on_nat_network => 1, recipes => { $recipe => undef }, dryrun => $dryrun );
            my @lines = split( m/\n/, $died );
            is( $lines[0], "vm.test.test runs recipes that write the address of the guest into a record: $recipe.",                                                                                          "$recipe is refused $run, naming the domain and the recipe" );
            is( $lines[1], 'The block of hv1 in hypervisors.conf names no static adapter with an address pool, so vm.test.test would have only a lease on the NAT network of hv1, and no address to write.', 'and the block of the hypervisor' );
            is( $lines[2], 'Give the block of hv1 a static adapter: static_nics, with ip_pool_NIC and gateway_NIC.',                                                                                         'and what to give it' );
            is( $lines[3], 'See Networks in docs/CONFIGURATION.md.  Or take those recipes off vm.test.test.',                                                                                                'and where that is written down' );
            unlike( $said, qr/takes[ ]a[ ]lease/, 'before it goes on to take the lease' );
        }
    }
};

subtest 'the same domain with an address of the pool is not refused' => sub {
    my ( undef, $died, $assigned ) = generate( nics => ['br0'], pools => { br0 => { cidr => ['192.0.2.0/24'] } }, on_nat_network => 0, recipes => { mail => undef } );
    like( $died, qr/\Afar[ ]enough$/m, 'got past the address' );
    is( scalar @$assigned, 1, 'which the pool gave it' );
};

subtest 'guest_secrets gets the configuration of its recipe over the globals' => sub {
    my %asked;
    my $ntp = Test::MockModule->new('Provisioner::Recipe::ntp');
    $ntp->redefine( guest_secrets => sub ( $self, $install_dir, $domain, %opts ) { %asked = %opts; return () } );
    my $gen = Test::MockModule->new( 'Trog::Provisioner::Config::Generator', no_auto => 1 );
    $gen->redefine( transfer_to         => sub { return ( ['192.0.2.50'], 22, 'someadmin' ) } );
    $gen->redefine( write_guest_secrets => sub { die "at the secrets\n" } );

    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    mkdir "$dir/$_" for qw{domains data};
    my ( undef, $died ) = generate( nics => ['br0'], pools => { br0 => { cidr => ['192.0.2.0/24'] } }, on_nat_network => 0, virbr_ip => '192.168.122.1', dir => $dir, recipes => { ntp => { admin_user => 'ntpadmin' } } );
    like( $died, qr/\Aat[ ]the[ ]secrets$/m, 'got as far as the secrets' ) or diag $died;
    is( $asked{admin_email}, 'bogus@test.test', 'a global reaches it, so an owner can come from one' );
    is( $asked{admin_user},  'ntpadmin',        'and the block of the recipe wins over the global of the same name' );
};

subtest 'each address reaches the network configuration of the guest' => sub {
    my %pools = ( br0 => { cidr => ['192.0.2.0/24'] }, virbr1 => { cidr => ['10.0.0.0/25'] } );

    # As far as the files that the guest first boots from, which the distro
    # recipe writes, and no further.
    my %handed;
    my $gen = Test::MockModule->new( 'Trog::Provisioner::Config::Generator', no_auto => 1 );
    $gen->redefine( transfer_to         => sub { return ( ['192.0.2.50'], 22, 'someadmin' ) } );
    $gen->redefine( write_guest_secrets => sub { return 1 } );
    my $distro = Test::MockModule->new('Provisioner::Recipe::ubuntu');
    $distro->redefine( generate_files => sub ( $self, $dir, %args ) { %handed = %args; die "far enough\n" } );

    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    mkdir "$dir/$_" for qw{domains data};
    my ( undef, $died ) = generate( nics => [qw{br0 virbr1}], pools => \%pools, on_nat_network => 0, virbr_ip => '192.168.122.1', dir => $dir );
    like( $died, qr/\Afar[ ]enough$/m, 'got as far as the distro recipe' ) or return;
    is_deeply( $handed{ips},     ['192.0.2.10/24'],            'the address of the guest, with the prefix of the network of its bridge' );
    is_deeply( $handed{nic_ips}, { virbr1 => '10.0.0.10/25' }, 'and the address on each other static adapter, with the prefix of its own' );
};

done_testing();

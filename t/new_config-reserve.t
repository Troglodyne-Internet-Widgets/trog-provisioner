#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

# The generator is loaded when the test runs rather than when it compiles, so
# perl sees each of its package variables named once here and calls that a typo.
no warnings qw{once};

=head1 NAME

t/new_config-reserve.t - whether bin/new_config reserves a guest on a
hypervisor that gives its guests their addresses, and names the address of the
guest as main_ip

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

use Provisioner::Cookbook();
use Provisioner::IPPool();

File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAadminskey someadmin\n" );

require_ok("$FindBin::Bin/../bin/new_config") or die "could not require SUT: $@";

my $RECIPES = "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml";

# A hypervisor that gives its guests their addresses, as Linode does, and that
# records what it was asked to reserve.
{

    package CloudProbe::HV;
    sub configured_resolvers { return ('192.0.2.254') }
    sub new                  { my ( $class, %o ) = @_; return bless { reserved => [], %o }, $class }
    sub manages_addresses    { return 1 }
    sub size_key             { return 'linode_type' }
    sub describe             { return 'cloud1' }
    sub guest_disks          { return ('sd*') }
    sub name                 { return 'cloud1' }
    sub domain_exists        { my ($self) = @_; return $self->{exists} }
    sub is_reservation       { my ($self) = @_; return $self->{reservation} }
    sub guest_ssh_ip         { my ($self) = @_; return $self->{ip} // '203.0.113.5' }

    sub reserve_guest {
        my ( $self, %spec ) = @_;
        push @{ $self->{reserved} }, \%spec;
        @$self{qw{exists reservation}} = ( 1, 1 );
        return 1;
    }
}

# Runs the generator for vm.test.test with @flags, on $hv, as far as the
# address of the guest.  The address database answers with one guest of the
# pool, unless $hv has real_pool, and then it is the database of the
# configuration directory, of the fleet that $hv names in fleet, or of none.
# The domains in recipes of $hv join vm.test.test, and the operator answers
# the answer of $hv at a terminal, or is not there without one.  Returns what
# it printed, the main_ip of the configuration, what it died with past that
# point, and the ipmap.
sub generate ( $hv, @flags ) {
    File::Slurper::Temp::write_text(
        $RECIPES,
        YAML::XS::Dump(
            {
                _base => {
                    _global => {
                        basedir       => File::Temp::tempdir( CLEANUP => 1 ),
                        data_source   => File::Temp::tempdir( CLEANUP => 1 ),
                        transfer_user => 'someadmin',
                        admin_user    => 'someadmin',
                        admin_email   => 'bogus@test.test',
                        admin_gecos   => 'Test Test',
                        linode_type   => 'g6-nanode-1',
                    },
                },
                'vm.test.test' => { ntp => undef },
                %{ $hv->{recipes} // {} },
            }
        )
    );

    my $main_ip;
    my $ipmap;
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( assignments => sub { return { 'cache.test.test' => '192.0.2.10' } } ) unless $hv->{real_pool};
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( choose => sub { return $hv } );
    $fleet->redefine( load   => sub { return $hv->{fleet} } ) if $hv->{fleet};
    my $terminal = Test::MockModule->new('Trog::Utils');
    $terminal->redefine( interactive => sub { return defined $hv->{answer} ? 1 : 0 } );
    $terminal->redefine( prompt      => sub { return $hv->{answer} } );
    my $generator = Test::MockModule->new( 'Trog::Provisioner::Config::Generator', no_auto => 1 );
    $generator->redefine( transfer_to           => sub { return ( ['198.51.100.1'], 22, 'someadmin' ) } );
    $generator->redefine( apply_global_defaults => sub ( $distro, $global ) { $main_ip = $global->{main_ip}; $ipmap = $global->{ipmap}; die "far enough\n" } );

    Provisioner::Cookbook->forget();
    my $died;
    my $said = capture_stdout {
        $died = exception { Trog::Provisioner::Config::Generator::main( '--recipes', $RECIPES, '--skip_ssh', @flags, 'vm.test.test' ) }
    };
    return ( $said, $main_ip, $died // q{}, $ipmap );
}

subtest 'a build reserves a guest that does not exist, and names its address' => sub {
    my $hv = CloudProbe::HV->new( exists => 0 );
    my ( $said, $main_ip, $died ) = generate( $hv, '--reserve' );
    like( $died, qr/\Afar[ ]enough$/m, 'got as far as the address' );
    is_deeply( $hv->{reserved}, [ { name => 'vm.test.test', size => 'g6-nanode-1' } ], 'the guest was reserved, of the type that the configuration names' );
    is( $main_ip, '203.0.113.5', 'and its address is the main_ip' );
    like( $said, qr/Reserved[ ]vm[.]test[.]test[ ]on[ ]cloud1/, 'and it says so' );
};

subtest 'nothing is reserved without the option, or on a dry run' => sub {
    foreach my $flags ( [], [qw{--reserve --dryrun}] ) {
        my $hv   = CloudProbe::HV->new( exists => 0 );
        my $what = @$flags ? 'a dry run' : 'a run without --reserve';
        my ( undef, $main_ip ) = generate( $hv, @$flags );
        is_deeply( $hv->{reserved}, [], "$what makes no guest" );
        is( $main_ip, undef, 'and there is no address to name' );
    }
};

subtest 'a guest that exists is not reserved again, and its address is the main_ip' => sub {
    my $hv = CloudProbe::HV->new( exists => 1 );
    my ( undef, $main_ip, undef, $ipmap ) = generate( $hv, '--reserve' );
    is_deeply( $hv->{reserved}, [], 'no second reservation' );
    is( $main_ip, '203.0.113.5', 'the address that the hypervisor gave it' );
    is_deeply( $ipmap, { 'cache.test.test' => '192.0.2.10' }, 'and the guests of the pool are in its ipmap, which a VPN client reaches' );
};

subtest 'the address that the hypervisor gave is recorded, so that ipmap names it for every guest' => sub {
    Provisioner::IPPool::DB::run( Provisioner::IPPool::db_path(), 'record', { ip => '192.0.2.10', domain => 'cache.test.test', nic => 'br0' }, create => 1 );

    my $hv = CloudProbe::HV->new( exists => 1, real_pool => 1 );
    my ( undef, $main_ip, $died, $ipmap ) = generate( $hv, '--reserve' );
    like( $died, qr/\Afar[ ]enough$/m, 'got as far as the address' );
    is( $main_ip, '203.0.113.5', 'the address that the hypervisor gave it is the main_ip' );
    is_deeply( $ipmap,                             { 'cache.test.test' => '192.0.2.10', 'vm.test.test' => '203.0.113.5' }, 'and it is in the ipmap of the render that learned it' );
    is_deeply( Provisioner::IPPool::assignments(), $ipmap,                                                                 'and in the database, for the guests that are rendered after it' );

    $hv->{ip} = '203.0.113.9';
    ( undef, undef, undef, $ipmap ) = generate( $hv, '--reserve' );
    is( $ipmap->{'vm.test.test'}, '203.0.113.9', 'a rebuild that gets a new address replaces the old one' );
    is_deeply( [ sort keys %{ Provisioner::IPPool::taken() } ], [qw{192.0.2.10 203.0.113.9}], 'which is not held any more' );

    Provisioner::IPPool::release('vm.test.test');
    ( undef, undef, undef, $ipmap ) = generate( CloudProbe::HV->new( exists => 1, real_pool => 1 ), '--dryrun' );
    is( $ipmap->{'vm.test.test'}, '203.0.113.5', 'a dry run records it too, as it assigns an address of the pool' );

    Provisioner::IPPool::release('vm.test.test');
    ( undef, undef, undef, $ipmap ) = generate( CloudProbe::HV->new( exists => 0, real_pool => 1 ), '--reserve', '--dryrun' );
    is_deeply( $ipmap, { 'cache.test.test' => '192.0.2.10' }, 'and a dry run of a guest that does not exist yet has no address to record' );
};

# A libvirt hypervisor that is this machine, which keeps its addresses in the
# database of the configuration directory, and a fleet of it and a cloud.
{

    package LanProbe::HV;
    sub new               { my ( $class, %o ) = @_; return bless {%o}, $class }
    sub manages_addresses { return 0 }
    sub is_local          { return 1 }
    sub ip_db             { return undef }
    sub name              { return 'hv1' }
    sub address_nic       { return 'br0' }
    sub static_pools      { return { br0 => { addresses => '192.0.2.20' } } }
    sub domain_exists     { my ($self) = @_; return $self->{exists} }

    package MoveProbe::Fleet;
    sub new        { my ( $class, %hvs ) = @_; return bless {%hvs}, $class }
    sub configured { return 1 }
    sub names      { my ($self) = @_; my @names = sort keys %$self; return @names }
    sub hypervisor { my ( $self, $name ) = @_; return $self->{$name} }
}

subtest 'a guest that moved from a libvirt hypervisor to a cloud gives back its address of the pool' => sub {
    Provisioner::IPPool::release('vm.test.test');
    Provisioner::IPPool::release('cache.test.test');
    Provisioner::IPPool::DB::run( Provisioner::IPPool::db_path(), 'record', { ip => '192.0.2.20', domain => 'vm.test.test', nic => 'br0' }, create => 1 );

    my $hv = CloudProbe::HV->new( exists => 1, real_pool => 1 );
    $hv->{fleet} = MoveProbe::Fleet->new( hv1 => LanProbe::HV->new( exists => 0 ), cloud1 => $hv );

    my ( $said, undef, $died ) = generate( $hv, '--reserve', '--dryrun' );
    like( $said, qr/^Would[ ]give[ ]back[ ]192[.]0[.]2[.]20[ ]on[ ]br0/m, 'a dry run says what it would give back' );
    like( $died, qr/a[ ]dry[ ]run[ ]does[ ]not[ ]give[ ]back/,            'and stops before it writes anything' );
    is_deeply( Provisioner::IPPool::assignments(), { 'vm.test.test' => '192.0.2.20' }, 'so the guest still has its address of the pool' );

    ( $said, undef, $died, my $ipmap ) = generate( $hv, '--reserve' );
    like( $said, qr/^Gave[ ]back[ ]192[.]0[.]2[.]20[ ]on[ ]br0/m, 'a build gives it back, and says so' );
    like( $said, qr/address[ ]database[ ]of[ ]hv1,[ ]because/,    'naming the database that held it' );
    is_deeply( $ipmap,                       { 'vm.test.test' => '203.0.113.5' },  'and names the address of the cloud in ipmap' );
    is_deeply( Provisioner::IPPool::taken(), { '203.0.113.5'  => 'vm.test.test' }, 'and the address of the pool is free' );
};

# A guest of the pool of hv1 that moves to a cloud, while web.test.test names
# it, before anything changed.
sub moving_with_dependent (%hv) {
    Provisioner::IPPool::release('vm.test.test');
    Provisioner::IPPool::DB::run( Provisioner::IPPool::db_path(), 'record', { ip => '192.0.2.20', domain => 'vm.test.test', nic => 'br0' }, create => 1 );
    my $hv = CloudProbe::HV->new( exists => 0, real_pool => 1, recipes => { 'web.test.test' => { logshipper => { host => 'vm.test.test' } } }, %hv );
    $hv->{fleet} = MoveProbe::Fleet->new( hv1 => LanProbe::HV->new( exists => 0 ), cloud1 => $hv );
    return $hv;
}

subtest 'a move that changes an address that another guest uses is refused, unless the operator takes it on' => sub {
    my $hv = moving_with_dependent();
    my ( $said, undef, $died ) = generate( $hv, '--reserve' );
    my $names = qr/web[.]test[.]test[ ]names[ ]vm[.]test[.]test/;
    like( $said, qr/^[ ]+$names[ ]in[ ]logshipper[.]host$/m, 'it names each guest that relies on the address, and why' );
    like( $died, qr/no[ ]terminal[ ]to[ ]ask/,               'and refuses without a terminal to ask on' );
    like( $died, qr{bin/provision[ ]web[.]test[.]test},      'saying what to do' );
    is_deeply( $hv->{reserved},                    [],                                 'so no guest was made' );
    is_deeply( Provisioner::IPPool::assignments(), { 'vm.test.test' => '192.0.2.20' }, 'and no address was given back' );

    $hv = moving_with_dependent( answer => 'n' );
    ( undef, undef, $died ) = generate( $hv, '--reserve' );
    like( $died, qr/did[ ]not[ ]change/, 'an operator who says no stops it too' );
    is_deeply( Provisioner::IPPool::assignments(), { 'vm.test.test' => '192.0.2.20' }, 'with the address as it was' );

    $hv = moving_with_dependent( answer => 'y' );
    ( $said, undef, $died ) = generate( $hv, '--reserve' );
    like( $died, qr/\Afar[ ]enough$/m,                                    'an operator who says yes moves it' );
    like( $said, qr{Provision[ ]each.*bin/provision[ ]web[.]test[.]test}, 'and is told what to build next' );

    $hv = moving_with_dependent();
    ( $said, undef, $died ) = generate( $hv, '--reserve', '--address-change-ok' );
    like( $died, qr/\Afar[ ]enough$/m,                                    '--address-change-ok moves it without a question' );
    like( $said, qr/--address-change-ok[ ]was[ ]given/,                   'and says that the operator takes it on' );
    like( $said, qr{Provision[ ]each.*bin/provision[ ]web[.]test[.]test}, 'and lists the guests to build again' );
    is_deeply( Provisioner::IPPool::assignments(), { 'vm.test.test' => '203.0.113.5' }, 'and the guest has the address of the cloud' );

    $hv = moving_with_dependent();
    ( $said, undef, $died ) = generate( $hv, '--reserve', '--dryrun' );
    like( $said, qr/web[.]test[.]test[ ]names[ ]vm[.]test[.]test/, 'a dry run lists them' );
    like( $died, qr/a[ ]dry[ ]run[ ]does[ ]not[ ]give[ ]back/,     'and goes on, to the stop of a dry run of a move' );
};

subtest 'a rebuild in place keeps the address, so guests that use it do not stop it' => sub {
    Provisioner::IPPool::release('vm.test.test');
    Provisioner::IPPool::record_given_address( 'vm.test.test', '203.0.113.5' );
    my $hv = CloudProbe::HV->new( exists => 1, real_pool => 1, recipes => { 'web.test.test' => { logshipper => { host => 'vm.test.test' } } } );
    $hv->{fleet} = MoveProbe::Fleet->new( hv1 => LanProbe::HV->new( exists => 0 ), cloud1 => $hv );
    my ( undef, undef, $died ) = generate( $hv, '--reserve' );
    like( $died, qr/\Afar[ ]enough$/m, 'the rebuild goes on without a terminal' );

    $hv->{exists} = 0;
    ( undef, undef, $died ) = generate( $hv, '--reserve' );
    like( $died, qr/no[ ]terminal[ ]to[ ]ask/, 'but a cloud that does not have the guest any more gives it a new address, and that is refused' );
};

subtest 'only a guest that wrote the address down stops a move' => sub {
    my $hv = moving_with_dependent( recipes => { 'web.test.test' => { backupdestination => { hosts => ['vm.test.test'] } } } );
    my ( $said, undef, $died ) = generate( $hv, '--reserve' );
    like( $died, qr/\Afar[ ]enough$/m, 'a guest that names it in a setting whose recipe writes no address down does not stop the move, because it finds the guest through DNS' );
    unlike( $said, qr/were[ ]built[ ]with[ ]that[ ]address/, 'and is not listed' );

    $hv = moving_with_dependent( recipes => { 'client.test.test' => { openvpnclient => { server => 'gate.test.test' } }, 'gate.test.test' => {} } );
    ( $said, undef, $died ) = generate( $hv, q{--reserve} );
    my $client = qr/client[.]test[.]test[ ]runs[ ]openvpnclient/;
    my $hosts  = qr{of[ ]vm[.]test[.]test[ ]into[ ]its[ ]/etc/hosts};
    like( $said, qr/^[ ]+$client,[ ].*[ ]$hosts$/m, 'a VPN client, which wrote the address of every guest into /etc/hosts, is listed' );
    like( $died, qr/no[ ]terminal[ ]to[ ]ask/,      'and stops the move' );
};

done_testing;

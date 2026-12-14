#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-IPPool.t - the static address pool: parsing it, and handing out of it

=cut

use Test::More;
use Test::Fatal;
use Test::MockModule qw{strict};
use File::Basename();
use File::Slurper();
use File::Slurper::Temp();
use File::Temp();
use IPC::Run3();
use POSIX();

use FindBin::libs;
use Trog::SQLite();
use Trog::HV::Libvirt();

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use_ok('Provisioner::IPPool');

# The database of this machine, which is the database without a fleet, and an
# operation of Provisioner::IPPool::DB on it.
sub local_db () { return Provisioner::IPPool::DB::dbh( Provisioner::IPPool::db_path(), create => 1 ) }
sub local_op ( $op, %args ) { return Provisioner::IPPool::DB::run( Provisioner::IPPool::db_path(), $op, \%args, create => 1 ) }
sub reserve  ( $ip, $name, $nic   = undef ) { return local_op( 'reserve', ip => $ip, name => $name, nic => $nic ) }
sub record   ( $ip, $domain, $nic = undef, $is_main = 1 ) { return local_op( 'record', ip => $ip, domain => $domain, nic => $nic, main => $is_main ) }

subtest 'pool_ips: explicit addresses' => sub {
    my @ips = Provisioner::IPPool::pool_ips( { addresses => '10.0.0.1 10.0.0.2 10.0.0.3' } );
    is_deeply \@ips, [qw{10.0.0.1 10.0.0.2 10.0.0.3}], 'parses space-separated addresses';
};

subtest 'pool_ips: a pool written as YAML lists' => sub {
    my @ips = Provisioner::IPPool::pool_ips( { addresses => [qw{10.0.0.1 10.0.0.2}], cidr => ['192.0.2.0/30'] } );
    is_deeply \@ips, [qw{10.0.0.1 10.0.0.2 192.0.2.1 192.0.2.2}], 'a list is a list, as an operator writes one';
};

subtest 'pool_ips: CIDR expansion' => sub {
    my @ips = Provisioner::IPPool::pool_ips( { cidr => '192.0.2.0/30' } );
    ok scalar(@ips) >= 2, 'expands CIDR to multiple IPs';
    like $ips[0], qr/^192\.0\.2\./, 'IPs are in correct subnet';
};

subtest 'pool_ips and blocks: an address written with the prefix of its network' => sub {
    my $pool = { addresses => '10.0.0.5/26 10.0.0.6', cidr => '10.0.0.8/30' };
    is_deeply( [ Provisioner::IPPool::pool_ips($pool) ], [qw{10.0.0.5 10.0.0.6 10.0.0.9 10.0.0.10}], 'is handed out without it' );
    is_deeply( [ Provisioner::IPPool::blocks($pool) ],   [qw{10.0.0.8/30 10.0.0.5/32 10.0.0.6/32}],  'and is a block of one address' );
};

subtest 'pool_ips: deduplicates overlap' => sub {
    my @ips = Provisioner::IPPool::pool_ips(
        {
            addresses => '10.0.0.1 10.0.0.2',
            cidr      => '10.0.0.0/31',
        }
    );
    my %seen;
    $seen{$_}++ for @ips;
    ok !( grep { $seen{$_} > 1 } keys %seen ), 'no duplicate IPs';
};

# --- Handing addresses out -----------------------------------------------------
#
# The database, not the file.  Two runs cannot share a file: both read it, both
# find the same first free address, both write, and the second write wins -- so
# a fan-out of provisions gives two guests the same address and neither says so.

sub fresh_db {
    Trog::SQLite::forget();

    # A directory per subtest, so one subtest's assignments are not another's.
    $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 );    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the subtest that called this reads it afterwards, which local would undo
    return;
}

subtest 'assign: picks the first free one' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10 10.9.9.11 10.9.9.12' };

    is( Provisioner::IPPool::assign( 'a.test', $pool ), '10.9.9.10', 'the first' );
    is( Provisioner::IPPool::assign( 'b.test', $pool ), '10.9.9.11', 'then the next' );
};

subtest 'assign: a domain that already has one is answered with it' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10 10.9.9.11' };

    # Idempotent, so re-provisioning does not move a guest to a new address and
    # anything that wants to know can just ask.
    my $first = Provisioner::IPPool::assign( 'a.test', $pool );
    is( Provisioner::IPPool::assign( 'a.test', $pool ), $first,      'the same address' );
    is( Provisioner::IPPool::assign( 'b.test', $pool ), '10.9.9.11', 'and nothing else was consumed' );
};

subtest 'guest_address: the guest that runs a domain, and its address' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10 10.9.9.11' };
    Provisioner::IPPool::assign( 'host.test', $pool );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( host_of => sub { my ( undef, $domain ) = @_; return $domain eq 'layered.test' ? 'host.test' : () } );

    is_deeply( [ Provisioner::IPPool::guest_address('host.test') ],    [ 'host.test', '10.9.9.10' ], 'a domain with a guest of its own' );
    is_deeply( [ Provisioner::IPPool::guest_address('layered.test') ], [ 'host.test', '10.9.9.10' ], 'a domain built onto another guest, at the address of that guest' );
    is_deeply( [ Provisioner::IPPool::guest_address('none.test') ],    [ 'none.test', undef ],       'and a guest with no address, which the caller names' );
};

subtest 'reachable_address: the guests reach a guest through its tunnel when it has one' => sub {
    my %held;
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( main_addresses => sub { return {%held} } );

    %held = ( guests => '192.0.2.5' );
    is( Provisioner::IPPool::reachable_address('relay.test'), '192.0.2.5', 'a guest on the LAN, at its address there' );

    %held = ( guests => '192.0.2.5', vpnclients => '198.51.100.5' );
    is( Provisioner::IPPool::reachable_address('relay.test'), '198.51.100.5', 'a guest that is a client of the VPN, at its address there' );

    %held = ( vpnclients => '198.51.100.5', others => '203.0.113.5' );
    like( exception { Provisioner::IPPool::reachable_address('relay.test') }, qr/an[ ]address[ ]in[ ]each[ ]of[ ]others,[ ]vpnclients/, 'two tunnels are a question it does not guess at' );

    %held = ();
    like( exception { Provisioner::IPPool::reachable_address('relay.test') }, qr/relay[.]test[ ]has[ ]no[ ]address/, 'and a guest with no address stops the build' );
};

subtest 'reached_through: the guest that routes the tunnel of a guest' => sub {
    my %held;
    my $mock = Test::MockModule->new('Provisioner::IPPool');
    $mock->redefine( main_addresses => sub { return {%held} } );
    my $pool = { bins => { guests => { cidr => '192.0.2.0/25' }, vpnclients => { cidr => '198.51.100.0/25', via => 'vpn.test' }, plain => { cidr => '203.0.113.0/25' } } };

    %held = ( guests => '192.0.2.5', vpnclients => '198.51.100.5' );
    is( Provisioner::IPPool::reached_through( 'relay.test', $pool ), 'vpn.test', 'a client of the VPN, through the via of its bin' );

    %held = ( guests => '192.0.2.5' );
    is( Provisioner::IPPool::reached_through( 'relay.test', $pool ), undef, 'a guest on the LAN, through nothing' );

    %held = ( plain => '203.0.113.5' );
    is( Provisioner::IPPool::reached_through( 'relay.test', $pool ), undef, 'and a guest in a bin that names no via' );

    %held = ( vpnclients => '198.51.100.5', plain => '203.0.113.5' );
    like( exception { Provisioner::IPPool::reached_through( 'relay.test', $pool ) }, qr/an[ ]address[ ]in[ ]each[ ]of[ ]plain,[ ]vpnclients/, 'two tunnels are refused, as reachable_address refuses them' );
};

subtest 'assign: reservations are not handed out' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10 10.9.9.11' };

    # The hypervisor and the gateway live in here so that nothing is ever given
    # an address something else is already answering on.
    is( reserve( '10.9.9.10', 'gateway:10.9.9.10' ), 1, 'reserved' );
    is( reserve( '10.9.9.10', 'gateway:10.9.9.10' ), 0, 'and saying so twice changes nothing' );

    is( Provisioner::IPPool::assign( 'a.test', $pool ), '10.9.9.11', 'the reserved one is skipped' );
};

subtest 'assign: dies when the pool is exhausted' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10' };

    Provisioner::IPPool::assign( 'a.test', $pool );
    like( exception { Provisioner::IPPool::assign( 'b.test', $pool ) }, qr/pool[ ]exhausted/, 'says so' );
};

subtest 'assign: dies when no pool is configured' => sub {
    fresh_db();
    like( exception { Provisioner::IPPool::assign( 'a.test', {} ) }, qr/No[ ]\[ip_pool\][ ]section/, 'says so' );
};

subtest 'offers: whether a bin has an address to give out' => sub {
    ok( Provisioner::IPPool::offers( { cidr => '192.0.2.0/30' } ),                              'a block' );
    ok( Provisioner::IPPool::offers( { addresses => '192.0.2.7' } ),                            'one address' );
    ok( !Provisioner::IPPool::offers( {} ),                                                     'no pool at all' );
    ok( !Provisioner::IPPool::offers( { addresses => [], cidr => [] } ),                        'a pool that names nothing' );
    ok( !Provisioner::IPPool::offers( { addresses => q{}, cidr => q{ } } ),                     'or names nothing in a string' );
    ok( !Provisioner::IPPool::offers( { bins => { vpn => { cidr => '10.8.0.0/30' } } } ),       'another bin is not the guests' );
    ok( Provisioner::IPPool::offers( { bins => { vpn => { cidr => '10.8.0.0/30' } } }, 'vpn' ), 'unless that is the bin asked about' );
};

subtest 'release: gives it back, and only for a guest' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10 10.9.9.11' };

    my $had = Provisioner::IPPool::assign( 'a.test', $pool );
    is_deeply( Provisioner::IPPool::release('a.test'), { guests => $had }, 'says what it released' );
    is( Provisioner::IPPool::held_by('a.test'),         undef, 'which it no longer holds' );
    is( Provisioner::IPPool::assign( 'b.test', $pool ), $had,  'and the address is available again' );

    is_deeply( Provisioner::IPPool::release('never.test'), {}, 'releasing what was never held is not an error' );

    # A reservation is not a guest, and bin/destroy must not be able to hand the
    # gateway out by being pointed at it.
    reserve( '10.9.9.11', 'gateway:10.9.9.11' );
    is_deeply( Provisioner::IPPool::release('gateway:10.9.9.11'), {}, 'and a reservation is not released' );
    is( Provisioner::IPPool::taken()->{'10.9.9.11'}, 'gateway:10.9.9.11', 'it is still spoken for' );
};

subtest 'assignments: guests only, which is what the zone renders' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10 10.9.9.11' };

    Provisioner::IPPool::assign( 'a.test', $pool );
    reserve( '10.9.9.11', 'hv:somewhere' );

    is_deeply( Provisioner::IPPool::assignments(), { 'a.test' => '10.9.9.10' }, 'the reservation is not a domain' );
    is_deeply(
        Provisioner::IPPool::taken(),
        { '10.9.9.10' => 'a.test', '10.9.9.11' => 'hv:somewhere' },
        'though it is certainly taken'
    );
};

# --- Bridges -------------------------------------------------------------------
#
# A guest has one address on the bridge of each of its static adapters, out of
# the pool of that bridge, and the one on the first is the address of the guest.

# The pool of a guest of a hypervisor with two static adapters, as pool_of
# makes it, with $first first.
sub two_bridges ($first) {
    my %nics = ( br0 => { addresses => '192.0.2.10 192.0.2.11' }, virbr1 => { addresses => '10.0.0.10 10.0.0.11' } );
    return { %{ $nics{$first} }, first_nic => $first, nics => \%nics, bins => {} };
}

subtest 'assign: an address on each bridge, and the first is the address of the guest' => sub {
    fresh_db();
    my $pool = two_bridges('virbr1');

    is( Provisioner::IPPool::assign( 'a.test', $pool ),               '10.0.0.10',  'the first static adapter, by default' );
    is( Provisioner::IPPool::assign( 'a.test', $pool, undef, 'br0' ), '192.0.2.10', 'and the other, out of its own pool' );
    is( Provisioner::IPPool::assign( 'a.test', $pool, undef, 'br0' ), '192.0.2.10', 'which it keeps' );
    is( Provisioner::IPPool::held_by('a.test'),                       '10.0.0.10',  'the address of the guest is the one on the first' );
    is( Provisioner::IPPool::held_by( 'a.test', undef, 'br0' ),       '192.0.2.10', 'and the one on a bridge is asked for by the bridge' );
    is_deeply( Provisioner::IPPool::assignments(),            { 'a.test' => '10.0.0.10' },                      'ipmap names the address of the guest, and nothing else' );
    is_deeply( Provisioner::IPPool::main_addresses('a.test'), { guests   => '10.0.0.10' },                      'and so do its main addresses, which the tunnels are read out of' );
    is_deeply( Provisioner::IPPool::nic_addresses('a.test'),  { virbr1   => '10.0.0.10', br0 => '192.0.2.10' }, 'while each bridge has its own' );

    # The order of static_nics is the configuration of today, and the row says
    # which one is the address of the guest.
    Provisioner::IPPool::assign( 'a.test', two_bridges('br0') );
    is_deeply( Provisioner::IPPool::assignments(), { 'a.test' => '192.0.2.10' }, 'a block that puts br0 first makes that the address of the guest' );

    is_deeply( Provisioner::IPPool::release('a.test'),       { guests => '192.0.2.10', 'guests on virbr1' => '10.0.0.10' }, 'and both go back, each named' );
    is_deeply( Provisioner::IPPool::nic_addresses('a.test'), {},                                                            'leaving nothing' );
};

subtest 'assign: an address from before the database knew bridges is kept' => sub {
    fresh_db();

    # What schema/ips.v2.update.sql leaves of a row from before it.
    record( '192.0.2.11', 'old.test', q{}, 1 );
    is_deeply( Provisioner::IPPool::assignments(), { 'old.test' => '192.0.2.11' }, 'it is still the address of its guest' );

    is( Provisioner::IPPool::assign( 'old.test', two_bridges('br0') ), '192.0.2.11', 'and the bridge whose pool holds it gets it' );
    is_deeply( Provisioner::IPPool::nic_addresses('old.test'), { br0 => '192.0.2.11' }, 'which the row records now' );
    is( Provisioner::IPPool::assign( 'old.test', two_bridges('br0'), undef, 'virbr1' ), '10.0.0.10', 'while a bridge that does not hold it gets an address of its own' );
};

subtest 'record: a reseed gives an address from before bridges its bridge' => sub {
    fresh_db();
    my $db = local_db();

    record( '192.0.2.11', 'old.test', q{}, 1 );
    is( record(qw{192.0.2.11 old.test br0 1}), 1, 'the hypervisor reporting it on br0 counts as a write' );
    is_deeply( Provisioner::IPPool::nic_addresses('old.test'), { br0        => '192.0.2.11' }, 'and the row records the bridge now' );
    is_deeply( Provisioner::IPPool::assignments(),             { 'old.test' => '192.0.2.11' }, 'and is still the address of its guest' );
    is( record(qw{192.0.2.11 old.test br0 1}), 0, 'a second report writes nothing' );

    record( '192.0.2.12', 'other.test', q{}, 1 );
    is( record(qw{192.0.2.12 moved.test br0 1}),                              0,   'another domain at that address gets nothing' );
    is( $db->selectrow_array(q{SELECT nic FROM ips WHERE ip = '192.0.2.12'}), q{}, 'and the row of the first keeps no bridge' );

    record( '192.0.2.13', 'two.test', q{}, 1 );
    record(qw{192.0.2.14 two.test br0 0});
    is( record(qw{192.0.2.13 two.test br0 1}),                                0,   'a domain that has an address on br0 already gets nothing' );
    is( $db->selectrow_array(q{SELECT nic FROM ips WHERE ip = '192.0.2.13'}), q{}, 'and the old row keeps no bridge, rather than break the one address per bridge' );

    reserve(qw{192.0.2.1 gateway:192.0.2.1 br0});
    is_deeply(
        local_op('bridges'),
        { '192.0.2.11' => 'br0', '192.0.2.12' => q{}, '192.0.2.13' => q{}, '192.0.2.14' => 'br0' },
        'bridges gives each address of a guest its bridge, empty where there is none, and leaves out a reservation'
    );
};

subtest 'dbh: a database from before bridges opens, and keeps its rows' => sub {
    fresh_db();

    # The schema and its first update, as a database of the last release has
    # them, with one guest and one reservation.
    require DBI;
    my $old        = DBI->connect( 'dbi:SQLite:dbname=' . Provisioner::IPPool::db_path(), q{}, q{}, { RaiseError => 1 } );
    my $dir        = File::Basename::dirname( Provisioner::IPPool::DB::schema_path() );
    my @statements = map { split m/;\s*$/m, File::Slurper::read_text("$dir/$_") } qw{ips.sql ips.v1.update.sql};
    for my $statement ( grep { m/\S/ } @statements ) {
        $old->do($statement);
    }
    $old->do('PRAGMA user_version = 1');
    $old->do(q{INSERT INTO ips (ip, domain, kind, bin) VALUES ('192.0.2.11', 'old.test', 'domain', 'guests'), ('192.0.2.1', 'gateway:192.0.2.1', 'reserved', 'guests')});
    $old->disconnect;
    Trog::SQLite::forget();

    is_deeply( Provisioner::IPPool::assignments(), { 'old.test' => '192.0.2.11' }, 'the guest is still in ipmap' );
    is( Provisioner::IPPool::taken()->{'192.0.2.1'},                                   'gateway:192.0.2.1', 'and the reservation still holds its address' );
    is( local_db()->selectrow_array(q{SELECT nic FROM ips WHERE domain = 'old.test'}), q{},                 'with no bridge, until the guest asks for its address' );
};

# --- Bins ----------------------------------------------------------------------
#
# A bin is a named part of the pool that hands out only its own addresses, so
# that the VPN clients cannot take the last address a guest needs, or the other
# way about.

subtest 'bins: the top of the pool is the bin of the guests' => sub {
    my %bins = Provisioner::IPPool::bins( { addresses => '10.9.9.10', bins => { vpnclients => { cidr => '10.8.0.128/30' } } } );
    is_deeply( [ sort keys %bins ],                                    [qw{guests vpnclients}],     'both bins' );
    is_deeply( [ Provisioner::IPPool::pool_ips( $bins{guests} ) ],     ['10.9.9.10'],               'the guests have the addresses at the top' );
    is_deeply( [ Provisioner::IPPool::pool_ips( $bins{vpnclients} ) ], [qw{10.8.0.129 10.8.0.130}], 'and the clients have their own block' );

    is_deeply( { Provisioner::IPPool::bins( {} ) }, {}, 'an empty pool has no bins' );
};

subtest 'bins: refused when they cannot be told apart' => sub {
    like(
        exception { Provisioner::IPPool::bins( { addresses => '10.9.9.10', bins => { guests => { addresses => '10.9.9.11' } } } ) },
        qr/top[ ]of[ ]ip_pool .* bin[ ]named[ ]guests/,
        'addresses at the top and a guests bin are two answers to one question'
    );
    is(
        exception { Provisioner::IPPool::bins( { cidr => '10.9.9.0/30', bins => { vpnclients => { addresses => '10.9.9.2' } } } ) },
        "ip_pool has 10.9.9.2/32 in the bin vpnclients and 10.9.9.0/30 in the bin guests, which overlap, and an address can belong to one bin only\n",
        'and an address in two bins names both blocks and both bins'
    );
    like(
        exception { Provisioner::IPPool::bins( { cidr => '10.9.0.0/16', bins => { vpnclients => { cidr => '10.9.200.0/24' } } } ) },
        qr/which[ ]overlap/,
        'and so is a block inside the block of another bin, without a look at each address'
    );
    is( exception { Provisioner::IPPool::bins( { cidr => '10.9.9.0/30', bins => { vpnclients => { cidr => '10.9.9.4/30' } } } ) }, undef, 'two blocks side by side do not overlap' );
    like( exception { Provisioner::IPPool::bins( { bins => { vpnclients => { addresses => 'bogus' } } } ) }, qr/Invalid[ ]CIDR[ ]'bogus\/32'[ ]in[ ]the[ ]bin[ ]vpnclients/, 'and an address that is not one is refused, with the bin that holds it' );
};

subtest 'bins_via and blocks: the bins that a guest routes to, as networks' => sub {
    my $pool = {
        cidr => '10.9.9.0/30',
        bins => {
            vpnclients => { cidr => '10.8.0.128/25', addresses => [qw{10.8.1.7 10.8.1.8}], via => 'vpn.test.test' },
            other      => { cidr => '10.7.0.0/30',   via => 'elsewhere.test.test' },
            plain      => { cidr => '10.6.0.0/30' },
        },
    };

    my %via = Provisioner::IPPool::bins_via( $pool, 'vpn.test.test' );
    is_deeply( [ keys %via ],                                                  ['vpnclients'],                              'only the bin that names the guest' );
    is_deeply( [ Provisioner::IPPool::blocks( $via{vpnclients} ) ],            [qw{10.8.0.128/25 10.8.1.7/32 10.8.1.8/32}], 'its cidr as it is, and each address as a /32' );
    is_deeply( { Provisioner::IPPool::bins_via( $pool, 'nobody.test.test' ) }, {},                                          'a guest that no bin names routes to none' );
    is_deeply( { Provisioner::IPPool::bins_via( $pool, q{} ) },                {},                                          'and a bin without via is not one that the empty name routes to' );
};

subtest 'assign: each bin hands out only its own addresses' => sub {
    fresh_db();
    my $pool = { addresses => '10.9.9.10', bins => { vpnclients => { addresses => '10.8.0.130 10.8.0.131' } } };

    is( Provisioner::IPPool::assign( 'a.test', $pool ),               '10.9.9.10',  'a guest gets a guest address' );
    is( Provisioner::IPPool::assign( 'a.test', $pool, 'vpnclients' ), '10.8.0.130', 'and the same domain gets a client address beside it' );
    is( Provisioner::IPPool::assign( 'a.test', $pool, 'vpnclients' ), '10.8.0.130', 'which it keeps' );
    is( Provisioner::IPPool::held_by( 'a.test', 'vpnclients' ),       '10.8.0.130', 'and which held_by reports for that bin' );
    is( Provisioner::IPPool::held_by('a.test'),                       '10.9.9.10',  'while the guests bin is the default' );
    like( exception { Provisioner::IPPool::assign( 'b.test', $pool ) }, qr/pool[ ]exhausted/, 'a full guests bin does not borrow from the clients' );
    is( Provisioner::IPPool::assign( 'b.test', $pool, 'vpnclients' ), '10.8.0.131', 'and the clients bin still has room' );
    like( exception { Provisioner::IPPool::assign( 'c.test', $pool, 'nosuch' ) }, qr/nosuch/, 'and a bin nobody configured is named in the refusal' );

    is_deeply( Provisioner::IPPool::assignments(), { 'a.test' => '10.9.9.10' }, 'only the guests get a record in the zone' );

    is_deeply( Provisioner::IPPool::release('a.test'), { guests => '10.9.9.10', vpnclients => '10.8.0.130' }, 'release gives back the address in each bin' );
    is( Provisioner::IPPool::held_by( 'a.test', 'vpnclients' ), undef, 'and a destroyed domain keeps no client address either' );
};

# A bin with via: the server can give an address out by hand, so it is asked
# before the bin hands out a new one.
my $VIA_POOL = { addresses => '10.9.9.10', bins => { vpnclients => { cidr => '10.8.0.128/29', via => 'vpn.test.test' } } };

# A guest_of that finds the server while $$said is defined, and notes each
# question in @$ran.
sub via_server {
    my ( $said, $ran ) = @_;
    return sub { push( @$ran, "guest_of $_[1]" ); return defined $$said ? bless( {}, 'ViaProbe' ) : undef };
}

subtest 'via_clients: what the server says its clients have' => sub {
    my $said = "laptop.test\t10.8.0.130\nphone\t-\nEND\n";
    my @ran;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => via_server( \$said, \@ran ) );
    local *ViaProbe::capture_sudo = sub { my ( undef, @argv ) = @_; push( @ran, join( q{ }, qw{sudo -n}, @argv ) ); return $said };

    is_deeply( { Provisioner::IPPool::via_clients('vpn.test.test') }, { 'laptop.test' => '10.8.0.130' }, 'each client with an address, and not the one whose file has none' );
    like( $ran[-1], qr/\Asudo[ ]-n[ ]sh[ ]-c[ ]/, 'asked as root' );
    cmp_ok( index( $ran[-1], 'openvpn-list-clients --static && echo END' ), '>=', 0, 'with a line that says the command finished' );

    $said = "END\n";
    is_deeply( { Provisioner::IPPool::via_clients('vpn.test.test') }, {}, 'a server with no static client lists none' );

    $said = "laptop.test\t10.8.0.130\n";
    like( exception { Provisioner::IPPool::via_clients('vpn.test.test') }, qr/did[ ]not[ ]say/, 'a list with no END is a command that did not finish' );

    $said = "laptop.test 10.8.0.130\nEND\n";
    like( exception { Provisioner::IPPool::via_clients('vpn.test.test') }, qr/not[ ]a[ ]name,[ ]a[ ]tab[ ]and[ ]an[ ]address/, 'and a line it cannot read is refused' );

    $said = undef;
    like( exception { Provisioner::IPPool::via_clients('vpn.test.test') }, qr/vpn[.]test[.]test[ ]is[ ]not[ ]up/, 'a server that is not up is named' );
};

subtest 'assign: a bin with via is refused, because its server gives out its addresses' => sub {
    fresh_db();
    my $guest_of = Test::MockModule->new('Trog::Hypervisors');
    $guest_of->redefine( guest_of => sub { die "the server was asked\n" } );

    like( exception { Provisioner::IPPool::assign( 'a.test', $VIA_POOL, 'vpnclients' ) }, qr/vpn[.]test[.]test,[ ]which[ ]gives[ ]out/, 'the bin is refused, and nobody is asked' );
    is_deeply( local_op('taken'), {}, 'and nothing is written' );
    is( Provisioner::IPPool::assign( 'b.test', $VIA_POOL ), '10.9.9.10', 'while a bin without via still hands out its addresses' );
};

subtest 'client_addresses: the address of a client of the VPN comes from its server, and from nothing else' => sub {
    fresh_db();
    my $said = "laptop.test\t10.8.0.129\nfar.test\t10.8.1.5\nEND\n";
    my @ran;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => via_server( \$said, \@ran ) );
    local *ViaProbe::capture_sudo = sub { return $said };
    my %config = (
        'laptop.test' => { openvpnclient => { issue_from => 'vpn.test.test' } },
        'far.test'    => { openvpnclient => { issue_from => 'vpn.test.test' } },
        'plain.test'  => {},
        'file.test'   => { openvpnclient => { cert_dir => '/bogus' } },
    );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub ( $, $domain, @ ) { return $config{$domain} // {} } );
    $cookbook->redefine( global_config => sub { return { ip_pool => $VIA_POOL } } );

    is_deeply( Provisioner::IPPool::client_addresses('laptop.test'), { vpnclients => '10.8.0.129' }, 'a client with issue_from has the address that the server gives it' );
    is_deeply( Provisioner::IPPool::main_addresses('laptop.test'),   { vpnclients => '10.8.0.129' }, 'and main_addresses has it, with nothing in the database' );
    is( Provisioner::IPPool::reachable_address('laptop.test'), '10.8.0.129', 'so the guests reach it there' );
    is_deeply( Provisioner::IPPool::client_addresses('far.test'), {}, 'an address of the server outside the bin is not the business of the pool' );

    @ran = ();
    for my $item (qw{plain.test file.test}) { is_deeply( Provisioner::IPPool::client_addresses($item), {}, "$item has none" ); }
    is_deeply( \@ran, [], 'and nobody is asked for a domain that is no client of a server of the pool' );

    $said = undef;
    like( exception { Provisioner::IPPool::main_addresses('laptop.test') }, qr/vpn[.]test[.]test[ ]is[ ]not[ ]up/, 'a server that cannot be asked stops the question, by name' );
};

subtest 'reserve_client_address: the server gives a client its address before the client exists' => sub {
    fresh_db();

    # A server whose clients are the ones that it has reserved.
    my %given;
    my $said = q{};
    my @ran;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => via_server( \$said, \@ran ) );
    local *ViaProbe::capture_sudo = sub {
        my ( undef, @argv ) = @_;
        push( @ran, $argv[-1] );
        if ( $argv[-1] =~ m/--reserve[ ]--address[ ]auto[ ](\S+)\z/ ) {
            my $next = '10.8.0.' . ( 129 + keys %given );
            $given{$1} //= $next;
            return "$given{$1}\n";
        }
        return join( q{}, map { "$_\t$given{$_}\n" } sort keys %given ) . "END\n";
    };
    my %config = (
        'laptop.test' => { openvpnclient => { issue_from => 'vpn.test.test' } },
        'plain.test'  => {},
    );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub ( $, $domain, @ ) { return $config{$domain} // {} } );
    $cookbook->redefine( global_config => sub { return { ip_pool => $VIA_POOL } } );

    like( exception { Provisioner::IPPool::reachable_address('laptop.test') }, qr/laptop[.]test[ ]has[ ]no[ ]address/, 'a client that the server does not know yet has no address' );
    is_deeply( Provisioner::IPPool::reserve_client_address('laptop.test'), { vpnclients => '10.8.0.129' }, 'until the server reserves one' );
    is( ( grep { index( $_, '--reserve' ) >= 0 } @ran )[0],    'exec 2>/dev/null; /usr/local/sbin/openvpn-client-config --reserve --address auto laptop.test', 'which it asks with the command of the openvpn recipe' );
    is( Provisioner::IPPool::reachable_address('laptop.test'), '10.8.0.129',                                                                                   'and then the guests reach it there' );
    is_deeply( Provisioner::IPPool::reserve_client_address('laptop.test'), { vpnclients => '10.8.0.129' }, 'and it keeps that address when it is reserved again' );

    @ran = ();
    is_deeply( Provisioner::IPPool::reserve_client_address('plain.test'), {}, 'a domain that is no client of a server of the pool gets nothing' );
    is_deeply( \@ran,                                                     [], 'and nobody is asked' );

    # As a server built before --reserve answers: no address, and a list without the client.
    local *ViaProbe::capture_sudo = sub { return "END\n" };
    like( exception { Provisioner::IPPool::reserve_client_address('laptop.test') }, qr/gave[ ]laptop[.]test[ ]no[ ]address.*--reserve/, 'a server that reserves nothing stops the build, and says that it may be too old' );

    $said = undef;
    like( exception { Provisioner::IPPool::reserve_client_address('laptop.test') }, qr/vpn[.]test[.]test[ ]is[ ]not[ ]up/, 'and so does a server that is not up, by name' );
};

subtest 'a database from before bins keeps every row, in the guests bin' => sub {
    fresh_db();

    # The table as it was, with no bin column and one name to one address.
    my $old = Trog::SQLite::dbh( undef, Provisioner::IPPool::db_path() );
    $old->do(q{CREATE TABLE ips (ip TEXT PRIMARY KEY NOT NULL, domain TEXT NOT NULL UNIQUE, kind TEXT NOT NULL DEFAULT 'domain', noted TEXT NOT NULL DEFAULT (datetime('now')))});
    $old->do(q{INSERT INTO ips (ip, domain, kind) VALUES ('10.9.9.10', 'a.test', 'domain'), ('10.9.9.11', 'hv:somewhere', 'reserved')});
    Trog::SQLite::forget();

    my $pool = { addresses => '10.9.9.10 10.9.9.11 10.9.9.12', bins => { vpnclients => { addresses => '10.8.0.130' } } };
    is_deeply( Provisioner::IPPool::assignments(), { 'a.test' => '10.9.9.10' }, 'the guest is still there' );
    is( Provisioner::IPPool::taken()->{'10.9.9.11'},                  'hv:somewhere', 'and so is the reservation' );
    is( Provisioner::IPPool::assign( 'a.test', $pool, 'vpnclients' ), '10.8.0.130',   'and the domain can hold a second address now' );
};

subtest 'a database of version 2 keeps every row, behind the view ips' => sub {
    fresh_db();

    # The schema as version 2 left it: the files up to v2 in a directory of
    # their own, which Trog::SQLite takes as the whole of the schema.
    my $schema = File::Temp::tempdir( CLEANUP => 1 );
    my $source = File::Basename::dirname( Provisioner::IPPool::DB::schema_path() );
    for my $item (qw{ips.sql ips.v1.update.sql ips.v2.update.sql}) { File::Slurper::Temp::write_text( "$schema/$item", File::Slurper::read_text("$source/$item") ); }
    my $old = Trog::SQLite::dbh( "$schema/ips.sql", Provisioner::IPPool::db_path() );
    for my $item (
        (
            [ qw{10.9.9.10 a.test domain guests br0},            1,   '2026-01-02 03:04:05' ],
            [ qw{10.0.0.10 a.test domain guests virbr1},         0,   '2026-01-02 03:04:06' ],
            [ qw{10.8.0.130 a.test domain vpnclients},           q{}, 1, '2026-01-02 03:04:07' ],
            [ qw{10.9.9.1 gateway:10.9.9.1 reserved guests br0}, 1,   '2026-01-02 03:04:08' ],
        )
    ) {
        $old->do( q{INSERT INTO ips (ip, domain, kind, bin, nic, main, noted) VALUES (?, ?, ?, ?, ?, ?, ?)}, undef, @$item );
    }
    Trog::SQLite::forget();

    my $db   = local_db();
    my $rows = $db->selectall_arrayref('SELECT ip, domain, kind, bin, nic, main, assigned_at FROM ips ORDER BY assigned_at');
    is_deeply(
        $rows,
        [
            [ qw{10.9.9.10 a.test domain guests br0},            1,   '2026-01-02 03:04:05' ],
            [ qw{10.0.0.10 a.test domain guests virbr1},         0,   '2026-01-02 03:04:06' ],
            [ qw{10.8.0.130 a.test domain vpnclients},           q{}, 1, '2026-01-02 03:04:07' ],
            [ qw{10.9.9.1 gateway:10.9.9.1 reserved guests br0}, 1,   '2026-01-02 03:04:08' ],
        ],
        'every row reads as it was, with noted as assigned_at'
    );
    is( $db->selectrow_array(q{SELECT type FROM sqlite_master WHERE name = 'ips'}), 'view', 'and ips is a view now' );
    is_deeply( $db->selectcol_arrayref('SELECT name FROM address_bins ORDER BY name'), [qw{guests vpnclients}], 'each bin is stored once' );
    is_deeply( $db->selectcol_arrayref('SELECT name FROM address_nics ORDER BY name'), [ q{}, qw{br0 virbr1} ], 'and each bridge' );

    is( reserve(qw{10.9.9.2 hv:somewhere br0}),                                        1, 'a write through the view counts its row' );
    is( reserve(qw{10.9.9.2 hv:somewhere br0}),                                        0, 'and one that it ignores counts none' );
    is( reserve(qw{10.9.9.2 hv:somewhere br7}),                                        0, 'also when the write it ignored added the name of a new bridge' );
    is( $db->selectrow_array(q{SELECT count(*) FROM address_nics WHERE name = 'br0'}), 1, 'without a second row for the bridge' );
    record(qw{10.9.9.20 b.test br9});
    is( $db->selectrow_array(q{SELECT nic FROM ips WHERE ip = '10.9.9.20'}), 'br9', 'a bridge that it has not seen is added' );
    $db->do(q{UPDATE ips SET nic = 'br0' WHERE ip = '10.9.9.20'});
    is( $db->selectrow_array(q{SELECT nic FROM ips WHERE ip = '10.9.9.20'}), 'br0', 'an update through the view changes the row' );
    is( local_op('clear_reservations'),                                      2,     'and a delete through it counts what it took away' );

    like( exception { $db->do(q{INSERT INTO ips (ip, domain, kind) VALUES ('10.9.9.30', 'c.test', 'borrowed')}) }, qr/ips:[ ]no[ ]such[ ]kind/, 'a kind that is not in the list is refused' );

    like( exception { $db->do(q{UPDATE ips SET kind = 'borrowed' WHERE ip = '10.9.9.10'}) },     qr/ips:[ ]no[ ]such[ ]kind/, 'by an update too' );
    like( exception { $db->do(q{INSERT INTO ips (ip, domain) VALUES ('10.9.9.10', 'c.test')}) }, qr/UNIQUE/,                  'and an address that is taken still is' );

    # The handle is shared, so a hook that somebody else set must survive the count.
    my $theirs = sub { return };
    $db->sqlite_update_hook($theirs);
    reserve(qw{10.9.9.3 hv:elsewhere br0});
    is( $db->sqlite_update_hook(undef), $theirs, 'the update hook that was there before a count is there after it' );

    # Without its trigger, a write to the view fails, which is the last thing
    # that this database is asked.
    $db->do('DROP TRIGGER ips_insert');
    $db->sqlite_update_hook($theirs);
    like( exception { reserve(qw{10.9.9.4 hv:elsewhere br0}) }, qr/view/, 'a write that fails dies' );
    is( $db->sqlite_update_hook(undef), $theirs, 'and puts the hook back too' );
};

{
    # A stand-in hypervisor, which is also its own libvirt connection.  The
    # sweep is the command that pings, and the other command lists the guests.
    package FakeHV;
    sub new               ( $class, %said ) { return bless {%said}, $class }
    sub manages_addresses ($self)           { return $self->{cloud} // 0 }

    # This machine, with the database of the configuration directory, unless
    # it is remote, and then it keeps the database at its ip_db.
    sub is_local ($self) { return $self->{remote} ? 0 : 1 }
    sub ip_db    ($self) { return $self->{ip_db} }
    sub name     ($self) { return $self->{name} }
    sub describe ($self) { return 'the hypervisor at qemu+ssh://' . ( $self->{name} // 'nowhere' ) . '.test/system' }

    # The guests that it runs, or the error of a hypervisor that cannot be asked.
    sub domain_exists ( $self, $domain ) {
        die $self->{down} if $self->{down};
        return ( grep { $_ eq $domain } @{ $self->{runs} // [] } ) ? 1 : 0;
    }

    # The pool of each static adapter: pools by bridge, or one pool on br0.
    sub static_pools ($self) {
        return $self->{pools} if $self->{pools};
        return $self->{pool} && %{ $self->{pool} } ? { br0 => $self->{pool} } : {};
    }
    sub static_nics   ($self)         { return $self->{nics} ? @{ $self->{nics} } : sort keys %{ $self->static_pools } }
    sub address_nic   ($self)         { return ( $self->static_nics )[0] }
    sub nic_gateway   ( $self, $nic ) { return $self->{gateways} ? $self->{gateways}{$nic} : $self->{gateway} }
    sub vmm           ($self)         { return $self }
    sub local_uri     ($self)         { return $self->{local_uri} // 'qemu:///system' }
    sub local_connect (@args)         { return Trog::HV::Libvirt::local_connect(@args) }

    # With a far side, the command runs in a shell here, with the programs of
    # that directory first on the PATH, as a hypervisor would run it.
    sub capture_cmd ( $self, @argv ) {
        my $cmd = $argv[-1];
        push @{ $self->{asked} }, $cmd;
        return index( $cmd, 'ping' ) >= 0 ? $self->{sweep} : $self->{guests} unless $self->{far_side};
        local $ENV{PATH} = "$self->{far_side}:/usr/bin:/bin";
        IPC::Run3::run3( \@argv, \undef, \my $out, \undef );
        return $out;
    }

    sub list_all_domains ($self) {
        return map { local ($_) = $_; FakeDomain->new($_) } @{ $self->{names} };
    }
    sub domain_dir ($self) { return $self->{domain_dir} // '/bogus' }
    sub ssh_host   ($self) { return $self->{host} }

    package FakeDomain;
    sub new      ( $class, $name ) { return bless { name => $name }, $class }
    sub get_name ($self)           { return $self->{name} }

    package FakeFleet;
    sub new ( $class, %hvs ) { return bless {%hvs}, $class }
    sub configured           { return 1 }
    sub names      ($self)       { my @names = sort keys %$self; return @names }
    sub hypervisor ( $self, $n ) { return $self->{$n} }
}

# Seeds from one stand-in hypervisor named hv1 with the pool $pool and the
# gateway $gateway, and returns what seed returned.
sub seed_from ( $pool, $gateway, %said ) {
    my $mock = Test::MockModule->new('Trog::Hypervisors');
    $mock->redefine( load => sub { return FakeFleet->new( hv1 => FakeHV->new( pool => $pool, gateway => $gateway, %said ) ) } );
    return Provisioner::IPPool::seed();
}

subtest 'seed: what is answering on the wire' => sub {
    fresh_db();

    # Two signals, because one is not trustworthy alone.  The sweep says which
    # addresses answered, which is deterministic; the neighbour table is
    # consulted for a second opinion and for the hardware address, because its
    # entries decay to STALE between the sweep and the read.
    my $recorded = seed_from(
        { cidr => '192.0.2.32/27' },
        '192.0.2.62',
        host   => '192.0.2.33',
        names  => [qw{guest.test quiet.test}],
        guests => "guest.test\t192.0.2.40\nquiet.test\t\nguest.test\t10.0.0.9\nguest.test\t192.0.2.40\n",
        sweep  => <<'SAID',
LIVE 192.0.2.40
LIVE 192.0.2.43
LIVE 192.0.2.50
LIVE 192.0.2.54
192.0.2.1 FAILED
192.0.2.40 lladdr 52:54:00:12:34:56 REACHABLE
192.0.2.43 lladdr 52:54:00:e7:46:8f REACHABLE
192.0.2.54 lladdr ce:f9:56:8c:db:2b STALE
192.0.2.55 lladdr 52:54:00:aa:bb:cc REACHABLE
192.0.2.59 lladdr 52:54:00:de:ad:01 STALE
192.0.2.61 lladdr 52:54:00:00:00:01 INCOMPLETE
SAID
    );

    my $taken = Provisioner::IPPool::taken();

    is( $taken->{'192.0.2.62'}, 'gateway:192.0.2.62', 'the gateway is reserved as the gateway' );
    is( $taken->{'192.0.2.33'}, 'hv:hv1',             'the hypervisor is reserved under its name' );

    # The NAT address of a guest is libvirt's to give out, and a guest named
    # twice, from its provision.conf and from libvirt, is one row.
    is( $taken->{'192.0.2.40'}, 'guest.test', 'a guest is recorded at its address, which is not a machine that answered' );
    ok( !exists $taken->{'10.0.0.9'}, 'and an address outside the pool is not recorded' );

    # .43 answered and is REACHABLE.  .54 answered but has gone STALE, which is
    # exactly the decay the ping result is there to survive.  .55 did not answer
    # but is REACHABLE, so something is there that does not speak ICMP.
    is( $taken->{'192.0.2.43'}, 'insitu:52:54:00:e7:46:8f', 'what answered and is reachable is reserved' );
    is( $taken->{'192.0.2.54'}, 'insitu:ce:f9:56:8c:db:2b', 'and the hardware address comes off the table even when the entry is stale' );
    is( $taken->{'192.0.2.55'}, 'insitu:52:54:00:aa:bb:cc', 'what is reachable and did not answer is reserved' );
    is( $taken->{'192.0.2.50'}, 'insitu:unknown',           'and what answered with no entry in the table has no hardware address' );

    # STALE without an answer is not a signal: it outlives the machine that put
    # it there, and .59 is an address a guest destroyed days ago used to have.
    ok( !exists $taken->{'192.0.2.59'}, 'a leftover entry is not read as occupied' );
    ok( !exists $taken->{'192.0.2.61'}, 'nor is one that never completed' );

    is( $recorded, scalar keys %$taken, 'and it counts each row it wrote' );
    is_deeply( local_db()->selectall_arrayref('SELECT source FROM seeded'), [ ['hv:hv1'] ], 'the hypervisor is marked as seeded' );
};

subtest 'seed: each hypervisor is seeded from its own pool, with its own gateway' => sub {
    fresh_db();

    # Two networks.  A guest of hv2 that reports an address on the network of
    # hv1 is not on that network, so the address of hv1 stays free.
    my %common = ( sweep => q{} );
    my $mock   = Test::MockModule->new('Trog::Hypervisors');
    $mock->redefine(
        load => sub {
            return FakeFleet->new(
                hv1   => FakeHV->new( %common, pool => { cidr => ['192.0.2.0/28'] },    gateway => '192.0.2.1',    names => ['one.test'], guests => "one.test\t192.0.2.5\n" ),
                hv2   => FakeHV->new( %common, pool => { cidr => ['198.51.100.0/28'] }, gateway => '198.51.100.1', names => ['two.test'], guests => "two.test\t198.51.100.5\ntwo.test\t192.0.2.6\n" ),
                cloud => FakeHV->new( cloud => 1, gateway => '203.0.113.1' ),
            );
        }
    );
    Provisioner::IPPool::seed();

    is_deeply(
        Provisioner::IPPool::taken(),
        { '192.0.2.1' => 'gateway:192.0.2.1', '192.0.2.5' => 'one.test', '198.51.100.1' => 'gateway:198.51.100.1', '198.51.100.5' => 'two.test' },
        'each gateway is reserved and each guest recorded in the pool of its own hypervisor, and a cloud adds nothing'
    );
};

subtest 'pool_of: the pool of a guest is the pool of its hypervisor and the bins of _global' => sub {
    my %bins = ( vpnclients => { cidr => '10.8.0.128/25', via => 'vpn.test' } );
    is_deeply(
        Provisioner::IPPool::pool_of( FakeHV->new( pools => { br0 => { cidr => ['192.0.2.0/28'] }, virbr1 => { cidr => ['10.0.0.0/25'] } }, nics => [qw{br0 virbr1}] ), { bins => \%bins } ),
        { cidr => ['192.0.2.0/28'], first_nic => 'br0', nics => { br0 => { cidr => ['192.0.2.0/28'] }, virbr1 => { cidr => ['10.0.0.0/25'] } }, bins => \%bins },
        'the pool of each static adapter by bridge, the first one at the top as the guests bin, beside the other bins'
    );
    is_deeply( Provisioner::IPPool::pool_of( FakeHV->new( cloud => 1, pool => { cidr => ['192.0.2.0/28'] } ), { bins => \%bins } ), { bins => \%bins },         'and no guests bin on a hypervisor that gives its guests their addresses' );
    is_deeply( Provisioner::IPPool::pool_of( FakeHV->new(),                                                   undef ),              { bins => {}, nics => {} }, 'and nothing at all when nothing names a pool' );
};

subtest 'guest_pools: no two pools share an address, not even two hypervisors on one network' => sub {
    my $fleet = sub (%pools) {
        return FakeFleet->new( map { local ($_) = $_; $_ => FakeHV->new( pool => $pools{$_} ) } keys %pools );
    };

    my %one = ( cidr => ['192.0.2.0/28'] );
    is_deeply( { Provisioner::IPPool::guest_pools( $fleet->( hv1 => {%one}, hv2 => { cidr => ['192.0.2.16/28'] }, hv3 => {} ) ) }, { hv1 => { br0 => \%one }, hv2 => { br0 => { cidr => ['192.0.2.16/28'] } } }, 'two pools on one bridge name that do not overlap have one each, and a hypervisor with none is left out' );

    my $err = ( exception { Provisioner::IPPool::guest_pools( $fleet->( hv1 => {%one}, hv2 => {%one} ) ) } ) // q{};
    like( $err, qr{hv1[ ].*0/28.*hv2[ ].*0/28}, 'the same range on two hypervisors is refused, naming both and the range' );
    like( $err, qr/its[ ]own[ ]database/,       'and saying why: each would give out its addresses' );

    $err = ( exception { Provisioner::IPPool::guest_pools( $fleet->( hv1 => {%one}, hv2 => { cidr => ['192.0.2.8/29'] } ) ) } ) // q{};
    like( $err, qr/hv1 .* hv2|hv2 .* hv1/, 'and so is a range that overlaps another without being the same' );

    $err = ( exception { Provisioner::IPPool::guest_pools( $fleet->( hv1 => {%one}, hv2 => { addresses => ['192.0.2.9'] } ) ) } ) // q{};
    like( $err,                                                                                              qr/hv1 .* 192[.]0[.]2[.]0\/28/,               'and an address inside the pool of another hypervisor, naming the one block' );
    like( $err,                                                                                              qr/hv2 .* 192[.]0[.]2[.]9\/32/,               'and the other' );
    like( $err,                                                                                              qr/which[ ]overlap/,                          'and saying why' );
    like( exception { Provisioner::IPPool::guest_pools( $fleet->( hv1 => { cidr => ['192.0.2.0/33'] } ) ) }, qr/Invalid[ ]CIDR .* ip_pool_br0[ ]of[ ]hv1/, 'and so is a block that is not one, by its bridge and its hypervisor' );

    my $renamed = FakeFleet->new( hv1 => FakeHV->new( pools => { br0 => {%one} } ), hv2 => FakeHV->new( pools => { lan0 => {%one} } ) );
    like( exception { Provisioner::IPPool::guest_pools($renamed) }, qr/br0[ ]of[ ]hv1 .* lan0[ ]of[ ]hv2 .* overlap/, 'and so is one range under two names of a bridge' );

    my $two = FakeFleet->new( hv1 => FakeHV->new( pools => { br0 => {%one}, virbr1 => { cidr => ['192.0.2.8/29'] } } ) );
    like( exception { Provisioner::IPPool::guest_pools($two) }, qr/br0[ ]of[ ]hv1 .* virbr1[ ]of[ ]hv1/, 'and two bridges of one hypervisor whose pools overlap' );

    my $within = FakeFleet->new( hv1 => FakeHV->new( pools => { br0 => { %one, addresses => ['192.0.2.5'] } } ) );
    is( exception { Provisioner::IPPool::guest_pools($within) }, undef, 'while the addresses and the blocks of one bridge may overlap, because they are one pool' );
};
subtest 'seed: each bridge is swept, and each address recorded on the bridge of its pool' => sub {
    fresh_db();

    my $hv = FakeHV->new(
        pools    => { br0 => { cidr => ['192.0.2.32/27'] }, virbr1 => { cidr => ['10.0.0.0/28'] } },
        nics     => [qw{virbr1 br0}],
        gateways => { virbr1 => '10.0.0.1', br0 => '192.0.2.62' },
        names    => ['guest.test'],
        guests   => "guest.test\t10.0.0.5\nguest.test\t192.0.2.40\n",
        sweep    => q{},
    );
    my $mock = Test::MockModule->new('Trog::Hypervisors');
    $mock->redefine( load => sub { return FakeFleet->new( hv1 => $hv ) } );
    Provisioner::IPPool::seed();

    my @swept = map { m/neigh[ ]show[ ]dev[ ]([\w.-]+)/ ? $1 : () } @{ $hv->{asked} };
    is_deeply( [ sort @swept ], [qw{br0 virbr1}], 'the neighbours of each bridge are asked' );

    my $rows = local_db()->selectall_hashref( 'SELECT ip, domain, nic, main FROM ips', 'ip' );
    is_deeply(
        { map { $_ => [ @{ $rows->{$_} }{qw{domain nic main}} ] } keys %$rows },
        {
            '10.0.0.1'   => [ 'gateway:10.0.0.1',   'virbr1', 1 ],
            '192.0.2.62' => [ 'gateway:192.0.2.62', 'br0',    1 ],
            '10.0.0.5'   => [ 'guest.test',         'virbr1', 1 ],
            '192.0.2.40' => [ 'guest.test',         'br0',    0 ],
        },
        'each gateway and each address of the guest on the bridge of its pool, and the one on the first of static_nics is its address'
    ) or diag explain $rows;
    is_deeply( Provisioner::IPPool::assignments(), { 'guest.test' => '10.0.0.5' }, 'which is the one in ipmap' );
};

# A far side for FakeHV: a directory of programs that stand in for those of
# the hypervisor.  ping answers for $answers only.  ip lists nothing.  virsh
# reports $guest_ip for each domain, and only when it is asked for the daemon
# $daemon.  sudo refuses, as it does for an account that has no grant for the
# command.
sub far_side ( $answers, $daemon, $guest_ip ) {
    my $dir     = File::Temp::tempdir( CLEANUP => 1 );
    my %program = (
        ping  => qq{#!/bin/sh\nfor a in "\$@"; do [ "\$a" = "$answers" ] && exit 0; done\nexit 1\n},
        ip    => qq{#!/bin/sh\nexit 0\n},
        virsh => qq{#!/bin/sh\n[ "\$1" = -c ] && [ "\$2" = "$daemon" ] && [ "\$3" = domifaddr ] || exit 1\necho " vnet0      52:54:00:00:00:01    ipv4         $guest_ip/24"\n},
        sudo  => qq{#!/bin/sh\necho 'sudo: a password is required' >&2\nexit 1\n},
    );
    foreach my $name ( keys %program ) {
        File::Slurper::Temp::write_text( "$dir/$name", $program{$name} );
        chmod 0755, "$dir/$name" or die "chmod $dir/$name: $!";
    }
    return $dir;
}

subtest 'seed: what it asks the hypervisor, it asks as the login user, and virsh asks the daemon of the hypervisor' => sub {

    # The account of a session has no grant for any of this.  Its sudo would
    # ask for a password, and over ssh nobody can type one, so the seed hung.
    # And sudo virsh asks the system daemon, which does not know the guests of
    # a session.
    foreach my $daemon (qw{qemu:///session qemu:///system}) {
        fresh_db();
        my $domains = File::Temp::tempdir( CLEANUP => 1 );
        mkdir "$domains/conf.test" or die "mkdir: $!";
        File::Slurper::Temp::write_text( "$domains/conf.test/provision.conf", "ips = 192.0.2.44\n" );

        my $hv = FakeHV->new(
            pool       => { cidr => '192.0.2.32/27' },
            gateway    => '192.0.2.62',
            names      => [qw{arp.test conf.test}],
            local_uri  => $daemon,
            domain_dir => $domains,
            far_side   => far_side( '192.0.2.50', $daemon, '192.0.2.41' ),
        );
        my $mock = Test::MockModule->new('Trog::Hypervisors');
        $mock->redefine( load => sub { return FakeFleet->new( hv1 => $hv ) } );
        Provisioner::IPPool::seed();

        my $taken = Provisioner::IPPool::taken();
        is( $taken->{'192.0.2.50'}, 'insitu:unknown', "$daemon: the sweep finds what answers a ping" )                                or diag explain $hv->{asked};
        is( $taken->{'192.0.2.41'}, 'arp.test',       "$daemon: virsh asks the daemon of the hypervisor for the address of a guest" ) or diag explain $hv->{asked};
        is( $taken->{'192.0.2.44'}, 'conf.test',      "$daemon: and the provision.conf of a guest is read" )                          or diag explain $hv->{asked};
    }
};

subtest 'a seed that could not finish is retried, not remembered' => sub {
    fresh_db();

    # What went wrong in practice: one hypervisor answered, another could not be
    # reached, and the database was left holding a single reservation.  Asking
    # "are there any rows at all" then said it was seeded, so every guest on the
    # fleet stayed missing and no later run went looking again.
    my $db = local_db();
    reserve( '10.9.9.10', 'hv:somewhere' );

    my $done = $db->selectall_arrayref('SELECT source FROM seeded');
    is_deeply( $done, [], 'a row is not a finished seed' );

    # Only the marker says so, and it is written after the hypervisor has
    # answered everything.
    $db->do("INSERT INTO seeded (source) VALUES ('hv:somewhere')");
    is_deeply(
        $db->selectall_arrayref('SELECT source FROM seeded'),
        [ ['hv:somewhere'] ],
        'and once it has, that hypervisor is not swept again'
    );
};

subtest 'two runs at once cannot be given the same address' => sub {
    fresh_db();

    # The entire reason this is a database.  Forked rather than mocked, because
    # what is being tested is two processes contending for one file -- which is
    # exactly what a fan-out of provisions is, and what the [ips] section could
    # not survive.
    my $pool = { cidr => '10.9.40.0/27' };

    pipe( my $read, my $write ) or die "pipe: $!";

    my @kids;
    foreach my $n ( 1 .. 8 ) {
        my $pid = fork();
        die "fork: $!" unless defined $pid;

        if ( !$pid ) {
            close($read) or die "Could not close the reading end of the pipe: $!";

            # A handle inherited across a fork is the one thing SQLite will not
            # forgive, so each child opens its own.
            Trog::SQLite::forget();
            my $got = eval { Provisioner::IPPool::assign( "d$n.test", $pool ) } // "ERROR: $@";
            print {$write} "$got\n";
            close($write) or die "Could not close the writing end of the pipe: $!";

            POSIX::_exit(0);
        }

        push( @kids, $pid );
    }

    close($write) or die "Could not close the writing end of the pipe: $!";
    my @said = <$read>;
    close($read) or die "Could not close the reading end of the pipe: $!";
    waitpid( $_, 0 ) for @kids;

    chomp @said;
    is( scalar @said, 8, 'every one of them got an answer' );
    unlike( join( ',', @said ), qr/ERROR/, 'and none of them failed' ) or diag join( "\n", @said );

    my %seen;
    my @twice = grep { $seen{$_}++ } @said;
    is_deeply( \@twice, [], 'no address was handed out twice' ) or diag join( ',', sort @said );
};

subtest 'pool_ips leaves the network and broadcast addresses alone' => sub {

    # A guest handed .0 or .63 of a /26 looks provisioned right up until it
    # cannot talk to anything.
    my @ips = Provisioner::IPPool::pool_ips( { cidr => '192.0.2.0/26' } );
    is scalar @ips, 62,           'a /26 offers 62 hosts, not 64';
    is $ips[0],     '192.0.2.1',  'starting after the network address';
    is $ips[-1],    '192.0.2.62', 'and stopping before the broadcast';
    ok !( grep { $_ eq '192.0.2.0' } @ips ),  'the network address is not on offer';
    ok !( grep { $_ eq '192.0.2.63' } @ips ), 'nor is the broadcast';

    is_deeply [ Provisioner::IPPool::pool_ips( { cidr => '10.0.0.0/30' } ) ],
      [ '10.0.0.1', '10.0.0.2' ], 'a /30 offers its two hosts';

    # RFC 3021: a /31 is a point to point link and both addresses are usable.
    is_deeply [ Provisioner::IPPool::pool_ips( { cidr => '10.0.0.4/31' } ) ],
      [ '10.0.0.4', '10.0.0.5' ], 'a /31 keeps both';

    is_deeply [ Provisioner::IPPool::pool_ips( { cidr => '10.0.0.9/32' } ) ],
      ['10.0.0.9'], 'and a /32 is the one host it names';

    # An explicit address list is taken at its word; if you wrote it down, you
    # meant it.
    is_deeply [ Provisioner::IPPool::pool_ips( { addresses => '192.0.2.0 192.0.2.5' } ) ],
      [ '192.0.2.0', '192.0.2.5' ], 'addresses given by hand are not second-guessed';

    like( exception { Provisioner::IPPool::pool_ips( { cidr => '2001:db8::/126' } ) }, qr/not[ ]IPv4/, 'an IPv6 block is refused rather than counted as integers' );

    my @wide = Provisioner::IPPool::pool_ips( { cidr => '10.16.0.0/20' } );
    is_deeply [ @wide[ 0, 1, -1 ] ], [qw{10.16.0.1 10.16.0.2 10.16.15.254}], 'a block wider than a /24 carries across the octets';
    is( scalar @wide, 4094, 'and holds each of its hosts once' );
};

subtest 'address_to_int and int_to_address: an address and its integer' => sub {
    my %pairs = ( '0.0.0.0' => 0, '0.0.1.0' => 256, '10.8.0.129' => 168296577, '255.255.255.255' => 4294967295 );
    foreach my $address ( sort keys %pairs ) {
        is( Provisioner::IPPool::address_to_int($address),           $pairs{$address}, "$address is $pairs{$address}" );
        is( Provisioner::IPPool::int_to_address( $pairs{$address} ), $address,         "and $pairs{$address} is $address" );
    }

    foreach my $bad ( qw{256.0.0.1 10.8.0 localhost}, q{}, undef ) {
        my $shown = $bad // 'undef';
        like( exception { Provisioner::IPPool::address_to_int($bad) }, qr/is[ ]not[ ]an[ ]IPv4[ ]address\n\z/, "'$shown' is not an address, and no name is resolved" );
    }

    # pack N wraps a number outside the range, so 2**32 would be 0.0.0.0.
    foreach my $bad ( -1, 4294967296, 1.5, 'ten', undef ) {
        my $shown = $bad // 'undef';
        like( exception { Provisioner::IPPool::int_to_address($bad) }, qr/is[ ]not[ ]an[ ]IPv4[ ]address[ ]as[ ]an[ ]integer/, "$shown is refused" );
    }
};

# --- One database for each hypervisor ------------------------------------------
#
# Each hypervisor keeps its own ips.db, and only processes on it open it.  The
# far side is played by a Remote::call that runs the operation on a database
# of this directory for each hypervisor, and notes who was asked what.

# A fleet of %hvs, each a FakeHV by name, and a Remote::call that answers for
# the remote ones.  Returns the mocks, and the list of [hypervisor, operation]
# that went to the far side.
sub with_fleet (%hvs) {
    fresh_db();
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    my @asked;
    my $hypervisors = Test::MockModule->new('Trog::Hypervisors');
    $hypervisors->redefine( load => sub { return FakeFleet->new(%hvs) } );
    my $remote = Test::MockModule->new('Provisioner::IPPool::Remote');
    $remote->redefine(
        call => sub ( $hv, $path, $op, $args, %opts ) {
            push @asked, [ $hv->name, $op ];
            die "Could not ask " . $hv->name . " for the addresses that it keeps: $hv->{unreachable}" if $hv->{unreachable};
            return Provisioner::IPPool::DB::run( $dir . ( $path =~ s{/}{_}gr ), $op, $args, create => 1 );
        }
    );
    $hvs{$_}{name} = $_ for keys %hvs;
    return { mocks => [ $hypervisors, $remote ], asked => \@asked };
}

subtest 'assign runs where the database of the pool is: here for this machine, and there for a remote one' => sub {
    my $faked = with_fleet(
        hv1 => FakeHV->new( pool => { addresses => '192.0.2.10' } ),
        hv2 => FakeHV->new( pool => { addresses => '198.51.100.10' }, remote => 1, ip_db => '/bogus/hv2/ips.db' ),
    );
    my $fleet = Trog::Hypervisors->load('/bogus');

    is( Provisioner::IPPool::assign( 'a.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv1'), {} ) ), '192.0.2.10', 'an address of this machine' );
    is_deeply( $faked->{asked}, [], 'is chosen here' );
    is( Provisioner::IPPool::held_by('a.test.test'), '192.0.2.10', 'in the database of the configuration directory' );

    @{ $faked->{asked} } = ();
    is( Provisioner::IPPool::assign( 'b.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv2'), {} ) ), '198.51.100.10', 'and an address of the remote one' );
    is_deeply( $faked->{asked}, [ [qw{hv2 assign}] ], 'there, in one operation' );
    ok( !local_db()->selectrow_array(q{SELECT ip FROM ips WHERE domain = 'b.test.test'}), 'and not here' );
};

subtest 'a read of the fleet asks every database, and dies naming one that does not answer' => sub {
    my $faked = with_fleet(
        hv1 => FakeHV->new( pool => { addresses => '192.0.2.10' },    remote => 1, ip_db => '/bogus/hv1/ips.db' ),
        hv2 => FakeHV->new( pool => { addresses => '198.51.100.10' }, remote => 1, ip_db => '/bogus/hv2/ips.db' ),
    );
    my $fleet = Trog::Hypervisors->load('/bogus');
    Provisioner::IPPool::assign( 'a.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv1'), {} ) );
    Provisioner::IPPool::assign( 'b.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv2'), {} ) );

    is_deeply( Provisioner::IPPool::assignments(),                 { 'a.test.test' => '192.0.2.10', 'b.test.test' => '198.51.100.10' }, 'the addresses of both' );
    is_deeply( Provisioner::IPPool::main_addresses('b.test.test'), { guests        => '198.51.100.10' },                                'and of one domain, wherever it is' );

    $fleet->hypervisor('hv2')->{unreachable} = "no route\n";
    like( exception { Provisioner::IPPool::taken() },       qr/Could[ ]not[ ]ask[ ]hv2/, 'one that cannot be asked stops the read, and is named' );
    like( exception { Provisioner::IPPool::assignments() }, qr/Could[ ]not[ ]ask[ ]hv2/, 'rather than a fleet with a hole in it' );
    delete $fleet->hypervisor('hv2')->{unreachable};

    Provisioner::IPPool::on_hypervisor( 'hv2', 'reserve', { ip => '192.0.2.10', name => 'hv:elsewhere', nic => 'br0' } );
    like( exception { Provisioner::IPPool::taken() },                                                                   qr/disagree:[ ]hv1[ ]says.*hv2[ ]says[ ]hv:elsewhere/, 'and two that disagree about an address stop it too' );
    like( exception { Provisioner::IPPool::on_hypervisor( undef, 'reserve', { ip => '192.0.2.11', name => 'hv:x' } ) }, qr/More[ ]than[ ]one[ ]hypervisor/,                    'a write with no hypervisor to go to is refused' );
};

subtest 'a remote hypervisor with a pool keeps its database at its ip_db, and has to name one' => sub {
    my $faked = with_fleet(
        hv1 => FakeHV->new( pool   => { addresses => '192.0.2.10' }, remote => 1 ),
        hv2 => FakeHV->new( remote => 1 ),
    );
    like( exception { Provisioner::IPPool::taken() }, qr/\A\[hv1\][ ].*no[ ]ip_db/, 'one with a pool and no ip_db is refused, by name' );

    $faked = with_fleet( hv2 => FakeHV->new( remote => 1 ) );
    is_deeply( Provisioner::IPPool::databases()->{list}, [], 'and one without a pool keeps none' );
};

subtest 'seed makes the database at an ip_db that has none, and nothing else does' => sub {
    my $faked = with_fleet(
        hv1 => FakeHV->new(
            pool    => { cidr => ['192.0.2.0/28'] },
            gateway => '192.0.2.1',
            names   => ['one.test'],
            guests  => "one.test\t192.0.2.5\n",
            sweep   => q{},
            remote  => 1,
            ip_db   => '/bogus/hv1/ips.db',
        ),
    );

    # The far side of with_fleet makes any database that it is asked about.
    # This one does what bin/ippool --db does, and makes one only on --create.
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    $faked->{mocks}[1]->redefine( call => sub ( $hv, $path, $op, $args, %opts ) { return Provisioner::IPPool::DB::run( "$dir/ips.db", $op, $args, %opts ) } );

    like( exception { Provisioner::IPPool::taken() }, qr/There[ ]is[ ]no[ ]address[ ]database/, 'a read does not make the database' );
    ok( !-e "$dir/ips.db", 'and leaves none behind' );

    Provisioner::IPPool::ensure_seeded();
    ok( -e "$dir/ips.db", 'the seed makes it' );
    is_deeply( Provisioner::IPPool::taken(), { '192.0.2.1' => 'gateway:192.0.2.1', '192.0.2.5' => 'one.test' }, 'and fills it with what the hypervisor runs before anything asks it for an address' );
};

subtest 'migrate: each hypervisor takes the rows of its own networks out of the old database' => sub {

    # The old database, as one ips.db of the configuration directory had it.
    fresh_db();
    my $old = Provisioner::IPPool::db_path();
    Provisioner::IPPool::assign( 'a.test.test', { addresses => '192.0.2.10' } );
    Provisioner::IPPool::assign( 'b.test.test', { addresses => '198.51.100.10' } );
    Provisioner::IPPool::assign( 'a.test.test', { bins      => { vpnclients => { cidr => '10.8.0.128/29' } } }, 'vpnclients' );
    reserve( '192.0.2.1', 'gateway:192.0.2.1' );

    my $faked = with_fleet(
        hv1 => FakeHV->new( pool => { cidr => '192.0.2.0/24' },    remote => 1, ip_db => '/bogus/hv1/ips.db' ),
        hv2 => FakeHV->new( pool => { cidr => '198.51.100.0/24' }, remote => 1, ip_db => '/bogus/hv2/ips.db' ),
    );
    is_deeply( Provisioner::IPPool::migrate( 'hv1', $old, dryrun => 1 ), { added => 2, kept => 0, skipped => 2 }, 'a dry run counts the address and the reservation of its network' );
    is_deeply( Provisioner::IPPool::taken(),                             {},                                      'and writes nothing' );

    is_deeply( Provisioner::IPPool::migrate( 'hv1', $old ), { added => 2, kept => 0, skipped => 2 }, 'hv1 takes its own' );
    {
        # Once the bin names its server, the server is the record of its
        # addresses, and the rows of the bin stay behind.
        my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
        $cookbook->redefine( base_global => sub { return { ip_pool => { bins => { vpnclients => { cidr => '10.8.0.128/29', via => 'vpn.test.test' } } } } } );
        is_deeply( Provisioner::IPPool::migrate( 'hv2', $old, bins => ['vpnclients'], dryrun => 1 ), { added => 1, kept => 0, skipped => 3 }, 'a bin with via is never migrated, even when it is named' );
    }
    is_deeply( Provisioner::IPPool::migrate( 'hv2', $old, bins => ['vpnclients'] ), { added => 2, kept => 0, skipped => 2 }, 'and hv2 its own, and a bin without via that it is to keep' );
    is_deeply(
        Provisioner::IPPool::taken(),
        { '192.0.2.10' => 'a.test.test', '192.0.2.1' => 'gateway:192.0.2.1', '198.51.100.10' => 'b.test.test', '10.8.0.129' => 'a.test.test' },
        'so the fleet holds each row once'
    );
    like( exception { Provisioner::IPPool::migrate( 'hv1', '/bogus/ips.db' ) }, qr{Could[ ]not[ ]read[ ].*/bogus/ips[.]db}, 'and an old database that is not there is named' );
};

# --- Addresses that a hypervisor gave -------------------------------------------

subtest 'record_given_address: an address that a cloud gave is in assignments until it is released' => sub {
    my $faked = with_fleet( cloud1 => FakeHV->new( cloud => 1 ) );

    is( Provisioner::IPPool::record_given_address( 'ns.test.test', '203.0.113.5' ), 1, 'a fleet of only a cloud has somewhere to record it' );
    is_deeply( Provisioner::IPPool::assignments(), { 'ns.test.test' => '203.0.113.5' }, 'and it is the address of the guest, which ipmap names' );
    is( Provisioner::IPPool::held_by('ns.test.test'),                               '203.0.113.5', 'held_by agrees' );
    is( Provisioner::IPPool::record_given_address( 'ns.test.test', '203.0.113.5' ), 0,             'a second run with the same address writes nothing' );

    is( Provisioner::IPPool::record_given_address( 'ns.test.test', '203.0.113.9' ), 1, 'a new address from a rebuild is written' );
    is_deeply( Provisioner::IPPool::assignments(), { 'ns.test.test' => '203.0.113.9' },  'in place of the old one' );
    is_deeply( Provisioner::IPPool::taken(),       { '203.0.113.9'  => 'ns.test.test' }, 'and the old address is free again' );

    is_deeply( Provisioner::IPPool::release('ns.test.test'), { guests => '203.0.113.9' }, 'release gives it back, as bin/destroy calls it' );
    is_deeply( Provisioner::IPPool::assignments(),           {},                          'and it is gone' );

    like( exception { Provisioner::IPPool::record_given_address( 'ns.test.test', 'ns.test.test' ) }, qr/not[ ]an[ ]IPv4[ ]address/, 'a name is not an address' );
    is_deeply( $faked->{asked}, [], 'and the cloud, which keeps no database, was never asked' );
};

subtest 'record_given_address: the database of this machine, and nowhere without a cloud' => sub {
    my $faked = with_fleet(
        hv1    => FakeHV->new( pool  => { addresses => '192.0.2.10' } ),
        cloud1 => FakeHV->new( cloud => 1 ),
    );
    my $databases = Provisioner::IPPool::databases();
    is( scalar @{ $databases->{list} }, 1,                     'a hypervisor that is this machine shares its database with the cloud' );
    is( $databases->{given},            $databases->{list}[0], 'which keeps what the cloud gave' );

    $faked = with_fleet(
        hv2    => FakeHV->new( pool  => { addresses => '198.51.100.10' }, remote => 1, ip_db => '/bogus/hv2/ips.db' ),
        cloud1 => FakeHV->new( cloud => 1 ),
    );
    $databases = Provisioner::IPPool::databases();
    is_deeply( [ map { $_->{name} } @{ $databases->{list} } ], [qw{hv2 local}], 'a remote hypervisor keeps its own, and this machine keeps the one of the cloud' );
    is( $databases->{given}{path}, Provisioner::IPPool::db_path(), 'in the configuration directory' );
    is(
        Provisioner::IPPool::assign( 'lab.test.test', { bins => { lab => { cidr => '10.9.0.0/29' } } }, 'lab' ),
        '10.9.0.1',
        'and a bin of _global still goes to the only database of a pool, which is not the one of the cloud'
    );
    is( Provisioner::IPPool::on_hypervisor( 'hv2', 'held_by', { domain => 'lab.test.test', bin => 'lab' } ), '10.9.0.1', 'on hv2' );

    $faked = with_fleet( hv1 => FakeHV->new( pool => { addresses => '192.0.2.10' } ) );
    like( exception { Provisioner::IPPool::record_given_address( 'ns.test.test', '203.0.113.5' ) }, qr/No[ ]hypervisor.*gives[ ]its[ ]guests[ ]their[ ]addresses/, 'a fleet with no cloud has no address of a cloud to record' );
};

subtest 'record_given_address: refused where a read of the fleet would find two answers' => sub {
    my $faked = with_fleet(
        hv2    => FakeHV->new( pool  => { addresses => '198.51.100.10 198.51.100.11' }, remote => 1, ip_db => '/bogus/hv2/ips.db' ),
        cloud1 => FakeHV->new( cloud => 1 ),
    );
    my $fleet = Trog::Hypervisors->load('/bogus');
    Provisioner::IPPool::assign( 'moved.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv2'), {} ) );
    Provisioner::IPPool::on_hypervisor( 'hv2', 'reserve', { ip => '203.0.113.7', name => 'insitu:unknown' } );

    my $moved = exception { Provisioner::IPPool::record_given_address( 'moved.test.test', '203.0.113.5' ) };
    like( $moved,                                                                                    qr/moved[.]test[.]test[ ]the[ ]address[ ]198[.]51[.]100[.]10/, 'a guest that still holds an address of a pool elsewhere is refused' );
    like( $moved,                                                                                    qr{bin/ippool[ ]--hypervisor=hv2[ ]release},                   'with how to give it back' );
    like( exception { Provisioner::IPPool::record_given_address( 'new.test.test', '203.0.113.7' ) }, qr/hv2[ ]gives[ ]203[.]0[.]113[.]7[ ]to[ ]insitu:unknown/,     'and so is an address that another database holds' );
    is_deeply( Provisioner::IPPool::assignments(), { 'moved.test.test' => '198.51.100.10' }, 'neither wrote anything, so the fleet still reads as one' );

    Provisioner::IPPool::record_given_address( 'one.test.test', '203.0.113.5' );
    my $reused = exception { Provisioner::IPPool::record_given_address( 'two.test.test', '203.0.113.5' ) };
    like( $reused, qr/203[.]0[.]113[.]5[ ]is[ ]held[ ]by[ ]one[.]test[.]test/, 'and an address that the cloud gave another guest before' );
    like( $reused, qr{bin/destroy},                                            'with how to give it back if that guest is gone' );
    is( Provisioner::IPPool::held_by('two.test.test'), undef, 'is not taken from it' );
};

subtest 'record_given_address: a guest of this machine with an address of the pool keeps it' => sub {
    my $faked = with_fleet(
        hv1    => FakeHV->new( pool  => { addresses => '192.0.2.10' } ),
        cloud1 => FakeHV->new( cloud => 1 ),
    );
    my $fleet = Trog::Hypervisors->load('/bogus');
    Provisioner::IPPool::assign( 'moved.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv1'), {} ) );
    like( exception { Provisioner::IPPool::record_given_address( 'moved.test.test', '203.0.113.5' ) }, qr/192[.]0[.]2[.]10[ ]of[ ]the[ ]pool[ ]on[ ]br0/, 'in the one database that both share, it is refused too' );
    is( Provisioner::IPPool::held_by('moved.test.test'), '192.0.2.10', 'and the guest keeps the address of the pool' );
};

# --- A guest that moves to another hypervisor -------------------------------------

# Two remote libvirt hypervisors with a database each, a hypervisor that is
# this machine, and a cloud, with moved.test.test on none of them.
sub moving_fleet (%over) {
    my $faked = with_fleet(
        hv1    => FakeHV->new( pool => { addresses => '192.0.2.10' }, remote => 1, ip_db => '/bogus/hv1/ips.db' ),
        hv2    => FakeHV->new( pool => { addresses => '198.51.100.10' }, remote => 1, ip_db => '/bogus/hv2/ips.db' ),
        here   => FakeHV->new( pools => { br1 => { addresses => '10.9.9.10 10.9.9.11' } } ),
        cloud1 => FakeHV->new( cloud => 1 ),
        %over,
    );
    $faked->{fleet} = Trog::Hypervisors->load('/bogus');
    return $faked;
}

subtest 'release_elsewhere: a guest that moved from one libvirt hypervisor to another has one address' => sub {
    my $faked = moving_fleet();
    my $fleet = $faked->{fleet};
    my %pool  = ( hv1 => Provisioner::IPPool::pool_of( $fleet->hypervisor('hv1'), {} ), hv2 => Provisioner::IPPool::pool_of( $fleet->hypervisor('hv2'), {} ) );
    Provisioner::IPPool::assign( 'moved.test.test', $pool{hv1} );

    # What bin/new_config does when it places the guest on hv2.
    is_deeply(
        Provisioner::IPPool::release_elsewhere( 'moved.test.test', $fleet->hypervisor('hv2'), $pool{hv2} ),
        [ { database => 'hv1', nic => 'br0', address => '192.0.2.10' } ],
        'the address of hv1 is given back'
    );
    Provisioner::IPPool::assign( 'moved.test.test', $pool{hv2} );
    is_deeply( Provisioner::IPPool::assignments(),                   { 'moved.test.test' => '198.51.100.10' }, 'so the fleet reads as one' );
    is_deeply( Provisioner::IPPool::on_hypervisor( 'hv1', 'taken' ), {},                                       'and hv1 can give the address to another guest' );

    is_deeply( Provisioner::IPPool::release_elsewhere( 'moved.test.test', $fleet->hypervisor('hv2'), $pool{hv2} ), [], 'a second build on hv2 gives back nothing' );
};

subtest 'release_elsewhere: nothing goes while the old hypervisor still runs the guest, or on a dry run' => sub {
    my $faked = moving_fleet();
    my $fleet = $faked->{fleet};
    my %pool  = ( hv1 => Provisioner::IPPool::pool_of( $fleet->hypervisor('hv1'), {} ), hv2 => Provisioner::IPPool::pool_of( $fleet->hypervisor('hv2'), {} ) );
    Provisioner::IPPool::assign( 'moved.test.test', $pool{hv1} );

    is_deeply(
        Provisioner::IPPool::release_elsewhere( 'moved.test.test', $fleet->hypervisor('hv2'), $pool{hv2}, dryrun => 1 ),
        [ { database => 'hv1', nic => 'br0', address => '192.0.2.10' } ],
        'a dry run says what it would give back'
    );
    is( Provisioner::IPPool::held_by('moved.test.test'), '192.0.2.10', 'and gives back nothing' );

    $fleet->hypervisor('hv1')->{runs} = ['moved.test.test'];
    like(
        exception { Provisioner::IPPool::release_elsewhere( 'moved.test.test', $fleet->hypervisor('hv2'), $pool{hv2} ) },
        qr/hv1,[ ]which[ ]gave[ ]it[ ]192[.]0[.]2[.]10/,
        'a guest that hv1 still runs keeps its address there'
    );
    is( Provisioner::IPPool::held_by('moved.test.test'), '192.0.2.10', 'which is still taken' );

    $fleet->hypervisor('hv1')->{down} = "no route\n";
    like( exception { Provisioner::IPPool::release_elsewhere( 'moved.test.test', $fleet->hypervisor('hv2'), $pool{hv2} ) }, qr/no[ ]route/, 'and so does one whose hypervisor cannot be asked' );
};

subtest 'release_elsewhere: to a cloud, from a remote libvirt hypervisor and from this machine' => sub {
    my $faked = moving_fleet();
    my $fleet = $faked->{fleet};
    my $cloud = $fleet->hypervisor('cloud1');
    Provisioner::IPPool::assign( 'remote.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv1'),  {} ) );
    Provisioner::IPPool::assign( 'local.test.test',  Provisioner::IPPool::pool_of( $fleet->hypervisor('here'), {} ) );

    foreach my $case ( [qw{remote.test.test hv1 br0 192.0.2.10 203.0.113.5}], [qw{local.test.test here br1 10.9.9.10 203.0.113.6}] ) {
        my ( $domain, $database, $nic, $old, $new ) = @$case;
        is_deeply( Provisioner::IPPool::release_elsewhere( $domain, $cloud, Provisioner::IPPool::pool_of( $cloud, {} ) ), [ { database => $database, nic => $nic, address => $old } ], "the address of the pool of $domain in the database of $database is given back" );
        is( Provisioner::IPPool::record_given_address( $domain, $new ), 1, 'and the address of the cloud is recorded' );
    }
    is_deeply( Provisioner::IPPool::assignments(), { 'remote.test.test' => '203.0.113.5', 'local.test.test' => '203.0.113.6' }, 'so the fleet reads as one' );

    is_deeply( Provisioner::IPPool::release_elsewhere( 'local.test.test', $cloud, {} ), [], 'and a second build on a cloud gives back nothing, because the address of a cloud is its own' );
};

subtest 'release_elsewhere: from a cloud, to a remote libvirt hypervisor and to this machine' => sub {
    my $faked = moving_fleet();
    my $fleet = $faked->{fleet};
    Provisioner::IPPool::record_given_address( 'remote.test.test', '203.0.113.5' );
    Provisioner::IPPool::record_given_address( 'local.test.test',  '203.0.113.6' );

    foreach my $case ( [qw{remote.test.test hv2 203.0.113.5 198.51.100.10}], [qw{local.test.test here 203.0.113.6 10.9.9.10}] ) {
        my ( $domain, $name, $old, $new ) = @$case;
        my $pool = Provisioner::IPPool::pool_of( $fleet->hypervisor($name), {} );
        is_deeply( Provisioner::IPPool::release_elsewhere( $domain, $fleet->hypervisor($name), $pool ), [ { database => 'here', nic => q{}, address => $old } ], "the address that the cloud gave $domain is given back when it goes to $name" );
        is( Provisioner::IPPool::assign( $domain, $pool ), $new, 'and it gets an address of the pool there' );
    }
    is_deeply( Provisioner::IPPool::assignments(), { 'remote.test.test' => '198.51.100.10', 'local.test.test' => '10.9.9.10' }, 'so the fleet reads as one' );

    # A row with no bridge from before the database recorded bridges, in the
    # pool of this machine, is the address of the guest there.
    local_op( 'record', ip => '10.9.9.11', domain => 'old.test.test' );
    my $here = $fleet->hypervisor('here');
    is_deeply( Provisioner::IPPool::release_elsewhere( 'old.test.test', $here, Provisioner::IPPool::pool_of( $here, {} ) ), [], 'an old address of the pool, with no bridge, is not taken for one that a cloud gave' );
    is( Provisioner::IPPool::held_by('old.test.test'), '10.9.9.11', 'and stays' );
};

subtest 'release_elsewhere: the addresses of the other bins stay, and without a fleet nothing is asked' => sub {
    my $faked = moving_fleet();
    my $fleet = $faked->{fleet};
    Provisioner::IPPool::assign( 'moved.test.test', Provisioner::IPPool::pool_of( $fleet->hypervisor('hv1'), {} ) );
    Provisioner::IPPool::on_hypervisor( 'hv1', 'assign', { domain => 'moved.test.test', bin => 'lab', nic => q{}, main => 1, guest => 0, candidates => ['10.7.0.1'] } );

    my $hv2 = $fleet->hypervisor('hv2');
    is( scalar @{ Provisioner::IPPool::release_elsewhere( 'moved.test.test', $hv2, Provisioner::IPPool::pool_of( $hv2, {} ) ) }, 1,          'only the address of the guests bin is given back' );
    is( Provisioner::IPPool::held_by( 'moved.test.test', 'lab' ),                                                                '10.7.0.1', 'and the address of another bin stays, because it belongs to no hypervisor' );

    fresh_db();
    my $none = Test::MockModule->new('Trog::Hypervisors');
    $none->redefine( load => sub { return bless {}, 'NoFleet' } );
    Provisioner::IPPool::assign( 'alone.test.test', { addresses => '10.9.9.10' } );
    is_deeply( Provisioner::IPPool::release_elsewhere( 'alone.test.test', $hv2, {} ), [], 'without a fleet, a guest has nowhere else to be' );
    is( Provisioner::IPPool::held_by('alone.test.test'), '10.9.9.10', 'and keeps its address' );
};

subtest 'address_change: a move, and a guest that its hypervisor gives a new address, change it' => sub {
    my $faked = moving_fleet();
    my $fleet = $faked->{fleet};
    my $hv1   = $fleet->hypervisor('hv1');
    my $hv2   = $fleet->hypervisor('hv2');
    my $cloud = $fleet->hypervisor('cloud1');
    my %pool  = ( hv1 => Provisioner::IPPool::pool_of( $hv1, {} ), hv2 => Provisioner::IPPool::pool_of( $hv2, {} ) );
    Provisioner::IPPool::assign( 'moved.test.test', $pool{hv1} );

    my $change = Provisioner::IPPool::address_change( 'moved.test.test', $hv2, $pool{hv2} );
    is( $change->{from}, '192.0.2.10', 'a move from hv1 to hv2 changes the address that the guest has' );
    like( $change->{why}, qr/moves[ ]to[ ].*hv2.*address[ ]database[ ]of[ ]hv1/, 'and says why' );
    is( Provisioner::IPPool::held_by('moved.test.test'), '192.0.2.10', 'and it gives back nothing' );
    ok( Provisioner::IPPool::address_change( 'moved.test.test', $cloud, {} ), 'so does a move to a cloud' );

    $hv1->{runs} = ['moved.test.test'];
    is( Provisioner::IPPool::address_change( 'moved.test.test', $hv1, $pool{hv1} ), undef, 'a rebuild in place keeps the row, and so the address' );

    Provisioner::IPPool::on_hypervisor( 'hv1', 'release', { domain => 'moved.test.test' } );
    like( Provisioner::IPPool::address_change( 'moved.test.test', $hv1, $pool{hv1} )->{why}, qr/no[ ]address.*first[ ]free/, 'a guest that runs on a pool with no row gets the first free address' );
    $hv1->{runs} = [];
    is( Provisioner::IPPool::address_change( 'moved.test.test', $hv1, $pool{hv1} ), undef, 'and a new guest has no address to change' );

    Provisioner::IPPool::record_given_address( 'cloudy.test.test', '203.0.113.5' );
    $change = Provisioner::IPPool::address_change( 'cloudy.test.test', $cloud, {} );
    is( $change->{from}, '203.0.113.5', 'a cloud that does not have the guest any more makes it again with a new address' );
    $cloud->{runs} = ['cloudy.test.test'];
    is( Provisioner::IPPool::address_change( 'cloudy.test.test', $cloud, {} ), undef, 'and a cloud that has it rebuilds the server that it has' );
    is( Provisioner::IPPool::address_change( 'new.test.test',    $cloud, {} ), undef, 'and a new guest of a cloud has no address to change' );
};

{

    package NoFleet;
    sub configured ($) { return 0 }
}

done_testing;

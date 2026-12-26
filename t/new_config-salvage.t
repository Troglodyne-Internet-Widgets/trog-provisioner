#!/usr/bin/env perl

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/new_config-salvage.t - refresh_salvage: a failed refresh that changed nothing, and one that did; where the salvage reads, and what it leaves on a remote mount

=cut

use FindBin;
use FindBin::libs;

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

use Test::More;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};
use IPC::Run3();

require_ok("$FindBin::Bin/../bin/new_config") or die "could not require SUT: $@";
require Trog::Guest;

# One fake guest: run_sudo says whether the command failed, and capture answers
# the mtime probe with whatever this test wants the tree to look like at that
# moment.  It keeps what it was constructed with, because refresh_salvage names
# the host in every message it prints and asks the guest which host that is.
sub guest_that {
    my (%behavior) = @_;

    my @probes = @{ $behavior{mtimes} };
    my $mock   = Test::MockModule->new('Trog::Guest');
    $mock->redefine( new      => sub { my ( $class, %opts ) = @_; return bless {%opts}, $class } );
    $mock->redefine( run_sudo => sub { $behavior{exit} } );
    $mock->redefine(
        capture_cmd => sub {
            my $now = shift @probes // $probes[-1];
            return join q{}, map { "$_\t$now->{$_}\n" } sort keys %$now;
        }
    );

    return $mock;
}

sub refresh {
    my ( $commands, $watched ) = @_;
    return Trog::Provisioner::Config::Generator::refresh_salvage(
        address    => '192.0.2.9',
        admin_user => 'admin',
        cfg_dir    => '/nonexistent',
        module     => 'mariadb',
        commands   => $commands,
        watched    => $watched,
    );
}

# Both halves of a salvage want the guest -- refresh_salvage once a module, the
# fetch once for each thing that module salvages -- and each of those used to be
# its own ssh handshake against a machine that is about to be thrown away.
subtest 'one connection per guest, however many times a run asks for one' => sub {
    my ( @built, @asked );
    my $mock = Test::MockModule->new('Trog::Guest');
    $mock->redefine(
        new => sub {
            my ( $class, %opts ) = @_;
            my $guest = bless {%opts}, $class;
            push @built, $guest;
            return $guest;
        }
    );
    $mock->redefine( run_sudo => sub { my ($guest) = @_; push @asked, $guest; return 0 } );

    my sub refresh_on ($address) {
        return Trog::Provisioner::Config::Generator::refresh_salvage(
            address    => $address,
            admin_user => 'admin',
            cfg_dir    => '/nonexistent',
            module     => 'mariadb',
            commands   => ['dump-it'],
            watched    => [],
        );
    }

    refresh_on('10.0.0.1/24');
    refresh_on('10.0.0.1/24');

    is( scalar @built, 1, 'asking twice opens one connection' );
    my ( $second, $first ) = @asked[ 1, 0 ];
    is( $second,           $first,     'and the second ask goes to the one already open' );
    is( $built[0]->{host}, '10.0.0.1', 'the address it connects to is not the cidr it was given' );

    # A run configures several domains, and each of them is a different guest.
    refresh_on('10.0.0.2/24');
    is( scalar @built, 2, 'a different guest is a different connection' );
    my ( $third, $opened ) = @asked[ 2, 0 ];
    isnt( $third, $opened, 'rather than the last one answered for it' );
};

subtest 'a refresh that worked says nothing' => sub {
    my $guard = guest_that( exit => 0, mtimes => [ { '/var/backups/db' => '100' }, { '/var/backups/db' => '200' } ] );

    my @said;
    local $SIG{__WARN__} = sub { push @said, @_ };
    is( refresh( ['dump-it'], ['/var/backups/db'] ), 1, 'it ran' );
    is_deeply( \@said, [], 'and warned about nothing' );
};

subtest 'a refresh that failed having touched nothing is a warning' => sub {
    my $guard = guest_that( exit => 1, mtimes => [ { '/var/backups/db' => '100' }, { '/var/backups/db' => '100' } ] );

    # Last night's dump is still exactly last night's dump.  Worth having, and
    # worth saying it is old.
    my @said;
    local $SIG{__WARN__} = sub { push @said, @_ };
    my $err = exception { refresh( ['dump-it'], ['/var/backups/db'] ) };
    is( $err, undef, 'it does not die' );
    like( join( q{}, @said ), qr/as[ ]old[ ]as[ ]the[ ]last[ ]time/, 'and says what came down is stale' );
};

subtest 'a refresh that failed having changed something dies before anything is fetched' => sub {
    my $guard = guest_that( exit => 1, mtimes => [ { '/var/backups/db' => '100' }, { '/var/backups/db' => '250' } ] );

    # This is the case the whole probe is for: a mysqldump killed midway leaves
    # a partial file, not a stale one, and fetching it would carry a corrupt
    # copy home and call it the state of the guest.
    my $err = exception { refresh( ['dump-it'], ['/var/backups/db'] ) };
    like( $err, qr/after[ ]changing[ ]what[ ]it[ ]was[ ]refreshing/, 'it dies' );
    like( $err, qr{/var/backups/db},                                 'naming what it touched' );
};

subtest 'each command is judged against what the one before it left' => sub {

    # The first command succeeds and moves the mtime, which is its job.  The
    # second fails without touching anything.  Comparing the second against the
    # state before the first would blame it for the first's work.
    my @probes = ( { '/var/backups/db' => '100' }, { '/var/backups/db' => '200' }, { '/var/backups/db' => '200' } );
    my @exits  = ( 0, 1 );

    my $mock = Test::MockModule->new('Trog::Guest');
    $mock->redefine( new      => sub { my ( $class, %opts ) = @_; return bless {%opts}, $class } );
    $mock->redefine( run_sudo => sub { shift @exits } );
    $mock->redefine(
        capture_cmd => sub {
            my $now = shift @probes;
            return join q{}, map { "$_\t$now->{$_}\n" } sort keys %$now;
        }
    );

    my @said;
    local $SIG{__WARN__} = sub { push @said, @_ };
    my $err = exception { refresh( [ 'snapshot', 'dump-it' ], ['/var/backups/db'] ) };
    is( $err, undef, 'the second failure is not blamed for the first success' );
    like( join( q{}, @said ), qr/as[ ]old[ ]as[ ]the[ ]last[ ]time/, 'and is reported as a stale refresh' );
};

subtest 'a recipe that watches nothing is not probed at all' => sub {
    my $asked = 0;
    my $mock  = Test::MockModule->new('Trog::Guest');
    $mock->redefine( new         => sub { my ( $class, %opts ) = @_; return bless {%opts}, $class } );
    $mock->redefine( run_sudo    => sub { 0 } );
    $mock->redefine( capture_cmd => sub { $asked++; return q{} } );

    is( refresh( ['dump-it'], [] ), 1, 'it still runs the command' );
    is( $asked,                     0, 'and asks the guest for no mtimes' );
};

# A guest that moves from one install_dir to another keeps its state under
# the old one until the rebuild, so the salvage has to read there.
subtest 'the salvage reads under --salvage-from, and under install_dir without it' => sub {
    my $generator = Test::MockModule->new( 'Trog::Provisioner::Config::Generator', no_auto => 1 );
    my @read_from;
    $generator->redefine( expand_dependent_domains => sub ($domain) { return $domain } );
    $generator->redefine( handle_domain            => sub ($domain) { push @read_from, Trog::Provisioner::Config::Generator::salvage_dir( { install_dir => '/bogus/new' } ); return 0 } );

    is( Trog::Provisioner::Config::Generator::main(qw{--salvage-from /bogus/old move.test.test}), 0, 'a run with --salvage-from' );
    is( Trog::Provisioner::Config::Generator::main('stay.test.test'),                             0, 'and the next run, without it' );
    is_deeply( \@read_from, [qw{/bogus/old /bogus/new}], 'read under the directory that it names, and then under install_dir, because main forgets it' );

    my $said = q{};
    IPC::Run3::run3( [ $^X, "$FindBin::Bin/../bin/new_config", qw{--salvage-from bogus/relative move.test.test} ], \undef, \$said, \$said );
    is( $? >> 8, 2, 'a relative path is refused, before anything runs' );
    like( $said, qr{absolute[ ]path,[ ]not[ ]bogus/relative}, 'and the refusal says why' );
};

# The home of an admin who runs the domain is the directory of the domain, so
# it moves with install_dir, and a home under /home does not.
subtest 'the home of the admin is read under --salvage-from when it is under install_dir' => sub {
    my $generator = Test::MockModule->new( 'Trog::Provisioner::Config::Generator', no_auto => 1 );
    my @homes;
    my %runs_it = ( install_dir => '/bogus/new', admin_home => '/bogus/new/move.test.test' );
    my %other   = ( install_dir => '/bogus/new', admin_home => '/home/bogusadmin' );
    $generator->redefine( expand_dependent_domains => sub ($domain) { return $domain } );
    $generator->redefine(
        handle_domain => sub ($domain) {
            push @homes, map { scalar Trog::Provisioner::Config::Generator::salvage_home($_) } \%runs_it, \%other, { install_dir => '/bogus/new' };
            return 0;
        }
    );

    is( Trog::Provisioner::Config::Generator::main(qw{--salvage-from /bogus/old move.test.test}), 0, 'a run with --salvage-from' );
    is( Trog::Provisioner::Config::Generator::main('move.test.test'),                             0, 'and the next run, without it' );
    is_deeply(
        \@homes,
        [ '/bogus/old/move.test.test', '/home/bogusadmin', undef, '/bogus/new/move.test.test', '/home/bogusadmin', undef ],
        'a home under install_dir moves to the directory it names, a home under /home stays, and no home is undef'
    );
};

# A runner keeps the configuration of the fleet in a share of the hypervisor,
# inside its domain directory, and a backup host keeps that, not the salvage.
subtest 'the salvage leaves alone what is on a remote mount' => sub {
    my @mounts = ( '/bogus/d/etc/fleet', '/bogus/data/' );
    my $around = sub ($remote) { [ Trog::Provisioner::Config::Generator::salvage_around_mounts( $remote, @mounts ) ] };

    is_deeply( $around->('/bogus/d/etc/fleet/'),                                             ['/bogus/d/etc/fleet'],   'a path that is the mount point is skipped' );
    is_deeply( $around->('/bogus/d/etc/fleet/sub'),                                          ['/bogus/d/etc/fleet'],   'and so is one under it' );
    is_deeply( $around->('/bogus/data'),                                                     ['/bogus/data'],          'whichever of the two has a trailing slash' );
    is_deeply( $around->('/bogus/d/'),                                                       [ undef, '/etc/fleet/' ], 'a path above a mount point is fetched, without the mount point, from where its fetch starts' );
    is_deeply( $around->('/bogus/d/etc'),                                                    [ undef, '/fleet/' ],     'which moves as the path does' );
    is_deeply( $around->('/bogus/d/etc/fleetwood/'),                                         [undef],                  'a path that only starts with the same letters is fetched whole' );
    is_deeply( $around->('/bogus/elsewhere'),                                                [undef],                  'as is one nowhere near a mount point' );
    is_deeply( [ Trog::Provisioner::Config::Generator::salvage_around_mounts('/bogus/d/') ], [undef],                  'and every path, on a guest with no remote mount' );
};

done_testing();

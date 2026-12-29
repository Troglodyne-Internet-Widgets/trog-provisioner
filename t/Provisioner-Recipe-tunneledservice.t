#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-tunneledservice.t - each tunnel leads to a socket that another guest offers, with a key that the guest issues

=cut

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use Test::Fatal      qw{exception};
use Test::MockModule();

use FindBin::libs;

use_ok('Provisioner::Recipe::tunneledservice') or BAIL_OUT('Provisioner::Recipe::tunneledservice does not load');

my $recipe = 'Provisioner::Recipe::tunneledservice'->new( output_dir => '/bogus', libdir => '.', target_packager => 'deb' );

my %tunnels = ( appdb => { host => 'db.test.test', service => 'mysql' } );
my $conf    = {
    'db.test.test'  => { tunneledservicehost => { services => { mysql => { socket => '/run/mysqld/mysqld.sock' } } } },
    'web.test.test' => { tunneledservice     => { tunnels  => \%tunnels } },
};

my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
$cookbook->redefine( configuration => sub { return $conf } );

subtest 'grants' => sub {
    is_deeply(
        [ $recipe->grants( 'web.test.test', tunnels => \%tunnels ) ],
        [ { recipe => 'tunneledservicehost', guest => 'db.test.test', client => 'web.test.test', tunnel => 'appdb', service => 'mysql' } ],
        'the guest that offers the socket issues the key of each tunnel'
    );
    is_deeply( [ $recipe->grants('web.test.test') ], [], 'and a domain with no tunnel holds nothing' );
};

subtest 'grant_terms' => sub {
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( reachable_address => sub ($domain) { return { 'web.test.test' => '192.0.2.7' }->{$domain} // die "$domain has no address\n" } );

    is_deeply( { $recipe->grant_terms( { client => 'web.test.test', guest => 'db.test.test' } ) }, { address => '192.0.2.7' }, 'the key accepts the address that the client connects from' );
    like( exception { $recipe->grant_terms( { client => 'lost.test.test', guest => 'db.test.test' } ) }, qr/has[ ]no[ ]address/, 'and a client with no address stops the build' );
};

subtest 'revocations' => sub {
    my @revoked = $recipe->revocations('web.test.test');
    is( scalar @revoked,      1,                                                                'the destruction of a guest takes back the key of each tunnel' );
    is( $revoked[0]{guest},   'db.test.test',                                                   'on the guest that offers the socket' );
    is( $revoked[0]{command}, '/usr/local/sbin/tunneledservicehost revoke web.test.test appdb', 'with the command that takes it back' );
};

subtest 'relies_on' => sub {
    my @reliances = $recipe->reliances( 'web.test.test', $conf, tunnels => \%tunnels );
    is_deeply( [ map { $_->{guest} } @reliances ], ['db.test.test'], 'a tunnel relies on the guest that offers its socket' );
    is( $reliances[0]{setting}, 'tunneledservice.tunnels.appdb.host', 'through the host of the tunnel, whose schema says that it keeps the address' ) or diag explain \@reliances;
};

subtest 'required_recipes' => sub {
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( reachable_address => sub ($domain) { return { 'db.test.test' => '192.0.2.8' }->{$domain} // die "$domain has no address\n" } );

    my %required = $recipe->required_recipes( tunnels => { %tunnels, other => { host => 'nowhere.test.test', service => 'redis' } } );
    is_deeply( { $required{ufw}->() },          { egress => { '192.0.2.8' => { 22 => 1 }, 'nowhere.test.test' => { 22 => 1 } } }, 'ufw lets the guest out to port 22 of each host, by its address, or by its name when the pool has none' );
    is_deeply( { $recipe->required_recipes() }, {},                                                                               'and a domain with no tunnel asks for nothing' );
};

subtest 'enrich' => sub {
    my %base = ( domain => 'web.test.test', user => 'someservice', tunnels => \%tunnels, ipmap => { 'db.test.test' => '192.0.2.8' } );

    my %opts = $recipe->enrich(%base);
    is_deeply(
        $opts{tunnel_list},
        [
            {
                name     => 'appdb',
                instance => 'appdb.web.test.test',
                address  => '192.0.2.8',
                account  => Provisioner::Recipe::tunneledservicehost::account_of('web.test.test'),
                remote   => '/run/mysqld/mysqld.sock',
                socket   => 'mysqld.sock',
                group    => 'someservice',
            }
        ],
        'a tunnel connects to the address of its host, as the account of this domain there, and gives its socket to the user of the domain'
    );

    %opts = $recipe->enrich( %base, tunnels => { appdb => { %{ $tunnels{appdb} }, group => 'dbclients' } } );
    is( $opts{tunnel_list}[0]{group}, 'dbclients', 'and to the group that it names, when it names one' );

    like( exception { $recipe->enrich( %base, ipmap   => {} ) },                                                           qr/has[ ]no[ ]address/,                                'a host with no address stops the build' );
    like( exception { $recipe->enrich( %base, tunnels => { appdb => { host => 'web.test.test', service => 'mysql' } } ) }, qr/leads[ ]to[ ]web[.]test[.]test[ ]itself|runs[ ]no/, 'and so does a tunnel to this guest' );
    like( exception { $recipe->enrich( %base, tunnels => { appdb => { %{ $tunnels{appdb} }, service => 'redis' } } ) },    qr/offers[ ]no[ ]service[ ]redis/,                     'and one to a service that the host does not offer' );
    like( exception { $recipe->enrich( %base, user    => 'Some.Service' ) },                                               qr/not[ ]an[ ]account[ ]name/,                         'and a default group that is not an account name' );

    is_deeply( { $recipe->enrich( domain => 'web.test.test', user => 'someservice' ) }->{tunnel_list}, [], 'a domain with no tunnel has none' );
};

had_no_warnings();
done_testing();

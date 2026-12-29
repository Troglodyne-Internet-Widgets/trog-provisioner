#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-tunneledservicehost.t - a guest offers its sockets to the account of each client, and issues and revokes its key

=cut

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use Test::Fatal      qw{exception};
use Test::MockModule();

use FindBin::libs;

use Trog::Patterns();

use_ok('Provisioner::Recipe::tunneledservicehost') or BAIL_OUT('Provisioner::Recipe::tunneledservicehost does not load');

my $recipe = 'Provisioner::Recipe::tunneledservicehost'->new( output_dir => '/bogus', libdir => '.', target_packager => 'deb' );

my $conf = {
    'db.test.test'    => { tunneledservicehost => { services => { mysql => { socket => '/run/mysqld/mysqld.sock', group => 'mysql' } } } },
    'plain.test.test' => { nginx               => {} },
    'web.test.test'   => {},
};

subtest 'account_of' => sub {
    my $account = Provisioner::Recipe::tunneledservicehost::account_of('web.test.test');
    like( $account, qr/\A tsvc- [[:xdigit:]]{11} \z/, 'the account of a client is tsvc- and eleven hex digits' );
    is( Provisioner::Recipe::tunneledservicehost::account_of('web.test.test'), $account, 'and the same for the same client' );
    isnt( Provisioner::Recipe::tunneledservicehost::account_of('api.test.test'), $account, 'and another for another client' );

    my $long = join( '.', ( 'a' x 63 ) x 3 ) . '.test';
    like( Provisioner::Recipe::tunneledservicehost::account_of($long), $Trog::Patterns::ACCOUNT_NAME, 'and an account name for a domain of any length' );
};

subtest 'socket_of' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration => sub { return $conf } );

    is( $recipe->socket_of( 'db.test.test', 'mysql' ), '/run/mysqld/mysqld.sock', 'the socket of a service is the one that its guest offers' );
    like( exception { $recipe->socket_of( 'db.test.test',    'redis' ) }, qr/offers[ ]no[ ]service[ ]redis.*It[ ]offers:[ ]mysql/, 'and a service that it does not offer stops the build, and names what it offers' );
    like( exception { $recipe->socket_of( 'plain.test.test', 'mysql' ) }, qr/runs[ ]no[ ]tunneledservicehost/,                     'and so does a guest that offers nothing' );
    like( exception { $recipe->socket_of( 'far.test.test',   'mysql' ) }, qr/not[ ]a[ ]guest[ ]of[ ]this[ ]installation/,          'and a host outside the installation' );
};

subtest 'issue_grant' => sub {
    my $grant = { recipe => 'tunneledservicehost', guest => 'db.test.test', client => 'web.test.test', tunnel => 'appdb', service => 'mysql' };
    my %files = $recipe->issue_grant( $grant, address => '192.0.2.7' );

    my $dir = '/etc/tunneledservice/appdb.web.test.test';
    is_deeply( [ sort keys %files ], [ "$dir/host.b64", "$dir/key.b64" ], 'the client gets the key of its tunnel and the host key of the guest, in the directory of the tunnel' );
    is( $files{"$dir/key.b64"}{issue}{guest}, 'db.test.test', 'and the guest that offers the socket issues them' );
    is(
        $files{"$dir/key.b64"}{issue}{command},
        '/usr/local/sbin/tunneledservicehost grant db.test.test mysql web.test.test appdb 192.0.2.7',
        'the key comes from the script of the guest, for the service, the client, the tunnel and the address that it connects from'
    );
    is( $files{"$dir/key.b64"}{mode},            '0600',                                         'and only root can read it' );
    is( $files{"$dir/host.b64"}{issue}{command}, 'base64 -w0 /etc/ssh/ssh_host_ed25519_key.pub', 'the host key is the one that sshd of the guest serves' );
};

subtest 'revoke_grant' => sub {
    my %revocation = $recipe->revoke_grant( { client => 'web.test.test', tunnel => 'appdb' } );
    is( $revocation{command}, '/usr/local/sbin/tunneledservicehost revoke web.test.test appdb', 'bin/destroy takes back the key of the tunnel' );
    like( $revocation{stays}, qr/revoke[ ]web[.]test[.]test[ ]appdb[ ]there\z/, 'and says how to do it by hand when the guest is down' );
};

subtest 'args' => sub {
    my %opts = $recipe->validate( domain => 'db.test.test', services => { mysql => { socket => '/run/mysqld/mysqld.sock' } } );
    is( $opts{services}{mysql}{socket}, '/run/mysqld/mysqld.sock', 'a service names its socket' );

    ok( exception { $recipe->validate( domain => 'db.test.test', services => { mysql    => { socket => 'mysqld.sock' } } ) },                           'and a socket that is not an absolute path stops the build' );
    ok( exception { $recipe->validate( domain => 'db.test.test', services => { 'My SQL' => { socket => '/run/mysqld/mysqld.sock' } } ) },               'and so does a name with a space' );
    ok( exception { $recipe->validate( domain => 'db.test.test', services => { mysql    => { socket => '/run/mysqld/mysqld.sock', port => 3306 } } ) }, 'and a field that the recipe does not take' );
};

had_no_warnings();
done_testing();

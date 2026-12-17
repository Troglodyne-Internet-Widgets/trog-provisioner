#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/health.t - bin/health: what each guest says about its last build, and whether it may need another

=cut

use Test::More;
use Capture::Tiny    qw{capture};
use Test::MockModule qw{strict};

use FindBin;
use FindBin::libs;

# Never the configuration of the installation.
## no critic (CompileTime) -- setting it at compile time is the point
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns

use Cpanel::JSON::XS();
use File::Path qw{make_path};
use File::Slurper::Temp();

my $script = "$FindBin::Bin/../bin/health";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

my $dir = $ENV{TROG_PROVISIONER_CONFIG};
make_path("$dir/recipes.d");
File::Slurper::Temp::write_text( "$dir/recipes.yaml", <<'YAML' );
_base:
    _global:
        admin_user: admin
        distro: ubuntu
_shared:
    web.test.test:
        - tenant.test.test
web.test.test:
    nginx:
tenant.test.test:
    nginx:
legacy.test.test:
    nginx:
lost.test.test:
    nginx:
YAML
File::Slurper::Temp::write_text( "$dir/recipes.d/legacy.test.test.yaml", "legacy.test.test:\n    nginx:\n" );
utime( 1_700_000_500, 1_700_000_500, "$dir/recipes.d/legacy.test.test.yaml" ) or die "Could not set the mtime: $!";

# A key for each machine but lost.test.test, which pins nothing.
my $PINS = "web.test.test ssh-ed25519 AAAAbogus\nlegacy.test.test ssh-ed25519 AAAAbogus\n";
File::Slurper::Temp::write_text( "$dir/known_hosts", $PINS );

my $SHA   = 'a' x 40;
my $BUILT = 1_765_000_000;

# The record of a build of $domain from $SHA, with the digest of the
# configuration as it is now, unless $digest says otherwise.
sub record_of ( $domain, %over ) {
    my $record = {
        version       => 1,
        domain        => $domain,
        generated     => '2025-12-06T05:46:40Z',
        commit        => $SHA,
        branch        => 'master',
        dirty         => Cpanel::JSON::XS::false,
        configuration => Provisioner::Cookbook->configuration_digest($domain),
        recipes       => [qw{ubuntu vm nginx}],
        %over,
    };
    return Cpanel::JSON::XS->new->canonical->encode($record) . "\n";
}

# Makes $mock, of Provisioner::BuildRecord, a git that has $SHA and HEAD, and
# whose diff from $SHA and log since a time give what %changes says, and
# nothing for every other command.
sub answer_git ( $mock, %changes ) {
    $mock->redefine(
        git => sub ( $checkout, @args ) {
            my $command = join q{ }, @args;
            return ( 0, "$SHA\n" )              if $command eq 'rev-parse --verify HEAD^{commit}';
            return ( 0, q{} )                   if $command eq "cat-file -e $SHA^{commit}";
            return ( 0, $changes{diff} // q{} ) if index( $command, "diff --name-only $SHA HEAD -- " ) == 0;
            return ( 0, $changes{log} // q{} )  if $command =~ m/\Alog[ ]--since=@[[:digit:]]+[ ]/ && index( $command, ' --name-only --format= HEAD -- ' ) > 0;
            return ( 128, q{} );
        }
    );
    return $mock;
}

# Makes $mock, of Trog::Bin::Health, answer for the guest at each address
# about each domain, keyed by the address and the domain: the exit code of
# ssh, its output, and what it said on standard error.  A guest that is not
# there does not answer.
sub answer_ssh ( $mock, %answers ) {
    $mock->redefine(
        run_ssh => sub (@argv) {
            my ($domain) = $argv[-1] =~ m/\bd=\W*([\w.-]+)/;
            my ($answer) = map { $answers{"$_ $domain"} // () } @argv;
            return @{ $answer // [ 255, q{}, "ssh: connect to host port 22: No route to host\n" ] };
        }
    );
    return $mock;
}

sub ask ($domain) {
    return Trog::Bin::Health::ask_for( $domain, Provisioner::Cookbook->configuration(), { 'web.test.test' => '192.0.2.10/24', 'legacy.test.test' => '192.0.2.11', 'lost.test.test' => '192.0.2.12' }, $PINS );
}

sub state_of ( $domain, $answer ) {
    my $guests = Test::MockModule->new( 'Trog::Bin::Health', no_auto => 1 );
    answer_ssh( $guests, ask($domain)->{address} . " $domain" => $answer );
    return Trog::Bin::Health::remote_state( ask($domain), 5 );
}

subtest 'ask_for: the guest that runs the domain, at its address in the databases' => sub {
    my $tenant = ask('tenant.test.test');
    is( $tenant->{machine}, 'web.test.test', 'a tenant is asked on the guest of its host' );
    is( $tenant->{address}, '192.0.2.10',    'at the address of that guest, without its prefix' );
    is( $tenant->{user},    'admin',         'as the admin_user of that guest' );
    like( Trog::Bin::Health::ask_for( 'lost.test.test', Provisioner::Cookbook->configuration(), {}, $PINS )->{unreachable}, qr/no[ ]address[ ]in[ ]the[ ]address[ ]databases/,           'a guest with no address there cannot be asked' );
    like( ask('lost.test.test')->{unreachable},                                                                             qr/no[ ]host[ ]key[ ]of[ ]lost[.]test[.]test[ ]is[ ]pinned/, 'and neither can one whose host key is not pinned, which ssh would refuse as if it did not match' );
    ok( !exists ask('web.test.test')->{unreachable}, 'but a guest with both can' );
};

subtest 'ssh_command: by address, with the pin of the machine, and never a question' => sub {
    my $argv = join q{ }, Trog::Bin::Health::ssh_command( ask('tenant.test.test'), 5, 'true' );
    like( $argv, qr/-o[ ]HostKeyAlias=web[.]test[.]test[ ]/,           'the host key of the machine, by its name' );
    like( $argv, qr/-o[ ]UserKnownHostsFile=\Q$dir\E\/known_hosts[ ]/, 'from known_hosts of the configuration' );
    like( $argv, qr/-o[ ]StrictHostKeyChecking=yes[ ]/,                'and a key that does not match is refused' );
    like( $argv, qr/-o[ ]BatchMode=yes[ ]/,                            'it asks nobody for anything' );
    like( $argv, qr/-o[ ]ConnectTimeout=5[ ]/,                         'and gives up on a dead guest soon' );
    like( $argv, qr/-l[ ]admin[ ]192[.]0[.]2[.]10[ ]--[ ]true\z/,      'and runs the command at the address' );
};

subtest 'report: the status file says how the last build ended' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git($git);

    my $ok = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "status\t$BUILT\t0\nlog\t1764990000\t1\nrecord\n" . record_of('web.test.test') ] ) );
    is( $ok->{state},       'OK',   'a status of 0 is OK' );
    is( $ok->{provisioned}, $BUILT, 'provisioned when the status file was written' );
    is_deeply( $ok->{reprovision}, [], 'and nothing changed since' ) or diag explain $ok;
    is( Trog::Bin::Health::line($ok), 'web.test.test OK, provisioned 2025-12-06 05:46 UTC', 'which is one line' );

    my $failed = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "status\t$BUILT\t2\nlog\t$BUILT\t0\n" ] ) );
    is( $failed->{state},                 'NOT OK',                                                            'any other status is NOT OK' );
    is( $failed->{detail},                'status 2',                                                          'and says which' );
    is( Trog::Bin::Health::line($failed), 'web.test.test NOT OK (status 2), provisioned 2025-12-06 05:46 UTC', 'on its line' );
};

subtest 'report: a missing status file says why it is missing' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git($git);

    my $unfinished = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "log\t$BUILT\t0\n" ] ) );
    is( $unfinished->{state}, 'NOT OK', 'a build that wrote its log and no status did not finish' );
    like( $unfinished->{detail}, qr/did[ ]not[ ]finish/, 'and says so' );

    my $running = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "log\t$BUILT\t0\nrunning\n" ] ) );
    like( $running->{detail}, qr/a[ ]build[ ]is[ ]running/, 'a build that runs now says so' );

    my $old = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "log\t$BUILT\t1\n" ] ) );
    is( $old->{state}, 'OK', 'a guest from before the status file, whose make finished, is OK' );
    like( $old->{detail}, qr/built[ ]before[ ]there[ ]was[ ]one/, 'and says that it predates the file' );
    is( $old->{provisioned}, $BUILT, 'provisioned when its setup.log was last written' );

    my $never = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, q{} ] ) );
    like( $never->{detail}, qr/no[ ]build[ ]ever[ ]ran/, 'and a guest with neither file never built' );
};

subtest 'report: a guest that cannot be asked is UNREACHABLE, with the reason' => sub {
    my $down = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 255, q{}, "ssh: connect to host 192.0.2.10 port 22: Connection timed out\n" ] ) );
    is( $down->{state},  'UNREACHABLE',                                                   'ssh exiting 255 is no connection' );
    is( $down->{detail}, 'ssh: connect to host 192.0.2.10 port 22: Connection timed out', 'and what ssh said is the reason' );

    my $no_sudo = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 1, q{}, "sudo: a password is required\n" ] ) );
    is( $no_sudo->{state}, 'UNREACHABLE', 'a check that fails on the guest has no answer either' );
    like( $no_sudo->{detail}, qr/a[ ]password[ ]is[ ]required/, 'and says why' );
};

subtest 'report: recipe drift, between the commit of the record and HEAD' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git( $git, diff => "templates/ubuntu/nginx.tt\n" );

    my $drift = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "status\t$BUILT\t0\nrecord\n" . record_of('web.test.test') ] ), against => 'HEAD' );
    is( $drift->{state}, 'OK', 'a guest that may need provisioning is still OK' );
    is_deeply( $drift->{reprovision}, [ 'recipes changed since ' . substr( $SHA, 0, 12 ) . ': nginx' ], 'the recipe whose file changed' );
    like( Trog::Bin::Health::line($drift), qr/;[ ]may[ ]need[ ]reprovision:[ ]recipes[ ]changed/, 'on the line' );

    my $dirty = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "status\t$BUILT\t0\nrecord\n" . record_of( 'web.test.test', dirty => Cpanel::JSON::XS::true ) ] ), against => 'HEAD' );
    ok( ( grep { m/not[ ]committed/ } @{ $dirty->{reprovision} } ), 'a guest built from a dirty tree is said to be' );

    my $stranger = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "status\t$BUILT\t0\nrecord\n" . record_of( 'web.test.test', commit => 'c' x 40 ) ] ), against => 'HEAD' );
    like( "@{ $stranger->{reprovision} }", qr/this[ ]checkout[ ]does[ ]not[ ]have/, 'and one built from a commit this checkout lacks' );
};

subtest 'report: configuration drift, when the digest is not the one of the record' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git($git);

    my $drift = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 0, "status\t$BUILT\t0\nrecord\n" . record_of( 'web.test.test', configuration => 'c' x 64 ) ] ), against => 'HEAD' );
    is_deeply( $drift->{reprovision}, ['the configuration changed'], 'the configuration changed, and the recipes did not' );
    ok( !$drift->{approximate}, 'which the record says for certain' );
};

subtest 'report: a guest without a record gets the approximate guess' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git( $git, log => "templates/ubuntu/nginx.tt\n" );

    my $old = Trog::Bin::Health::report( 'legacy.test.test', state_of( 'legacy.test.test', [ 0, "status\t1700000000\t0\n" ] ), against => 'HEAD' );
    ok( $old->{approximate}, 'it is marked approximate' );
    is_deeply(
        $old->{reprovision},
        [ 'recipes changed after it was built, by commit date: nginx', 'recipes.d/legacy.test.test.yaml changed after it was built' ],
        'from the commit dates of its recipes, and the mtime of its file in recipes.d'
    ) or diag explain $old;
    ok( index( Trog::Bin::Health::line($old), '; may need reprovision (approximate, no build record): ' ) > 0, 'and the line says so' ) or diag Trog::Bin::Health::line($old);

    my $later = Trog::Bin::Health::report( 'legacy.test.test', state_of( 'legacy.test.test', [ 0, "status\t1700001000\t0\n" ] ), against => 'HEAD' );
    is_deeply( $later->{reprovision}, ['recipes changed after it was built, by commit date: nginx'], 'a guest built after its file changed is not told about the file' );
};

subtest 'main: every domain, in parallel, as JSON' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git($git);
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( assignments => sub { return { 'web.test.test' => '192.0.2.10', 'legacy.test.test' => '192.0.2.11' } } );
    my $guests = Test::MockModule->new( 'Trog::Bin::Health', no_auto => 1 );
    answer_ssh(
        $guests,
        '192.0.2.10 web.test.test'    => [ 0,   "status\t$BUILT\t0\nrecord\n" . record_of('web.test.test') ],
        '192.0.2.10 tenant.test.test' => [ 0,   "log\t$BUILT\t0\n" ],
        '192.0.2.11 legacy.test.test' => [ 255, q{}, "Host key verification failed.\n" ],
    );

    my ( $out, $err, $rc ) = capture { Trog::Bin::Health::main( '--json', '--workers', 2 ) };
    is( $rc, 1, 'it exits 1 when a guest is not OK' ) or diag $err;
    my $reports = Cpanel::JSON::XS->new->decode($out);
    is_deeply(
        { map { $_->{domain} => $_->{state} } @$reports },
        { 'legacy.test.test' => 'UNREACHABLE', 'lost.test.test' => 'UNREACHABLE', 'tenant.test.test' => 'NOT OK', 'web.test.test' => 'OK' },
        'one report for each domain, each from its own worker'
    ) or diag $out;
    my ($legacy) = grep { $_->{domain} eq 'legacy.test.test' } @$reports;
    is( $legacy->{detail}, 'Host key verification failed.', 'a guest whose host key does not match its pin is not asked' );

    ( $out, $err, $rc ) = capture { Trog::Bin::Health::main('web.test.test') };
    is( $rc,  0,                                                      'and 0 when every guest asked is OK' ) or diag $err;
    is( $out, "web.test.test OK, provisioned 2025-12-06 05:46 UTC\n", 'with a line for each' );
};

done_testing();

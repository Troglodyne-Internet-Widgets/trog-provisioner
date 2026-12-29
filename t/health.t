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
use Test::Fatal      qw{exception};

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
# about each domain, keyed by the address and the domain: the exit code and
# the output, which holds standard error too.  A guest that is not there does
# not answer.
sub answer_ssh ( $mock, %answers ) {
    $mock->redefine(
        run_on_guest => sub ( $ask, $timeout, @command ) {
            my ($domain) = $command[-1] =~ m/\bd=\W*([\w.-]+)/;
            return @{ $answers{"$ask->{address} $domain"} // [ 255, 'nothing answered on port 22' ] };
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

subtest 'fleet_guests: the guests of each hypervisor, and which could not say' => sub {
    my $libvirt = Test::MockModule->new('Trog::HV::Libvirt');
    my $linode  = Test::MockModule->new('Trog::HV::Linode');
    my %asked;
    $libvirt->redefine( guest_names => sub ($self) { $asked{ $self->name }++; return qw{web.test.test legacy.test.test} } );
    $linode->redefine( guest_names => sub ($self) { $asked{ $self->name }++; return qw{lost.test.test} } );

    my ( $hosted, $unasked ) = Trog::Bin::Health::fleet_guests(0);
    ok( !defined $hosted, 'with no fleet, nothing says which guests exist' );
    is_deeply( $unasked, [], 'and nothing is said to be unasked either' );

    File::Slurper::Temp::write_text( "$dir/hypervisors.conf", <<'CONF' );
[hv1]
libvirt_uri = qemu+ssh://root@hv1.test.test/system
[cloud1]
linode_token = secret:bogus/linode/password
region = us-east
CONF

    ( $hosted, $unasked ) = Trog::Bin::Health::fleet_guests(0);
    is_deeply( $hosted, { 'web.test.test' => 'hv1', 'legacy.test.test' => 'hv1' }, 'each guest of a hypervisor that needs no secret, by the hypervisor that has it' );
    is( scalar @$unasked, 1, 'without --credentials, the hypervisor that needs a secret is not asked' );
    like( $unasked->[0], qr/\Acloud1\b.*--credentials/, 'and the reason names it and the option' );
    is_deeply( \%asked, { hv1 => 1 }, 'so its guest_names is never called, which would open the store' );

    ( $hosted, $unasked ) = Trog::Bin::Health::fleet_guests(1);
    is_deeply( $unasked, [], 'with --credentials, every hypervisor is asked' );
    is( $hosted->{'lost.test.test'}, 'cloud1', 'and the guests of the one that needs a secret are there too' );

    $libvirt->redefine( guest_names => sub ($self) { die "Cannot recv data: Connection reset by peer\n" } );
    ( $hosted, $unasked ) = Trog::Bin::Health::fleet_guests(1);
    like( "@$unasked", qr/\Ahv1:[ ]Cannot[ ]recv[ ]data/, 'a hypervisor that dies is named, with what it said' );

    unlink "$dir/hypervisors.conf" or die "Could not remove the fleet of the test: $!";
};

subtest 'ask_for: the guest that runs the domain, at its address in the databases' => sub {
    my $tenant = ask('tenant.test.test');
    is( $tenant->{machine}, 'web.test.test', 'a tenant is asked on the guest of its host' );
    is( $tenant->{address}, '192.0.2.10',    'at the address of that guest, without its prefix' );
    is( $tenant->{user},    'admin',         'as the admin_user of that guest' );
    like( Trog::Bin::Health::ask_for( 'lost.test.test', Provisioner::Cookbook->configuration(), {}, $PINS )->{unreachable}, qr/no[ ]address[ ]in[ ]the[ ]address[ ]databases/, 'a guest with no address there cannot be asked' );
    my $unpinned = ask('lost.test.test');
    ok( !exists $unpinned->{unreachable}, 'a guest whose host key is not pinned may well answer' );
    like( $unpinned->{unpinned}, qr/no[ ]host[ ]key[ ]of[ ]lost[.]test[.]test[ ]is[ ]pinned/, 'but it is not asked, because ssh would refuse it as if its key did not match' );
    like( $unpinned->{unpinned}, qr/rebuild[ ]it.*bin\/known_hosts/,                          'and the reason names the two ways to get a pin' );
    ok( !exists ask('web.test.test')->{unreachable} && !exists ask('web.test.test')->{unpinned}, 'but a guest with both can' );

    my $conf = Provisioner::Cookbook->configuration();
    my $gone = Trog::Bin::Health::ask_for( 'tenant.test.test', $conf, {}, q{}, { 'legacy.test.test' => 'hv1' } );
    like( $gone->{unprovisioned}, qr/no[ ]hypervisor[ ]of[ ]the[ ]fleet[ ]has[ ]web[.]test[.]test/, 'a guest that no hypervisor has is not asked, and the reason names its machine' );
    ok( !exists $gone->{unreachable} && !exists $gone->{unpinned}, 'whatever else it lacks' );
    ok( !exists Trog::Bin::Health::ask_for( 'tenant.test.test', $conf, { 'web.test.test' => '192.0.2.10' }, $PINS, { 'web.test.test' => 'hv1' } )->{unprovisioned}, 'but one that a hypervisor has is asked' );
    ok( !exists Trog::Bin::Health::ask_for( 'web.test.test',    $conf, { 'web.test.test' => '192.0.2.10' }, $PINS, undef )->{unprovisioned},                        'and so is any guest when the fleet could not say' );
};

subtest 'ssh_options: the pin of the machine, one attempt, and never a question' => sub {
    my %opts   = Trog::Bin::Health::ssh_options( ask('tenant.test.test'), 5 );
    my $master = join q{ }, @{ $opts{master_opts} };
    like( $master, qr/-o[ ]HostKeyAlias=web[.]test[.]test\b/,           'the host key of the machine, by its name' );
    like( $master, qr/-o[ ]UserKnownHostsFile=\Q$dir\E\/known_hosts\b/, 'from known_hosts of the configuration' );
    like( $master, qr/-o[ ]StrictHostKeyChecking=yes\b/,                'and a key that does not match is refused' );
    like( $master, qr/-o[ ]ConnectTimeout=5\b/,                         'it gives up on a dead guest soon' );
    is( $opts{batch_mode}, 1, 'it asks nobody for anything' );
    is( $opts{retry_max},  1, 'and tries once' );
};

# A connection that runs each command with what %answer says, as
# Net::OpenSSH::More's cmd returns it.
package Fake::Connection {
    sub cmd ( $self, @command ) { push @{ $self->{ran} }, \@command; return @{ $self->{answer} } }
}

subtest 'run_on_guest: the command on the guest, or what the connection said' => sub {
    my $machine = Test::MockModule->new('Trog::Machine');
    my ( %got, $connection );
    $machine->redefine(
        ssh => sub ( $self, %opts ) {
            %got = ( host => $self->ssh_host, user => $self->ssh_user, %opts );
            print "Attempt 1 of 1 to reach the guest failed\n";
            return $connection // die
              "[FATAL] Failed to establish SSH connection after 1 attempts.  The last attempt said: unable to establish master SSH connection: master process exited unexpectedly @@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@ Offending ED25519 key in /bogus/known_hosts:13 Host key for web.test.test has changed and you have requested strict checking. Host key verification failed..  Stopping here.\n";
        }
    );

    my ( $out, $err, @got ) = capture { Trog::Bin::Health::run_on_guest( ask('tenant.test.test'), 5, 'true' ) };
    is_deeply( \@got, [ 255, 'Host key verification failed.' ], 'no connection is 255, with the reason the library gave' );
    is( "$out$err", q{}, 'and what the library printed on the way does not reach the terminal' );
    is_deeply( [ @got{qw{host user}} ], [ '192.0.2.10', 'admin' ], 'it connects to the address of the machine, as its admin_user' );
    like( join( q{ }, @{ $got{master_opts} } ), qr/HostKeyAlias=web[.]test[.]test/, 'with ssh_options' );

    $connection = bless { answer => [ "out\nsudo: a password is required", q{}, 3 ] }, 'Fake::Connection';
    ( undef, undef, @got ) = capture { Trog::Bin::Health::run_on_guest( ask('tenant.test.test'), 5, qw{sudo -n true} ) };
    is_deeply( \@got,              [ 3, "out\nsudo: a password is required" ], 'a connection gives the exit code and the output of the command' );
    is_deeply( $connection->{ran}, [ [qw{sudo -n true}] ],                     'which it ran as the words it was given' );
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
    my $down = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 255, "ssh: connect to host 192.0.2.10 port 22: Connection timed out\n" ] ) );
    is( $down->{state},  'UNREACHABLE',                                                   'ssh exiting 255 is no connection' );
    is( $down->{detail}, 'ssh: connect to host 192.0.2.10 port 22: Connection timed out', 'and what ssh said is the reason' );

    my $no_sudo = Trog::Bin::Health::report( 'web.test.test', state_of( 'web.test.test', [ 1, "sudo: a password is required\n" ] ) );
    is( $no_sudo->{state}, 'UNREACHABLE', 'a check that fails on the guest has no answer either' );
    like( $no_sudo->{detail}, qr/a[ ]password[ ]is[ ]required/, 'and says why' );
};

subtest 'report: a guest with no pin is UNPINNED, not UNREACHABLE' => sub {
    my $unpinned = Trog::Bin::Health::report( 'lost.test.test', { unpinned => 1, reason => 'no host key of lost.test.test is pinned' } );
    is( $unpinned->{state},  'UNPINNED',                                'a guest that was not asked for want of a pin says so' );
    is( $unpinned->{detail}, 'no host key of lost.test.test is pinned', 'with the reason' );
    is_deeply( $unpinned->{reprovision}, [], 'and no guess about its build' );
};

subtest 'report: a guest that no hypervisor has is UNPROVISIONED' => sub {
    my $gone = Trog::Bin::Health::report( 'lost.test.test', { unprovisioned => 1, reason => 'no hypervisor of the fleet has lost.test.test' } );
    is( $gone->{state},                           'UNPROVISIONED',                                 'a guest that no hypervisor has says so' );
    is( $gone->{detail},                          'no hypervisor of the fleet has lost.test.test', 'with the reason' );
    is( Trog::Bin::Health::freshness( {%$gone} ), 'unknown',                                       'and nothing is known of its build' );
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
    $pool->redefine( assignments => sub { return { 'web.test.test' => '192.0.2.10', 'legacy.test.test' => '192.0.2.11', 'lost.test.test' => '192.0.2.12' } } );
    my $guests = Test::MockModule->new( 'Trog::Bin::Health', no_auto => 1 );
    answer_ssh(
        $guests,
        '192.0.2.10 web.test.test'    => [ 0,   "status\t$BUILT\t0\nrecord\n" . record_of('web.test.test') ],
        '192.0.2.10 tenant.test.test' => [ 0,   "log\t$BUILT\t0\n" ],
        '192.0.2.11 legacy.test.test' => [ 255, "Host key verification failed.\n" ],
    );

    {
        local $Net::OpenSSH::More::VERSION = '1.07';
        like( exception { Trog::Bin::Health::main('web.test.test') }, qr/needs[ ]Net::OpenSSH::More[ ]1[.]08/, 'a library that throws master_opts away is refused before any guest is asked, because no host key would be checked' );
    }
    local $Net::OpenSSH::More::VERSION = '1.08';

    my ( $out, $err, $rc ) = capture { Trog::Bin::Health::main( '--json', '--workers', 2 ) };
    is( $rc, 1, 'it exits 1 when a guest is not OK' ) or diag $err;
    my $reports = Cpanel::JSON::XS->new->decode($out);
    is_deeply(
        { map { $_->{domain} => $_->{state} } @$reports },
        { 'legacy.test.test' => 'UNREACHABLE', 'lost.test.test' => 'UNPINNED', 'tenant.test.test' => 'NOT OK', 'web.test.test' => 'OK' },
        'one report for each domain, each from its own worker'
    ) or diag $out;
    my ($legacy) = grep { $_->{domain} eq 'legacy.test.test' } @$reports;
    is( $legacy->{detail}, 'Host key verification failed.', 'a guest whose host key does not match its pin is not asked' );
    my ($lost) = grep { $_->{domain} eq 'lost.test.test' } @$reports;
    like( $lost->{detail}, qr/no[ ]host[ ]key[ ]of[ ]lost[.]test[.]test[ ]is[ ]pinned/, 'a guest with an address and no pin is UNPINNED, and ssh is never started for it, which would make it UNREACHABLE here' );
    is( $lost->{freshness}, 'unknown', 'and nothing is known of its build' );

    my ($web) = grep { $_->{domain} eq 'web.test.test' } @$reports;
    is( $web->{freshness},   'current', 'the JSON has the freshness of the short line' );
    is( $web->{provisioned}, $BUILT,    'and the time of the build of the long one' );

    ( $out, $err, $rc ) = capture { Trog::Bin::Health::main( '--workers', 2 ) };
    is( $out, <<'LINES', 'without an option, one short line for each domain, in columns' );
legacy.test.test  UNREACHABLE  unknown
lost.test.test    UNPINNED     unknown
tenant.test.test  NOT OK       current?
web.test.test     OK           current
LINES

    ( $out, $err, $rc ) = capture { Trog::Bin::Health::main( '--verbose', 'web.test.test' ) };
    is( $rc,  0,                                                      'and 0 when every guest asked is OK' ) or diag $err;
    is( $out, "web.test.test OK, provisioned 2025-12-06 05:46 UTC\n", 'with --verbose, the long line for each' );
};

subtest 'main: a domain that no hypervisor has is UNPROVISIONED, when every one answered' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git($git);
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( assignments => sub { return { 'web.test.test' => '192.0.2.10', 'legacy.test.test' => '192.0.2.11' } } );
    my $guests = Test::MockModule->new( 'Trog::Bin::Health', no_auto => 1 );
    answer_ssh(
        $guests,
        '192.0.2.10 web.test.test'    => [ 0, "status\t$BUILT\t0\nrecord\n" . record_of('web.test.test') ],
        '192.0.2.10 tenant.test.test' => [ 0, "log\t$BUILT\t0\n" ],
    );
    $guests->redefine( fleet_guests => sub ($credentials) { return ( { 'web.test.test' => 'hv1' }, [] ) } );
    local $Net::OpenSSH::More::VERSION = '1.08';

    my ( $out, $err, $rc ) = capture { Trog::Bin::Health::main(qw{--json web.test.test tenant.test.test legacy.test.test lost.test.test}) };
    my %state = map { $_->{domain} => $_->{state} } @{ Cpanel::JSON::XS->new->decode($out) };
    is_deeply(
        \%state,
        { 'web.test.test' => 'OK', 'tenant.test.test' => 'NOT OK', 'legacy.test.test' => 'UNPROVISIONED', 'lost.test.test' => 'UNPROVISIONED' },
        'a domain whose machine no hypervisor has is UNPROVISIONED, also a tenant of a machine that exists is not'
    ) or diag $out;
    is( $err, q{}, 'and nothing is warned when every hypervisor answered' );

    $guests->redefine( fleet_guests => sub ($credentials) { return ( { 'web.test.test' => 'hv1' }, ['cloud1 needs a secret from the store: give --credentials'] ) } );
    ( $out, $err, $rc ) = capture { Trog::Bin::Health::main(qw{--json legacy.test.test lost.test.test}) };
    %state = map { $_->{domain} => $_->{state} } @{ Cpanel::JSON::XS->new->decode($out) };
    is_deeply( \%state, { 'legacy.test.test' => 'UNREACHABLE', 'lost.test.test' => 'UNREACHABLE' }, 'when one could not say, no domain is UNPROVISIONED, because its guest may be there' ) or diag $out;
    like( $err, qr/UNPROVISIONED:[ ]cloud1[ ]needs/, 'and a warning says which hypervisor was not asked, and what that costs' );

    my @given;
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( load => sub ( $class, @ ) { push @given, 'load'; return 1 } );
    $guests->redefine( fleet_guests => sub ($credentials) { push @given, "fleet_guests($credentials)"; return ( undef, [] ) } );
    capture { Trog::Bin::Health::main(qw{--credentials --json lost.test.test}) };
    is_deeply( \@given, [ 'load', 'fleet_guests(1)' ], 'with --credentials, the passwords are read before any hypervisor is asked' );
};

subtest 'freshness: whether the guest may need to be provisioned again, in one word' => sub {
    my %ok = ( state => 'OK', provisioned => $BUILT, reprovision => [] );
    is( Trog::Bin::Health::freshness( {%ok} ),                                                  'current',  'a build that nothing changed since is current' );
    is( Trog::Bin::Health::freshness( { %ok, reprovision => ['the configuration changed'] } ),  'stale',    'a reason to provision again is stale' );
    is( Trog::Bin::Health::freshness( { %ok, approximate => 1 } ),                              'current?', 'a guess without a build record has a question mark' );
    is( Trog::Bin::Health::freshness( { %ok, approximate => 1, reprovision => ['x'] } ),        'stale?',   'when it says stale too' );
    is( Trog::Bin::Health::freshness( { state => 'NOT OK', reprovision => [] } ),               'unknown',  'a guest that never built has nothing to be current with' );
    is( Trog::Bin::Health::freshness( { state => 'NOT OK', record => {}, reprovision => [] } ), 'current',  'but a build record alone says what it was built from' );
    is( Trog::Bin::Health::freshness( { state => 'UNREACHABLE', reprovision => [] } ),          'unknown',  'and a guest that cannot be asked is unknown' );
    is( Trog::Bin::Health::freshness( { state => 'UNPINNED', reprovision => [] } ),             'unknown',  'as is one that is not asked for want of a pin' );
};

subtest 'summary_lines: the columns fit the longest domain and state' => sub {
    is_deeply(
        [ Trog::Bin::Health::summary_lines( { domain => 'a.test.test', state => 'OK', freshness => 'current' }, { domain => 'long.a.test.test', state => 'NOT OK', freshness => 'stale' } ) ],
        [ "a.test.test       OK      current\n", "long.a.test.test  NOT OK  stale\n" ],
        'two spaces after the widest of each column'
    );
    is_deeply( [ Trog::Bin::Health::summary_lines() ], [], 'and no reports are no lines' );
};

done_testing();

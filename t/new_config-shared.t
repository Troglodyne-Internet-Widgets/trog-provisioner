#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/new_config-shared.t - what bin/new_config refuses when one domain is layered
onto another

=cut

# Asserting a file was generated is what this file does, and -f is how you ask.
## no critic (ValuesAndExpressions::ProhibitFiletest_f)

use FindBin;
use FindBin::libs;

# Never the installation's real configuration: what this asserts should not
# depend on which machine it runs on, and the pool it takes an address out of
# has to be one of ours.
## no critic (CompileTime) -- setting it at compile time is the point.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

use Test::More;
use Test::MockModule qw{strict};
use Test::Fatal      qw{exception};
use File::Temp       qw{tempdir tempfile};
use File::Slurper();
use File::Slurper::Temp();
use YAML::XS();

use Provisioner::Cookbook();
use Trog::Config();
use Trog::Secrets();
use Trog::Test::Store();

Trog::Test::Store::throwaway();

# The administrator's keys are read out of the configuration directory now,
# rather than named as an identity for cloud-init to fetch at first boot.
File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAadminskey someadmin\n" );

# Loaded here so Test::MockModule has a package to attach to: the generator
# requires a recipe only when it reaches it, which is after the mock is wanted.
Provisioner::Cookbook->load('nosnap');

require Trog::HV;
require Trog::HV::Libvirt;

# The two facts the generator asks a hypervisor for.  Answered here because what
# this file is about is what the generator refuses, and asking a real one would
# mean it only runs on a machine that happens to be one.
my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
$hv_mock->redefine( virbr_ip  => sub { '192.168.122.1' } );
$hv_mock->redefine( sshd_port => sub { 22 } );

require_ok("$FindBin::Bin/../bin/new_config") or die "could not require SUT: $@";

# The resolvers, the gateway and the pool that the block of the hypervisor
# names, which the local hypervisor of a test has no block for.  See
# Trog::HV/configured_resolvers and Trog::HV/nic_pool.
my $hv_network = Test::MockModule->new('Trog::HV');
$hv_network->redefine( configured_resolvers => sub { return ('192.0.2.254') } );
$hv_network->redefine( static_nics          => sub { return ('br0') } );
$hv_network->redefine( nic_gateway          => sub { return '192.0.2.254' } );
$hv_network->redefine( nic_prefix_length    => sub { return 24 } );
$hv_network->redefine(
    nic_pool => sub {
        return { addresses => [ map { "192.0.2.$_" } 100 .. 199 ] };
    }
);

my $HOST   = 'host.test.test';      ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $TENANT = 'tenant.test.test';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

# A guest with two domains on it, generated the way bin/provision generates one:
# naming the tenant expands the list to include its host, and the host is done
# first.
sub generate {
    my (%on) = @_;
    my $tmpdir = $on{tmpdir} // tempdir( CLEANUP => 1 );
    mkdir "$tmpdir/domains";

    # Where each domain's data comes from.  The generator refuses a domain that
    # cannot say, so the directory has to be there as well as named below.
    mkdir "$tmpdir/data";
    mkdir "$tmpdir/data/$_" for ( $HOST, $TENANT );

    # One resolver on purpose, written as a scalar rather than a list.  That is
    # what an operator writes, and bin/new_config dereferenced it raw when it
    # wrote provision.conf -- so generating from this is what catches it coming
    # back.
    my %global = (
        data_source   => "$tmpdir/data",
        basedir       => "$tmpdir/domains",
        transfer_user => 'someadmin',
        admin_user    => 'someadmin',
        admin_email   => 'bogus@test.test',
        admin_gecos   => 'Test Test',
        %{ $on{global} // {} },
    );

    my %recipes = (

        _base   => { _global => \%global, %{ $on{base} // {} } },
        _shared => { $HOST   => [$TENANT] },
        $HOST   => $on{host}   // { nosnap => undef },
        $TENANT => $on{tenant} // { nosnap => undef },
        %{ $on{others} // {} },
    );

    my ( $rh, $recipe_file ) = tempfile( UNLINK => 1 );
    print {$rh} YAML::XS::Dump( \%recipes );
    close($rh) or die "Could not close $recipe_file: $!";

    # A recipe that asks about another domain, as ossec does in watches, reads
    # the configuration of the installation, whatever --recipes says.
    if ( $on{installation} ) {
        File::Slurper::Temp::write_text( Trog::Config->path('recipes.yaml'), YAML::XS::Dump( \%recipes ) );
        Provisioner::Cookbook->forget();
    }

    # Nothing to reset between runs: each one generates the host again, which
    # replaces what it recorded last time.

    my $err = exception {
        Trog::Provisioner::Config::Generator::main(
            '--recipes', $recipe_file,
            '--skip_ssh',
            $TENANT,
        );
    };

    return ( $err, "$tmpdir/domains" );
}

# Every file in t/ goes to the guest and runs there, so a test left over from a
# recipe taken off the domain fails the build on a guest that has no such thing.
subtest 'a generation replaces the guest tests of the last one' => sub {
    my $tmpdir = tempdir( CLEANUP => 1 );
    my ( $err, $domains ) = generate( tmpdir => $tmpdir );
    is( $err, undef, 'the first generation runs' ) or diag $err;

    my $stale = "$domains/$HOST/t/gone.t";
    File::Slurper::Temp::write_text( $stale, "print qq{not ok 1\\n};\n" );
    ( $err, $domains ) = generate( tmpdir => $tmpdir );
    is( $err, undef, 'and the second' ) or diag $err;

    ok( !-e $stale,                     'the test of a recipe no longer on the domain is gone' );
    ok( -f "$domains/$HOST/t/nosnap.t", 'and the test of one still on it is there' );
    ok( -f "$domains/$HOST/t/ubuntu.t", 'and so is the test of the distro recipe, which is not one of its modules' );
};

# An installation whose guests provision through the cache of another, as a
# runner does, holds the certificate of the authority of the cache and not the
# key.  The block of its hypervisor names the cache by address, which its own
# pool does not hold.
subtest 'a guest uses the cache of its hypervisor, and trusts it with no key here' => sub {
    my $cert = "$ENV{TROG_PROVISIONER_CONFIG}/fetchcache-ca.crt";
    File::Slurper::Temp::write_text( $cert, "the certificate of the authority of the fleet\n" );
    my $fetches = Test::MockModule->new('Provisioner::Recipe::nosnap');
    $fetches->redefine( fetch_hosts => sub { return ('www.cpan.org') } );

    $hv_network->redefine( configured_cache => sub { return '192.0.2.30' } );

    my ( $err, $domains ) = generate();
    $hv_network->unmock('configured_cache');
    is( $err, undef, 'the generation runs' ) or diag $err;
    like( File::Slurper::read_text("$domains/$HOST/Makefile"), qr{fetch_via_cache[ ]on[ ]192\.0\.2\.30[ ]}, 'and points the guest at the cache of its hypervisor' );

    ( $err, undef ) = generate( global => { cache => '192.0.2.30' } );
    like( $err // q{}, qr{/cache:[ ]_global[ ]no[ ]longer}, 'a cache in _global is refused' );
    like( $err // q{}, qr{hypervisors[.]conf},              'and the message says where it went' );
    is( eval { File::Slurper::read_text("$domains/$HOST/fetchcache-ca.crt") } // q{}, "the certificate of the authority of the fleet\n", 'and the guest trusts the authority of the fleet, not a new one' );
    is( File::Slurper::read_text($cert), "the certificate of the authority of the fleet\n", 'which is still the one the installation holds' );

    unlink $cert or die "unlink: $!";
};

subtest 'two domains on one guest generate when the recipe can be shared' => sub {
    my ( $err, $domains ) = generate();

    is( $err, undef, 'the generation runs to the end' ) or diag $err;
    ok( -f "$domains/$HOST/Makefile",   'the host was generated' );
    ok( -f "$domains/$TENANT/Makefile", 'and so was the domain layered onto it' );

    # Neither of these guests has the data recipe in its build: it is required
    # by a recipe that declares restores, and nosnap declares none.  The target
    # is makefile.tt's own and is emitted regardless, so what it interpolates
    # there is an empty fragment rather than an absent one.
    like(
        File::Slurper::read_text("$domains/$HOST/Makefile"),
        qr{^/etc/provisioner/state/\Q$HOST\E/data:$}m,
        'the data target is written even with no data recipe to fill it'
    );
};

# The guest of the host fetches the payload of the tenant with the key of the
# host, so the modules of both are in the one file that the key reaches.
subtest 'the key of the host reaches the modules of its tenant, and the tenant has no file of its own' => sub {
    my ( $err, $domains ) = generate();
    is( $err, undef, 'the generation runs to the end' ) or diag $err;

    my $has = sub ( $file, $text, $name ) { cmp_ok( index( File::Slurper::read_text($file), $text ), '>=', 0, $name ) or diag File::Slurper::read_text($file) };
    $has->( "$domains/$HOST/rsyncd.conf",           "\n&include $domains/$HOST/rsyncd.d\n",         'the file of the host includes the part of each domain on its guest' );
    $has->( "$domains/$HOST/rsyncd.d/$HOST.conf",   "[payload.$HOST]\npath = $domains/$HOST\n",     'its own part serves its payload' );
    $has->( "$domains/$HOST/rsyncd.d/$TENANT.conf", "[payload.$TENANT]\npath = $domains/$TENANT\n", 'and the part of the tenant, beside it, serves the payload of the tenant' );
    ok( !-e "$domains/$TENANT/rsyncd.conf", 'the tenant gets no file of its own, because no key of its own fetches anything' );
};

# sshd offers the key in the seed before bin/provision places the one that the
# store holds.  So the two must be the same key.  Which entry a domain names is
# t/Provisioner-Recipe-sshd.t's business.
subtest 'the seed carries the host key that the store holds' => sub {
    my ( $err, $domains ) = generate();
    is( $err, undef, 'the generation runs to the end' ) or return diag $err;

    foreach my $domain ( $HOST, $TENANT ) {
        my %held = Trog::Secrets->lookup( Trog::Config->path('secrets.kdbx'), 'throwaway', key => Provisioner::Cookbook->load('sshd')->host_key_ref($domain) );
        like( $held{key} // q{}, qr/OPENSSH[ ]PRIVATE[ ]KEY/, "the store made a host key for $domain" );

        my $user_data = YAML::XS::LoadFile("$domains/$domain/user-data");
        ok( defined $held{key} && ( $user_data->{ssh_keys}{ed25519_private} // q{} ) eq "$held{key}\n", "and the seed of $domain gives cloud-init that key" );
    }
};

# The fragment of a recipe fetches its module by name, so two modules of one
# name would serve one of the two directories to both.
subtest 'a recipe that serves a directory under a name that is taken is refused' => sub {
    my $nosnap = Test::MockModule->new('Provisioner::Recipe::nosnap');

    $nosnap->redefine( fetch_sources => sub { return ( data => '/bogus/elsewhere' ) } );
    my ($err) = generate();
    like( $err // q{}, qr{nosnap[ ]serves[ ]/bogus/elsewhere},       'the name of the data of every guest' );
    like( $err // q{}, qr{module[ ]data,[ ]which[ ]is[ ]the[ ]name}, 'which the message names' );

    $nosnap->redefine( fetch_sources => sub { return ( skel => '/bogus/elsewhere' ) } );
    ($err) = generate( host => { nosnap => undef, adminconfig => { skel => '/bogus/dotfiles' } } );
    like( $err // q{}, qr{already[ ]serves[ ]/bogus/}, 'and a name that another recipe of the domain serves' );
};

# A tenant runs on the guest of its host, so the release of the tenant is the
# release of that guest.
subtest 'a tenant on another release than its host is refused' => sub {
    my ( $err, $domains ) = generate( tenant => { _global => { release => 'resolute' }, nosnap => undef } );

    ok( $err, 'the generation stops' ) or return;
    like( $err, qr/names[ ]the[ ]release[ ]resolute/, 'naming the release of the tenant' );
    like( $err, qr/\Q$HOST\E[ ]is[ ]on[ ]noble/,      'and the host and its release' );
    ok( !-f "$domains/$TENANT/Makefile", 'and nothing is generated for it' );
};

subtest 'a host and its tenant on one release that is not the pinned one' => sub {
    my %resolute = ( _global => { release => 'resolute' }, nosnap => undef );
    my ( $err, $domains ) = generate( host => {%resolute}, tenant => {%resolute} );

    is( $err, undef, 'the generation runs to the end' ) or return diag $err;

    my $conf = File::Slurper::read_text("$domains/$TENANT/provision.conf");
    like( $conf, qr/^\s*release=resolute$/m,                                       'provision.conf names the release of the domain' );
    like( $conf, qr{^\s*image=https://cloud-images[.]ubuntu[.]com/resolute/\S+$}m, 'and the hypervisor image of that release' );
};

subtest 'a recipe that cannot be shared is refused rather than replacing the first domain' => sub {

    # One of these on a guest, and it cannot be told about a second domain: the
    # second provision would not add itself, it would replace what the first
    # configured, and say nothing about it.
    my $nosnap = Test::MockModule->new('Provisioner::Recipe::nosnap');
    $nosnap->redefine( is_multi_tenant => sub { 0 } );

    my ( $err, $domains ) = generate();

    ok( $err, 'the generation stops' ) or return;
    like( $err, qr/\bnosnap\b/,  'naming the recipe that cannot take a second domain' );
    like( $err, qr/\Q$TENANT\E/, 'and the domain being layered on' );
    like( $err, qr/\Q$HOST\E/,   'and the one it is being layered onto' );

    ok( !-f "$domains/$TENANT/Makefile", 'and nothing is generated for it' );
};

subtest 'two recipes on one guest cannot claim one port, from two domains either' => sub {

    # Two recipes that need nothing, made to bind a port.  A domain resolves its
    # recipes alone, so only the guest's claims so far can show ufw the other.
    for my $item (qw{tmpfs}) { Provisioner::Cookbook->load($item); }
    my %mock = map { local ($_) = $_; $_ => Test::MockModule->new("Provisioner::Recipe::$_") } qw{nosnap tmpfs};
    for my $key ( keys %mock ) {
        $mock{$key}->redefine( listens => sub { return 3000 } );
    }

    my ( $err, $domains ) = generate( host => { nosnap => undef }, tenant => { tmpfs => undef } );
    ok( $err, 'the generation stops' ) or return;
    like( $err, qr{/listeners/3000/:::.*\(nosnap,[ ]tmpfs\)}, 'at the port and the address, naming both recipes' );
    ok( !-f "$domains/$TENANT/Makefile", 'and nothing is generated for the domain that came second' );

    ( $err, $domains ) = generate();
    is( $err, undef, 'one recipe on two domains is one claim' ) or diag $err;

    $mock{tmpfs}->redefine( listens => sub { return 3001 } );
    ( $err, $domains ) = generate( host => { nosnap => undef }, tenant => { tmpfs => undef } );
    is( $err, undef, 'and two recipes on two ports are two claims' ) or diag $err;

    # The kernel lets loopback and a specific external address share a port.
    $mock{nosnap}->redefine( listens => sub { return '127.0.0.1:3000' } );
    $mock{tmpfs}->redefine( listens => sub { return '203.0.113.8:3000' } );
    ( $err, $domains ) = generate( host => { nosnap => undef }, tenant => { tmpfs => undef } );
    is( $err, undef, 'two recipes on two addresses of one port are two claims' ) or diag $err;

    # It does not let every address share a port with anything.
    $mock{tmpfs}->redefine( listens => sub { return 3000 } );
    ( $err, $domains ) = generate( host => { nosnap => undef }, tenant => { tmpfs => undef } );
    ok( $err, 'and a tenant on every address of a port that the host binds on loopback is refused' ) or return;
    like( $err, qr{/listeners/3000:}, 'at the port' );
    my $named = quotemeta q{(127.0.0.1 {nosnap}, :: {tmpfs})};
    like( $err, qr{$named}, 'naming each address and the recipe on it' );
};

subtest 'two recipes that cannot share a machine are refused on a host and its tenant' => sub {
    for my $item (qw{tmpfs}) { Provisioner::Cookbook->load($item); }
    my $tmpfs = Test::MockModule->new('Provisioner::Recipe::tmpfs');
    $tmpfs->redefine( exclusive_on_machine_with => sub { return qw{nosnap} } );

    my ( $err, $domains ) = generate( host => { nosnap => undef }, tenant => { tmpfs => undef } );
    ok( $err, 'the generation stops when the tenant names the recipe of the host' ) or return;
    my $refused = qr/[ ]has[ ]tmpfs,[ ]which[ ]cannot[ ]be[ ]on[ ]one[ ]machine/;
    my $holder  = qr/[ ]with[ ]the[ ]nosnap[ ]of[ ]/;
    like( $err, qr/\Q$TENANT\E$refused$holder\Q$HOST\E/, 'naming both recipes and both domains' );
    ok( !-f "$domains/$TENANT/Makefile", 'and nothing is generated for the tenant' );

    $tmpfs->unmock('exclusive_on_machine_with');
    my $nosnap = Test::MockModule->new('Provisioner::Recipe::nosnap');
    $nosnap->redefine( exclusive_on_machine_with => sub { return qw{tmpfs} } );
    ( $err, $domains ) = generate( host => { nosnap => undef }, tenant => { tmpfs => undef } );
    like( $err // q{}, qr/cannot[ ]be[ ]on[ ]one[ ]machine/, 'and when the host names the recipe of the tenant' );

    $nosnap->unmock('exclusive_on_machine_with');
    ( $err, $domains ) = generate( host => { nosnap => undef }, tenant => { tmpfs => undef } );
    is( $err, undef, 'and when neither names the other, both generate' ) or diag $err;
};

# Each domain has a ufw target, and setup-ufw-rules starts with a ufw reset, so
# the build of a tenant removes every rule that the build of its host wrote.
# The firewall of the tenant has to be the firewall of the whole guest.
subtest 'a tenant keeps the egress that the recipes of its host asked ufw for' => sub {

    # A recipe that listens gets ufw, so the tenant has a ufw target of its own.
    for my $item (qw{tmpfs}) { Provisioner::Cookbook->load($item); }
    my $tmpfs = Test::MockModule->new('Provisioner::Recipe::tmpfs');
    $tmpfs->redefine( listens => sub { return 3001 } );
    my $nosnap = Test::MockModule->new('Provisioner::Recipe::nosnap');
    $nosnap->redefine( rate_limits => sub { return ( 3002 => 7 ) } );

    my %nfs = ( server => '192.0.2.5', export => '/bogus/export', mountpoint => '/bogus/mnt/nfs' );
    my ( $err, $domains ) = generate( host => { nosnap => undef, mounts => { nfs => [ {%nfs} ] } }, tenant => { tmpfs => undef } );
    is( $err, undef, 'the generation runs to the end' ) or return diag $err;

    my $egress = qr{setup-ufw-egress[^\n]*[ ]'192[.]0[.]2[.]5=2049'};
    my $tenant = File::Slurper::read_text("$domains/$TENANT/Makefile");
    like( File::Slurper::read_text("$domains/$HOST/Makefile"), $egress,                                   'the host lets the guest reach its NFS server' );
    like( $tenant,                                             qr{/setup-ufw-rules$}m,                    'the tenant resets the firewall of the guest in its own ufw target' );
    like( $tenant,                                             $egress,                                   'and lets the guest reach the NFS server of its host again' );
    like( $tenant,                                             qr{setup-ufw-ratelimits[^\n]*[ ]'3002=7'}, 'and limits the port of a recipe of its host again' );
};

# The usual way to turn on logging for a fleet is one logshipper in _base, which
# every tenant inherits.  The machine runs one rsyslog, so the tenant gets the
# shipping of its host, and an agent of OSSEC when the collector runs a manager.
subtest 'a tenant ships its logs with its host, and runs its agent of OSSEC' => sub {
    my $LOGS   = 'logs.test.test';
    my %fleet  = ( installation => 1, base => { logshipper => { host => $LOGS } }, others => { $LOGS => { ossec => undef } } );
    my $tmpdir = sub {
        my $dir = tempdir( CLEANUP => 1 );
        mkdir "$dir/data";
        mkdir "$dir/data/$LOGS";
        return $dir;
    };

    my ( $err, $domains ) = generate( %fleet, tmpdir => $tmpdir->() );
    is( $err, undef, 'a tenant that inherits the logshipper of _base generates' ) or return diag $err;

    my $makefile = File::Slurper::read_text("$domains/$TENANT/Makefile");
    like( $makefile, qr{^/etc/provisioner/state/global_logshipper:$}m, 'its makefile ships the logs of the machine, as the host does' );
    like( $makefile, qr{^/etc/provisioner/state/global_ossecagent:$}m, 'and runs the agent of the machine' );

    my $wanted = YAML::XS::LoadFile("$domains/$HOST/guest-secrets.yaml");
    ok( $wanted->{'/etc/ossec-client.keys.b64'}, 'the host holds the key of the agent of the machine' );
    $wanted = YAML::XS::LoadFile("$domains/$TENANT/guest-secrets.yaml");
    ok( !exists $wanted->{'/etc/ossec-client.keys.b64'}, 'and the tenant holds none, so its build does not give the agent a new key' );

    ( $err, $domains ) = generate( %fleet, tmpdir => $tmpdir->(), tenant => { nosnap => undef, logshipper => { host => $LOGS, selector => 'auth,authpriv.*' } } );
    ok( $err, 'a tenant that asks for other logs than its host is refused' ) or return;
    like( $err, qr/logshipper/,          'naming the recipe' );
    like( $err, qr/selector/,            'and the setting' );
    like( $err, qr/auth,authpriv[.][*]/, 'and what the tenant asks for' );
    like( $err, qr/[*][.][*]/,           'and what the host ships' );
    ok( !-f "$domains/$TENANT/Makefile", 'and nothing is generated for the tenant' );
};

# The build of a tenant can be the first run of the global half of a recipe on
# its guest, so the secrets of the machine that the global half reads must come
# with it.
subtest 'a tenant places the secrets of its host that the global half of a recipe reads' => sub {
    my $nosnap = Test::MockModule->new('Provisioner::Recipe::nosnap');
    $nosnap->redefine(
        guest_secrets => sub ( $self, $install_dir, $domain, %opts ) {
            return ( "/bogus/$domain.key" => { ref => "secret:bogus/$domain/password", generate => sub { return "the key of $domain\n" } } );
        }
    );
    $nosnap->redefine( render_global => sub { return "true\n" } );

    my $held = sub ($domains) { return YAML::XS::LoadFile("$domains/$TENANT/guest-secrets.yaml") };

    $nosnap->redefine( has_global_template => sub { return 1 } );
    my ( $err, $domains ) = generate();
    is( $err, undef, 'the generation runs to the end' ) or return diag $err;
    ok( $held->($domains)->{"/bogus/$HOST.key"},   'the tenant places the secret that the host has for a recipe with a global half' );
    ok( $held->($domains)->{"/bogus/$TENANT.key"}, 'beside its own' );

    $nosnap->redefine( has_global_template => sub { return 0 } );
    ( $err, $domains ) = generate();
    is( $err, undef, 'the generation runs to the end' ) or return diag $err;
    ok( !exists $held->($domains)->{"/bogus/$HOST.key"}, 'but not the secret of a recipe that has none' );
    ok( $held->($domains)->{"/bogus/$TENANT.key"},       'and still its own' );
};

# cloud-init makes the home of the admin once, from the settings of the host,
# and the recipes of a tenant write the dotfiles of the admin there.
subtest 'the home of the admin on a tenant is the one that its host made' => sub {
    my $tmpdir = tempdir( CLEANUP => 1 );
    my ( $err, $domains ) = generate( tmpdir => $tmpdir, global => { install_dir => '/bogus/hosts' }, host => { adminconfig => { skel => "/bogus/dotfiles" } }, tenant => { adminconfig => { skel => "/bogus/dotfiles" } } );
    is( $err, undef, 'the generation runs to the end' ) or return diag $err;

    my $home = sub ($domain) {
        my ($said) = File::Slurper::read_text("$domains/$domain/t/adminconfig.t") =~ m/is\(\$home,\s*'([^']*)'/;
        return $said;
    };
    is( $home->($HOST),   "/bogus/hosts/$HOST", 'the admin runs the host, so its home is the directory of the host' );
    is( $home->($TENANT), "/bogus/hosts/$HOST", 'and the guest test of the tenant expects the same home' );
};

done_testing;

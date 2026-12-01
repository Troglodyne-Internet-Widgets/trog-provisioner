#!/usr/bin/env perl

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/skills-scratch-config.t - the provisioning-recipes scratch configuration: what
it builds, and what it refuses to take from the installation

=cut

use Test::More;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use YAML::XS();

use FindBin;
use FindBin::libs;
use Trog::Test::Checkout();
Trog::Test::Checkout::only_in_checkout('The skill under .claude/');

use Trog::Hypervisors();
use Trog::Hypervisors::Config();
use Trog::Secrets();

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

require_ok("$FindBin::Bin/../.claude/skills/provisioning-recipes/scripts/scratch_config")
  or BAIL_OUT('the scratch_config script does not load');

# An installation shaped like the real one: a _base naming a credential, a
# recipe set every guest would inherit, and a domain of its own.
sub installation {
    my (%extra) = @_;

    my $source = tempdir( CLEANUP => 1 );
    my $fleet  = delete $extra{fleet};
    File::Slurper::Temp::write_text( "$source/hypervisors.conf", $fleet ) if defined $fleet;
    File::Slurper::Temp::write_binary(
        "$source/recipes.yaml",
        YAML::XS::Dump(
            {
                _base => {
                    _global => {
                        registrar   => { type => 'easydns', key => 'secret:group/entry/field' },
                        libdir      => ['/opt/vendor-recipes'],
                        basedir     => '/bogus',
                        admin_user  => 'operator',
                        admin_gecos => 'The Operator',
                        admin_email => 'operator@test.test',
                        %extra,
                    },
                    letsencrypt => {},
                    auditd      => {},
                },
                'theirs.test.test' => { ntp => {} },
            }
        )
    );

    return $source;
}

sub scratch {
    my (%opts) = @_;

    my $source = delete $opts{source} // installation( mirror => 'http://mirror.test/ubuntu' );
    my $dir    = tempdir( CLEANUP => 1 );

    Trog::Skill::ScratchConfig::build( $source, $dir, %opts );
    return ( YAML::XS::Load( File::Slurper::read_binary("$dir/recipes.yaml") ), $dir );
}

# bin/new_config refuses to build a guest with nobody authorized on it, so a
# scratch configuration has to end up with keys whatever the installation has.
subtest 'somebody is authorized on a scratch guest either way' => sub {
    my $operator = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAoperatorskey operator\n";

    my $source = installation();
    File::Slurper::Temp::write_text( "$source/admin_authorized_keys", $operator );

    my ( undef, $dir ) = scratch( source => $source );
    is( File::Slurper::read_text("$dir/admin_authorized_keys"), $operator, 'the installation keys are copied as they stand' );

    # And an installation nobody has seeded yet still produces a configuration a
    # guest can be built from.  Nothing is lost by the stand-in: what reaches a
    # scratch guest is the domain key, which the ubuntu recipe authorizes on
    # every guest whatever else is in the list.
    my ( undef, $bare ) = scratch( source => installation() );
    like( File::Slurper::read_text("$bare/admin_authorized_keys"), qr/\Assh-/, 'and a throwaway one is minted when it has none' );

    # write_ssh_keypair sets no mode, so without a chmod of our own the umask
    # decides and the private half is readable by anyone on this machine.
    my $mode = ( stat("$bare/scratch_admin_key") )[2] & oct('7777');
    is( sprintf( '%04o', $mode ), '0600', 'with the private half of it kept to ourselves' );
};

subtest 'the base is built here rather than taken from the installation' => sub {
    my ($recipes) = scratch();

    is_deeply( [ sort keys %$recipes ],              ['_base'],   'no domain of the installation comes across' );
    is_deeply( [ sort keys %{ $recipes->{_base} } ], ['_global'], 'and none of its recipe set either' );

    # A guest asked for two recipes was installing a certificate authority and a
    # DNS server, because the installation's _base said every guest gets them.
    ok( !exists $recipes->{_base}{letsencrypt}, 'so a scratch guest gets what new_guest named' );
    ok( !exists $recipes->{_base}{auditd},      'and nothing the fleet happens to give its own' );
};

# The settings of the installation are not a credential and a guest cannot be
# built without them, so they come across while the recipes beside them do not.
subtest 'a scratch guest is configured as a real one is' => sub {
    my ($recipes) = scratch();
    my $global = $recipes->{_base}{_global};

    is( $global->{admin_user}, 'operator', 'the administrator of the installation administers a scratch guest too' );
};

subtest 'nothing it cannot hold a credential for comes with it' => sub {
    my ( $recipes, $dir ) = scratch();

    # The whole reason the store is thrown away: this harness has no way into the
    # real one.  Copying a _base that names secrets meant every scratch guest
    # carried a registrar whose credentials were invented.
    my $yaml = File::Slurper::read_binary("$dir/recipes.yaml");
    unlike( $yaml, qr/secret:/, 'no secret reference survives into the scratch configuration' );
    ok( !exists $recipes->{_base}{_global}{registrar}, 'the registrar in particular does not' );
    ok( !exists $recipes->{_base}{_global}{libdir},    'nor the vendor recipe directories' );
};

subtest 'its data source is its own' => sub {
    my ( $recipes, $dir ) = scratch();

    is( $recipes->{_base}{_global}{data_source}, "$dir/data", 'inside the scratch directory' );
    ok( -d "$dir/data", 'and the directory is there to be read' );
};

subtest 'and so are its domain directories, so that an account that cannot write those of the installation can build a guest' => sub {
    my ( $recipes, $dir ) = scratch();

    is( $recipes->{_base}{_global}{basedir}, "$dir/domains", 'inside the scratch directory, and not the basedir of the installation' );
    ok( -d "$dir/domains", 'and the directory is there to be written' );
};

subtest 'its address pool is the one of the installation, so a real guest cannot take what a scratch one holds' => sub {
    my $source = installation();
    my ( undef, $dir ) = scratch( source => $source );
    my $pool = { addresses => '192.0.2.10 192.0.2.11' };

    my $scratch_address = do {
        local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
        Provisioner::IPPool::assign( 'scratch.test', $pool );
    };
    my $real_address = do {
        local $ENV{TROG_PROVISIONER_CONFIG} = $source;
        Provisioner::IPPool::assign( 'real.test.test', $pool );
    };
    isnt( $real_address, $scratch_address, 'a real guest assigned after a scratch one gets another address' );

    Trog::Skill::ScratchConfig::remove($dir);
    local $ENV{TROG_PROVISIONER_CONFIG} = $source;
    is( Provisioner::IPPool::held_by('real.test.test'), $real_address, 'and the removal of the scratch config leaves the pool of the installation' );
};

subtest 'the mirror is carried over, being the one thing that is not a credential' => sub {
    my ($recipes) = scratch();
    is( $recipes->{_base}{_global}{mirror}, 'http://mirror.test/ubuntu', 'so a scratch build is no slower than a real one' );

    # And nothing invented when the installation has none.
    my ($bare) = scratch( source => installation() );
    ok( !exists $bare->{_base}{_global}{mirror}, 'and none conjured when there is none to take' );
};

# The cache of a guest is the cache of the block of its hypervisor, so a
# scratch configuration sets the blocks that it copies.
subtest 'CPAN suites and a fetch cache, when they are asked for' => sub {
    my $source = installation( fleet => "[hv1]\nlibvirt_uri = qemu:///system\ncache = fleet-cache.test\n\n[hv2]\nlibvirt_uri = qemu+ssh://root\@hv2.test.test/system\n" );
    my $caches = sub { return { Trog::Hypervisors::Config->load("$_[0]/hypervisors.conf")->caches } };

    my ( $recipes, $dir ) = scratch( source => $source );
    ok( !exists $recipes->{_base}{_global}{cpan_notest}, 'suites skipped by default, as on a real guest' );
    is_deeply( $caches->($dir), {}, 'and nothing provisions through a cache unasked, whatever the installation names' );

    ($recipes) = scratch( source => $source, cpan_tests => 1 );
    is( $recipes->{_base}{_global}{cpan_notest}, 0, '--cpan-tests turns the suites on' );

    ( $recipes, $dir ) = scratch( source => $source, cache => 'fetchcache.test', cpan_tests => 1 );
    is_deeply( $caches->($dir), { hv1 => 'fetchcache.test', hv2 => 'fetchcache.test' }, '--cache names it in every block, for every guest' );
    is( $recipes->{_base}{_global}{cpan_notest}, 0, 'and the suites come too' );

    like( exception { scratch( cache => 'fetchcache.test' ) }, qr/has[ ]none[ ]to[ ]copy/, 'with no hypervisors.conf to copy, a cache cannot be named' );
};

# The fleet's cache, as a guest of the installation would use it.  The cache is
# answered by a mock: what is under test is what the configuration does with
# the answer, not the network.
subtest 'the fleet cache, its address and its authority, only when it answers' => sub {
    my $hv     = "libvirt_uri = qemu:///system\n";
    my $source = installation( fleet => "[hv1]\n${hv}cache = 192.0.2.9\n\n[hv2]\n$hv" );
    File::Slurper::Temp::write_text( "$source/fetchcache-ca.crt", "the authority of the fleet\n" );

    my @asked;
    my $answer = { success => 1, status => 200, content => "ok\n" };
    my $http   = Test::MockModule->new('HTTP::Tiny');
    $http->redefine( get => sub { my ( $self, $url, $args ) = @_; push( @asked, "$url via $args->{peer}" ); return {%$answer} } );

    my $fleet = Trog::Skill::ScratchConfig::fleet_cache($source);
    is( $fleet->{address}, '192.0.2.9', 'the address of the cache is the one the installation gives it' );
    like( $asked[0], qr{\Ahttps://[^/]+/fetchcache-status[ ]via[ ]192\.0\.2\.9\z}, 'and it was asked as a guest asks it, at that address' );

    my ( undef, $dir ) = scratch( source => $source, fleet => $fleet );
    is_deeply( { Trog::Hypervisors::Config->load("$dir/hypervisors.conf")->caches }, { hv1 => '192.0.2.9', hv2 => '192.0.2.9' }, 'the guests of every block provision through it, named by address' );
    is( File::Slurper::read_text("$dir/fetchcache-ca.crt"), "the authority of the fleet\n", 'and trust its authority, from the certificate alone' );

    $answer = { success => 0, status => 599, content => "Could not connect to '192.0.2.9:443': Connection refused" };
    @asked  = ();
    like( exception { Trog::Skill::ScratchConfig::fleet_cache($source) }, qr/did[ ]not[ ]answer/, 'a cache that does not answer is refused' );
    is( scalar @asked, 1, 'after one try, because no other host would connect either' );

    $answer = { success => 0, status => 599, content => 'SSL connect attempt failed: certificate verify failed' };
    @asked  = ();
    exception { Trog::Skill::ScratchConfig::fleet_cache($source) };
    ok( @asked > 1, 'a host that the cache does not hold a certificate for is passed over for the next' );

    like(
        exception { Trog::Skill::ScratchConfig::fleet_cache( installation( fleet => "[hv1]\n$hv" ) ) },
        qr/names[ ]a[ ]cache/, 'an installation without a cache has none to give'
    );
    like(
        exception { Trog::Skill::ScratchConfig::fleet_cache( installation( fleet => "[hv1]\n${hv}cache = 192.0.2.9\n\n[hv2]\n${hv}cache = 192.0.2.10\n" ) ) },
        qr/more[ ]than[ ]one[ ]cache/, 'and one whose blocks name two caches has no one to give'
    );
    unlink "$source/fetchcache-ca.crt";
    like( exception { Trog::Skill::ScratchConfig::fleet_cache($source) }, qr/fetchcache-ca\.crt/, 'nor does one without the certificate of its authority' );
};

# A kept hypervisor gets the temporary token that the operator gave, and the
# installation's store, which holds the production one, stays shut.
subtest 'a kept hypervisor gets the temporary token, and the real store is never opened' => sub {
    my $source = installation();
    Trog::Secrets->create(
        "$source/secrets.kdbx", 'the-real-one',
        'secret:solusvm/api/password' => 'the production token',
    );
    File::Slurper::Temp::write_text( "$source/hypervisors.conf", "[node1]\nsolusvm = node.test.test\nsolusvm_token = secret:solusvm/api/password\n" );

    my $dir = tempdir( CLEANUP => 1 );
    my @asked;
    my ( $password, undef, undef, $real, $left_out ) = Trog::Skill::ScratchConfig::build(
        $source, $dir,
        keep      => ['node1'],
        token_for => sub ($ref) { push @asked, $ref; return 'a temporary token' },
    );

    is_deeply( \@asked,   ['secret:solusvm/api/password'], 'the operator is asked for a token for what the kept block names' );
    is_deeply( $real,     ['secret:solusvm/api/password'], 'and the report says which' );
    is_deeply( $left_out, [],                              'and the kept block stays' );

    my %held = Trog::Secrets->lookup( "$dir/secrets.kdbx", $password, token => 'secret:solusvm/api/password' );
    is( $held{token}, 'a temporary token', 'the scratch store holds the temporary token, not the production one' );

    like(
        exception { Trog::Skill::ScratchConfig::build( $source, tempdir( CLEANUP => 1 ) ) }, qr/Every[ ]hypervisor\N+--keep/,
        'without a kept block, a fleet that is all credentials leaves nothing to build on, and it says what to do'
    );
    like(
        exception {
            Trog::Skill::ScratchConfig::build( $source, tempdir( CLEANUP => 1 ), keep => ['bogus'], token_for => sub { 'x' } )
        },
        qr/no[ ]hypervisor[ ]called[ ]bogus/,
        'and a block that is not there cannot be kept'
    );
};

# The usual scratch guest goes to a hypervisor that needs no credential.  The
# store stays shut, and nothing that cannot be reached is left in the fleet for
# bin/provision to choose or for bin/destroy to ask.
subtest 'a hypervisor that needs a credential is left out, unless it is kept' => sub {
    my $source = installation();
    File::Slurper::Temp::write_text( "$source/hypervisors.conf", <<'CONF' );
[local]
libvirt_uri = qemu+ssh://somebody@local.test.test/system
resolvers   = 192.0.2.254
static_nics = br0
gateway_br0 = 192.0.2.254
ip_pool_br0 = 192.0.2.0/26
prefix_br0  = 24

[node1]
solusvm       = node.test.test
solusvm_token = secret:solusvm/api/password

[spare]
libvirt_uri = qemu+ssh://somebody@spare.test.test/system
CONF

    my $dir = tempdir( CLEANUP => 1 );
    my ( undef, $has_fleet, undef, $real, $left_out ) = Trog::Skill::ScratchConfig::build( $source, $dir );

    ok( $has_fleet, 'the fleet comes with it' );
    is_deeply( $left_out, ['node1'], 'without the hypervisor that names a credential, which is said' );
    is_deeply( $real,     [],        'and no token was asked for' );

    my $fleet = Trog::Hypervisors::Config->load("$dir/hypervisors.conf");
    is_deeply( [ $fleet->names ],             [qw{local spare}], 'the others are still there, in their order' );
    is_deeply( [ $fleet->secret_references ], [],                'and the scratch fleet names no secret' );

    my $local = Trog::Hypervisors->load("$dir/hypervisors.conf")->hypervisor('local');
    is( $local->nic_gateway('br0'), '192.0.2.254', 'a scratch guest reaches the network the same way' );
    is_deeply( $local->nic_pool('br0'), { cidr => ['192.0.2.0/26'] }, 'and draws from the same pool, so it cannot take an address a real guest has' );
    ok( !-e "$source/secrets.kdbx", 'the installation has no store here, so nothing could have opened one' );
};

done_testing();

#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Cookbook.t - the catalog: what recipes exist, and what a config for one looks like

=cut

use Test::More;
use Time::HiRes();
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};

use FindBin;
use FindBin::libs;

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Clone();
use Cwd();
use File::Spec();
use File::Temp();
use File::Slurper();
use File::Slurper::Temp();
use YAML::XS();

use Provisioner::Cookbook();
use Trog::Utils();

subtest 'configuration() reads recipes.yaml and the recipes.d beside it' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", <<'YAML' );
_base:
    ntp:
        pool: base.pool
_shared:
    one.test:
        - two.test
one.test:
    ntp:
    mariadb:
        version: '10.11'
YAML

    mkdir "$dir/recipes.d";
    File::Slurper::Temp::write_text( "$dir/recipes.d/two.test.yaml", <<'YAML' );
_base:
    ntp:
        pool: somewhere.else
_shared: {}
two.test:
    ntp:
YAML

    Provisioner::Cookbook->forget();
    my $conf = Provisioner::Cookbook->configuration("$dir/recipes.yaml");

    is( $conf->{_base}{ntp}{pool}, 'base.pool', 'the base survives a domain file that also names one' );
    is_deeply( $conf->{_shared}{'one.test'}, ['two.test'], 'and so does _shared' );
    ok( exists $conf->{'one.test'}, 'the domain in recipes.yaml is there' );
    ok( exists $conf->{'two.test'}, 'and the one in recipes.d' );
    is( $conf->{'one.test'}{mariadb}{version}, '10.11', 'with what it was configured with' );

    is_deeply( Provisioner::Cookbook->configuration("$dir/nosuch.yaml"), {}, 'a configuration that is not there is empty, not fatal' );
};

subtest 'a domain file adds to recipes.yaml rather than overruling it' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "one.test:\n    ntp:\n        pool: base.pool\n" );
    mkdir "$dir/recipes.d";
    File::Slurper::Temp::write_text( "$dir/recipes.d/one.test.yaml", "one.test:\n    ntp:\n        pool: domain.pool\n        iburst: 1\n" );

    Provisioner::Cookbook->forget();
    my $conf = Provisioner::Cookbook->configuration("$dir/recipes.yaml");

    is( $conf->{'one.test'}{ntp}{pool},   'base.pool', 'the value both files carry is the one recipes.yaml gave it' );
    is( $conf->{'one.test'}{ntp}{iburst}, 1,           'and what only the domain file says is added' );
};

subtest 'configuration() is read once and remembered' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "one.test:\n    ntp:\n" );

    Provisioner::Cookbook->forget();
    my $first = Provisioner::Cookbook->configuration("$dir/recipes.yaml");

    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "two.test:\n    ntp:\n" );
    is_deeply( Provisioner::Cookbook->configuration("$dir/recipes.yaml"), $first, 'the file is not re-read under a running command' );

    Provisioner::Cookbook->forget();
    ok( exists Provisioner::Cookbook->configuration("$dir/recipes.yaml")->{'two.test'}, 'and forget() makes it read again' );
};

subtest 'remember() seats what a run resolved, so recipes read that' => sub {

    # The installation's own directory, not a tempdir of its own: domain_config
    # with no configuration reads Trog::Config's path, so seating anywhere else
    # is seating under one key and reading from another.
    my $dir = $ENV{TROG_PROVISIONER_CONFIG};
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "a.test:\n    pdns:\n        api_key: 'secret:g/e/password'\n" );

    Provisioner::Cookbook->forget();
    is( Provisioner::Cookbook->domain_config('a.test')->{pdns}{api_key}, 'secret:g/e/password', 'the file says where the password is' );

    # bin/new_config resolves into a clone, so what it remembered stays the
    # reference -- and a recipe reading a sibling through domain_config rendered
    # that reference into the file meant to authenticate with it.
    my $resolved = { 'a.test' => { pdns => { api_key => 'REAL' } } };
    Provisioner::Cookbook->remember( "$dir/recipes.yaml", $resolved );

    is( Provisioner::Cookbook->domain_config('a.test')->{pdns}{api_key}, 'REAL', 'after seating, a recipe reads what the run resolved' );

    # A copy, not the caller's structure.  bin/new_config seats what it resolved
    # and then keeps editing it -- folding _base into the domain it is building,
    # then deleting _base outright.  Holding the reference meant a later reader
    # lost the inheritance, invisibly for the domain being built and not at all
    # invisibly for a domain layered onto another, which asks about its host.
    $resolved->{'a.test'}{pdns}{api_key} = 'CHANGED-AFTERWARDS';
    delete $resolved->{'a.test'}{pdns}{soa};
    is( Provisioner::Cookbook->domain_config('a.test')->{pdns}{api_key}, 'REAL', 'and editing it afterwards does not reach what was seated' );

    # And it is remembered the way anything else is: keyed by resolved path, and
    # dropped by forget rather than outliving the command that seated it.
    Provisioner::Cookbook->forget();
    is( Provisioner::Cookbook->domain_config('a.test')->{pdns}{api_key}, 'secret:g/e/password', 'and forget() puts it back to what is on disk' );
};

subtest 'template_dirs puts the directory the distro recipe names first' => sub {
    my $base = Provisioner::Cookbook->template_dir;
    is_deeply( Provisioner::Cookbook->template_dirs('ubuntu'), [ "$base/ubuntu", $base ], 'the distro directory, then the generic one' );
    is_deeply( Provisioner::Cookbook->template_dirs(undef),    [$base],                   'and only the generic one with no distro' );

    # The recipe reads its generated files out of template_subdir, so the
    # search path has to name that directory and not the recipe name.
    my $ubuntu = Test::MockModule->new( Provisioner::Cookbook->load('ubuntu') );
    $ubuntu->redefine( template_subdir => sub { return 't_elsewhere' } );
    is( Provisioner::Cookbook->template_dirs('ubuntu')->[0], "$base/t_elsewhere", 'the distro directory is the one template_subdir names' );
};

subtest 'domain_config folds _base into the domain, the way a provision reads it' => sub {
    my $conf = {
        _base => {
            _global    => { user        => 'www-data' },
            autoupdate => { autorestart => '/root/no_autorestart' },
            ntp        => { pool        => 'base.pool' },
        },
        'one.test' => {
            _global => { user   => 'someone-else' },
            ntp     => { iburst => 1 },
            nginx   => {},
        },
    };

    my $one = Provisioner::Cookbook->domain_config( 'one.test', $conf );

    is( $one->{ntp}{pool},   'base.pool', 'what _base configures a recipe with reaches the domain' );
    is( $one->{ntp}{iburst}, 1,           'and what the domain adds is kept' );
    ok( exists $one->{nginx}, 'along with a recipe only the domain asks for' );
    is( $one->{autoupdate}{autorestart}, '/root/no_autorestart', 'and a _base recipe the domain never mentions comes with it' );

    # _global merges the other way round -- the domain's own wins -- so it is
    # not this method's to answer.
    ok( !exists $one->{_global}, 'the global section is not part of it' );

    is_deeply( $conf->{'one.test'}{ntp}, { iburst => 1 }, 'the configuration it was handed is not written into' );

    is_deeply(
        Provisioner::Cookbook->base_config($conf)->{ntp}, { pool => 'base.pool' },
        'with no domain it is what _base says, which is what a domain gets by default'
    );
    is_deeply(
        Provisioner::Cookbook->domain_config( 'nosuch.test', $conf )->{ntp}, { pool => 'base.pool' },
        'and a domain nothing configures gets the same'
    );
};

subtest 'where _base and a domain disagree, the domain wins' => sub {
    my $conf = {
        _base      => { ntp => { pool => 'base.pool', iburst => 1 } },
        'one.test' => { ntp => { pool => 'domain.pool' } },
    };

    # _base is a base of defaults.  It took _base's side until this was fixed,
    # so a domain could not override anything _base named and the value it wrote
    # was discarded without a word -- see the account in domain_config.
    my $one = Provisioner::Cookbook->domain_config( 'one.test', $conf );
    is( $one->{ntp}{pool}, 'domain.pool', 'the domain value is the one that survives' );

    # Key by key, not block for block: saying one thing about a recipe does not
    # throw away everything else _base said about it.
    is( $one->{ntp}{iburst}, 1, 'and the rest of what _base said about that recipe is still there' );
};

subtest 'a list in _base is added to rather than replaced' => sub {
    my $conf = {
        _base      => { adminconfig => { pkgs => [qw{vim tig}] } },
        'one.test' => { adminconfig => { pkgs => ['emacs'] } },
    };

    # Every Hash::Merge behavior concatenates arrays, including the one this
    # used to have, so fixing the precedence did not change this and no
    # precedence could.  Asserted rather than left to be discovered: it is the
    # one place _base does not behave the way the rest of it now does, and it
    # decides whether a list belongs in _base at all.
    is_deeply(
        Provisioner::Cookbook->domain_config( 'one.test', $conf )->{adminconfig}{pkgs},
        [qw{vim tig emacs}],
        'both, in that order'
    );
};

subtest 'a recipe that a domain names with nothing under it gets what _base says' => sub {
    my %accounts = ( probe => { authority => 'ns.test.test', zones => ['one.test.test'] } );
    my $conf     = {
        _base           => { registrar => { accounts => \%accounts }, ntp => { pool => 'base.pool' } },
        'one.test.test' => { registrar => undef,                      ntp => {} },
        'two.test.test' => { nginx     => undef },
    };

    # A bare `registrar:` and `registrar: ~` are both undef, and the docs spell
    # a recipe with no settings that way.  It names the recipe and says nothing
    # about its settings, as {} does, so it must not replace what _base says.
    my $one = Provisioner::Cookbook->domain_config( 'one.test.test', $conf );
    is_deeply( $one->{registrar}, { accounts => \%accounts }, 'a null block inherits the _base block, accounts and all' )
      or diag explain $one->{registrar};
    my $empty = Provisioner::Cookbook->domain_config( 'one.test.test', { %$conf, 'one.test.test' => { registrar => {} } } );
    is_deeply( $one->{registrar}, $empty->{registrar}, 'the same as an empty block' );
    is( $one->{ntp}{pool}, 'base.pool', 'and an empty block still inherits, as it did' );

    # Where _base says nothing about the recipe, there is nothing to inherit.
    # The domain still names it, and readers already take undef as no settings.
    my $two = Provisioner::Cookbook->domain_config( 'two.test.test', $conf );
    ok( exists $two->{nginx}, 'a null block that _base does not configure still names the recipe' );
    is( $two->{nginx}, undef, 'with nothing under it' );

    is( $conf->{'one.test.test'}{registrar}, undef, 'the configuration it was handed is not written into' );
};

subtest 'a null block in a file of recipes.d inherits _base as well' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", <<'YAML' );
_base:
    registrar:
        accounts:
            probe:
                authority: ns.test.test
                zones: [ one.test.test ]
YAML
    mkdir "$dir/recipes.d";

    # What bin/new_guest writes for a recipe that needs nothing.
    File::Slurper::Temp::write_text( "$dir/recipes.d/one.test.test.yaml", "one.test.test:\n    registrar: ~\n" );

    Provisioner::Cookbook->forget();
    my $conf = Provisioner::Cookbook->configuration("$dir/recipes.yaml");
    is_deeply(
        [ sort keys %{ Provisioner::Cookbook->domain_config( 'one.test.test', $conf )->{registrar}{accounts} // {} } ],
        ['probe'], 'the domain sees the account that _base lists'
    );
    Provisioner::Cookbook->forget();
};

subtest 'host_of names the guest a domain is layered onto' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", <<'YAML' );
_shared:
    host.test:
        - tenant.test
        - other.test
host.test:
    pdns:
tenant.test:
    letsencrypt:
alone.test:
    letsencrypt:
YAML

    Provisioner::Cookbook->forget();

    is( scalar Provisioner::Cookbook->host_of('tenant.test'), 'host.test', 'a domain built onto another names that machine' );
    is( scalar Provisioner::Cookbook->host_of('other.test'),  'host.test', 'and so does the second one on it' );

    # The distinction every caller turns on.  A recipe asks this to decide
    # whether to read a sibling's configuration rather than its own, so a domain
    # with a machine of its own has to answer nothing rather than answer itself.
    #
    # scalar, because this returns nothing rather than undef -- in the list is()
    # takes, nothing would vanish and shift the arguments along.
    is( scalar Provisioner::Cookbook->host_of('alone.test'), undef, 'a domain with a machine of its own is layered onto nothing' );
    is( scalar Provisioner::Cookbook->host_of('host.test'),  undef, 'and neither is the host itself' );
    is( scalar Provisioner::Cookbook->host_of(undef),        undef, 'and asking about no domain at all is not fatal' );

    # A configuration to work from rather than the one the environment names:
    # bin/new_config resolved the secrets in its copy and passes that.
    is(
        scalar Provisioner::Cookbook->host_of( 'x.test', { _shared => { 'y.test' => ['x.test'] } } ),
        'y.test',
        'a caller can hand it the configuration it means'
    );

    is( scalar Provisioner::Cookbook->host_of( 'x.test', {} ), undef, 'and one with no _shared layers nothing onto anything' );

    Provisioner::Cookbook->forget();
};

subtest 'machine_of names the guest that runs a domain' => sub {
    my $conf = { _shared => { 'host.test' => ['tenant.test'] } };
    is( Provisioner::Cookbook->machine_of( 'tenant.test', $conf ), 'host.test',  'a tenant runs on its host' );
    is( Provisioner::Cookbook->machine_of( 'host.test',   $conf ), 'host.test',  'the host runs on itself' );
    is( Provisioner::Cookbook->machine_of( 'alone.test',  $conf ), 'alone.test', 'and so does a domain with a machine of its own' );
};

subtest 'configures says whether a name is a domain of this installation' => sub {
    my $conf = { _base => {}, 'guest.test' => { nginx => {} } };
    is( Provisioner::Cookbook->configures( 'guest.test',   $conf ), 1, 'a domain of the configuration is one of ours' );
    is( Provisioner::Cookbook->configures( 'outside.test', $conf ), 0, 'a host that it does not name is outside' );
    is( Provisioner::Cookbook->configures( '_base',        $conf ), 0, 'and a section of the configuration is no domain' );
    is( Provisioner::Cookbook->configures( undef,          $conf ), 0, 'and nor is no name' );
};

subtest 'domains lists each domain of the configuration and no section' => sub {
    my $conf = { _base => {}, _shared => { 'b.test' => ['c.test'] }, 'b.test' => {}, 'a.test' => {}, 'c.test' => {} };
    is_deeply( [ Provisioner::Cookbook->domains($conf) ],             [qw{a.test b.test c.test}], 'every domain, sorted, and neither _base nor _shared' );
    is_deeply( [ Provisioner::Cookbook->domains( { _base => {} } ) ], [],                         'and none when only _base is there' );
};

subtest 'asking about a domain does not configure it' => sub {
    my $conf = { _base => { _global => { cache => 'cache.test' } }, 'cache.test' => { fetchcache => {} } };

    is_deeply( Provisioner::Cookbook->global_config( 'outside.test', $conf ), { cache => 'cache.test' }, 'a domain with no configuration gets the _global of _base' );
    Provisioner::Cookbook->upstream_cycle( 'outside.test', $conf );
    Provisioner::Cookbook->upstream_domains( 'outside.test', $conf );
    Provisioner::Cookbook->named_guests( 'outside.test', $conf );

    is( Provisioner::Cookbook->configures( 'outside.test', $conf ), 0, 'and afterwards it is still not a domain of the configuration, so bin/new_config still refuses it' );
    is_deeply( Provisioner::Cookbook->domain_config( 'outside.test', $conf ), {}, 'and domain_config gives it _base without _global' );
    is( Provisioner::Cookbook->configures( 'outside.test', $conf ), 0, 'which leaves it out of the configuration too' );
};

subtest 'a domain is required, and _base has subs of its own' => sub {
    my $conf = { _base => { _global => { cache => 'cache.test' }, ntp => { pool => 'base.pool' } } };

    foreach my $sub (qw{domain_config global_config globals}) {
        like( exception { Provisioner::Cookbook->$sub( undef, $conf ) }, qr/\A$sub[ ]needs[ ]a[ ]domain[.][ ]+base_\w+[ ]returns/, "$sub dies with no domain, and names the sub for _base" );
    }
    is_deeply( Provisioner::Cookbook->base_config($conf), { ntp => { pool => 'base.pool' } }, 'base_config is _base without its _global' );
    is_deeply( Provisioner::Cookbook->base_global($conf), { cache => 'cache.test' },          'base_global is the _global of _base' );
    is_deeply( Provisioner::Cookbook->base_config( {} ),  {},                                 'and both are empty when there is no _base' );
    is_deeply( Provisioner::Cookbook->base_global( {} ),  {},                                 'the second as well' );
};

subtest 'helo_name_of is one name for the machine, whatever domain asks' => sub {
    my $conf = { 'mx.test' => { mail => {} } };
    is( Provisioner::Cookbook->helo_name_of( 'mx.test', $conf ), 'mail.mx.test', 'a guest of its own that runs mail announces the mail name of its domain' );

    $conf = { _shared => { 'mx.test' => [ 'a.test', 'b.test' ] }, 'mx.test' => { nginx => {} }, 'a.test' => { mail => {} }, 'b.test' => { mail => {} } };
    is( Provisioner::Cookbook->helo_name_of( 'a.test', $conf ), 'mx.test', 'a tenant on a host that runs no mail announces the name of the host' );
    is( Provisioner::Cookbook->helo_name_of( 'b.test', $conf ), 'mx.test', 'and so does every other tenant there' );

    $conf->{'mx.test'}{mail} = {};
    is( Provisioner::Cookbook->helo_name_of( 'a.test', $conf ), 'mail.mx.test', 'and on a host that runs mail, the mail name of the host' );

    $conf = { _base => { mail => {} }, 'mx.test' => { nginx => {} } };
    is( Provisioner::Cookbook->helo_name_of( 'mx.test', $conf ), 'mail.mx.test', 'mail named in _base counts, because the machine runs it' );
};

subtest 'the data source, and a domain inside it' => sub {
    my $conf = {
        _base       => { _global => { data_source => '/opt/data', install_dir => '/opt/domains' } },
        'one.test'  => { ntp     => {} },
        'own.test'  => { _global => { install_dir => '/srv' } },
        'none.test' => { ntp     => {} },
    };

    is( Provisioner::Cookbook->data_dir( 'one.test', $conf ), '/opt/data/one.test', 'the directory a domain owns under the source' );

    # Where a domain contradicts _base, the domain's is the answer a provision
    # would use, _base being a base of defaults.
    is( Provisioner::Cookbook->install_dir( 'own.test', $conf ), '/srv',         'a domain can put its install dir somewhere else' );
    is( Provisioner::Cookbook->install_dir( 'one.test', $conf ), '/opt/domains', 'without disturbing what _base said for the rest' );

    is( Provisioner::Cookbook->data_dir( undef,      $conf ), undef, 'no domain, no directory' );
    is( Provisioner::Cookbook->data_dir( 'one.test', {} ),    undef, 'and none when nothing says where the data source is' );
};

subtest 'admin_home: the directory of the domain when the admin runs it' => sub {
    my %g = ( admin_user => 'boss', install_dir => '/bogus/hosts', domain => 'one.test' );

    is( Provisioner::Cookbook->admin_home( %g, user => 'boss' ), '/bogus/hosts/one.test', 'the admin is the user' );
    is( Provisioner::Cookbook->admin_home(%g),                   '/bogus/hosts/one.test', 'and no user means the admin, as validate says' );
    is( Provisioner::Cookbook->admin_home( %g, user => 'svc' ),  '/home/boss',            'a service user runs the domain, so the admin lives under /home' );

    is( Provisioner::Cookbook->admin_home( %g, install_dir => undef ), '/home/boss', 'no install_dir, no directory of the domain to be the home' );
    is( Provisioner::Cookbook->admin_home( %g, domain      => undef ), '/home/boss', 'and the same without a domain' );
    is_deeply( [ Provisioner::Cookbook->admin_home( %g, admin_user => undef ) ], [], 'and nothing at all without an admin' );
};

subtest 'the shelf has the recipes on it' => sub {
    my @names = Provisioner::Cookbook->names();

    ok( scalar @names > 20, 'there are a good few' );
    is_deeply( [ sort @names ], \@names, 'sorted, so a listing is stable' );
    ok( ( grep { $_ eq 'mariadb' } @names ), 'mariadb is one of them' );

    # It lives in lib/Provisioner/, not lib/Provisioner/Recipe/, because
    # everything in the latter is discovered and loaded as a recipe.
    ok( !( grep { $_ eq 'Cookbook' } @names ), 'and the cookbook is not a recipe' );
};

subtest 'has() and load()' => sub {
    ok( Provisioner::Cookbook->has('ntp'),           'a real one' );
    ok( !Provisioner::Cookbook->has('nosuchrecipe'), 'and one that is not' );

    # Nothing that could reach the filesystem outside the recipe directory.
    ok( !Provisioner::Cookbook->has('../Cookbook'), 'no traversal' );
    ok( !Provisioner::Cookbook->has(undef),         'no undef' );
    ok( !Provisioner::Cookbook->has(''),            'no empty string' );

    is( Provisioner::Cookbook->load('ntp'), 'Provisioner::Recipe::ntp', 'loads and names the class' );
    isa_ok( Provisioner::Cookbook->load('ntp'), 'Provisioner::Recipe' );

    my $err = exception { Provisioner::Cookbook->load('nosuchrecipe') };
    like( $err, qr/No[ ]recipe[ ]named[ ]'nosuchrecipe'/, 'says which name it did not know' );
    like( $err, qr/bin\/recipes/,                         'and where to find the ones it does' );
};

subtest 'abstract() reads the file rather than loading it' => sub {
    like( Provisioner::Cookbook->abstract('ntp'), qr/\S/, 'ntp says what it is for' );
    is( Provisioner::Cookbook->abstract('nosuchrecipe'), undef, 'and a missing one says nothing' );

    my @missing = grep { local ($_) = $_; !defined Provisioner::Cookbook->abstract($_) } Provisioner::Cookbook->names();
    is_deeply( \@missing, [], 'every recipe has an ABSTRACT line' ) or diag "no abstract: @missing";
};

subtest 'properties() reads what the validator reads, and nothing else' => sub {
    is_deeply( Provisioner::Cookbook->properties( { properties => { a => {} } } ), { a => {} }, 'properties' );

    # Deliberately not 'parameters'.  OpenAPIv3 ignores it, so offering those
    # fields in a scaffold would claim the recipe checks something it does not.
    is_deeply( Provisioner::Cookbook->properties( { parameters => { b => {} } } ), {}, 'not parameters' );
    is_deeply( Provisioner::Cookbook->properties( {} ),                            {}, 'neither' );
    is_deeply( Provisioner::Cookbook->properties(undef),                           {}, 'nothing at all' );
};

# --- Scaffolding -------------------------------------------------------------
# Against a made-up recipe, so that editing a real one cannot quietly change
# what these assert.
{

    package Provisioner::Recipe::t_scaffold;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA) -- a class declared in the test, with no file behind it

    sub args {
        return (
            type       => 'object',
            required   => [qw{needed defaulted nested listed filled}],
            properties => {
                needed    => { type => 'string' },
                defaulted => { type => 'string', default => 'a default' },
                optional  => { type => 'string' },
                opt_dflt  => { type => 'string', default => 'optional default' },
                listed    => { type => 'array',  items   => { type => 'string' } },
                nested    => {
                    type       => 'object',
                    required   => [qw{inner}],
                    properties => {
                        inner    => { type => 'string' },
                        inner_op => { type => 'string' },
                    },
                },
                bag => { type => 'object', additionalProperties => { type => 'string' } },

                # Only additionalProperties, as grubconf's grub_vars: nothing to
                # scaffold through, and it may not be empty.
                filled => { type => 'object', minProperties => 1, additionalProperties => { type => 'string' } },

                # Answered by whatever builds the guest rather than by an
                # operator: the storage volume it made, the MAC it assigned.
                computed => { type => 'string', readOnly => 1 },
            },
        );
    }
}

sub scaffold_of {
    my (%opts) = @_;
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { 'Provisioner::Recipe::t_scaffold' } );
    return Provisioner::Cookbook->scaffold( 't_scaffold', %opts );
}

subtest 'a scaffold is the smallest thing that could work' => sub {
    my ( $config, @todo ) = scaffold_of();

    is( $config->{defaulted}, 'a default',                        'a required field with a default gets it' );
    is( $config->{needed},    Provisioner::Cookbook->PLACEHOLDER, 'and one without gets a placeholder' );

    ok( !exists $config->{optional}, 'optional fields are left out' );
    ok(
        !exists $config->{opt_dflt},
        'including ones with defaults, so the recipe default keeps applying rather than being frozen here'
    );

    is_deeply(
        $config->{nested}, { inner => Provisioner::Cookbook->PLACEHOLDER },
        'a required object is scaffolded through, required fields only'
    );
    is_deeply( $config->{listed}, [ Provisioner::Cookbook->PLACEHOLDER ], 'an array gets one item to copy' );
    is( $config->{filled}, Provisioner::Cookbook->PLACEHOLDER, 'a required map that may not be empty gets a placeholder' );

    is_deeply(
        [ sort @todo ], [qw{t_scaffold.filled t_scaffold.listed[0] t_scaffold.needed t_scaffold.nested.inner}],
        'and the paths that need a human come back, defaults not among them'
    );
};

subtest 'all => 1 is the full menu' => sub {
    my ($config) = scaffold_of( all => 1 );

    is( $config->{opt_dflt},         'optional default',                 'optional fields appear, with their defaults' );
    is( $config->{optional},         Provisioner::Cookbook->PLACEHOLDER, 'and without' );
    is( $config->{nested}{inner_op}, Provisioner::Cookbook->PLACEHOLDER, 'through nested objects too' );
    ok( !exists $config->{bag}, 'but a map that may be empty is left out, since nothing in it can be offered' );
};

subtest 'a readOnly field is never offered to fill in' => sub {
    my ($full) = scaffold_of( all => 1 );
    ok( !exists $full->{computed}, 'not even on the full menu, whatever builds the guest having answered it already' );

    my ( $config, @todo ) = scaffold_of();
    ok( !exists $config->{computed},                      'nor in the smallest thing that could work' );
    ok( !( grep { index( $_, 'computed' ) >= 0 } @todo ), 'and not among the paths that need a human' );
};

subtest 'provided fields are left alone' => sub {

    # There is nothing to fill in when _base supplies it, and asking is how a
    # generated file grows a field pinning what the fleet was meant to decide.
    my ( $config, @todo ) = scaffold_of( provided => { needed => 'from _base' } );

    ok( !exists $config->{needed},                      'not written' );
    ok( !( grep { index( $_, 'needed' ) >= 0 } @todo ), 'and not asked about' );
    is( $config->{defaulted}, 'a default', 'the rest is unaffected' );
};

subtest 'a recipe that needs nothing gets nothing' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { 'Provisioner::Recipe' } );    # args() returns ()

    my ( $config, @todo ) = Provisioner::Cookbook->scaffold('anything');
    is( $config, undef, 'undef, which is how the config files spell it: a bare key' );
    is_deeply( \@todo, [], 'and nothing to do' );
};

# A dependency graph made up here too, so that editing a real recipe cannot
# quietly change what these assert.  t_requirer wants three things: one nothing
# supplies, one it supplies itself, and an interface the depsolver resolves.
{

    package Provisioner::Recipe::t_requirer;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA) -- a class declared in the test, with no file behind it

    sub required_recipes {
        return (
            t_dep       => sub { () },
            t_satisfied => sub { ( needed => 'from the requirer' ) },
        );
    }
}

{

    package Provisioner::Recipe::t_dep;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_deep => sub { () } );
    }
    sub args { return ( type => 'object', required => [qw{secret}], properties => { secret => { type => 'string' } } ) }
}

{

    package Provisioner::Recipe::t_loner;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub exclusive_with { return qw{t_deep} }
}

{

    package Provisioner::Recipe::t_satisfied;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub args { return ( type => 'object', required => [qw{needed}], properties => { needed => { type => 'string' } } ) }
}

{

    package Provisioner::Recipe::t_deep;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub args { return ( type => 'object', required => [qw{buried}], properties => { buried => { type => 'string' } } ) }
}

{

    package Provisioner::Recipe::t_thrower;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    # What tcms does: builds a path out of options bin/new_config passes to the
    # sub and this walk has none of.
    sub required_recipes {
        return ( t_dep => sub { die "no install_dir to build a path from\n" } );
    }
}

{

    package Provisioner::Recipe::t_reader;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    # What its sub was handed, for the test to read.
    our %handed;

    sub required_recipes {
        return ( t_satisfied => sub { %handed = @_; return ( needed => 'x' ) } );
    }
}

# Two recipes that require one more, which asks for a list of its dependency.
# The walk visits t_lister once for each of them.
{

    package Provisioner::Recipe::t_pair;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_left => sub { () }, t_right => sub { () } );
    }
}

{

    package Provisioner::Recipe::t_left;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_lister => sub { () } );
    }
}

{

    package Provisioner::Recipe::t_right;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_lister => sub { () } );
    }
}

{

    package Provisioner::Recipe::t_lister;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_listed => sub { ( items => ['once'] ) } );
    }
}

{

    package Provisioner::Recipe::t_listed;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)
}

{

    package Provisioner::Recipe::t_cycle_a;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_cycle_b => sub { () } );
    }
}

{

    package Provisioner::Recipe::t_cycle_b;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_cycle_c => sub { () } );
    }
}

{

    package Provisioner::Recipe::t_cycle_c;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_cycle_a => sub { ( from_c => 'said by c' ) } );
    }
}

{

    package Provisioner::Recipe::t_self;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub required_recipes {
        return ( t_self => sub { ( names => ['its own'] ) } );
    }
}

{

    package Provisioner::Recipe::t_both;
    our @ISA = ('Provisioner::Recipe');    ## no critic (ClassHierarchies::ProhibitExplicitISA)

    sub served_names {
        return ('www.d.test');
    }

    sub rate_limits {
        return ( 8443 => 64 );
    }

    sub required_recipes {
        return (
            letsencrypt => sub { ( certificate_readers => ['t_both'] ) },
            ufw         => sub { ( rate_limits         => { 8443 => 128 } ) },
        );
    }
}

sub dependencies_of {
    my ( $named, %opts ) = @_;
    my $mock = Test::MockModule->new('Provisioner::Cookbook');

    # By name, because this fixture has several recipes in it rather than one.
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );

    # A domain is required rather than defaulted, so a caller with no real one
    # says which bogus one it means.
    return Provisioner::Cookbook->scaffold_dependencies( $named, domain => 'd.test', %opts );
}

subtest 'a dependency nobody named still says what it wants' => sub {
    my ( $blocks, @todo ) = dependencies_of( ['t_requirer'] );

    is_deeply( $blocks->{t_dep}, { secret => Provisioner::Cookbook->PLACEHOLDER }, 'a block to hold the value' );
    ok( ( grep { $_ eq 't_dep.secret' } @todo ), 'and the path comes back to be printed' ) or diag "todo: @todo";
};

subtest 'what the requirer supplies is not asked for twice' => sub {
    my ( $blocks, @todo ) = dependencies_of( ['t_requirer'] );

    ok( !exists $blocks->{t_satisfied}, 'no block for a dependency its requirer covered' );
    is_deeply( [ grep { m/\At_satisfied/ } @todo ], [], 'and nothing to fill in for it' );
};

subtest 'the walk reaches a dependency of a dependency' => sub {
    my ( $blocks, @todo ) = dependencies_of( ['t_requirer'] );

    is_deeply( $blocks->{t_deep}, { buried => Provisioner::Cookbook->PLACEHOLDER }, 'reached through t_dep' );
    ok( ( grep { $_ eq 't_deep.buried' } @todo ), 'and reported with the rest' );
};

subtest 'recipes_with names every recipe that the guest is built from' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );

    my @recipes = Provisioner::Cookbook->recipes_with( ['t_requirer'], domain => 'd.test' );
    is_deeply( [ sort @recipes ], [qw{mailsender t_deep t_dep t_requirer t_satisfied}], 'the recipe named, what it requires, and what that requires, with mailsender, which every recipe requires' ) or diag "got: @recipes";
};

subtest 'needs_recipe holds the machine of a domain to what it holds another guest to' => sub {
    my %configured = ( 'ns.test'     => { pdns => {} } );
    my %host       = ( 'tenant.test' => 'web.test' );
    my $mock       = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $configured{$domain} // {} } );
    $mock->redefine( host_of       => sub { my ( undef, $domain ) = @_; return $host{$domain} } );

    my $needs = sub {
        my @args = @_;
        return exception { Provisioner::Cookbook->needs_recipe( @args, 'pdns', 'the authority' ) }
    };
    is( $needs->( 'web.test',    'ns.test' ),    undef,                                                                                                     'a guest that runs the recipe passes' );
    is( $needs->( 'web.test',    'other.test' ), "web.test names other.test as the authority, but other.test runs no pdns in this installation.\n",         'another guest that does not is refused' );
    is( $needs->( 'web.test',    'web.test' ),   "web.test is the authority, but runs no pdns.  Add pdns to web.test.\n",                                   'and so is the domain itself, told what to add' );
    is( $needs->( 'tenant.test', 'web.test' ),   "tenant.test is on web.test, which is the authority, but web.test runs no pdns.  Add pdns to web.test.\n", 'and the host of a tenant, told where to add it' );
};

subtest 'a required_recipes sub always gets the domain and install_dir' => sub {

    dependencies_of( ['t_reader'] );
    is( $Provisioner::Recipe::t_reader::handed{domain},      'd.test',     'the domain it was called for, which no _global can name' );
    is( $Provisioner::Recipe::t_reader::handed{install_dir}, '/opt/hosts', 'and the default install_dir, when _global names none' );

    dependencies_of( ['t_reader'], global_config => { install_dir => '/srv' } );
    is( $Provisioner::Recipe::t_reader::handed{install_dir}, '/srv', 'but what _global says wins' );
};

subtest 'resolve_dependencies closes the list over what its recipes require' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );

    my %conf = ( t_requirer => {} );
    my ( $modules, $builders, $required_by ) = Provisioner::Cookbook->resolve_dependencies(
        modules     => ['t_requirer'],
        domain_conf => \%conf,
        distro      => 'ubuntu',
        provisioner => {
            template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
            output_dir    => File::Temp::tempdir( CLEANUP => 1 ),
        },
        domain => 'd.test',
    );

    ok( ( grep { $_ eq 't_dep' } @$modules ),  'what a recipe requires is added to the list' );
    ok( ( grep { $_ eq 't_deep' } @$modules ), 'and what that one requires in turn' );

    # The point of doing this once rather than twice: the dependency ends up
    # configured out of what asked for it, not merely present.
    is( $conf{t_satisfied}{needed}, 'from the requirer', 'and is configured out of what asked for it' );

    # Returned rather than rebuilt: bin/new_config uses these same objects for
    # the is_module filter, the tenancy check and the render loop.
    ok( $builders->{t_dep}, 'the builders come back for the caller to reuse' );

    # The order is the build's, and it is the whole reason a dependency is named
    # again every time something requires it: lastuniq keeps the last mention,
    # which puts it after everything that dragged it in.  A fragment may not
    # assume its dependency has already run, and grafanasyslog creates its paths
    # root-owned because of it -- so an inversion here breaks a guest rather
    # than a test.
    my %at;
    my $i = 0;
    $at{$_} = $i++ for @$modules;

    cmp_ok( $at{t_requirer}, '<', $at{t_dep},  'a dependency comes after the recipe that required it' );
    cmp_ok( $at{t_dep},      '<', $at{t_deep}, 'and one reached through it comes after that' );

    is( scalar @$modules, scalar keys %at, 'and the list comes back deduplicated, so callers need not' );

    # bin/new_config makes these the order-only prerequisites of the makefile, which
    # are the order under make -j.  Each must agree with the list, or make
    # would be told two orders at once.
    is_deeply( $required_by->{t_dep},  ['t_requirer'], 'what requires what comes back too' );
    is_deeply( $required_by->{t_deep}, ['t_dep'],      'one level at a time' );
    ok( !exists $required_by->{t_requirer}, 'and a recipe nothing required has no entry' );
    foreach my $dep ( sort keys %$required_by ) {
        for my $item ( @{ $required_by->{$dep} } ) { cmp_ok( $at{$item}, '<', $at{$dep}, "$item comes before $dep in the list as well" ); }
    }
};

subtest 'a recipe visited twice asks for its list once' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );

    my %conf = ( t_pair => {} );
    Provisioner::Cookbook->resolve_dependencies(
        modules     => ['t_pair'],
        domain_conf => \%conf,
        distro      => 'ubuntu',
        provisioner => {
            template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
            output_dir    => File::Temp::tempdir( CLEANUP => 1 ),
        },
        domain => 'd.test',
    );

    # nginx dies on a name that two of its sites list, so a repeat reads as two
    # recipes that claim one name.
    is_deeply( $conf{t_listed}{items}, ['once'], 'what t_lister asked for is there once, though both t_left and t_right required it' )
      or diag explain $conf{t_listed};
};

subtest 'recipes that require each other are resolved, in the order they were found' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );

    my %provisioner = (
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => File::Temp::tempdir( CLEANUP => 1 ),
    );

    # A cycle sent the walk round it for ever, so an alarm turns that into a
    # failure.
    local $SIG{ALRM} = sub { die "went round the cycle\n" };
    Time::HiRes::alarm(10);
    my %conf = ( t_cycle_a => {} );
    my ( $modules, undef, $required_by ) = Provisioner::Cookbook->resolve_dependencies( modules => ['t_cycle_a'], domain_conf => \%conf, distro => 'ubuntu', provisioner => \%provisioner, domain => 'd.test' );
    Time::HiRes::alarm(0);

    is_deeply( $modules, [qw{t_cycle_a t_cycle_b t_cycle_c mailsender}], 'each comes after the one that found it, and mailsender, which each requires, after all of them' );
    is( $conf{t_cycle_a}{from_c}, 'said by c', 'and the requirement that closes the cycle still configures its dependency' );
    ok( !$required_by->{t_cycle_a}, 'but does not order it, because make would get two orders at once' );

    Time::HiRes::alarm(10);
    %conf = ( t_self => {} );
    ($modules) = Provisioner::Cookbook->resolve_dependencies( modules => ['t_self'], domain_conf => \%conf, distro => 'ubuntu', provisioner => \%provisioner, domain => 'd.test' );
    Time::HiRes::alarm(0);

    is_deeply( $modules,             [qw{t_self mailsender}], 'a recipe that requires itself is there once' );
    is_deeply( $conf{t_self}{names}, ['its own'],             'and configures itself' );
};

subtest 'a dependency that the base class and the recipe both name gets what each asks' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return $name eq 't_both' ? "Provisioner::Recipe::$name" : $mock->original('load')->(@_) } );
    my %provisioner = (
        distro        => 'ubuntu',
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => File::Temp::tempdir( CLEANUP => 1 ),
    );
    my %conf = ( t_both => {} );
    Provisioner::Cookbook->resolve_dependencies( modules => ['t_both'], domain_conf => \%conf, distro => 'ubuntu', provisioner => \%provisioner, domain => 'd.test' );

    is_deeply( $conf{letsencrypt}{hostnames},           ['www.d.test'], 'what the base class asks' );
    is_deeply( $conf{letsencrypt}{certificate_readers}, ['t_both'],     'and what the recipe asks' );
    is( $conf{ufw}{rate_limits}{8443}, 128, 'where both set one value, the recipe wins' );
};

subtest 'the same configuration comes back in the same order every run' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );

    my ($modules) = Provisioner::Cookbook->resolve_dependencies(
        modules     => ['t_requirer'],
        domain_conf => { t_requirer => {} },
        distro      => 'ubuntu',
        provisioner => {
            template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
            output_dir    => File::Temp::tempdir( CLEANUP => 1 ),
        },
        domain => 'd.test',
    );

    my %at;
    my $i = 0;
    $at{$_} = $i++ for @$modules;

    # t_requirer names both of these, so nothing but the walk decides which lands
    # first.  Taken in hash order that was a different answer in every process,
    # and the makefile built from this list came out with its targets in a
    # different sequence on each run of an unchanged configuration.
    cmp_ok( $at{t_dep}, '<', $at{t_satisfied}, 'two recipes required by one are placed in lexical order' );
};

# Configuring a dependency explicitly: a block inside a recipe's stanza, named
# for a recipe it requires.  See docs/CONFIGURATION.md.
subtest 'a dependency configured inside its requirer is lifted out of the stanza' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );

    my $out  = File::Temp::tempdir( CLEANUP => 1 );
    my %conf = ( t_requirer => { t_dep => { secret => 'said here' }, t_nonsense => { x => 1 } } );

    Provisioner::Cookbook->resolve_dependencies(
        modules     => ['t_requirer'],
        domain_conf => \%conf,
        distro      => 'ubuntu',
        provisioner => {
            template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
            output_dir    => $out,
        },
        domain => 'd.test',
    );

    is( $conf{t_dep}{secret}, 'said here', 'what the stanza said reaches the dependency' );
    ok( !exists $conf{t_requirer}{t_dep}, 'and is gone from the requirer, which declares no such field' );

    # The other half, and what makes that lifting load-bearing: a block named for
    # a recipe this one does not require is left where it was written, and a
    # schema that refuses what it does not declare is what says so.  It used to
    # travel to the templates and configure nothing.
    ok( exists $conf{t_requirer}{t_nonsense}, 'a block naming a recipe it does not require stays put' );
    like(
        exception {
            'Provisioner::Recipe::t_requirer'->new( template_dirs => ['templates'], output_dir => $out )->validate( %{ $conf{t_requirer} }, domain => 'd.test' );
        },
        qr/t_nonsense/,
        'so the refusal names it, rather than the build ignoring it'
    );
};

subtest 'two recipes that cannot share a domain are refused, however they got there' => sub {
    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( load => sub { my ( undef, $name ) = @_; return "Provisioner::Recipe::$name" } );
    my $resolve = sub {
        my (@named) = @_;
        return Provisioner::Cookbook->resolve_dependencies(
            modules     => \@named,
            domain_conf => { t_dep => { secret => 'x' } },
            distro      => 'ubuntu',
            provisioner => { template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => File::Temp::tempdir( CLEANUP => 1 ) },
            domain      => 'd.test',
        );
    };

    # t_deep comes in two levels down, through t_requirer and then t_dep.
    my $err = exception { $resolve->(qw{t_loner t_requirer}) };
    $err //= q{};
    like( $err, qr/d[.]test[ ]has[ ]both[ ]t_loner[ ]and[ ]t_deep/, 'a domain with both is refused' );
    like( $err, qr/t_deep[ ][(]required[ ]by[ ]t_dep[)]/,           'saying what brought in the one that nobody named' );

    is( exception { $resolve->(qw{t_loner}) },    undef, 'either alone is fine' );
    is( exception { $resolve->(qw{t_requirer}) }, undef, 'and so is the other' );

    # A machine is wider than a domain, so a pair that cannot share a machine
    # cannot share a domain either.
    my $loner = Test::MockModule->new( 'Provisioner::Recipe::t_loner', no_auto => 1 );
    $loner->redefine( exclusive_with            => sub { return () } );
    $loner->redefine( exclusive_on_machine_with => sub { return qw{t_deep} } );
    $err = exception { $resolve->(qw{t_loner t_requirer}) };
    $err //= q{};
    like( $err, qr/d[.]test[ ]has[ ]both[ ]t_loner[ ]and[ ]t_deep/, 'a domain with a pair that cannot share a machine is refused too' );
    like( $err, qr/cannot[ ]be[ ]on[ ]one[ ]machine/,               'and told that the pair cannot share a machine' );
    $loner->unmock_all();

    $mock->unmock('load');
    is_deeply( [ Provisioner::Cookbook->load('nginxdirindex')->exclusive_with() ],         [qw{nginxproxy}], 'nginxdirindex and nginxproxy both write the vhost of the domain' );
    is_deeply( [ Provisioner::Cookbook->load('mailrelay')->exclusive_on_machine_with() ],  [qw{mail}],       'mailrelay and mail both answer port 25 of the machine' );
    is_deeply( [ Provisioner::Cookbook->load('ossecagent')->exclusive_on_machine_with() ], [qw{ossec}],      'the packages of the OSSEC agent and manager conflict' );
};

subtest 'a recipe the caller already named is left to the caller' => sub {
    my ($blocks) = dependencies_of( [qw{t_requirer t_dep}] );

    ok( !exists $blocks->{t_dep}, 'no second block for a recipe already scaffolded' );
    ok( exists $blocks->{t_deep}, 'though what that one requires is still followed' );
};

subtest 'a recipe that cannot say what it wants is named, not skipped' => sub {
    my $err = exception { dependencies_of( ['t_thrower'] ) };

    # Its sub reads a global it was not handed.  Skipping the dependency would
    # leave a build that refuses later for a reason nothing here mentioned, so
    # both this and bin/new_config stop and say which recipe could not answer.
    ok( $err, 'the walk refuses rather than carrying on without it' );

    # First, that the refusal is the one this wrote.  warnings FATAL => 'all'
    # makes an uninitialized value in the message itself the exception, so a
    # missing domain replaced the whole sentence with a complaint about the line
    # building it -- and the three assertions below merely said "doesn't match",
    # never that there was no message to match against.
    unlike( $err, qr/uninitialized/, 'and the refusal is a sentence, not a warning from building one' );

    like( $err, qr/t_thrower/,              'naming the recipe that could not answer' );
    like( $err, qr/t_dep/,                  'and what it was asked about' );
    like( $err, qr/_global[ ]in[ ]recipes/, 'and where the configuration it wanted comes from' );

    # And a caller that named no domain at all is refused rather than defaulted
    # into.  Depsolving without knowing what is being provisioned is not a state
    # to carry on from, and a plausible-looking stand-in would hide it.
    my $nameless = exception {
        Provisioner::Cookbook->resolve_dependencies( modules => ['t_requirer'], domain_conf => {} );
    };
    like( $nameless, qr/needs[ ]the[ ]domain/, 'a walk with no domain is refused outright' );
};

subtest 'defaults are copied, not shared' => sub {
    my ($one) = scaffold_of();
    my ($two) = scaffold_of();
    push @{ $one->{listed} }, 'mutated';
    is( scalar @{ $two->{listed} }, 1, 'one scaffold cannot reach into the next' );
};

# --- Finding what is left ----------------------------------------------------
subtest 'placeholders_in walks the whole structure' => sub {
    my $ph = Provisioner::Cookbook->PLACEHOLDER;

    is_deeply(
        [
            Provisioner::Cookbook->placeholders_in(
                {
                    mariadb => { root_pw => $ph, version => '10.11', flags => [ 'ok', $ph ] },
                    ufw     => undef,
                    nested  => { a => { b => $ph } },
                }
            )
        ],
        [qw{mariadb.flags[1] mariadb.root_pw nested.a.b}],
        'hashes, arrays and undefs alike'
    );

    is_deeply(
        [ Provisioner::Cookbook->placeholders_in( { a => 1, b => 'fine' } ) ], [],
        'and says nothing when there is nothing left'
    );

    is_deeply( [ Provisioner::Cookbook->placeholders_in($ph) ], [''], 'a bare placeholder is its own path' );
};

subtest 'every real recipe can be loaded and scaffolded' => sub {

    my @broken;
    foreach my $name ( Provisioner::Cookbook->names() ) {
        eval {
            Provisioner::Cookbook->scaffold($name);
            Provisioner::Cookbook->spec($name);
            1;
        } or push @broken, "$name: $@";
    }
    is_deeply( \@broken, [], 'all of them' ) or diag join "\n", @broken;
};

subtest 'no recipe declares its fields somewhere the validator will not look' => sub {

    # An object schema spells its fields "properties".  Spell it "parameters"
    # and OpenAPIv3 skips the lot: the recipe looks validated, accepts anything,
    # and says nothing.  Seven did.  This is why they do not any more.
    my @wrong;
    foreach my $name ( Provisioner::Cookbook->names() ) {
        my %spec = Provisioner::Cookbook->spec($name);
        push @wrong, map { "$name: $_" } stray_parameters( \%spec );
    }
    is_deeply( \@wrong, [], 'every schema says properties' ) or diag join "\n", @wrong;
};

# Anywhere in a schema that a "parameters" key sits where "properties" belongs.
sub stray_parameters {
    my ($node) = @_;

    return map { $_->[0] eq q{} ? '(top level)' : $_->[0] }
      grep { ref ${ $_->[1] } eq 'HASH' && exists ${ $_->[1] }->{parameters} } Trog::Utils::slots_in( \$node );
}

subtest 'where a domain lives is _global to say, not the data recipe' => sub {
    my $conf = {
        _base        => { _global => { install_dir => '/srv/domains', data_source => '/srv/data' } },
        'own.test'   => { _global => { install_dir => '/elsewhere' } },
        'plain.test' => {},
    };

    is( Provisioner::Cookbook->install_dir( 'plain.test', $conf ), '/srv/domains', 'what _base says' );
    is( Provisioner::Cookbook->install_dir( 'own.test',   $conf ), '/elsewhere',   'and a domain may say otherwise' );
    is( Provisioner::Cookbook->data_source( 'plain.test', $conf ), '/srv/data', 'likewise the source' );

    # The older spelling is gone rather than deprecated: nothing reads `to` or
    # `from` under data, so a configuration saying only those gets the default
    # and nothing respectively.  A path that is not the default, or this would
    # pass whether the fallback were there or not.
    my $legacy = { _base => { data => { from => '/opt/data', to => '/somewhere/else' } }, 'a.test' => {} };
    is( Provisioner::Cookbook->install_dir( 'a.test', $legacy ), '/opt/hosts', 'the default, rather than what data says' );
    is( Provisioner::Cookbook->data_source( 'a.test', $legacy ), undef,        'and nothing at all for the source' );

    # A path to render is harmless to guess at.  Where the teardown sweeps is
    # not, so that one says nothing rather than pointing at a directory nobody
    # named.
    is( Provisioner::Cookbook->install_dir( 'a.test', {} ), '/opt/hosts', 'install_dir has a default, which is not the /opt/domains of basedir' );
    is( Provisioner::Cookbook->data_source( 'a.test', {} ), undef,        'and data_source deliberately has none' );
};

subtest 'the recipes that direct a build are not offered as things to put on one' => sub {
    my %named = map { $_ => 1 } Provisioner::Cookbook->names();

    foreach my $director ( Provisioner::Cookbook->directors() ) {
        ok( !$named{$director},                                 "names() does not offer $director" );
        ok( Provisioner::Cookbook->has($director),              "but has() still finds $director" );
        ok( defined Provisioner::Cookbook->abstract($director), "and it says what it is for" );
    }

    ok( $named{nginx}, 'while an ordinary recipe is offered' );
};

subtest 'a distribution is a directory of recipes, and is found by being one' => sub {
    my @distros = Provisioner::Cookbook->distros();

    ok( scalar( grep { $_ eq 'ubuntu' } @distros ), 'ubuntu is a distribution here' );
    is_deeply( [@distros], [ sort @distros ], 'and they come back sorted' );

    # Read off the directory rather than listed anywhere, so adding a
    # distribution is adding files.
    foreach my $distro (@distros) {
        ok( Provisioner::Cookbook->has($distro), "$distro has a distro recipe of its own, not just a directory" );
    }
};

subtest 'load with a distribution' => sub {
    is( Provisioner::Cookbook->load( 'nginx', distro => 'ubuntu' ), 'Provisioner::Recipe::Ubuntu::nginx', 'a recipe with a version for this distribution' );
    is( Provisioner::Cookbook->load( 'nginx', distro => 'Ubuntu' ), 'Provisioner::Recipe::Ubuntu::nginx', 'however it is capitalized' );
    is( Provisioner::Cookbook->load( 'nginx', distro => 'nosuch' ), 'Provisioner::Recipe::nginx',         'and the recipe itself where there is no version for it' );

    # Absence is the only thing that falls back.  A subclass that does not
    # compile, or one that forgot its parent, must take the run down rather than
    # quietly leaving the guest with the base class's empty deps().
    is( Provisioner::Cookbook->load( 'nginx', distro => '../../evil' ), 'Provisioner::Recipe::nginx', 'and a distribution name that is not one is not a path to load from' );
};

subtest 'the defaults a schema declares, for the callers that fill fields in themselves' => sub {
    my %vm = Provisioner::Cookbook->defaults('vm');

    # bin/new_config writes these into provision.conf and bin/new_guest writes
    # them into a domain block; both read them from here so a guest that says
    # nothing and a guest scaffolded by hand are the same guest.
    is( $vm{memory}, 8092, 'memory' );
    is( $vm{cpus},   4,    'cpus' );
    ok( $vm{size} > 0, 'and a disk size' );

    # Only fields that declare one: a field with no default is the operator's
    # to supply, and reporting undef for it would read as an answer.
    ok( !exists $vm{disk_cache}, 'a field with no default is not offered one' );
    ok( !exists $vm{image},      'nor a required field' );
};

subtest 'fetch_hosts: every host any recipe downloads from, once each' => sub {
    my %declared;
    foreach my $name ( Provisioner::Cookbook->names ) {
        $declared{$_}++ for Provisioner::Cookbook->load($name)->fetch_hosts;
    }

    my @hosts = Provisioner::Cookbook->fetch_hosts;
    is_deeply( \@hosts, [ sort keys %declared ], 'what each recipe names, sorted, and each once' );
    ok( ( grep { $_ eq 'www.cpan.org' } @hosts ), 'CPAN among them, which the perl recipe names' );

    # The cache writes each into a regex and a certificate.
    my @bad = grep { !m/\A(?:[[:lower:]\d](?:[[:lower:]\d-]*[[:lower:]\d])?\.)+[[:lower:]\d](?:[[:lower:]\d-]*[[:lower:]\d])?\z/ } @hosts;    ## no critic (RegularExpressions::ProhibitComplexRegexes)
    is_deeply( \@bad, [], 'every one of them a plain, lowercase host name' );
};

subtest 'configured_fetch_hosts: what the domains this installation has will actually reach' => sub {

    # A configuration of its own, on a path nothing has read yet: configuration()
    # remembers each file by path, so a test that wrote into one already read
    # would be asserting against the answer from before it wrote.
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "_base:\n  _global:\n    distro: ubuntu\n" );
    File::Slurper::Temp::write_text(
        "$dir/recipes.d/somewhere.test.yaml",
        "somewhere.test:\n  koan:\n    repo_url: \"https://gitea.internal/o/koan.git\"\n  tcms: ~\n"
    );

    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    my @configured = Provisioner::Cookbook->configured_fetch_hosts;

    ok( ( grep { $_ eq 'gitea.internal' } @configured ), 'a host only a repo_url names' );
    ok( ( grep { $_ eq 'github.com' } @configured ),     'and the default host of a recipe that configures nothing' );

    # The point of the method: the class-level list cannot see the first of
    # those, because it is asked with no configuration at all.
    my %class = map { $_ => 1 } Provisioner::Cookbook->fetch_hosts;
    ok( !$class{'gitea.internal'}, 'which fetch_hosts, asked of the class, does not' );

    is_deeply( [@configured], [ sort @configured ], 'sorted' );
    is( scalar( grep { $_ eq 'github.com' } @configured ), 1, 'and once each, however many domains name it' );
};

subtest 'record_setting writes one setting into the file of the domain' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    File::Slurper::Temp::write_text( "$dir/recipes.yaml",                  "_base:\n  _global:\n    distro: ubuntu\nset.test:\n  registrar:\n    unmanaged: 0\n" );
    File::Slurper::Temp::write_text( "$dir/recipes.d/somewhere.test.yaml", "somewhere.test:\n  _global:\n    memory: 2048\n  registrar:\n" );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    my $path = Provisioner::Cookbook->record_setting( 'somewhere.test', 'registrar', unmanaged => 1 );
    is( $path, "$dir/recipes.d/somewhere.test.yaml", 'the file of the domain' );
    is_deeply(
        YAML::XS::Load( File::Slurper::read_binary($path) ),
        { 'somewhere.test' => { _global => { memory => 2048 }, registrar => { unmanaged => 1 } } },
        'holds the setting in its block, and everything that it held before'
    );
    is( Provisioner::Cookbook->domain_config('somewhere.test')->{registrar}{unmanaged}, 1, 'and the configuration that this process reads has it' );

    Provisioner::Cookbook->record_setting( 'new.test', 'registrar', unmanaged => 1 );
    is_deeply( YAML::XS::Load( File::Slurper::read_binary("$dir/recipes.d/new.test.yaml") ), { 'new.test' => { registrar => { unmanaged => 1 } } }, 'a domain with no file gets one' );

    like( exception { Provisioner::Cookbook->record_setting( 'set.test', 'registrar', unmanaged => 1 ) }, qr/already[ ]sets[ ]registrar[.]unmanaged[ ]for[ ]set[.]test/, 'and a setting that recipes.yaml makes is not written where it would not take effect' );
    Provisioner::Cookbook->forget();
};

subtest 'configured_fetch_hosts copes with a configuration that is not there' => sub {

    # fetchcache asks this while building its schema, which the unit tests do
    # against a scratch directory with nothing in it.
    local $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 );
    is_deeply( [ Provisioner::Cookbook->configured_fetch_hosts ], [], 'no configuration, no hosts, no exception' );
};

subtest 'configured_fetch_hosts names a recipe that cannot answer, rather than leaving its hosts out' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    File::Slurper::Temp::write_text( "$dir/recipes.yaml",                  "_base:\n  _global:\n    distro: ubuntu\n" );
    File::Slurper::Temp::write_text( "$dir/recipes.d/somewhere.test.yaml", "somewhere.test:\n  koan:\n    repo_url: \"https://gitea.internal/o/koan.git\"\n" );

    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    my $koan = Test::MockModule->new('Provisioner::Recipe::koan');
    $koan->redefine( fetch_hosts => sub { die "no idea\n" } );

    my $err = exception { Provisioner::Cookbook->configured_fetch_hosts };
    like( $err, qr/The[ ]koan[ ]recipe[ ]could[ ]not[ ]say[ ]which[ ]hosts[ ]somewhere\.test[ ]fetches[ ]from/, 'names the recipe and the domain' );      ## no critic (RegularExpressions::ProhibitComplexRegexes)
    like( $err, qr/no[ ]idea/,                                                                                  'and passes on what the recipe said' );
};

# Every setting an installation shares used to live in a second file, where
# each reader checked for the ones it wanted and named the first one missing.
subtest 'the settings of an installation are validated in one place' => sub {
    my %said = (
        _base => {
            _global => {
                basedir     => '/bogus',
                admin_user  => 'someadmin',
                admin_gecos => 'Some Admin',
                admin_email => 'someadmin@test.test',
            },
        },
        'own.test.test' => { _global => { admin_user => 'somebody' } },
    );

    my $base = Provisioner::Cookbook->base_globals( \%said );
    is( $base->{admin_user}, 'someadmin', 'the settings of _base are what it says' );

    my $own = Provisioner::Cookbook->globals( 'own.test.test', \%said );
    is( $own->{admin_user},  'somebody',            'a domain overrides a setting of _base' );
    is( $own->{admin_email}, 'someadmin@test.test', 'and inherits the ones it says nothing about' );

    # The block of the hypervisor names them, see Trog::HV/configured_resolvers,
    # Trog::HV/nic_gateway and Trog::HV/nic_pool.
    my $own_global = sub (%global) {
        return exception { Provisioner::Cookbook->globals( 'own.test.test', { %said, 'own.test.test' => { _global => \%global } } ) }
    };
    like( $own_global->( resolvers => ['8.8.8.8'] ),                                          qr{/resolvers:[ ]The[ ]build[ ]works[ ]this[ ]out}, 'and resolvers are not a setting of _global' );
    like( $own_global->( gateway   => '192.0.2.254' ),                                        qr{/gateway:[ ]The[ ]build[ ]works[ ]this[ ]out},   'nor is the gateway' );
    like( $own_global->( ip_pool   => { cidr => '192.0.2.0/24' } ),                           qr{/ip_pool:[ ]Properties[ ]not[ ]allowed:[ ]cidr}, 'nor the pool of the guests, as the top of ip_pool' );
    like( $own_global->( ip_pool   => { bins => { guests => { cidr => '192.0.2.0/24' } } } ), qr{/ip_pool/bins:[ ]/propertyName/guests},          'nor as a bin named guests' );
    is( $own_global->( ip_pool => { bins => { vpnclients => { cidr => '10.8.0.128/25', via => 'vpn.test.test' } } } ), undef, 'while the other bins are' );
    like( $own_global->( nameservers => { ns2 => 'ns2.test.test' } ), qr{/nameservers:[ ]Nothing[ ]declares[ ]this[ ]setting}, 'and a zone names only the ns1 of the guest that holds it, so there are no nameservers to set' );
    like( $own_global->( cache => 'cache.test.test' ), qr{It[ ]is[ ]now[ ]the[ ]cache[ ]in[ ]the[ ]block}, 'and a setting that moved says where it went' );

    # Six hand-written refusals, each naming one setting, in the order the
    # script happened to read them: an operator fixed one and ran it again.
    my $err = exception { Provisioner::Cookbook->base_globals( { _base => { _global => { basedir => '/bogus' } } } ) };
    like( $err, qr/admin_user/,    'a missing setting is refused' );
    like( $err, qr/admin_gecos/,   'with every other missing one named in the same breath' );
    like( $err, qr/admin_email/,   'so one run says all of it' );
    like( $err, qr/recipes\.yaml/, 'and the refusal says which file to write them in' );

    like(
        exception { Provisioner::Cookbook->globals( 'own.test.test', { 'own.test.test' => { _global => { transfer_ip => 'not-an-address' } } } ) },
        qr/own\.test\.test/,
        'and a refusal for one domain names the domain'
    );
};

# Every setting that global_schema requires, and nothing else.
my %BASE_GLOBAL = (
    basedir     => '/bogus',
    admin_user  => 'someadmin',
    admin_gecos => 'Some Admin',
    admin_email => 'someadmin@test.test',
);

# A recipe receives only the keys of _global that its schema names, so a key
# that nothing declares reaches nothing, whoever wrote it.
subtest 'a setting that nothing declares is refused' => sub {
    my %declared = map { $_ => 1 } Provisioner::Cookbook->declared_globals;
    ok( $declared{basedir}, 'what global_schema declares is declared' );
    ok( $declared{cpus},    'and so is what a director declares' );
    ok( $declared{skel},    'and what a recipe declares' );
    ok( !$declared{wibble}, 'but not a key that nothing declares' );

    ok( Provisioner::Cookbook->base_globals( { _base => { _global => { %BASE_GLOBAL, cpus => 2, libdir => ['/bogus'] } } } ), 'a key a recipe owns passes, and so does libdir' );

    my $err = exception { Provisioner::Cookbook->base_globals( { _base => { _global => { %BASE_GLOBAL, wibble => 1, wobble => 2 } } } ) };
    like( $err, qr{/wibble:[ ]Nothing[ ]declares}, 'a key nothing declares is refused' );
    like( $err, qr{/wobble:},                      'every one of them, in the same refusal' );

    $err = exception { Provisioner::Cookbook->globals( 'own.test.test', { _base => { _global => \%BASE_GLOBAL }, 'own.test.test' => { _global => { wibble => 1 } } } ) };
    like( $err, qr{own[.]test[.]test.*/wibble:}s, 'including one in the _global of a domain, naming the domain' );
};

subtest 'the internal name of a domain is its own, and has a default' => sub {
    my %said = (
        _base           => { _global => \%BASE_GLOBAL },
        'one.test.test' => { _global => { internal_name => 'guest.one.test.test' } },
        'two.test.test' => { _global => {} },
    );

    is( Provisioner::Cookbook->globals( 'two.test.test', \%said )->{internal_name}, 'internal.two.test.test', 'a domain that says nothing gets internal.$domain' );
    is( Provisioner::Cookbook->globals( 'one.test.test', \%said )->{internal_name}, 'guest.one.test.test',    'and an explicit value is kept' );

    like( exception { Provisioner::Cookbook->globals( 'one.test.test', { %said, 'one.test.test' => { _global => { internal_name => 'not a name' } } } ) }, qr{/internal_name:}, 'a value that is no hostname is refused' );
    ok( ( grep { $_ eq 'internal_name' } Provisioner::Cookbook->declared_globals ), 'and it is a declared setting of _global' );
};

# bin/new_config and the hypervisors read distro from _global, which is where
# docs/CONFIGURATION.md tells an operator to write it.
subtest 'distro is a setting of _global' => sub {
    my %declared = map { $_ => 1 } Provisioner::Cookbook->declared_globals;
    ok( $declared{distro}, 'distro is declared' );

    my $said = Provisioner::Cookbook->base_globals( { _base => { _global => { %BASE_GLOBAL, distro => 'ubuntu' } } } );
    is( $said->{distro}, 'ubuntu', 'a distribution that has recipes passes' );

    $said = Provisioner::Cookbook->base_globals( { _base => { _global => \%BASE_GLOBAL } } );
    is( $said->{distro}, 'ubuntu', 'and one that names none gets ubuntu, which every guest ran before it could be named' );

    # A typing error that fell back to the generic recipes would build a guest
    # with no packages.
    like( exception { Provisioner::Cookbook->base_globals( { _base => { _global => { %BASE_GLOBAL, distro => 'unbuntu' } } } ) }, qr{/distro:}, 'and one that has no recipes is refused' );
};

# Trog::Local reads it, and sshd takes it unquoted, through setup_transfer_user.
subtest 'guest_keys is a setting of _global' => sub {
    my $said = Provisioner::Cookbook->base_globals( { _base => { _global => \%BASE_GLOBAL } } );
    is( $said->{guest_keys}, '/var/lib/trog-provisioner/guest-keys', 'an installation that names none keeps the directory that every machine used before' );

    $said = Provisioner::Cookbook->base_globals( { _base => { _global => { %BASE_GLOBAL, guest_keys => '/bogus/shared/guest-keys' } } } );
    is( $said->{guest_keys}, '/bogus/shared/guest-keys', 'a directory on a share that two machines see' );

    foreach my $bad ( 'bogus/relative', '/bogus/a space', '/bogus/a"quote' ) {
        like( exception { Provisioner::Cookbook->base_globals( { _base => { _global => { %BASE_GLOBAL, guest_keys => $bad } } } ) }, qr{/guest_keys:}, "'$bad', which a line of sshd cannot hold, is refused" );
    }
};

# A YAML scalar is a string, and a list of one written as a scalar is what an
# operator writes.  A single alias anywhere in the map used to arrive as a
# string, which the aliases schema refuses and which the caller cannot
# dereference -- so one domain with one alias refused every domain on the
# installation.
subtest 'one alias is a list, as two already were' => sub {
    my %conf = (
        _base             => { _global => { basedir => '/bogus' } },
        'one.test.local'  => { _global => { aliases => 'solo.test.local' } },
        'two.test.local'  => { _global => { aliases => [ 'first.test.local', 'second.test.local' ] } },
        'none.test.local' => { _global => { basedir => '/bogus' } },
    );

    my $aliases = Provisioner::Cookbook->alias_map( \%conf );

    is_deeply( $aliases->{'one.test.local'}, ['solo.test.local'],                         'a lone alias is a one-element list rather than a string' );
    is_deeply( $aliases->{'two.test.local'}, [ 'first.test.local', 'second.test.local' ], 'and a pair is left as the list it already was' );
    ok( !exists $aliases->{'none.test.local'}, 'and a domain naming none is not in the map at all' );
    ok( !exists $aliases->{_base},             'nor is _base, which is not a domain' );
};

subtest 'upstream_domains: the guests a domain needs up first, in the order to build them' => sub {
    my %conf = (
        _base         => { _global      => { mirror => 'mirror.test' } },
        'mirror.test' => { aptmirror    => {} },
        'logs.test'   => { logcollector => {} },
        'web.test'    => { logshipper   => { host => 'logs.test' } },
        'tenant.test' => { cron         => {} },
        'plain.test'  => { _global      => { mirror => q{} }, logshipper => { host => 'syslog.vendor.test' } },
        'byip.test'   => { _global      => { mirror => '192.0.2.9' } },
        _shared       => { 'web.test'   => ['tenant.test'] },
    );
    my $up = sub { [ Provisioner::Cookbook->upstream_domains( $_[0], \%conf ) ] };

    is_deeply( $up->('web.test'),    [qw{mirror.test logs.test}], 'the mirror first, which the collector needs too, then the collector' );
    is_deeply( $up->('logs.test'),   ['mirror.test'],             'the collector needs the mirror' );
    is_deeply( $up->('mirror.test'), [],                          'and the mirror, which names itself, needs nothing' );
    is_deeply( $up->('tenant.test'), [qw{mirror.test logs.test}], 'a domain on the guest of another needs what that guest needs, and not the guest' );
    is_deeply( $up->('plain.test'),  [],                          'an empty mirror and a host outside the installation are nothing to build' );
    is_deeply( $up->('byip.test'),   [],                          'and neither is a mirror named by its address' );

    $conf{'apt.test'} = { _global => { mirror => 'http://mirror.test/ubuntu' } };
    is_deeply( $up->('apt.test'), ['mirror.test'], 'a URL whose host is a guest here names that guest' );
    $conf{'apt.test'}{_global}{mirror} = 'http://archive.elsewhere.test/ubuntu';
    is_deeply( $up->('apt.test'), [], 'and one whose host is not, nothing' );

    # The mirror and the collector each use the other when it is up, and each
    # builds without the other.
    $conf{'mirror.test'}{logshipper} = { host => 'logs.test' };
    is_deeply( $up->('web.test'),                                               [qw{mirror.test logs.test}], 'a cycle of weak settings is ignored, and the order still holds where it can' );
    is_deeply( [ Provisioner::Cookbook->upstream_cycle( 'web.test', \%conf ) ], [],                          'and upstream_cycle finds none' );

    # A setting that no schema marks may be one that a build needs.  With one
    # step strong, the guest at the weak step builds first, without the other.
    $conf{'logs.test'}{_global} = { api => 'https://mirror.test/v1' };
    is_deeply( $up->('web.test'), [qw{mirror.test logs.test}], 'a cycle with one weak step is ignored too, and the guest that needs the other strongly waits for it' );

    $conf{'mirror.test'}{_global} = { api => 'https://logs.test/v1' };
    my $cycle = exception { $up->('web.test') };
    $cycle //= q{};
    like( $cycle, qr/logs[.]test[ ]names[ ]mirror[.]test[ ]in[ ]_global[.]api/, 'a cycle in which every step is strong is refused, naming each setting' );
    like( $cycle, qr/mirror[.]test[ ]names[ ]logs[.]test[ ]in[ ]_global[.]api/, 'both of them' );
    unlike( $cycle, qr/logshipper[.]host/,  'and not a weak setting beside them' );
    unlike( $cycle, qr/web[.]test[ ]names/, 'nor the guest that only leads into it' );

    is_deeply(
        [ map { "$_->{by} $_->{setting}" } Provisioner::Cookbook->upstream_cycle( 'web.test', \%conf ) ],
        [ 'mirror.test _global.api', 'logs.test _global.api' ],
        'upstream_cycle returns the same cycle, and does not die'
    );
    is_deeply( [ Provisioner::Cookbook->upstream_cycle( 'web.test', \%conf, 'mirror.test' ) ], [], 'with one of its guests up, there is none' );
    is_deeply(
        [ Provisioner::Cookbook->upstream_domains( 'web.test', \%conf, 'mirror.test' ) ],
        [qw{mirror.test logs.test}],
        'and upstream_domains returns both, the one that is up first'
    );
    is_deeply( [ Provisioner::Cookbook->upstream_cycle( 'plain.test', \%conf ) ], [], 'a domain that needs no guest of the cycle has none' );
};

# Each guest that serves the fleet configured in _base, as an installation
# turns them on, so that each of them names the others.
subtest 'upstream_domains: the guests that serve the fleet, each configured to use the others' => sub {
    my %conf = (
        _base => {
            _global    => { mirror   => 'mirror.test' },
            logshipper => { host     => 'logs.test' },
            sssd       => { ldap_uri => 'ldaps://ldap.test', base_dn => 'dc=ldap,dc=test' },
        },
        'mirror.test' => { aptmirror    => {} },
        'logs.test'   => { logcollector => {} },
        'ldap.test'   => { ldap         => { admin_password => 'throwaway' } },
        'web.test'    => { nginx        => {} },
    );
    my $up = sub { [ Provisioner::Cookbook->upstream_domains( $_[0], \%conf ) ] };

    is( $up->('web.test')->[0], 'mirror.test', 'the mirror comes first, because every other guest names it' );
    is_deeply( [ sort @{ $up->('web.test') } ], [qw{ldap.test logs.test mirror.test}], 'and a guest that uses all three gets all three' );
    is( $up->('ldap.test')->[0], 'mirror.test', 'which holds for the directory too' );
    is_deeply( [ sort @{ $up->('ldap.test') } ], [qw{logs.test mirror.test}], 'which uses the others, and not itself' );

    # Found in the order a, c, b, and b is the one that the most guests name.
    my %named = (
        'a.test'   => { logshipper        => { host  => 'b.test' } },
        'b.test'   => { logshipper        => { host  => 'a.test' } },
        'c.test'   => { logshipper        => { host  => 'b.test' } },
        'web.test' => { backupdestination => { hosts => [ 'a.test', 'c.test' ] }, logshipper => { host => 'b.test' } },
    );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'web.test', \%named ) ], [qw{b.test a.test c.test}], 'of the guests in a loop, the one that the others name most goes first, and not the one found first' );
};

subtest 'named_guests: each setting that names a guest here, and which' => sub {
    my %conf = (
        _base         => { _global      => { mirror => 'mirror.test' } },
        'mirror.test' => { aptmirror    => {} },
        'logs.test'   => { logcollector => {} },
        'web.test'    => {
            _global           => { admin_email => 'root@logs.test', contact => 'mailto:root@logs.test', note => 'secret:logs.test/x/y', path => 'logs.test/var', api => 'https://mirror.test/v1' },
            backupdestination => { hosts       => [ 'elsewhere.test', 'logs.test:2222' ] },
            logshipper        => { host        => 'https://logs.test/in' },
        },
        'tenant.test' => { cron       => {} },
        _shared       => { 'web.test' => ['tenant.test'] },
    );

    is_deeply(
        [ Provisioner::Cookbook->named_guests( 'web.test', \%conf ) ],
        [
            { guest => 'mirror.test', setting => '_global.api',                by => 'web.test', weak => 0, uses => ['service'],           why => 'names mirror.test in _global.api' },
            { guest => 'mirror.test', setting => '_global.mirror',             by => 'web.test', weak => 1, uses => [qw{address service}], why => 'names mirror.test in _global.mirror' },
            { guest => 'logs.test',   setting => 'backupdestination.hosts[1]', by => 'web.test', weak => 1, uses => ['service'],           why => 'names logs.test in backupdestination.hosts[1]' },
            { guest => 'logs.test',   setting => 'logshipper.host',            by => 'web.test', weak => 1, uses => [qw{address service}], why => 'names logs.test in logshipper.host' },
        ],
        'a domain, a domain with a port and a URL name a guest, and an address, a reference, a path and a host elsewhere do not'
    );
    my %shouting = ( %conf, 'web.test' => { logshipper => { host => 'LOGS.Test.' } } );
    is_deeply(
        [ map { "$_->{guest} $_->{setting}" } Provisioner::Cookbook->named_guests( 'web.test', \%shouting ) ],
        [ 'mirror.test _global.mirror', 'logs.test logshipper.host' ],
        'a guest named in another case, or with a trailing dot, is the same guest, as DNS compares names'
    );
    ok( !( grep { !$_->{weak} && $_->{setting} ne '_global.api' } Provisioner::Cookbook->named_guests( 'web.test', \%conf ) ), 'only a setting that a schema marks is weak, and one that nothing declares is strong' );

    # host is weak in logshipper, and a recipe that needs its host to build can
    # declare host too.  _global hands the value to both.
    my $strong = Test::MockModule->new('Provisioner::Recipe::nginx');
    $strong->redefine( args => sub { return ( type => 'object', properties => { host => { type => 'string' } } ) } );
    $conf{'web.test'}{_global}{host} = 'logs.test';
    my ($host) = grep { $_->{setting} eq '_global.host' } Provisioner::Cookbook->named_guests( 'web.test', \%conf );
    is( $host->{weak}, 0, 'a key of _global that one recipe marks weak and another does not is strong' );
    delete $conf{'web.test'}{_global}{host};

    # The route to a bin needs only the address of the guest it goes through.
    $conf{'web.test'}{_global}{ip_pool} = { bins => { vpnclients => { via => 'logs.test', note => 'logs.test' } } };
    my %pool = map { $_->{setting} => $_->{weak} } grep { index( $_->{setting}, 'ip_pool' ) >= 0 } Provisioner::Cookbook->named_guests( 'web.test', \%conf );
    is_deeply(
        \%pool,
        { '_global.ip_pool.bins.vpnclients.via' => 1, '_global.ip_pool.bins.vpnclients.note' => 0 },
        'a field that is marked below a key of _global is weak, and one beside it that nothing declares is strong'
    );
    delete $conf{'web.test'}{_global}{ip_pool};
    is_deeply( [ Provisioner::Cookbook->direct_upstream_domains( 'web.test', \%conf ) ], [qw{mirror.test logs.test}], 'each guest once' );
    is_deeply(
        [ map { $_->{by} } Provisioner::Cookbook->named_guests( 'tenant.test', \%conf ) ],
        [qw{tenant.test web.test web.test web.test web.test}],
        'a domain on the guest of another names what that guest names, and says whose setting it is'
    );
    is_deeply( [ Provisioner::Cookbook->named_guests( 'mirror.test', \%conf ) ], [], 'and a guest that names itself names nothing' );
};

subtest 'relying_on: every guest that relies on a guest, and what it takes from it' => sub {
    my %conf = (
        'logs.test'  => { logcollector  => {} },
        'web.test'   => { logshipper    => { host   => 'logs.test' } },
        'vpn.test'   => { openvpnclient => { server => 'gate.test' } },
        'gate.test'  => { cron          => {} },
        'ns.test'    => { pdns          => {} },
        'zone.test'  => { registrar     => { authority => 'NS.test.' } },
        'app.test'   => { _global       => { api       => 'https://ns.test/v1' } },
        'alone.test' => { cron          => {} },
        'own.test'   => { registrar     => {} },
        'bare.test'  => { cron          => {} },
        _shared      => { 'zone.test'   => [qw{own.test bare.test}] },
    );
    my $reliances = sub ($domain) {
        return [ map { "$_->{domain} by $_->{by}: " . join( q{,}, @{ $_->{uses} } ) . ( $_->{weak} ? ' weak' : ' strong' ) } Provisioner::Cookbook->relying_on( $domain, \%conf ) ];
    };

    is_deeply(
        [ Provisioner::Cookbook->relying_on( 'logs.test', \%conf ) ],
        [
            { domain => 'vpn.test', by => 'vpn.test', guest => 'logs.test', weak => 1, uses => ['address'], why => 'runs openvpnclient, which writes the address of logs.test into its /etc/hosts' },
            { domain => 'web.test', by => 'web.test', guest => 'logs.test', weak => 1, uses => [qw{address service}], setting => 'logshipper.host', why => 'names logs.test in logshipper.host' },
        ],
        'a guest that names it in a setting whose address its recipe writes, and a VPN client, which lists every guest, each sorted by the domain that relies on it'
    );
    is_deeply(
        $reliances->('ns.test'),
        [ 'app.test by app.test: service strong', 'own.test by own.test: address,service,zone strong', 'vpn.test by vpn.test: address weak', 'zone.test by zone.test: address,service,zone strong' ],
        'its zone for the domain whose authority it is, in any spelling, and for a domain on that guest whose own registrar takes the authority of its host, but not for one that runs no registrar'
    );
    is_deeply(
        $reliances->('zone.test'),
        [ 'ns.test by ns.test: address weak', 'vpn.test by vpn.test: address weak' ],
        'the guest that holds its zone, which takes its API calls only from the address that it knew, and not the domains on its own guest'
    );
    is_deeply( $reliances->('vpn.test'), [],                      'a VPN client does not rely on itself, and a guest that nothing names has nobody to tell' );
    is_deeply( $reliances->('NS.Test.'), $reliances->('ns.test'), 'a domain is asked for in any spelling' );

    $conf{'vpn.test'} = { cron => {} };
    is_deeply( $reliances->('alone.test'), [], 'and without a VPN client, nothing else that lists every guest counts' );
};

subtest 'relying_on: a reliance on a guest outside the configuration counts for nothing' => sub {
    my %conf = ( 'web.test' => { cron => { note => 1 } }, 'logs.test' => {} );
    my $cron = Test::MockModule->new( Provisioner::Cookbook->load('cron') );
    $cron->redefine( relies_on => sub { return ( { guest => 'elsewhere.test', why => 'reads it', weak => 1, uses => ['address'] }, { guest => 'Logs.Test.', why => 'reads it', weak => 1, uses => ['address'] } ) } );
    is_deeply( [ map { $_->{guest} } Provisioner::Cookbook->relying_on( 'logs.test', \%conf ) ], ['logs.test'], 'only the guest of the configuration is kept, in its spelling there' );
};

subtest 'upstream_domains: a reliance on an address alone orders no build' => sub {

    # The authority holds the zone of the client and lets it call its API from
    # the address that it knew: a weak reliance on the address of the client.
    # The client needs the authority up, for its zone.  So the two make a loop.
    my %conf = (
        'ns.test'     => { pdns          => {} },
        'web.test'    => { registrar     => { authority => 'ns.test' } },
        'client.test' => { openvpnclient => {} },
    );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'web.test', \%conf ) ],           ['ns.test'], 'the client of an authority builds after the authority' );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'ns.test', \%conf ) ],            [],          'and the authority, which writes the address of the client, needs no guest up first' );
    is_deeply( [ Provisioner::Cookbook->upstream_cycle( 'ns.test', \%conf ) ],              [],          'and the loop is no cycle that stops a build' );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'client.test', \%conf ) ],        [],          'a VPN client, which writes the address of every guest, needs none of them up first' );
    is_deeply( [ Provisioner::Cookbook->direct_upstream_domains( 'client.test', \%conf ) ], [],          'nor does it have to reach any of them where it is placed' );

    # The same loop with a weak step that uses a service: the authority ships
    # its logs to the client.
    $conf{'ns.test'}{logshipper} = { host => 'web.test' };
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'ns.test',  \%conf ) ], [],          'a guest that needs the domain up first is not built before it, though the domain names it weakly' );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'web.test', \%conf ) ], ['ns.test'], 'and it builds after the domain, as before' );
    is_deeply( [ Provisioner::Cookbook->upstream_cycle( 'ns.test', \%conf ) ], [], 'and the loop with a weak step in it is no cycle' );
};

subtest 'distros_in_use: each distribution with each release a domain builds on' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    my $ubuntu   = Provisioner::Cookbook->load('ubuntu');
    my $pinned   = $ubuntu->release;

    $cookbook->redefine(
        configuration => sub {
            return {
                _base        => { _global => { distro => 'ubuntu' } },
                'old.test'   => {},
                'moved.test' => { _global => { release => 'resolute' } },
                'also.test'  => { _global => { release => 'resolute' } },
            };
        }
    );
    is_deeply(
        [ map { [ @{$_}[ 0, 1 ] ] } Provisioner::Cookbook->distros_in_use ],
        [ [ $ubuntu, $pinned ], [ $ubuntu, 'resolute' ] ],
        'the pinned release for a domain that names none, and each release that one names, once'
    );

    $cookbook->redefine( configuration => sub { return { _base => {} } } );
    is_deeply( [ map { [ @{$_}[ 0, 1 ] ] } Provisioner::Cookbook->distros_in_use ], [ [ $ubuntu, $pinned ] ], 'and the pinned release of ubuntu for a configuration with no domains' );
};

subtest 'as_written and configuration_digest: the configuration as its files say it, after a run resolved its secrets' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", <<'YAML' );
_base:
    _global:
        admin_user: admin
    registrar:
        key: "secret:Hosting/DNS/password"
web.test.test:
    nginx:
other.test.test:
    nginx:
        client_max_body_size: 1m
YAML

    Provisioner::Cookbook->forget();
    my $before = Provisioner::Cookbook->configuration_digest( 'web.test.test', "$dir/recipes.yaml" );
    like( $before, qr/\A [[:xdigit:]]{64} \z/, 'the digest is a SHA-256 in hex' );

    # As bin/new_config does: resolve into a clone, and remember the clone.
    my $resolved = Clone::clone( Provisioner::Cookbook->configuration("$dir/recipes.yaml") );
    $resolved->{_base}{registrar}{key} = 'hunter2';
    Provisioner::Cookbook->remember( "$dir/recipes.yaml", $resolved );

    is( Provisioner::Cookbook->configuration("$dir/recipes.yaml")->{_base}{registrar}{key},  'hunter2',                     'the recipes read the secret' );
    is( Provisioner::Cookbook->as_written("$dir/recipes.yaml")->{_base}{registrar}{key},     'secret:Hosting/DNS/password', 'as_written has the reference still' );
    is( Provisioner::Cookbook->configuration_digest( 'web.test.test', "$dir/recipes.yaml" ), $before,                       'so the digest is the same after the secrets were resolved, and holds none of them' );

    isnt( Provisioner::Cookbook->configuration_digest( 'other.test.test', "$dir/recipes.yaml" ), $before, 'another domain has another digest' );

    File::Slurper::Temp::write_text( "$dir/recipes.yaml", File::Slurper::read_text("$dir/recipes.yaml") =~ s/admin_user:[ ]admin/admin_user: someone/r );
    Provisioner::Cookbook->forget();
    isnt( Provisioner::Cookbook->configuration_digest( 'web.test.test', "$dir/recipes.yaml" ), $before, 'and a change to the _global of _base changes the digest of the domain' );

    File::Slurper::Temp::write_text( "$dir/recipes.yaml", File::Slurper::read_text("$dir/recipes.yaml") =~ s/admin_user:[ ]someone/admin_user: admin/r );
    Provisioner::Cookbook->forget();
    is( Provisioner::Cookbook->configuration_digest( 'web.test.test', "$dir/recipes.yaml" ), $before, 'and the same files give the same digest again' );
    Provisioner::Cookbook->forget();
};

subtest 'recipe_files: the modules and the templates that a recipe is made of' => sub {
    my $root = Cwd::abs_path("$FindBin::Bin/..");
    my $rel  = sub ($files) {
        my @relative = sort map { local ($_) = $_; File::Spec->abs2rel( File::Spec->rel2abs($_), $root ) } @$files;
        return \@relative;
    };

    my $tpsgi = Provisioner::Cookbook->recipe_files( 'tpsgi', 'ubuntu' );
    is_deeply( $rel->( $tpsgi->{modules} ), [ 'lib/Provisioner/Recipe/Ubuntu/tpsgi.pm', 'lib/Provisioner/Recipe/tpsgi.pm' ], 'the recipe, and its version for the distribution' );
    my %templates = map { $_ => 1 } @{ $rel->( $tpsgi->{templates} ) };
    ok( $templates{'templates/files/tpsgi.tt'},        'a file of template_files' );
    ok( $templates{'templates/ubuntu/files/tpsgi.tt'}, 'in each directory where the renderer looks, whether a file is there or not' );

    my %registrar = map { $_ => 1 } @{ $rel->( Provisioner::Cookbook->recipe_files( 'registrar', 'ubuntu' )->{templates} ) };
    ok( $registrar{'templates/ubuntu/registrar.tt'},        'its fragment' );
    ok( $registrar{'templates/files/registrar.publish.tt'}, 'and a template that its fragment includes' );

    my %nginx = map { $_ => 1 } @{ $rel->( Provisioner::Cookbook->recipe_files( 'nginx', 'ubuntu' )->{templates} ) };
    ok( $nginx{'templates/tests/nginx.tt'}, 'its guest test' );

    my %ubuntu = map { $_ => 1 } @{ $rel->( Provisioner::Cookbook->recipe_files( 'ubuntu', 'ubuntu' )->{templates} ) };
    ok( $ubuntu{'templates/ubuntu/files/ubuntu.setup.sh.tt'}, 'and for a distro recipe, a file of its name that it renders in enrich' );

    is( Provisioner::Cookbook->recipe_files( 'nginx', 'ubuntu' ), Provisioner::Cookbook->recipe_files( 'nginx', 'ubuntu' ), 'a second question gets the answer of the first' );
};

done_testing();

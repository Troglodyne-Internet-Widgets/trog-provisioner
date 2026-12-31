#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/new_config.t - bin/new_config, with the filesystem mocked out from under it

=cut

use FindBin;
use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

use Test::More;
use Test::MockModule qw{strict};
use Test::Fatal      qw{exception};

# Because Config::Simple is incompatible with Test::MockFile
use File::Temp;
use File::Path qw{make_path};

# None of the modules below are called from this file, and all of them have to be
# here: anything that opens a file has to be compiled before Test::MockFile
# installs its own open, or it will open the real one at runtime.  Loading them
# is the point, so the unused-import policy has nothing to go on.
## no critic (ProhibitUnusedImports)

# Because this slurps in schema defs
use JSON::Validator::Schema::Troglodyne;

# We have to use any deps of the SUT that actually touch files in BEGIN
use Text::Xslate;
use Config::Simple;

# This one, and not the Trog::Machine that reaches it.  It loads File::HomeDir
# in a BEGIN block, which stats the filesystem looking for xdg-user-dir, and
# compiled after MockFile that is a fatal unmocked stat rather than a lookup
# nobody cares about.
#
# Trog::Machine would fix that too and break something else: it uses
# File::Slurper, so loading it here would compile File::Slurper's opens before
# MockFile could replace them, and every read the SUT does through
# Provisioner::Cookbook would go to the real filesystem and fail on /bogus.
use Net::OpenSSH::More;

# Dist::Conformance::Check::SystemPackages, which the tcms recipe loads, loads
# this, and its file-level code stats ~/.inflectrc.
use Lingua::EN::Inflect ();
## use critic

# It is important to use MockFile last
use Test::MockFile();

require_ok("$FindBin::Bin/../bin/new_config") or die "could not require SUT: $@";

# The resolvers, the gateway and the pool that the block of the hypervisor
# names, which the local hypervisor of a test has no block for.  See
# Trog::HV/configured_resolvers and Trog::HV/nic_pool.
my $hv_network = Test::MockModule->new('Trog::HV');
$hv_network->redefine( configured_resolvers => sub { return ('192.0.2.254') } );
$hv_network->redefine( static_nics          => sub { return ('br0') } );
$hv_network->redefine( nic_gateway          => sub { return '192.0.2.254' } );
$hv_network->redefine( nic_prefix_length    => sub { return 24 } );
$hv_network->redefine( nic_pool             => sub { return { addresses => [ '192.0.2.1', '192.0.2.2' ] } } );

# Provisioner::Cookbook reads the recipes, which are the program rather than its
# data: has stats a .pm, and globals lists the directory to learn which _global
# keys a recipe declares.  Strict mode has to be told which real trees the SUT
# needs, as it is for $salvage_root below.
#
# By suffix rather than by path, because the stat is against the canonical path
# perl resolved the require to while FindBin gives $Bin/../lib -- and
# normalising that would mean statting it.
Test::MockFile::add_strict_rule_for_filename( [qr{/lib/Provisioner/Recipe(?:/|\z)}] => 1 );

# The fetchcache schema asks the installation's own recipes.yaml which hosts
# its domains reach, and every subtest here names its file with --recipes, so
# the installation has none.
my $no_installation = Test::MockFile->file("$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml");

my $basedir = '/bogus';

# A File::Find compiled before Test::MockFile, as under Devel::Cover, stats the
# real disk.  So this hands wanted the faked, empty $dir in $_, as no_chdir
# does, and walks every other root for real.  Returns the guard of the mock.
my sub mocked_empty_find ($dir) {
    my $find = Test::MockModule->new('File::Find');
    my $real = $find->original('find');
    $find->redefine(
        find => sub ( $options, @roots ) {
            for my $root (@roots) {
                if ( $root ne $dir ) {
                    $real->( $options, $root );
                    next;
                }
                local $_ = $dir;
                $options->{wanted}->();
            }
            return;
        }
    );
    return $find;
}

subtest "new_config dies when passed a domain with no configuration" => sub {

    # recipes.yaml has _base but no 'testdomain.test.local' top-level key
    my $recipe = <<"RECIPES";
---
_base:
  _global:
    basedir: $basedir
    admin_user: tester
    admin_gecos: Test User
    admin_email: test\@test.test
    transfer_user: provision
  adminconfig:
    pkgs:
      - vim
RECIPES

    # Setup fake files/dirs
    my $td_mock     = Test::MockFile->new_dir( $basedir,             { mode => oct('755') } );
    my $tdd_mock    = Test::MockFile->new_dir( "$basedir/recipes.d", { mode => oct('755') } );
    my $recipe_mock = Test::MockFile->file( "$basedir/recipes.yaml", $recipe );
    my $find_mock   = mocked_empty_find("$basedir/recipes.d");                    ## no critic (Variables::ProhibitUnusedVarsStricter) -- the guard restores the real find when the subtest ends

    # Read out of the configuration directory rather than fetched by cloud-init,
    # and MockFile is strict here: an unmocked read is fatal, not a miss.  The
    # path is the one Trog::Config resolves, which is the environment override
    # this file sets in BEGIN rather than the basedir the rest of these mock.
    my $keys_mock = Test::MockFile->file( "$ENV{TROG_PROVISIONER_CONFIG}/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAtesterskey tester\n" );

    my $result = exception {
        Trog::Provisioner::Config::Generator::main(
            '--recipes', "$basedir/recipes.yaml",
            '--skip_ssh',
            'testdomain.test.local',
        )
    };

    like(
        $result,
        qr/No[ ]recipe[ ]configuration\N*testdomain\.test\.local/i,
        'dies with helpful message when domain is missing from recipe config',
    );

};

# Loopback answers on a guest running its own DNS and nowhere else.  Named by
# a hypervisor it reaches every guest there, most of which have nothing listening
# there -- which is what had the fetch cache stripping it back out of the list
# it hands nginx, and every few lookups was a refused connection.
#
subtest 'a hypervisor that names loopback as a resolver is refused' => sub {
    $hv_network->redefine( configured_resolvers => sub { return ( '127.0.0.1', '192.0.2.254' ) } );

    # Its own directory, because Provisioner::Cookbook keeps one configuration
    # per path and the subtest above has already read the one at $basedir.
    my $loopdir = '/bogus-loopback';

    my $recipe = <<"RECIPES";
---
_base:
  _global:
    basedir: $loopdir
    admin_user: tester
    admin_gecos: Test User
    admin_email: test\@test.test
    transfer_user: provision
  adminconfig:
    pkgs:
      - vim
testdomain.test.local:
  adminconfig: {}
RECIPES

    my $td_mock     = Test::MockFile->new_dir( $loopdir,             { mode => oct('755') } );
    my $tdd_mock    = Test::MockFile->new_dir( "$loopdir/recipes.d", { mode => oct('755') } );
    my $recipe_mock = Test::MockFile->file( "$loopdir/recipes.yaml", $recipe );
    my $find_mock   = mocked_empty_find("$loopdir/recipes.d");                    ## no critic (Variables::ProhibitUnusedVarsStricter) -- the guard restores the real find when the subtest ends

    my $keys_mock = Test::MockFile->file( "$ENV{TROG_PROVISIONER_CONFIG}/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAtesterskey tester\n" );

    my $result = exception {
        Trog::Provisioner::Config::Generator::main(
            '--recipes', "$loopdir/recipes.yaml",
            '--skip_ssh',
            'testdomain.test.local',
        )
    };

    like( $result, qr/127[.]0[.]0[.]1/,                 'the refusal names the address' );
    like( $result, qr/runs[ ]its[ ]own[ ]DNS[ ]server/, 'and says where it would answer' );
    like( $result, qr/nostubresolver/,                  'and which recipe puts it in front for such a guest' );
    $hv_network->redefine( configured_resolvers => sub { return ('192.0.2.254') } );
};

# Plain open, not File::Slurper: loading that here would put it in memory ahead
# of Test::MockFile, and anything compiled before the mock is installed opens
# files for real.
my sub slurp ($path) {
    open( my $fh, '<', $path ) or die "Could not read $path: $!";
    local $/;
    my $content = <$fh>;
    close($fh) or die "Could not close $path: $!";
    return $content;
}

subtest "a domain with no recipe costs nothing" => sub {

    # auto_assign takes an address out of the pool for good, and get_secrets
    # opens the password database and prompts.  Neither should happen on the
    # way to telling somebody they typed the name wrong.
    my $recipe = <<"RECIPES";
---
_base:
  _global:
    basedir: $basedir
    admin_user: tester
    admin_gecos: Test User
    admin_email: test\@test.test
    transfer_user: provision
  adminconfig:
    pkgs:
      - vim
RECIPES

    my $td_mock     = Test::MockFile->new_dir( $basedir,             { mode => oct('755') } );
    my $tdd_mock    = Test::MockFile->new_dir( "$basedir/recipes.d", { mode => oct('755') } );
    my $recipe_mock = Test::MockFile->file( "$basedir/recipes.yaml", $recipe );
    my $find_mock   = mocked_empty_find("$basedir/recipes.d");                    ## no critic (Variables::ProhibitUnusedVarsStricter) -- the guard restores the real find when the subtest ends

    # Read out of the configuration directory rather than fetched by cloud-init,
    # and MockFile is strict here: an unmocked read is fatal, not a miss.  The
    # path is the one Trog::Config resolves, which is the environment override
    # this file sets in BEGIN rather than the basedir the rest of these mock.
    my $keys_mock = Test::MockFile->file( "$ENV{TROG_PROVISIONER_CONFIG}/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAtesterskey tester\n" );

    my $before = slurp("$basedir/recipes.yaml");

    my $result = exception {
        Trog::Provisioner::Config::Generator::main(
            '--recipes', "$basedir/recipes.yaml",
            '--skip_ssh',
            'typo.test.local',
        )
    };

    like( $result, qr/No[ ]recipe[ ]configuration/i, 'it says the recipe is missing' );
    is(
        slurp("$basedir/recipes.yaml"), $before,
        'and recipes.yaml is untouched, so the typo cost no address'
    );
};

subtest 'a recipe that names rate limits depends on ufw for them' => sub {
    require Provisioner::Recipe::redis;
    require Provisioner::Recipe::tmpfs;
    require Provisioner::Recipe::plexmediaserver;

    my %prov = ( template_dirs => ['templates'], output_dir => '/tmp', target_packager => 'deb' );

    my $redis = 'Provisioner::Recipe::redis'->new(%prov);
    my %req   = Provisioner::Recipe::required_recipes( $redis, domain => 'd.test' );
    ok( $req{ufw}, 'redis requires ufw' );
    is_deeply(
        { $req{ufw}->() },
        { rate_limits => { 6379 => 512 }, listeners => { 6379 => { '127.0.0.1' => { redis => 1 } } } },
        'and hands it the port it listens on, with its claim to it on the address it binds'
    );

    # redis's own spelling of bind: a list, - for an address it may start
    # without, and * and ::* for every address.
    my %bound = $redis->claims( bind => '10.9.8.7 -::1', port => 6380 );
    is_deeply( \%bound, { 6380 => { '10.9.8.7' => { redis => 1 }, '::1' => { redis => 1 } } }, 'redis claims each address in bind, on its port' );
    %bound = $redis->claims( bind => '* -::*' );
    is_deeply( \%bound, { 6379 => { q{::} => { redis => 1 } } }, 'and * is every address' );

    # Most recipes listen on nothing, or reach the network through nginx.
    my $tmpfs          = 'Provisioner::Recipe::tmpfs'->new(%prov);
    my %tmpfs_requires = $tmpfs->required_recipes( domain => 'd.test' );
    ok( !exists $tmpfs_requires{ufw}, 'a recipe that binds no port requires no ufw for it' );

    # Provisioner::Cookbook asks the base class and the override, and merges the two.
    my $plex = 'Provisioner::Recipe::plexmediaserver'->new(%prov);
    my %preq = ( Provisioner::Recipe::required_recipes( $plex, domain => 'd.test' ), $plex->required_recipes( domain => 'd.test' ) );
    ok( $preq{letsencrypt}, 'plexmediaserver keeps the dependency it declared' );
    ok( $preq{ufw},         'and gains the one its limits imply' );
};

subtest 'apply_global_defaults: every recipe sees the distribution defaults' => sub {
    require Provisioner::Recipe::ubuntu;

    my %global = ( domain => 'guest.test.test' );
    Trog::Provisioner::Config::Generator::apply_global_defaults( 'Provisioner::Recipe::ubuntu', \%global );
    is( $global{mirror}, q{}, 'a default nobody wrote down is there for every recipe to see' );

    my %said = ( domain => 'guest.test.test', mirror => 'http://m.test.test/ubuntu' );
    Trog::Provisioner::Config::Generator::apply_global_defaults( 'Provisioner::Recipe::ubuntu', \%said );
    is( $said{mirror}, 'http://m.test.test/ubuntu', 'what _global said wins over the default' );
};

# Which of the vm recipe's fields _global may pass through into provision.conf.
# Read off the schema rather than listed here, so a computed field added to that
# recipe cannot start being offered without this noticing.
subtest 'hv_settings offers the machine knobs, not the facts about the machine' => sub {
    my %settings = map { $_ => 1 } Trog::Provisioner::Config::Generator::hv_settings();

    ok( $settings{disk_cache}, 'a knob an operator may set is passed through' );
    ok( $settings{cpu_mode},   'and so is the CPU model' );

    my $props    = Provisioner::Cookbook->properties( { Provisioner::Cookbook->spec('vm') } );
    my @readonly = sort grep { $props->{$_}{readOnly} } keys %$props;
    ok( scalar @readonly, 'the vm recipe declares fields it answers for itself' ) or return;

    # Naming one of these in _global would write it into provision.conf and point
    # the domain XML at a volume, or a MAC, that nobody created.
    my @offered = grep { $settings{$_} } @readonly;
    is( "@offered", q{}, 'and none of those can be named in _global' );
};

# A setting of 0 is an answer, and the vm recipe reads disk_iothreads=0 as "no
# iothreads".  An empty one is not: Config::Simple reads a bare `key=` that way.
subtest 'hv_lines passes a setting of 0 through, and leaves out an empty one' => sub {
    my $lines = Trog::Provisioner::Config::Generator::hv_lines( { disk_iothreads => 0, disk_cache => q{}, disk_queues => undef, cpu_mode => 'host-passthrough' }, { cpu_mode => 1 } );

    like( $lines, qr/^disk_iothreads=0$/m, 'a 0 is written' );
    unlike( $lines, qr/disk_cache|disk_queues/, 'an empty or absent setting is not' );
    unlike( $lines, qr/cpu_mode/,               'and neither is one already written above' );
};

# A stand-in for the guest, which is the only part of a salvage that has to be
# one.  The fetch lands nothing, so what is in the destination is what the test
# put there, and the fetch keeps its options for a test to read.  The other
# thing salvage_path asks the guest is whether the path still holds anything:
# rc is what `test -e` exits, and listed is what the dry run of the fetch lists.
{

    package MockGuest;

    sub new { my ( $class, %args ) = @_; return bless { listed => ['state.db'], %args }, $class }
    sub run_sudo { my ( $self, @argv ) = @_; $self->{asked} = \@argv; return $self->{rc} }

    sub get_dir {
        my ( $self, $remote, $local, %opts ) = @_;
        if ( delete $opts{dryrun} ) {
            $self->{dry} = { remote => $remote, %opts };
            return $self->{listed};
        }
        $self->{fetched} = { remote => $remote, local => $local, %opts };
        return 1;
    }
}

# Real directories under here, not mocks.  What the check asks is whether
# anything actually landed on the hypervisor's disk, and answering that against a
# mocked filesystem would only prove the mock agrees with itself.  Strict mode
# has to be told this one tree is allowed, as it is told about the others above.
my $salvage_root = File::Temp::tempdir( CLEANUP => 1 );
Test::MockFile::add_strict_rule_for_filename( [ $salvage_root, qr/^\Q$salvage_root\E/ ] => 1 );

subtest 'a salvage that came back with nothing says so, by name' => sub {
    my $landed = "$salvage_root/landed";
    mkdir $landed                           or die "Could not create $landed: $!";
    open( my $fh, '>', "$landed/dump.rdb" ) or die "Could not write into $landed: $!";
    print {$fh} "state\n";
    close($fh) or die "Could not close $landed/dump.rdb: $!";

    my $empty = "$salvage_root/empty";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    mkdir $empty or die "Could not create $empty: $!";

    my %args = (
        recipe     => 'redis',
        host       => 'd.test.local',
        user       => 'tester',
        remote     => '/var/lib/redis',
        deleted_to => "$salvage_root/aside",
    );

    # A destination with state in it is a salvage that worked, on this run or on
    # an earlier one.  newer_only means the second run against an unchanged guest
    # copies nothing at all, and that must not read as a failure.
    my $guest = MockGuest->new( rc => 0 );
    my $quiet = Trog::Provisioner::Config::Generator::salvage_path(
        %args,
        guest       => $guest,
        destination => $landed,
        exclude     => ['*.sock'],
    );
    ok( !$quiet, 'a destination with state in it is not complained about' );

    # As root, or a service's own state directory comes down empty; and only
    # what is newer on the guest, or the second run fetches everything again.
    is_deeply(
        $guest->{fetched},
        { remote => '/var/lib/redis', local => $landed, exclude => ['*.sock'], deleted_to => "$salvage_root/aside", update => 1, sudo => 1 },
        'it fetched the path into the destination, as root, only what is newer, and set aside what the guest dropped'
    );

    # A salvage that mirrors with nowhere to keep what it deletes would take the
    # only copy of it.
    my %no_aside = %args;
    delete $no_aside{deleted_to};
    like(
        exception { Trog::Provisioner::Config::Generator::salvage_path( %no_aside, guest => MockGuest->new( rc => 0 ), destination => $landed ) },
        qr/needs[ ]deleted_to/,
        'and it refuses to run without a directory for what the guest dropped'
    );

    # Nothing under the path on the guest: either it was never created, or the
    # service has not written into it.  Both are what a first build looks like,
    # and the fetch reads what the service owns now, so neither is unreadable.
    my $absent = Trog::Provisioner::Config::Generator::salvage_path(
        %args,
        guest       => MockGuest->new( rc => 1 ),
        destination => $empty,
    );
    ok( $absent,              'a path holding nothing is still reported' );
    ok( !$absent->{alarming}, 'but not as a problem, because that is what a first build looks like' );
    like( $absent->{message}, qr/nothing[ ]to[ ]salvage/, 'and it says why there was nothing' );

    # The one that matters: the guest has files there and we came away with none.
    my $guest_of_lost = MockGuest->new( rc => 0 );
    my $lost          = Trog::Provisioner::Config::Generator::salvage_path(
        %args,
        guest       => $guest_of_lost,
        destination => $empty,
        exclude     => ['*.sock'],
        hide        => ['/dump.rdb'],
    );
    ok( $lost->{alarming}, 'a path that still holds files but yielded nothing is a problem' );
    is_deeply( $guest_of_lost->{asked}, [qw{test -e /var/lib/redis}], 'whether the path is there is asked first' );
    my %fetch_opts = %{ $guest_of_lost->{fetched} };
    delete @fetch_opts{qw(local deleted_to update)};
    is_deeply( $guest_of_lost->{dry}, \%fetch_opts, 'and the dry run asks with the options of the fetch, so the two cannot disagree' );
    like( $lost->{message}, qr/redis/,          'the message names the recipe' );
    like( $lost->{message}, qr{/var/lib/redis}, 'and the path on the guest' );
    like( $lost->{message}, qr/\Q$empty\E/,     'and where the nothing landed' );
    is( $lost->{recipe}, 'redis', 'the recipe comes back out for the summary at the end of the run' );

    # test exits 0 or 1 and nothing else, so anything else is the question not
    # having been asked -- a guest that went away mid-run, or a sudo refused.
    # Filing that as a service which has never run would put the alarm out on
    # state that is still there.
    my $dropped = Trog::Provisioner::Config::Generator::salvage_path(
        %args,
        guest       => MockGuest->new( rc => 255 ),
        destination => $empty,
    );
    ok( $dropped->{alarming}, 'a check that could not be run at all stays a problem' );
    like( $dropped->{message}, qr/could[ ]not[ ]ask/, 'and says that is what happened, rather than guessing' );

    # A new homeserver holds only what the fetch skips and hides.
    my $skipped = Trog::Provisioner::Config::Generator::salvage_path(
        %args,
        guest       => MockGuest->new( rc => 0, listed => [] ),
        destination => $empty,
    );
    ok( !$skipped->{alarming}, 'a path that holds only what the fetch does not take is no gap' );
    like( $skipped->{message}, qr/nothing[ ]to[ ]salvage/, 'and it says that there was nothing' );

    # Undef is a dry run that failed, as for a path that rsync cannot read.
    my $unlisted = Trog::Provisioner::Config::Generator::salvage_path(
        %args,
        guest       => MockGuest->new( rc => 0, listed => undef ),
        destination => $empty,
    );
    ok( $unlisted->{alarming}, 'a dry run that failed is a problem' );
    like( $unlisted->{message}, qr/dry[ ]run[ ]of[ ]the[ ]fetch[ ]failed/, 'and it says which question failed' );
};

# A live database that a tree holds comes down as a copy of its own, so the
# fetch of the tree must not take it.  See remote_hide in
# Provisioner::Recipe.
subtest 'a salvage hides what the recipe keeps on its own' => sub {
    my $landed = "$salvage_root/hidden";
    mkdir $landed                           or die "Could not create $landed: $!";
    open( my $fh, '>', "$landed/repo.txt" ) or die "Could not write into $landed: $!";
    print {$fh} "state\n";
    close($fh) or die "Could not close $landed/repo.txt: $!";

    my $guest = MockGuest->new( rc => 0 );
    Trog::Provisioner::Config::Generator::salvage_path(
        recipe      => 'gogs',
        host        => 'd.test.local',
        user        => 'tester',
        remote      => '/bogus/git',
        deleted_to  => "$salvage_root/aside",
        guest       => $guest,
        destination => $landed,
        hide        => ['/data/gogs.db'],
    );
    is_deeply( $guest->{fetched}{hide}, ['/data/gogs.db'], 'the fetch hides the database' );
};

subtest 'an empty tree of directories is not a salvage' => sub {

    # The guest still has files at the path, so each destination below that
    # counts as empty is a salvage that lost them.
    my %args = (
        recipe     => 'slapd',
        host       => 'd.test.local',
        user       => 'tester',
        remote     => '/etc/ldap/slapd.d',
        deleted_to => "$salvage_root/aside",
    );
    my sub gap_at ($destination) {
        return Trog::Provisioner::Config::Generator::salvage_path( %args, guest => MockGuest->new( rc => 0 ), destination => $destination );
    }

    # rget makes the local directories on the way down whether or not it can read
    # what is inside them, so this is exactly what an unreadable fetch leaves.
    my $dir = "$salvage_root/slapd";
    mkdir $dir           or die "Could not create $dir: $!";
    mkdir "$dir/slapd.d" or die "Could not create $dir/slapd.d: $!";

    ok( gap_at($dir)->{alarming}, 'directories alone do not count as anything having landed' );

    open( my $fh, '>', "$dir/slapd.d/olcDatabase.ldif" ) or die "Could not write into $dir/slapd.d: $!";
    close($fh)                                           or die "Could not close $dir/slapd.d/olcDatabase.ldif: $!";

    ok( !gap_at($dir), 'a file anywhere underneath does' );

    ok( gap_at("$salvage_root/never-made")->{alarming}, 'and a destination nothing ever created has nothing in it' );

    # A symlink counts as having landed, and is not walked into: one salvaged off
    # a guest can point anywhere, including back at the tree it sits in.
    my $links = "$salvage_root/links";
    mkdir $links                     or die "Could not create $links: $!";
    symlink( $links, "$links/loop" ) or die "Could not symlink into $links: $!";

    ok( !gap_at($links), 'a symlink is something, and looking at it does not walk into itself' );
};

# A guest whose fetch makes the destination and its parents, as get_dir in
# Trog::Machine does before rsync runs, and lands one file if told to.
{

    package MakingGuest;
    use parent -norequire, 'MockGuest';

    sub get_dir {
        my ( $self, $remote, $local ) = @_;
        File::Path::make_path($local);
        if ( $self->{lands} ) {
            open( my $fh, '>', "$local/$self->{lands}" ) or die "Could not write into $local: $!";
            close($fh)                                   or die "Could not close $local/$self->{lands}: $!";
        }
        return 1;
    }
}

subtest 'a fetch that brings nothing takes away the directories that it made' => sub {
    my %args = (
        recipe     => 'trogrunner',
        host       => 'd.test.local',
        user       => 'tester',
        remote     => '/bogus/d.test.local/trog-provisioner/',
        deleted_to => "$salvage_root/aside",
    );
    my $data = "$salvage_root/data";
    mkdir $data or die "Could not create $data: $!";

    my $gap = Trog::Provisioner::Config::Generator::salvage_path( %args, guest => MakingGuest->new( rc => 1 ), destination => "$data/nested/trog-provisioner/" );
    ok( $gap && !$gap->{alarming}, 'a path that is not on the guest is reported, quietly' );
    ok( !-e "$data/nested",        'and every directory that the fetch made is gone, the highest one too' );
    ok( -d $data,                  'but not the directory that was there before it' );

    mkdir "$data/kept" or die "Could not create $data/kept: $!";
    Trog::Provisioner::Config::Generator::salvage_path( %args, guest => MakingGuest->new( rc => 1 ), destination => "$data/kept" );
    ok( -d "$data/kept", 'a destination that was there before the fetch stays, empty or not' );

    ok( !Trog::Provisioner::Config::Generator::salvage_path( %args, guest => MakingGuest->new( rc => 0, lands => 'ips.db' ), destination => "$data/fresh/trog-provisioner/" ), 'a fetch that lands a file is a salvage' );
    ok( -e "$data/fresh/trog-provisioner/ips.db",                                                                                                                              'and what it made stays, with the file in it' );
};

done_testing();

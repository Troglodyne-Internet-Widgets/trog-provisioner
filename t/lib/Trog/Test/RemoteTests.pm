package Trog::Test::RemoteTests;

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

Trog::Test::RemoteTests - generate one recipe's domain, and check that it has its
guest tests

=head1 SYNOPSIS

In F<t/remotetests-ntp.t>:

    use FindBin::libs;
    use Trog::Test::RemoteTests();
    Trog::Test::RemoteTests::run('ntp');

=head1 DESCRIPTION

Each recipe has a test of its own in F<t/remotetests-$recipe.t>, and each one
calls C<run> with its recipe.  So the pre-commit hook, which runs the tests that
a change can break, runs the one for the recipe that changed, and not all of
them.  F<t/recipes-remotetests.t> checks that every recipe has one.

C<run> writes a configuration for a domain for every recipe, the way an
installation has many, and runs F<bin/new_config> for the domain of C<$recipe>
only.  Then it checks that the configuration package has what F<bin/provision>
needs, every file that C<template_files> names, and every guest test that
C<tests> names.  It does not provision a guest.  The hypervisor, the
archives of vendors and the repository of tCMS are mocked, because the recipe is what is under test.  So
it reaches no network.

It skips unless C<AUTHOR_TESTING> is set.

=cut

# Never the installation's real /etc/trog-provisioner: what these assert on
# must not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- every test that uses this reads it after BEGIN returns, which local would undo

use FindBin;
use List::Util();
use File::Copy();
use File::Slurper::Temp();
use File::Temp();
use File::Touch();
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};
use Test::More;
use YAML::XS();

use Provisioner::Cookbook();
use Provisioner::Utils();
use Trog::Config();
use Trog::Test::RecipeConfig();
use Trog::Test::Store();

my $TLD = 'test.test';

=head1 FUNCTIONS

=head2 recipes()

The recipes that have a test of their own: C<data>, and every recipe that
L<Provisioner::Cookbook> names except C<registrar>.  registrar is the
credentials for a zone that somebody else holds, and installs nothing to test.

    my @recipes = recipes();

=cut

sub recipes {
    return ( 'data', grep { $_ ne 'data' } Provisioner::Cookbook->names() );
}

=head2 run($recipe)

Generates the domain of C<$recipe>, checks what it generated, and ends the test
with C<done_testing>.  It skips the whole test unless C<AUTHOR_TESTING> is set.

=cut

sub run {
    my ($recipe) = @_;

    plan skip_all => 'Test must be run under AUTHOR_TESTING' unless $ENV{AUTHOR_TESTING};

    # The administrator's keys are read out of the configuration directory,
    # rather than named as an identity for cloud-init to fetch at first boot.
    File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAadminskey someadmin\n" );

    require_ok("$FindBin::Bin/../bin/new_config") or die "could not require SUT: $@";

    # What this is about is the recipe: that it renders, and that the generator
    # writes out what the recipe says it does.  The hypervisor is not part of
    # that, so the facts that the generator wants from it are answered here.
    # Trog::HV requires its backend lazily, so it is loaded for the mock to
    # attach to.
    require Trog::HV;
    require Trog::HV::Libvirt;
    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( virbr_ip  => sub { '192.168.122.1' } );
    $hv_mock->redefine( sshd_port => sub { 22 } );

    # No guest runs, because these tests build none.  The generator asks
    # before it gives a guest that others name the first free address.
    $hv_mock->redefine( domain_exists => sub { return 0 } );

    # The resolvers that the block of the hypervisor names, which the local
    # hypervisor of these tests has no block for.
    $hv_mock->redefine( configured_resolvers => sub { return qw{192.0.2.254 8.8.8.8 1.1.1.1} } );
    $hv_mock->redefine( static_nics          => sub { return ('br0') } );
    $hv_mock->redefine( nic_gateway          => sub { return '192.0.2.254' } );
    $hv_mock->redefine( nic_prefix_length    => sub { return 24 } );

    # One address per domain out of the pool.  A hundred is more than there are
    # recipes, and none is the gateway or the .50 that these settings say is us.
    $hv_mock->redefine(
        nic_pool => sub {
            return { addresses => [ map { "192.0.2.$_" } 100 .. 199 ] };
        }
    );

    # The archive of a vendor is not part of it either.  The generator fetches
    # the key, trims it with gpg, and asks for the suites of each one that a
    # recipe names, and pdns names one for every domain here, because each
    # holds its own zone.
    require Provisioner::Packager::Deb;
    my $apt_mock = Test::MockModule->new('Provisioner::Packager::Deb');
    $apt_mock->redefine( fetch    => sub { return { success => 1, status => 200, content => "-----BEGIN PGP PUBLIC KEY BLOCK-----\nbogus\n-----END PGP PUBLIC KEY BLOCK-----\n" } } );
    $apt_mock->redefine( trim_key => sub { return "trimmed:$_[0]" } );

    # That key has no fingerprint, so a source that pins one goes in without
    # it.  t/Provisioner-Packager-Deb.t tests the pin.
    my $files = $apt_mock->original('files');
    $apt_mock->redefine(
        files => sub {
            my ( $class, @sources ) = @_;
            return $files->( $class, map { my %source = %$_; delete $source{fingerprint}; \%source } @sources );
        }
    );

    # Nor is the repository of tCMS, whose metamerge.yml the tcms recipe reads
    # its packages from.
    require Provisioner::Recipe::tcms;
    my $tcms_mock = Test::MockModule->new('Provisioner::Recipe::tcms');
    $tcms_mock->redefine( fetch_repo_meta => sub { return "x_system_packages:\n  File::LibMagic:\n    deb: libmagic-dev\n" } );

    # In this test's own configuration directory.
    Trog::Test::Store::throwaway();

    my $tmpdir = File::Temp::tempdir( CLEANUP => 1 );

    # The recipes.yaml of the run, with a domain for every recipe, and what a
    # recipe reads from the directory of the run.
    mkdir "$tmpdir/$_"           for qw{dotfiles dotfiles/someadmin data domains};
    mkdir "$tmpdir/data/$_.$TLD" for qw{data backup backupdestination};
    File::Touch::touch("$tmpdir/dotfiles/test");

    # The backup recipes read a key from the data directory, and making one
    # takes time that no other recipe needs to spend.
    if ( $recipe =~ m{\Abackup} ) {
        Provisioner::Utils::write_ssh_keypair( "$tmpdir/data/backup.$TLD/backup.rsa", RSA => 2048, 'Trog::Test::RemoteTests' );
        File::Copy::copy( "$tmpdir/data/backup.$TLD/backup.rsa", "$tmpdir/data/backupdestination.$TLD/backup.rsa" ) or die "Could not copy the backup key: $!";
    }

    my @recipes = recipes();

    my %global = (
        user          => 'test',
        data_source   => "$tmpdir/data",
        install_dir   => "$tmpdir/domains",
        basedir       => "$tmpdir/domains",
        transfer_user => 'someadmin',
        admin_user    => 'someadmin',
        admin_email   => 'bogus@test.test',
        admin_gecos   => 'Test Test',
    );

    # Each domain has its own recipe, and the recipes that `modules` names
    # beside it.  Beside it, not in it: a recipe's configuration takes only its
    # own fields.
    my %required = Trog::Test::RecipeConfig::required_config($tmpdir);
    my %config   = (
        _base => {
            _global   => \%global,
            registrar => $required{registrar},
        }
    );
    my $registrar = Provisioner::Cookbook->load('registrar');
    foreach my $name (@recipes) {
        my %own     = %{ $required{$name}     // {} };
        my @modules = @{ delete $own{modules} // [] };
        $config{"$name.$TLD"} = { $name => \%own, map { $_ => $required{$_} // {} } @modules };

        # Every domain but data answers to data.$TLD as well, which is what the
        # aliases of a real installation look like.
        $config{"$name.$TLD"}{_global} = { aliases => ["data.$TLD"] } unless $name eq 'data';

        # A recipe that cannot share a machine with pdns names the pdns domain
        # of the run as the authority of its zone, and holds no zone of its own.
        if ( List::Util::any { $_ eq 'pdns' } Provisioner::Cookbook->load($name)->exclusive_on_machine_with ) {
            $config{"$name.$TLD"}{registrar} = { authority => "pdns.$TLD" };
            next;
        }

        # A domain under the reserved TLD holds its own zone, as bin/new_guest
        # writes it.
        my %walk = ( base => $config{_base}, global_config => { %global, %{ $config{"$name.$TLD"}{_global} // {} } } );
        $config{"$name.$TLD"}{$_} = $required{$_} // {} for $registrar->zone_server_for( "$name.$TLD", [ $name, @modules ], %walk );
    }

    # Where the configuration of the installation is, because a recipe that
    # asks about another domain reads it there, whatever --recipes says.
    # zone_server_for read it before it was written.
    my $recipe_file = Trog::Config->path('recipes.yaml');
    File::Slurper::Temp::write_text( $recipe_file, YAML::XS::Dump( \%config ) );
    Provisioner::Cookbook->forget();

    # By module name, never by path.  A file required once by path and once by
    # name is compiled twice, and FATAL warnings make the second a death.
    require_ok("Provisioner::Recipe::$recipe");
    my $r = "Provisioner::Recipe::$recipe"->new( output_dir => $tmpdir );

    # t/recipes-remotetests.t checks that there are some, without AUTHOR_TESTING.
    my @tests = $r->tests();

    my %files = $r->template_files();

    # The authority that such a recipe names gets its address when its own
    # domain is configured, so that domain goes first, as in an installation.
    if ( List::Util::any { $_ eq 'pdns' } $r->exclusive_on_machine_with ) {
        my $authority = exception { Trog::Provisioner::Config::Generator::main( '--recipes', $recipe_file, '--skip_ssh', "pdns.$TLD" ) };
        is( $authority, undef, "new_config configured pdns.$TLD, the authority of the zone of $recipe.$TLD" );
    }

    # Run new_config for the domain of the recipe, and check what it wrote.
    my $result = exception {
        Trog::Provisioner::Config::Generator::main(
            '--recipes', $recipe_file,
            '--skip_ssh',
            "$recipe.$TLD",
        )
    };
    is( $result, undef, 'new_config ran without issue' );

    ## no critic (ValuesAndExpressions::ProhibitFiletest_f) -- each is a file that this run just made, in a directory that nothing else can see
    my $ddir = "$tmpdir/domains/$recipe.$TLD";
    for my $item  (qw{Makefile data.tar.gz provision.conf users.yaml}) { ok( -f "$ddir/$item",  "$item generated" ); }
    for my $value ( values %files )                                    { ok( -f "$ddir/$value", "$value generated in datadir" ); }

    foreach my $test (@tests) {
        my $tname = $test =~ s/tt\z/t/r;
        ok( -f "$ddir/t/$tname", "test generated in $ddir/t/$tname" );
    }
    ## use critic
    done_testing();
    return;
}

1;

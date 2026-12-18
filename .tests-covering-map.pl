package Trog::TestsCoveringMap;    ## no critic (Modules::RequireFilenameMatchesPackage) -- tests-covering looks for this file by this name at the root

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

Trog::TestsCoveringMap - which tests reach the files that no test loads, for
tests-covering

=head1 DESCRIPTION

This is F<.tests-covering-map.pl>.  C<tests-covering> finds it at the root, and
git-hooks/pre-commit asks it which tests a commit can break.  It follows the
Perl that each test loads.  This map answers for the files it cannot follow.  See "THE MAP" in
L<Perl::Tests::Covering>.

=over

=item A template

A template stands for the recipe that renders it, so the tests that load the
recipe are chosen.  C<recipe_files> of L<Provisioner::Cookbook> says which
templates each recipe is made of.  F<templates/makefile.tt> stands for F<bin/new_config>, which
renders it.
F<templates/tests/guest_secrets.tt> stands for it too, because it renders the test of
the secrets of the guest from what every recipe declares.

=item F<openssl.conf>

It stands for F<bin/new_config>, which copies it into the configuration of
every domain, for the ssl target of the makefile.

=item A script under F<scripts/>

A script runs on the system perl of a guest, or in a shell, and neither records
what it loads.  It stands for each test that names it, by its path or by its
file name, and for F<t/new_config-packaging.t>, which packs every script into
the payload of a guest.

=item Files that the code reads at run time

F<schema/ips.sql> and each of its updates stand for L<Provisioner::IPPool>,
which builds F<ips.db> from them.  F<virtiofs-better> stands for L<Trog::HV::Libvirt>, which runs it on
the hypervisor, and for each test that names it.
F<hypervisors.conf.example> stands for each test that names it.

=item A new recipe

L<Provisioner::Cookbook> finds recipes at run time, so nothing in a diff uses a
new one.  A recipe that no test loads yet stands for the Cookbook.

=item Documentation

Markdown, F<docs/>, F<LICENSE>, F<CHANGES> and F<example.test/>, the example of
the configuration of a domain, reach no test.

=item Configuration of the tools, and the hooks that run them

F<dist.ini>, F<weaver.ini>, F<.mailmap>, F<.gitignore>, F<.perltidyrc>, the
C<perlcritic> profiles and the files that they read, and F<.perl-slop.json>,
which configures the gates of the perl-slop plugin, reach no test.  The pre-commit hook runs
C<perltidy> and C<perlcritic> itself, and no test reads these files from this
checkout.

F<git-hooks/pre-commit> is in the same position.  It is shell, nothing loads
it, and a change to it cannot break a test -- so running every test to find out
says nothing that reading the hook does not.

=item F<git-hooks/post-commit>, F<post-merge>, F<post-rewrite> and F<refresh-coverage>

Each stands for each test that names it.  F<t/post-commit.t> runs them as git
does.

=item A file under F<completions/>

A bash completion is shell, and nothing loads it.  It stands for each test that
names it.  F<t/bash-completion.t> runs it in bash.

=back

Anything else is left unexplained, and the hook then runs every test.

=cut

use File::Basename();
use File::Spec();
use Provisioner::Cookbook();

# The hooks that refresh the records, which t/post-commit.t runs as git does.
my %REFRESH_HOOKS = map { ( "git-hooks/$_" => 1 ) } qw{post-commit post-merge post-rewrite refresh-coverage};

# Read by the tools that the hook runs, and by dzil, and by no test.
my %TOOL_CONFIGURATION = map { $_ => 1 } qw{
  dist.ini weaver.ini .mailmap .gitignore .perl-slop.json .perltidyrc .perlcriticrc .perlcriticrc.scripts
  scripts/.perlcriticrc .preferred_modules.ini .preferred_modules.scripts.ini
  .preferred_binaries.ini .pod_stopwords
  git-hooks/pre-commit
};

# The path of each template, relative to the root, and the files that stand for
# it.  Built on the first call, because loading every recipe takes a second.
my %stands_for;

# The tests that name $name, as a whole word: a path, or a file name, which is
# how most tests name a script.
my sub tests_naming ($name) {
    my @tests;
    foreach my $test ( glob 't/*.t' ) {

        # The test of this map names paths to ask the map about, not to read.
        next if $test eq 't/tests-covering-map.t';
        open( my $fh, '<', $test ) or die "Cannot read $test: $!";
        my $source = do { local $/; <$fh> };
        close($fh) or die "Cannot close $test: $!";
        push @tests, $test if $source =~ m{(?<![\w.-])\Q$name\E(?![\w.-])};
    }
    return @tests;
}

return sub {
    my ($path) = @_;

    # NO_TESTS in Perl::Tests::Covering, spelled out so that the test of this
    # map does not need the module.
    return q{} if $path =~ m{(?:[.]md|\ALICENSE|\ACHANGES)\z} || $path =~ m{\A(?:docs|example[.]test)/};

    # Before the scripts, because scripts/.perlcriticrc is a link to the profile.
    return q{} if $TOOL_CONFIGURATION{$path};

    if ( $path =~ m{\Atemplates/} ) {
        unless (%stands_for) {

            # recipe_files of the Cookbook says which templates each recipe is
            # made of, the templates that they include among them.
            foreach my $distro ( Provisioner::Cookbook->distros ) {
                foreach my $name ( Provisioner::Cookbook->names, Provisioner::Cookbook->directors ) {
                    my $files   = Provisioner::Cookbook->recipe_files( $name, $distro );
                    my @modules = map { local ($_) = $_; File::Spec->abs2rel($_) } @{ $files->{modules} };
                    foreach my $template ( @{ $files->{templates} } ) {
                        push @{ $stands_for{ File::Spec->abs2rel($template) } }, @modules;
                    }
                }
            }
            $stands_for{'templates/makefile.tt'} = ['bin/new_config'];

            # Rendered by bin/new_config from the guest_secrets of every recipe, so
            # no recipe names it in tests.
            $stands_for{'templates/tests/guest_secrets.tt'} = ['bin/new_config'];
        }
        my %unique = map { $_ => 1 } @{ $stands_for{$path} // [] };
        my @unique = sort keys %unique;
        return @unique;
    }

    if ( $path =~ m{\Ascripts/[^/]+\z} ) {
        my %tests = map { $_ => 1 } tests_naming( File::Basename::basename($path) ), 't/new_config-packaging.t';
        my @tests = sort keys %tests;
        return @tests;
    }

    return tests_naming($path)                               if $REFRESH_HOOKS{$path} || $path eq 'hypervisors.conf.example' || $path eq 'clod.json' || $path =~ m{\Acompletions/[^/]+\z};
    return ( 'lib/Trog/HV/Libvirt.pm', tests_naming($path) ) if $path eq 'virtiofs-better';
    return 'lib/Provisioner/IPPool.pm'                       if $path =~ m{\Aschema/ips(?:[.]v\d+[.]update)?[.]sql\z};

    # bin/new_config copies it into the configuration of every domain.
    return 'bin/new_config' if $path eq 'openssl.conf';

    return 'lib/Provisioner/Cookbook.pm' if $path =~ m{\Alib/Provisioner/Recipe/.+[.]pm\z};

    return;
};

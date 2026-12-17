package Provisioner::Cookbook;

#ABSTRACT: What recipes there are, what each takes, and what a configuration for them looks like.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Clone qw{clone};
use Cpanel::JSON::XS();
use Cwd();
use Digest::SHA();
use File::Basename();
use File::Find();
use List::Util qw{any uniq};
use Provisioner::Utils();
use File::Slurper();
use File::Slurper::Temp();
use File::Temp();
use Hash::Merge();
use JSON::Validator::Schema::Troglodyne;
use URI();
use YAML::XS();

use Trog::Config();
use Trog::Hypervisors::Config();
use Trog::Patterns();
use Trog::Secrets();
use Trog::Utils();

# The name of a bin of the ip_pool.
my $BIN_NAME = qr/\A [[:lower:]] [[:lower:][:digit:]_-]* \z/;

=head1 NAME

Provisioner::Cookbook - what recipes there are, what each takes, and what a
configuration for them looks like before anybody fills it in.

=head1 SYNOPSIS

    use Provisioner::Cookbook();

    my @all = Provisioner::Cookbook->names();
    my %spec = Provisioner::Cookbook->spec('mariadb');

    my ($config, @todo) = Provisioner::Cookbook->scaffold('mariadb');
    # $config: { version => 'CHANGEME', root_pw => 'CHANGEME', ... }
    # @todo:   qw{mariadb.dumpfile mariadb.root_pw mariadb.version}

=head1 DESCRIPTION

Every recipe declares what it takes in C<args()>, an OpenAPIv3 object schema.
From those declarations alone, this module answers three questions: which recipes
exist, what each one accepts, and what the smallest working configuration is.

F<bin/recipes> answers the first two and F<bin/new_guest> answers the third.
Both are this module with a command line.

L<Provisioner::Recipe> defines what a recipe is.  This module lists the
recipes.  It is not under F<Provisioner/Recipe/>, because the code discovers
and loads everything there as a recipe.

=head1 CLASS METHODS

=head2 recipe_dir

Returns the directory that holds the recipe modules.  It is found relative to
this file, so a checkout and an installed dist give the same answer.

Takes no arguments.

Returns Str, the directory.

    my $dir = Provisioner::Cookbook->recipe_dir;

=cut

sub recipe_dir { return File::Basename::dirname(__FILE__) . '/Recipe' }

=head2 use_libdirs(@to_include)

Makes the recipes of each vendor F<libdir> available: its F<lib/> goes onto
C<@INC>, and C<has>, C<names> and C<load> search its recipe directory.  A
directory already in use is skipped, so this is safe to call again.  Returns
every F<libdir> in use, in order.

C<configuration> and C<remember> call this for each C<libdir> that a
C<_global> names, in C<_base> or in a domain.  So every tool that reads the
configuration sees the vendor recipes before it asks about a recipe.

The vendor directories come after this checkout, both on C<@INC> and in the
search.  A vendor recipe with the name of a recipe here is never loaded.  This
is process-wide, as C<@INC> is, and C<forget> does not undo it.

=over 4

=item \@to_include - Str - each F<libdir>; a false one is skipped

=back

Returns a list of Str, the F<libdir>s in use.

    my \@libdirs = Provisioner::Cookbook->use_libdirs('/bogus/vendor');

=cut

# The vendor libdirs whose lib/ this has appended to @INC, in order.
my @LIBDIRS;

sub use_libdirs {
    my ( $class, @to_include ) = @_;

    foreach my $libdir ( grep { $_ } @to_include ) {
        next if any { $_ eq $libdir } @LIBDIRS;
        push( @LIBDIRS, $libdir );
        push( @INC,     "$libdir/lib" );
    }

    return @LIBDIRS;
}

=head2 recipe_dirs

Returns the directories that hold recipe modules, in the order they are
searched: C<recipe_dir>, then the recipe directory of each F<libdir> from
C<use_libdirs> that has one.

Takes no arguments.

Returns a list of Str, the directories.

    my \@dirs = Provisioner::Cookbook->recipe_dirs;

=cut

sub recipe_dirs {
    my ($class) = @_;
    return ( $class->recipe_dir, grep { -d } map { "$_/lib/Provisioner/Recipe" } @LIBDIRS );
}

=head2 recipe_file($relative)

Returns the path of the first file named C<$relative> in C<recipe_dirs>, such
as C<nginx.pm> or C<Ubuntu/nginx.pm>, or undef when none has it.

=over 4

=item relative - Str - the path of the file, relative to a recipe directory

=back

Returns Str or undef: the path.

    my $path = Provisioner::Cookbook->recipe_file('Ubuntu/nginx.pm');

=cut

sub recipe_file {
    my ( $class, $relative ) = @_;

    ## no critic (ValuesAndExpressions::ProhibitFiletest_f) -- whether there is one is the whole question
    return List::Util::first { -f } map { "$_/$relative" } $class->recipe_dirs;
}

=head2 template_dir

Returns the template directory.  It is found relative to this file, for the
same reason as C<recipe_dir>.

Takes no arguments.

Returns Str, the directory.

    my $dir = Provisioner::Cookbook->template_dir;

=cut

sub template_dir { return Cwd::abs_path( File::Basename::dirname(__FILE__) . '/../../templates' ) }

=head2 template_dirs($distro, @libdirs)

Returns an array reference of the template search path for a build, in the
order that a renderer tries it.

The directory for a distribution comes before the generic one.  So
F<templates/ubuntu/nginx.tt> wins over F<templates/nginx.tt>, because the
renderer finds it first.  No other code knows about this order.  Every fragment
today is written for apt and systemd, so it lives under F<ubuntu/>.
F<templates/> holds what is truly shared: F<makefile.tt> and most of F<files/>
and F<tests/>.

Each vendor F<libdir> comes after the checkout, in the same pattern.  A vendor
recipe adds to what ships here and does not override it.

The distribution's directory is the one its recipe names in C<template_subdir>.
That recipe looks up its own generated files there as well, so the two cannot
name different directories.  C<$distro> has to name a distro recipe.

=over 4

=item distro - Str - optional: the name of a distro recipe

=item \@libdirs - Str - each vendor F<libdir>

=back

Returns ArrayRef[Str], the directories.  Dies as C<load> does for a C<$distro>
that is not a recipe.

    my $dirs = Provisioner::Cookbook->template_dirs('ubuntu');

=cut

sub template_dirs {
    my ( $class, $distro, @libdirs ) = @_;

    my $subdir = $distro ? $class->load($distro)->template_subdir : undef;
    my @bases  = ( $class->template_dir, map { "$_/templates" } @libdirs );
    return [ map { ( ( $subdir ? "$_/$subdir" : () ), $_ ) } @bases ];
}

=head2 names

Returns, sorted, the name of every recipe that a domain can be built with,
from each of C<recipe_dirs>.  Dies if C<recipe_dir> does not exist.

This leaves out the recipes that direct a build and do not take part in it,
because nobody writes one under a domain.  See C<directors>.

Takes no arguments.

Returns a list of Str, the names.

    my \@names = Provisioner::Cookbook->names;

=cut

sub names {
    my ($class) = @_;

    my $dir = $class->recipe_dir;
    die "Could not read $dir\n" unless -d $dir;

    my %director = map { $_ => 1 } $class->directors();
    my @names;
    foreach my $recipes ( $class->recipe_dirs ) {
        foreach my $file ( Provisioner::Utils::files_in($recipes) ) {
            next unless substr( $file, -3 ) eq '.pm';
            my $name = substr( $file, 0, -3 );
            push( @names, $name ) unless $director{$name};
        }
    }

    my @sorted = sort( uniq(@names) );
    return @sorted;
}

=head2 fetch_hosts

Returns every host that any recipe names in C<fetch_hosts>, sorted and without
duplicates.  L<Provisioner::Recipe::fetchcache> uses these hosts by default.

This loads every recipe, which C<names> does not.  It asks once for each set of
C<use_libdirs>, because the answer is a fact about the code.

Takes no arguments.

Returns a list of Str, the hosts.  Dies as C<load> does.

    my \@hosts = Provisioner::Cookbook->fetch_hosts;

=cut

sub fetch_hosts {
    my ($class) = @_;

    state %hosts;
    my $hosts = $hosts{ join( "\0", @LIBDIRS ) } //= [ List::Util::uniq( sort map { local ($_) = $_; $class->load($_)->fetch_hosts } $class->names ) ];
    return @$hosts;
}

=head2 secret_references()

Every C<secret:> reference this installation asks the store for, sorted and
without duplicates.  These go in:

=over 4

=item * What the configuration writes down, at any depth, which
C<needed()> of L<Trog::Secrets> finds.

=item * What each recipe of each domain places from the store, which its
C<guest_secrets> names.

=item * The key of each configured domain, which opens the guest and which
C<ref_for_key()> of L<Trog::Guest> names.

=item * The ssh host key of the guest of each configured domain, which
C<host_key_ref()> of L<Provisioner::Recipe::sshd> names.  Every guest has that recipe,
and no configuration names it, so the loop over the recipes of a domain does
not find it.

=item * What a block of F<hypervisors.conf> names, such as a hypervisor's API
token, which C<secret_references()> of L<Trog::Hypervisors::Config> finds.

=back

F<bin/forget_secret> asks so that it can refuse to delete one that is still
wanted, and F<bin/regroup_secrets> asks so that it knows which group each entry
belongs in.  Neither can work it out from the store itself: an entry says what
it is called, not who reads it.

A recipe this installation does not have is skipped rather than fatal, as in
C<configured_fetch_hosts>.

Takes no arguments.

Returns a list of Str, the references.  Dies when a file of the configuration is
not valid YAML, and when a recipe cannot be loaded.

    my \@refs = Provisioner::Cookbook->secret_references;

=cut

sub secret_references {
    my ($class) = @_;

    my $conf   = $class->configuration();
    my %needed = Trog::Secrets->needed($conf);

    my @refs = ( values %needed, Trog::Hypervisors::Config->load( Trog::Hypervisors::Config->default_path )->secret_references );

    foreach my $domain ( grep { $_ ne '_base' } sort keys %$conf ) {
        my $config  = $class->domain_config( $domain, $conf );
        my $install = $class->install_dir( $domain, $conf );

        # Not a use at the top: Trog::Guest loads Net::OpenSSH::More, which
        # loads File::HomeDir in a BEGIN block, which stats the filesystem
        # looking for xdg-user-dir.  Every test that mocks the filesystem loads
        # this module, and an unmocked stat is fatal there.
        require Trog::Guest;
        push( @refs, Trog::Guest->ref_for_key($domain), $class->load('sshd')->host_key_ref($domain) );

        foreach my $recipe ( sort keys %$config ) {
            next unless $class->has($recipe);

            my %placed = eval { $class->load($recipe)->guest_secrets( $install, $domain, %{ $config->{$recipe} // {} } ) } or next;
            push( @refs, map { $_->{ref} } grep { ref eq 'HASH' && $_->{ref} } values %placed );
        }
    }

    return uniq( sort grep { $_ } @refs );
}

=head2 configured_fetch_hosts

Returns every host that the configured domains of this installation download
from, sorted and without duplicates.  Each recipe of a domain is asked
C<fetch_hosts> with the configuration of that domain.

C<fetch_hosts> above cannot give this answer, because it asks the class with no
configuration.  So a recipe with a configured upstream names only its default
host.  Examples are C<repo_url> in koan and trogrunner, and C<api_url> in
admincode.  The C<upstreams> of L<Provisioner::Recipe::fetchcache> default to this
list together with C<fetch_hosts>.  So the cache also answers for a host that
only a F<recipes.d> entry names.

Dies if a recipe cannot say which hosts a domain fetches from.

This method does not cache its answer.  C<configuration> already remembers
each file by path.  A second cache with a different lifetime goes stale under a
test that points C<TROG_PROVISIONER_CONFIG> at a different place.

Takes no arguments.

Returns a list of Str, the hosts.

    my \@hosts = Provisioner::Cookbook->configured_fetch_hosts;

=cut

sub configured_fetch_hosts {
    my ($class) = @_;

    my $conf = $class->configuration();
    my @hosts;

    # _base holds what every domain gets, and it is not a guest of its own.
    foreach my $domain ( grep { $_ ne '_base' } sort keys %$conf ) {
        my $config = $class->domain_config( $domain, $conf );

        foreach my $recipe ( sort keys %$config ) {

            # Other code reports a recipe that this installation does not have.
            # Here it is not a reason to fetch nothing.
            next unless $class->has($recipe);
            eval { push( @hosts, $class->load($recipe)->fetch_hosts( %{ $config->{$recipe} // {} } ) ); 1 } or do {
                die "The $recipe recipe could not say which hosts $domain fetches from: $@";
            };
        }
    }

    return List::Util::uniq( sort grep { $_ } @hosts );
}

=head2 cache_classes

Returns every cache class that any recipe declares, as a list of C<{ class
=E<gt> ..., pattern =E<gt> ... }>.  L<Provisioner::Recipe::fetchcache> uses
them to decide how long it keeps a file.

This asks every recipe, not only the recipes of one domain, because the cache
serves the whole fleet.  It asks once for each set of C<use_libdirs>.

Takes no arguments.

Returns a list of HashRef.  Dies as C<load> does.

    my \@classes = Provisioner::Cookbook->cache_classes;

=cut

sub cache_classes {
    my ($class) = @_;

    state %classes;
    my $classes = $classes{ join( "\0", @LIBDIRS ) } //= [ map { local ($_) = $_; $class->load($_)->cache_classes } $class->names ];
    return @$classes;
}

=head2 directors

Returns the recipes that direct a build and do not run in one: C<vm>, and the
distro recipe of each distribution that has a namespace.

They are recipes in all other ways.  They declare C<args>, F<recipes.yaml>
configures them, and C<bin/recipes> prints their schema.  But nobody names one
under a domain, just as nobody names the hypervisor there.  So C<names> leaves
them out.  C<has> and C<load> still answer for them.

The list comes from names, not from C<is_module> on each module, because
C<names> loads nothing.  C<abstract> reads the file for the same reason.
C<t/recipes.t> makes sure that the two answers agree.

Takes no arguments.

Returns a list of Str, the names.

    my \@directors = Provisioner::Cookbook->directors;    # ( 'vm', 'ubuntu' )

=cut

sub directors {
    my ($class) = @_;
    return ( 'vm', $class->distros() );
}

=head2 $class->distros_in_use()

The distributions and releases that the configuration builds guests of, as
pairs of a loaded distro recipe and a release: the C<distro> of each domain's
C<_global>, C<ubuntu> where it names none, and the C<release> there, or the one
that recipe pins.  For a configuration with no domains yet, the
pinned release of C<ubuntu> alone.  A preflight check that asks whether a
hypervisor has an image asks it for each pair.

Takes no arguments.

Returns a list of ArrayRef, each C<[ $class, $release ]>.  Dies as C<load> does
for a C<distro> that names no recipe, and as the distro recipe does for a
release that it does not pin.

    for my $pair ( Provisioner::Cookbook->distros_in_use ) { my ( $distro, $release ) = \@$pair; ... }

=cut

sub distros_in_use {
    my ($class) = @_;

    my $conf = eval { $class->configuration() } // {};

    my %named;
    foreach my $domain ( $class->domains($conf) ) {
        my $global = eval { $class->global_config( $domain, $conf ) } // {};
        my $name   = $global->{distro}                                // 'ubuntu';
        $named{$name}{ $global->{release} // $class->load($name)->release } = 1;
    }
    $named{ubuntu} = { $class->load('ubuntu')->release => 1 } unless %named;

    return map {
        my $name = $_;
        map { local ($_) = $_; [ $class->load($name), $_ ] } sort keys %{ $named{$name} }
    } sort keys %named;
}

=head2 $class->globals_in_use($key)

Every value that C<$key> takes in the C<_global> of a domain, sorted, without
repeats.  A preflight check that asks whether a hypervisor can build what the
guests ask for asks it for C<size_key>: the types the configuration names, and
nothing about a type nobody uses.

=over 4

=item key - Str - the key of C<_global>

=back

Returns a list of Str, the values.

    my \@types = Provisioner::Cookbook->globals_in_use('linode_type');

=cut

sub globals_in_use {
    my ( $class, $key ) = @_;

    my $conf = eval { $class->configuration() } // {};
    my %named;
    foreach my $domain ( $class->domains($conf) ) {
        my $value = ( eval { $class->global_config( $domain, $conf ) } // {} )->{$key};
        $named{$value} = 1 if defined $value && length $value;    ## no critic (ValuesAndExpressions::ProhibitDefinedBeforeLength) -- what somebody wrote, whatever it is
    }

    my @named = sort keys %named;
    return @named;
}

=head2 distros

Returns, sorted and in lower case, the distributions that have recipes.  These
are the values that C<distro> in the C<_global> block of a domain can take.

There is one for each subdirectory of the recipe directory.  C<Recipe/Ubuntu/>
holds the specializations for Ubuntu, and C<Recipe/ubuntu.pm> is the distro
recipe itself.  The list comes from the directory, so to add a distribution you
add files.

Takes no arguments.

Returns a list of Str, the names.

    my \@distros = Provisioner::Cookbook->distros;    # ( 'ubuntu' )

=cut

sub distros {
    my ($class) = @_;
    my @distros = sort map { lc } Provisioner::Utils::dirs_in( $class->recipe_dir );
    return @distros;
}

=head2 has($name)

Returns true if there is a recipe named C<$name> in C<recipe_dirs>.  A name
that is not a single word is never a recipe.

=over 4

=item name - Str - the name of the recipe

=back

Returns Bool.

    print "there is one\n" if Provisioner::Cookbook->has('nginx');

=cut

sub has {
    my ( $class, $name ) = @_;
    return 0 unless defined $name && $name =~ m/\A\w+\z/;

    return defined $class->recipe_file("$name.pm");
}

=head2 load($name, %opts)

Loads the recipe C<$name> and returns its class name.

Dies if there is no recipe by that name, and points to C<bin/recipes> for the
list.  A typo is the likeliest reason for a bad name.  Also dies if the module
does not inherit from L<Provisioner::Recipe>.

C<distro> asks for the specialization of the recipe for that distribution, for
example C<Provisioner::Recipe::Ubuntu::nginx> in place of
C<Provisioner::Recipe::nginx>.  This is how a build chooses its package names.
A recipe with no specialization for that distribution comes back as itself.
Most recipes install nothing, and a shared C<deps> stays shared.

Only a missing specialization falls back to the recipe itself.  If the file
exists, this C<require>s it with no C<eval>, so a specialization that does not
compile stops the run.  With a fallback, a typo in F<Ubuntu/mail.pm> gives a
guest without postfix, and nothing says why.  For the same reason, this dies if
the specialization does not inherit from the recipe.  Otherwise a subclass that
forgot its C<parent> inherits an empty C<deps> and quietly installs nothing.

=over 4

=item name - Str - the name of the recipe

=item distro - Str - optional: the distribution, whose specialization is wanted

=back

Returns Str, the name of the class.

    my $class = Provisioner::Cookbook->load( 'nginx', distro => 'ubuntu' );    # 'Provisioner::Recipe::Ubuntu::nginx'

=cut

sub load {
    my ( $class, $name, %opts ) = @_;

    die "No recipe named '" . ( $name // '' ) . "'.\n" . "Try `bin/recipes` for the ones there are.\n"
      unless $class->has($name);

    my $module = "Provisioner::Recipe::$name";
    require "Provisioner/Recipe/$name.pm";    ## no critic (Modules::RequireBarewordIncludes)

    die "$module loaded but is not a Provisioner::Recipe\n"
      unless $module->isa('Provisioner::Recipe');

    return $module unless defined $opts{distro} && $opts{distro} =~ m/\A\w+\z/;

    my $namespace = ucfirst lc $opts{distro};
    return $module unless defined $class->recipe_file("$namespace/$name.pm");

    my $specific = "Provisioner::Recipe::${namespace}::$name";
    require "Provisioner/Recipe/$namespace/$name.pm";    ## no critic (Modules::RequireBarewordIncludes)

    die "$specific loaded but is not a $module.  A distro's version of a recipe has to\ninherit from it -- add `use parent qw{$module}`.\n"
      unless $specific->isa($module);

    return $specific;
}

=head2 abstract($name)

Returns the one-line description from the C<#ABSTRACT> line of the recipe, or
undef if there is none.  Dies if it cannot close the file.

It reads the file and does not load the module.  So a list of every recipe
costs one open for each recipe and no module loads.

=over 4

=item name - Str - the name of the recipe

=back

Returns Str or undef: the abstract.

    my $abstract = Provisioner::Cookbook->abstract('nginx');

=cut

sub abstract {
    my ( $class, $name ) = @_;

    my $path = $class->recipe_file("$name.pm") // return undef;
    open( my $fh, '<', $path ) or return undef;
    while ( my $line = <$fh> ) {
        next unless $line =~ m/\A\s*[#]\s*ABSTRACT:\s*(\N+?)\s*\z/;
        my $abstract = $1;
        close($fh) or die "Could not close $path: $!\n";
        return $abstract;
    }
    close($fh) or die "Could not close $path: $!\n";
    return undef;
}

=head2 spec($name, %opts)

Returns the C<args()> schema of the recipe C<$name>, as a hash.  Dies as
C<load> does.

C<args()> is an instance method, and C<validate> calls it on an object.  A
recipe can compute a default from C<$self>.  So this calls C<args()> on an
object and not on the class name.  C<%opts> become the fields of that object.

C<output_dir> defaults to one scratch directory for the process, which is
removed at exit.  At least one recipe generates a secret and writes it there
when it is asked what it takes.  A description of a recipe must not leave files
in the current directory.

A recipe can do real work here.  The garage recipe asks GitHub for the current
release to use as its version default.  So C<spec('garage')> makes a network
request and takes as long as that request.

=over 4

=item name - Str - the name of the recipe

=item opts - HASH - the fields of the object, with C<output_dir>, Str, optional

=back

Returns a list of pairs, the schema.

    my %spec = Provisioner::Cookbook->spec('nginx');

=cut

sub spec {
    my ( $class, $name, %opts ) = @_;

    my $module = $class->load($name);

    state $scratch;
    $opts{output_dir} //= ( $scratch //= File::Temp::tempdir( CLEANUP => 1 ) );

    return bless( \%opts, $module )->args();
}

=head2 recipe_files($name, $distro)

The files that the recipe C<$name> is made of, for the distribution
C<$distro>.  A change to one of them changes what the recipe does to a guest.

=over 4

=item * C<modules>: the module of the recipe, and the module of its
specialization for C<$distro>, when there is one.

=item * C<templates>: in each directory of C<template_dirs>, its fragment and
its global fragment, and each key of its C<template_files> under F<files/>.
The guest tests of C<tests> under F<tests/> of C<template_dir>.  For a distro
recipe, also each F<files/$distro.*.tt>, which it renders in C<enrich> and does
not name in C<template_files>.  Then each template that one of those includes
with C<INCLUDE>, and what that one includes in turn.

=back

A template is a place where the renderer looks, and not only a file that is
there.  So a list holds the path in each directory of the search, whether or
not a file is there now.  A file that moves from F<templates/> to
F<templates/ubuntu/> is the same template.

C<template_files> is asked with no recipes and with every recipe, because
C<ufw> names the profile of each recipe that is on the guest, and the profile
that it drops when none is.

F<.tests-covering-map.pl> turns these around, to find the recipe that a
template stands for.  F<bin/health> asks which of them changed since a guest
was built.  It asks once for each recipe, distribution and set of
C<use_libdirs>, and remembers the answer.

=over 4

=item name - Str - the name of the recipe

=item distro - Str - the name of a distro recipe

=back

Returns HashRef, of C<modules> and C<templates>, each an ArrayRef[Str] of
paths.  Dies as C<load> does.

    my $files = Provisioner::Cookbook->recipe_files( 'nginx', 'ubuntu' );

=cut

sub recipe_files {
    my ( $class, $name, $distro ) = @_;

    state %files;
    my $memo = join( "\0", $name, $distro, @LIBDIRS );
    return $files{$memo} if $files{$memo};

    my $recipe_class = $class->load( $name, distro => $distro );
    my $dirs         = $class->template_dirs( $distro, @LIBDIRS );

    # One scratch directory for the process, as in spec().  ufw clears a
    # directory under it in template_files.
    state $scratch;
    my $recipe = $recipe_class->new(
        distro          => $distro,
        target_packager => $class->load($distro)->packager,
        template_dirs   => $dirs,
        output_dir      => ( $scratch //= File::Temp::tempdir( CLEANUP => 1 ) ),
    );

    my %template_files = ( $recipe->template_files(), $recipe->template_files( $class->names, $class->directors ) );
    my @in_dirs        = ( @{$recipe}{qw{template global_template}}, map { "files/$_" } sort keys %template_files );

    my @templates = map {
        my $dir = $_;
        map { "$dir/$_" } @in_dirs
    } @{$dirs};
    my $tests = $class->template_dir . '/tests';
    push @templates, map { "$tests/$_" } $recipe->tests;
    if ( any { $_ eq $name } $class->distros ) {
        foreach my $dir ( @{$dirs} ) { push @templates, glob "$dir/files/$name.*.tt" }
    }

    # What each template includes, and what that includes, until nothing new.
    my %seen;
    my @todo = @templates;
    while ( defined( my $includer = shift @todo ) ) {
        next if $seen{$includer}++;
        open( my $fh, '<', $includer ) or next;
        my $text = do { local $/; <$fh> };
        close($fh) or die "Could not close $includer: $!\n";
        foreach my $included ( $text =~ m{\[%\s*INCLUDE\s+["']([^"']+)["']}g ) {
            my @found = grep { -e } map { "$_/$included" } @{$dirs};
            push @templates, @found;
            push @todo,      @found;
        }
    }

    my @modules = grep { defined } map { local ($_) = $_; $class->recipe_file($_) } ( ( ucfirst lc $distro ) . "/$name.pm", "$name.pm" );

    return $files{$memo} = { modules => \@modules, templates => [ uniq @templates ] };
}

=head2 properties($spec)

Returns the C<properties> hash of an object schema, or an empty hash if
C<$spec> has none.

It reads only C<properties>, which is the name that OpenAPIv3 uses and that the
validator reads.  A schema that spells it C<parameters> gets an empty hash
here.  A scaffold that offered those fields claims that the recipe checks
something that it does not check.  F<t/Provisioner-Cookbook.t> fails on any
recipe that spells it C<parameters>.

=over 4

=item spec - HashRef - an object schema

=back

Returns HashRef, the properties.

    my $props = Provisioner::Cookbook->properties( { Provisioner::Cookbook->spec('nginx') } );

=cut

sub properties {
    my ( $class, $spec ) = @_;
    return {} unless ref $spec eq 'HASH';
    return ref $spec->{properties} eq 'HASH' ? $spec->{properties} : {};
}

=head2 defaults($name, %opts)

Returns the defaults that the schema of recipe C<$name> declares, as a hash of
field to value.  C<%opts> go to C<spec>.

This is for a caller that fills in a field itself and does not let the
validator do it.  C<bin/new_config> writes F<provision.conf>, and
C<bin/new_guest> writes a domain block.  With this, the value that they write is
the value that the recipe uses.

It returns only top-level fields that declare a default.  A nested default
belongs to the object that declares it, and the validator applies it.  See
C<args()> of L<Provisioner::Recipe>.

=over 4

=item name - Str - the name of the recipe

=item opts - HASH - as for C<spec>

=back

Returns a list of pairs, from each field to its default.  Dies as C<spec> does.

    my %defaults = Provisioner::Cookbook->defaults('nginx');

=cut

sub defaults {
    my ( $class, $name, %opts ) = @_;

    my $props = $class->properties( { $class->spec( $name, %opts ) } );
    return map { exists $props->{$_}{default} ? ( $_ => $props->{$_}{default} ) : () } keys %$props;
}

=head2 PLACEHOLDER

Returns the value for a required field that has no default: the string
C<CHANGEME>.

It is an obvious string on purpose.  A required boolean filled in with a
plausible C<0> provisions quietly and wrongly.  This string fails validation of
a boolean, and the error names the key.

Takes no arguments.

Returns Str, C<CHANGEME>.

    my $todo = Provisioner::Cookbook->PLACEHOLDER;

=cut

sub PLACEHOLDER { return 'CHANGEME' }

=head2 scaffold($name, %opts)

Returns the smallest configuration for recipe C<$name> that can work, and a
list of the dotted paths in it that a person still has to fill in.  Dies as
C<spec> does.

    my ($config, @todo) = Provisioner::Cookbook->scaffold('mariadb');

A required field gets its default if the recipe has one, and C<PLACEHOLDER> if
not.  Other fields are left out, so the defaults of the recipe keep applying and
are not frozen into the generated file.

C<all> also includes the optional fields, with their defaults where they have
them.  Use it when you intend to edit the full list anyway.

C<provided> is configuration that comes from somewhere else, usually the
C<_base> block of F<recipes.yaml>.  Its fields are left out and are not
reported as missing.  A request for a value that is already supplied makes a
generated file pin fields that nobody meant to pin.

C<output_dir> goes to C<spec>.

The configuration is undef for a recipe that needs nothing.  The configuration
files spell that as a bare C<nosnap:> with nothing under it.  The domain still
gets what C<_base> says about the recipe.  See C<domain_config>.

=over 4

=item name - Str - the name of the recipe

=item all - Bool - optional: also the optional fields

=item provided - HashRef - optional: the configuration from somewhere else

=item output_dir - Str - optional: as for C<spec>

=back

Returns a list: HashRef or undef, the configuration, then Str, each dotted
path to fill in.

=cut

sub scaffold {
    my ( $class, $name, %opts ) = @_;

    my %spec = $class->spec( $name, output_dir => $opts{output_dir} );

    # A node is an object of the schema, or a value in one.  The nodes are
    # listed first, and then each is decided after all the nodes under it.
    my @nodes = ( { object => 1, prop => \%spec, path => $name, opts => \%opts } );
    for ( my $i = 0; $i < scalar(@nodes); $i++ ) {
        my $node = $nodes[$i];
        my ( $prop, $path, $opts ) = @$node{qw{prop path opts}};

        my @under;
        if ( $node->{object} ) {
            my $props    = $class->properties($prop);
            my %required = map { $_ => 1 } @{ $prop->{required} // [] };
            my $provided = ref $opts->{provided} eq 'HASH' ? $opts->{provided} : {};

            # The build fills in a readOnly field, so an operator writes
            # nothing there.
            @under = map { { key => $_, prop => $props->{$_}, path => "$path.$_", opts => { %$opts, provided => $provided->{$_} } } }
              grep { ref $props->{$_} eq 'HASH' && !exists $provided->{$_} && !$props->{$_}{readOnly} && ( $required{$_} || $opts->{all} ) }
              sort keys %$props;
        }
        elsif ( !exists $prop->{default} ) {
            my $type = $prop->{type} // '';
            @under = ( { object => 1, prop => $prop, path => $path, opts => $opts } ) if $type eq 'object';
            @under = ( { prop   => $prop->{items} // {}, path => "$path\[0]", opts => $opts } ) if $type eq 'array';
        }

        $node->{under} = \@under;
        push( @nodes, @under );
    }

    foreach my $node ( reverse @nodes ) {
        my ( $prop, $path ) = @$node{qw{prop path}};
        my $type = $prop->{type} // '';
        my ($only) = map { $_->{result} } @{ $node->{under} };

        if ( $node->{object} ) {
            my ( %out, @todo );
            foreach my $field ( grep { defined $_->{result}[0] } @{ $node->{under} } ) {
                my ( $value, @sub ) = @{ $field->{result} };
                $out{ $field->{key} } = $value;
                push @todo, @sub;
            }
            $node->{result} = [ \%out, @todo ];
        }
        elsif ( exists $prop->{default} ) {
            $node->{result} = [ clone( $prop->{default} ) ];
        }
        elsif ( $type eq 'object' && %{ $only->[0] } ) {
            $node->{result} = $only;
        }
        elsif ( $type eq 'object' && !$prop->{minProperties} ) {

            # An object with only additionalProperties has nothing to
            # scaffold.  It is left out, unless it must have a property, and
            # then a person must choose one, below.
            $node->{result} = [undef];
        }
        elsif ( $type eq 'array' ) {
            my ( $item, @todo ) = @$only;
            $node->{result} = defined $item ? [ [$item], @todo ] : [ [] ];
        }
        else {
            $node->{result} = [ $class->PLACEHOLDER, $path ];
        }
    }

    my ( $config, @todo ) = @{ $nodes[0]{result} };
    return ( undef,   @todo ) unless ref $config eq 'HASH' && %$config;
    return ( $config, @todo );
}

# The walk of resolve_dependencies over the recipes of @$named, with the
# provisioner options that a scaffold has.  Returns what resolve_dependencies
# returns, and the domain_conf that it filled in.
my sub scaffold_walk ( $class, $named, %opts ) {
    my $base   = ref $opts{base} eq 'HASH'          ? $opts{base}          : {};
    my $global = ref $opts{global_config} eq 'HASH' ? $opts{global_config} : {};
    my $distro = $global->{distro} // 'ubuntu';

    # Worked out here and not asked of the caller, because bin/new_guest does
    # not know which packager a distribution uses.
    # One scratch directory for the process, as in spec(), because nothing here
    # writes to it.
    state $scratch;
    my %provisioner = (
        distro          => $distro,
        target_packager => $class->load($distro)->packager,
        template_dirs   => $class->template_dirs($distro),
        output_dir      => $opts{output_dir} // ( $scratch //= File::Temp::tempdir( CLEANUP => 1 ) ),
    );

    # One entry for each named recipe.  The walk merges what each dependency
    # contributes into these.
    my %domain_conf = map { local ($_) = $_; $_ => clone( $base->{$_} // {} ) } @$named;

    my ( $modules, $builders ) = $class->resolve_dependencies(
        modules       => [@$named],
        domain_conf   => \%domain_conf,
        global_config => $global,
        distro        => $distro,
        provisioner   => \%provisioner,
        domain        => $opts{domain},
    );
    return ( $modules, $builders, \%domain_conf );
}

=head2 $class->recipes_with(\@named, %opts)

Returns the recipes of C<@named> and every recipe that they require, as
C<bin/new_config> adds them.  C<%opts> is as in C<scaffold_dependencies>.

=over 4

=item named - ArrayRef[Str] - the recipes that a person named

=item opts - HASH - as for C<scaffold_dependencies>

=back

Returns a list of Str, the names.  Dies as C<resolve_dependencies> does.

    my \@recipes = Provisioner::Cookbook->recipes_with( ['tcms'], domain => 'web.test.test' );

=cut

sub recipes_with {
    my ( $class, $named, %opts ) = @_;

    my ( $modules, $builders ) = scaffold_walk( $class, $named, %opts );
    return grep { local ($_) = $_; $builders->{$_}->is_module } @$modules;
}

=head2 scaffold_dependencies(\@named, %opts)

Returns a hash reference of the blocks that a domain needs for recipes that
nobody named, and the dotted paths in them that a person still has to fill in.

    my ( $blocks, @todo ) = Provisioner::Cookbook->scaffold_dependencies( ['grafanasyslog'] );

C<scaffold> answers for one recipe, and C<bin/new_guest> asks it about each
recipe on its command line.  That is not the full set that the guest is built
from.  C<bin/new_config> adds each dependency from C<required_recipes>, so a
recipe that nobody named can arrive with required fields of its own.  The
recipe that asked for it usually supplies them.  When it cannot, a person must
know.  For example, C<grafana> wants an C<admin_password>, and a dependent
recipe cannot choose a password for the operator.  Without this, the report
says that there is nothing to fill in.  Then C<bin/new_config> refuses the
configuration when the guest is already going up.

Only dependencies that still want a value come back.  The depsolver adds the
recipe either way, so a block here is a place to put a value, not a request for
the recipe.

C<base> is the C<_base> block and C<global_config> is the C<_global> block, as
F<recipes.yaml> lays them out.  C<domain> is required, as in
C<resolve_dependencies>.  C<all> and C<output_dir> go to C<scaffold>.

Dies as C<resolve_dependencies> does, which includes a C<required_recipes> sub
that cannot answer without the global configuration.

=over 4

=item named - ArrayRef[Str] - the recipes that a person named

=item domain - Str - the domain

=item base - HashRef - optional: the C<_base> block

=item global_config - HashRef - optional: the C<_global> block

=item all - Bool - optional: as for C<scaffold>

=item output_dir - Str - optional: as for C<scaffold>

=back

Returns a list: HashRef, the blocks, then Str, each dotted path to fill in.

=cut

sub scaffold_dependencies {
    my ( $class, $named, %opts ) = @_;

    my $base = ref $opts{base} eq 'HASH' ? $opts{base} : {};
    my ( $modules, $builders, $domain_conf ) = scaffold_walk( $class, $named, %opts );

    # The caller already scaffolded the recipes it named.
    my %named = map { $_ => 1 } @$named;

    my ( %blocks, @todo );
    foreach my $dep (@$modules) {
        next if $named{$dep};
        next unless $builders->{$dep}->is_module;

        my ( $config, @needed ) = $class->scaffold(
            $dep,
            all        => $opts{all},
            output_dir => $opts{output_dir},
            provided   => { %{ $domain_conf->{$dep} // {} }, %{ $base->{$dep} // {} } },
        );
        next unless @needed;

        $blocks{$dep} = $config;
        push @todo, @needed;
    }

    return ( \%blocks, @todo );
}

=head2 placeholders_in($config, $path)

Returns every place in C<$config> that still holds C<PLACEHOLDER>, as dotted
paths, with a list item as C<[n]>.  C<$path> is the prefix for those paths, and
is empty by default.

A placeholder is a valid string, so nothing downstream rejects it.
C<root_pw: CHANGEME> validates, provisions, and gives a database whose root
password is CHANGEME.  So a person must look, and this method finds what to
look at.

=over 4

=item config - HashRef - the configuration

=item path - Str - optional: the prefix of the paths

=back

Returns a list of Str, the paths.

    my \@todo = Provisioner::Cookbook->placeholders_in( $config, 'mariadb' );

=cut

sub placeholders_in {
    my ( $class, $config, $path ) = @_;

    return map { $_->[0] } grep {
        local ($_) = $_;
        my $value = ${ $_->[1] };
        defined $value && !ref $value && $value eq $class->PLACEHOLDER
    } Trog::Utils::slots_in( \$config, $path );
}

=head2 requires_transitively(\%required_by, $recipe, $dependency)

True when C<$recipe> requires C<$dependency>, directly or through other
recipes, as far as C<%required_by> knows so far.  C<%required_by> maps a
dependency to the recipes that require it, as C<resolve_dependencies> builds
it.  A function.

=over 4

=item required_by - HashRef[HashRef] - from each dependency to the recipes that require it

=item recipe - Str - the recipe

=item dependency - Str - the dependency

=back

Returns Bool, 1 or 0.

    my $cycle = Provisioner::Cookbook::requires_transitively( { ufw => { nginx => 1 } }, 'nginx', 'ufw' );    # 1

=cut

sub requires_transitively {
    my ( $required_by, $recipe, $dependency ) = @_;
    my %seen  = ( $dependency => 1 );
    my @queue = ($dependency);
    while ( defined( my $at = shift @queue ) ) {
        foreach my $requirer ( keys %{ $required_by->{$at} // {} } ) {
            return 1 if $requirer eq $recipe;
            push( @queue, $requirer ) unless $seen{$requirer}++;
        }
    }
    return 0;
}

# What one required_recipes entry asks of its dependency.  An entry that is not
# a sub asks for nothing.
my sub asked_of ( $asks, @given ) {
    return ref $asks eq 'CODE' ? $asks->(@given) : ();
}

=head2 resolve_dependencies(%args)

Adds to the module list of a domain everything that its recipes require, and
configures what that adds.

    my ( $modules, $builders ) = Provisioner::Cookbook->resolve_dependencies(
        modules       => [ $distro_name, sort keys %{ $conf->{$domain} } ],
        domain_conf   => $conf->{$domain},
        global_config => \%global,
        distro        => $distro_name,
        provisioner   => \%provisioner_opts,
        domain        => $domain,
    );

A recipe names what it needs in C<required_recipes>, and each dependency can
need more.  So the list is walked while it grows, not once.  Each dependency is
added and configured from what the recipes that depend on it asked for.  Where
two of them asked for different values, the dependency C<reconcile>s them.

Returns an array reference of the expanded list, a hash reference of the
builders that it made, keyed by recipe name, and a hash reference of what
requires what: each recipe that something required, to a sorted array
reference of the recipes that required it.  C<bin/new_config> writes those as
order-only prerequisites in the makefile, so that each dependency runs after the recipes that
required it, whatever order make picks.  Reuse the builders, so that
nothing loads every recipe a second time.  C<domain_conf> changes in place.
The configuration of each dependency becomes the merge of what the domain wrote
and what each dependent gave it.

Dies when two recipes of the list cannot be on one domain, as
C<exclusive_with()> of L<Provisioner::Recipe> or
C<exclusive_on_machine_with()> of L<Provisioner::Recipe> says, and names what required
each.

The list comes back in build order.  A dependency is added again each time
something requires it.  The last mention counts, because the dependency must
run after everything that requires it.  So the list goes through C<lastuniq>
before it returns.  C<is_module()> of L<Provisioner::Recipe> says which entries are
modules, and the caller filters them.

C<domain> is required, and this dies without it.  Do not cover a missing domain
with a default.  A caller with no real domain must knowingly supply a made-up
one.

=head3 Two sources, on purpose

The dependencies come from the C<required_recipes> of the base class and from
the C<required_recipes> of the recipe.  This calls the base class version
directly, not through the recipe.  The base class decides what every recipe
owes: C<ufw> its rate limits, and C<data> its restores.  An override that does
not call C<SUPER> must not drop those, and many overrides do not call it.

Where both name one dependency, both subs run, and what they ask merges.  A
list gets the items of both.  Where both set one scalar, the recipe wins, as
the configuration nearer the guest wins everywhere else.  So nginx can pass
its unit to C<letsencrypt>, and C<letsencrypt> still gets the names that the
base class passes for nginx.

=head3 Recipes that require each other

A dependency comes after each recipe that requires it, so two recipes that
require each other, directly or through others, have no such order.  The
requirement that closes the cycle still configures its dependency, at once,
but does not move it.  The dependency is not asked again what it requires.  So the recipes of a cycle keep the order in which this found them,
which is the same on every run.  A recipe that requires itself, as pdns does
when it holds the zone of a name that it serves, configures itself.

=head3 When a recipe cannot say what it wants

A C<required_recipes> sub gets the global configuration and the configuration
of the requiring recipe, and reads both.  For example, C<tcms> builds a path
from C<install_dir> and C<domain>.  The sub always gets those two.  C<domain> is
the domain that this was called for.  If C<_global> names no C<install_dir>,
the sub gets the default of the C<install_dir> method.  A value in
C<global_config> takes precedence.

A sub that reads any other global dies without it, and its message is about
what it was building, not about a configuration.  So this dies with a message
that names the recipe that did not answer and the dependency it was asked
about.  That configuration comes from C<_global> in F<recipes.yaml>.  A caller
without it has a file to fix, not a dependency to skip.

=over 4

=item modules - ArrayRef[Str] - the recipes of the domain

=item domain_conf - HashRef - the configuration of each recipe, changed in place

=item global_config - HashRef - optional: the C<_global> of the domain

=item distro - Str - the distribution

=item provisioner - HashRef - optional: the options of the constructor of each recipe

=item domain - Str - the domain

=back

Returns a list of three: ArrayRef[Str], the list, HashRef, the builders, and
HashRef[ArrayRef[Str]], what requires what.  Dies also when a
C<required_recipes> sub dies, and when a dependency cannot C<reconcile> what
two recipes asked of it.

=cut

sub resolve_dependencies {
    my ( $class, %args ) = @_;

    my @modules       = @{ $args{modules} // [] };
    my $domain_conf   = $args{domain_conf}   // {};
    my $global_config = $args{global_config} // {};
    my $distro        = $args{distro};
    my $provisioner   = $args{provisioner} // {};

    # Every refusal below names the domain.
    my $domain = $args{domain}
      or die "resolve_dependencies needs the domain being provisioned; pass one, bogus if that is what the caller has.\n";

    # What every required_recipes sub is handed.  The domain and install_dir
    # are there even when the caller's _global has neither, because no file can
    # name the domain, and install_dir has a default.  A value in _global wins.
    my %given = (
        domain      => $domain,
        install_dir => $class->install_dir( $domain, {} ),
        %$global_config,
    );

    my $depmod_conf = {};
    my %builders;
    my %required_by;

    # An object, so that a Hash::Merge behavior set elsewhere cannot change it.
    # It keeps the left, because these merges build the options of a dependency
    # one requester at a time, and reconcile settles where two disagree.
    state $dep_merger = Hash::Merge->new('STORAGE_PRECEDENT');

    # The configuration of each recipe as the domain wrote it, taken on the
    # first visit.  A recipe is visited once for each recipe that depends on
    # it, and each visit merges into this copy.  Hash::Merge appends lists, so a
    # merge into the result of the previous visit repeats a list once per visit.
    my %as_written;

    # What each recipe last asked of each of its dependencies.  A recipe that
    # several recipes require is visited once for each, and asks the same each
    # time, so a request merged again would repeat each list in it.
    my %asked;
    state $request_encoder = do {
        my $encoder = Cpanel::JSON::XS->new->canonical;
        $encoder->allow_blessed->allow_unknown;
    };

    # A C-style loop reads the length of @modules on each pass, so it also
    # visits the dependencies that the walk pushes onto the list.  A foreach
    # must not see its array change.
    for ( my $i = 0; $i < scalar(@modules); $i++ ) {
        my $module  = $modules[$i];
        my $builder = $builders{$module} //= $class->load( $module, distro => $distro )->new(%$provisioner);

        my $pconf = $domain_conf->{$module} // {};

        # The base class first, then the recipe.  See L</Two sources, on purpose>.
        my %dep_recipes;

        # The recipes reached so far.  A recipe that nothing requires, such as
        # pdns, is in it from the start.
        my @pairs = (
            Provisioner::Recipe::required_recipes( $builder, %given, %$pconf, modules => [@modules] ),
            $builder->required_recipes( %given, %$pconf, modules => [@modules] ),
        );
        while ( my ( $required, $asks ) = splice( @pairs, 0, 2 ) ) {
            my $earlier = $dep_recipes{$required};
            $dep_recipes{$required} = exists $dep_recipes{$required} ? sub { return %{ $dep_merger->merge( { asked_of( $asks, @_ ) }, { asked_of( $earlier, @_ ) } ) } } : $asks;
        }

        # Sorted, so that two identical provisions produce the same makefile.
        # Hash order is per process, so without this the targets come out in a
        # different sequence every run.  It does not touch the ordering rule:
        # each dependency is still appended after the recipe that named it.
        foreach my $required ( sort keys(%dep_recipes) ) {

            my $manual_args = delete $pconf->{$required} // {};

            # A sub computes the options for the dependency.  Options that the
            # domain wrote for it take precedence.
            my %depargs;
            if ( ref $dep_recipes{$required} eq 'CODE' ) {
                my $said;
                my $answered = eval { %depargs = $dep_recipes{$required}->( %given, %$pconf ); 1 };
                $said = $@ unless $answered;
                die "$domain: the $module recipe could not say what it wants from $required.\n" . "It said: $said" . "A required_recipes sub reads the global configuration it is handed, so this is usually one of those missing.  Those come from _global in recipes.yaml.\n"
                  unless $answered;
            }
            my %cur_args = %$manual_args ? ( $required => $manual_args ) : ( $required => \%depargs );

            # Push it each time something names it.  lastuniq keeps the last
            # mention, which puts a dependency after everything that requires it.
            # Not where it closes a cycle, which has no such order, and where
            # each push would go round the cycle again.  See L</Recipes that
            # require each other>.
            my $closes = requires_transitively( \%required_by, $required, $module );
            unless ( $required eq $module || $closes ) {
                push( @modules, $required );
                $required_by{$required}{$module} = 1;
            }

            my $request = $request_encoder->encode( \%cur_args );
            next if ( $asked{$module}{$required} // q{} ) eq $request;
            $asked{$module}{$required} = $request;

            $depmod_conf = $dep_merger->merge( $depmod_conf, \%cur_args );

            # Hash::Merge picks a side where two dependents disagree.  Only the
            # required recipe knows which side is right, so it is asked, and it
            # dies if it does not know.
            $class->load( $required, distro => $distro )->reconcile( $depmod_conf->{$required}, $cur_args{$required} );

            # The walk does not visit it again, so it takes this now.
            $domain_conf->{$required} = $dep_merger->merge( $depmod_conf->{$required}, $as_written{$required} // {} ) if $closes;
        }

        # Merge in what every dependent asked of this recipe.
        $as_written{$module} //= clone($pconf);
        if ( $depmod_conf->{$module} ) {
            $domain_conf->{$module} = $dep_merger->merge( $depmod_conf->{$module}, $as_written{$module} );

            # Also compare what the operator wrote for this recipe with what
            # its dependents asked for.
            for my $item ( ( $depmod_conf->{$module}, $as_written{$module} ) ) { $builder->reconcile( $domain_conf->{$module}, $item ); }
        }
    }

    my @resolved = Provisioner::Utils::lastuniq(@modules);

    # Two recipes that cannot be on one domain, as exclusive_with in
    # Provisioner::Recipe says, are refused, naming what brought each in.
    my %on    = map { $_ => 1 } @resolved;
    my $named = sub ($recipe) {
        my @by = sort keys %{ $required_by{$recipe} // {} };
        return @by ? "$recipe (required by " . join( q{, }, @by ) . q{)} : $recipe;
    };
    foreach my $module ( grep { $builders{$_} } @resolved ) {
        foreach my $other ( grep { $on{$_} } $builders{$module}->exclusive_with ) {
            die "$domain has both " . $named->($module) . ' and ' . $named->($other) . ".\n" . "They cannot be on one domain; see exclusive_with in Provisioner::Recipe::$module.\n" . "Remove one of them, or the recipe that requires it, or give one of them a domain of its own.\n";
        }
        foreach my $other ( grep { $on{$_} } $builders{$module}->exclusive_on_machine_with ) {
            die "$domain has both " . $named->($module) . ' and ' . $named->($other) . ".\n" . "They cannot be on one machine; see exclusive_on_machine_with in Provisioner::Recipe::$module.\n" . "Remove one of them, or the recipe that requires it, or give one of them a machine of its own.\n";
        }
    }

    return ( \@resolved, \%builders, { map { $_ => [ sort keys %{ $required_by{$_} } ] } keys %required_by } );
}

=head2 configuration($path)

Returns the recipe configuration of an installation as a hash reference, keyed
by domain.  It is F<recipes.yaml>, with each F<recipes.d/*.yaml> next to it
merged in.  C<$path> defaults to the F<recipes.yaml> in the directory of
L<Trog::Config>.  If that file does not exist, this returns an empty
configuration.  Dies if a file is not valid YAML.

The file of a domain adds to the main file and does not override it.  Where
both files set a key, the value from F<recipes.yaml> stays.  This ignores
C<_base> and C<_shared> in the files of a domain, because one guest does not
decide what every guest gets.

It reads each file once and remembers the result.  Nobody edits the
configuration under a command that is already running on it.

=over 4

=item path - Str - optional: the path of F<recipes.yaml>

=back

    my $conf = Provisioner::Cookbook->configuration;

=cut

# Keyed by resolved path, so two installations give two answers, and a second
# read of one file does no work.
my %CONFIGURATION;

# Every libdir that a _global names: _base first, then each domain by name, so
# that the order of the search is the same on every run.
my sub libdirs_in ($conf) {
    return () unless ref $conf eq 'HASH';

    my @globals = grep { ref eq 'HASH' } map { ref $conf->{$_} eq 'HASH' ? $conf->{$_}{_global} : () } ( '_base', sort grep { $_ ne '_base' } keys %$conf );
    return map { @{ Provisioner::Utils::coerce_arrayref( $_->{libdir} ) } } @globals;
}

# Each configuration as its files say it, by the same key, which remember does
# not replace.  See as_written.
my %AS_WRITTEN;

# The configuration in the files at $path, merged as configuration says.
my sub read_configuration ($path) {
    my $conf = YAML::XS::Load( File::Slurper::read_binary($path) );

    # An object, so that a Hash::Merge behavior set elsewhere cannot change it.
    # It keeps the left, because the file of a domain adds to recipes.yaml and
    # does not override it.
    state $merger = Hash::Merge->new('STORAGE_PRECEDENT');
    my $extra = File::Basename::dirname($path) . '/recipes.d';
    File::Find::find(
        {
            wanted => sub {
                my $file = $_;
                ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
                return unless -f $file && $file =~ m/\.yaml$/;

                my $domain = YAML::XS::Load( File::Slurper::read_binary($file) );
                delete $domain->{$_} for qw{_base _shared};

                $conf = $merger->merge( $conf, $domain );
            },
            no_chdir => 1,
            bydepth  => 1,
        },
        $extra
    ) if -d $extra;

    return $conf;
}

sub configuration {
    my ( $class, $path ) = @_;
    $path //= Trog::Config->path('recipes.yaml');

    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
    return {} unless -f $path;

    my $key = Cwd::abs_path($path);
    return $CONFIGURATION{$key} if $CONFIGURATION{$key};

    my $conf = read_configuration($key);
    $AS_WRITTEN{$key} //= clone($conf);

    $class->use_libdirs( libdirs_in($conf) );
    return $CONFIGURATION{$key} = $conf;
}

=head2 as_written($path)

Returns the configuration as its files say it, as C<configuration> read it the
first time.  C<remember> does not change it.  So every C<secret:> reference is
still a reference here, also after F<bin/new_config> resolved the secrets of a
domain and remembered the copy that holds them.  C<$path> defaults as in
C<configuration>.  Do not change the result: every caller shares it.

=over 4

=item path - Str - optional: the path of F<recipes.yaml>

=back

Returns HashRef, the configuration.  Dies as C<configuration> does.

    my $conf = Provisioner::Cookbook->as_written;

=cut

sub as_written {
    my ( $class, $path ) = @_;
    $path //= Trog::Config->path('recipes.yaml');

    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
    return {} unless -f $path;

    my $key = Cwd::abs_path($path);
    return $AS_WRITTEN{$key} //= read_configuration($key);
}

=head2 configuration_digest($domain, $path)

Returns the SHA-256, in hex, of what the configuration says about C<$domain>:
C<domain_config> and C<global_config> of the domain, from C<as_written>, as
canonical JSON.  F<bin/new_config> writes it into the build record of the
guest, and F<bin/health> compares it with the digest of the configuration
now.  See L<Provisioner::BuildRecord>.

It reads C<as_written>, and not the copy that C<remember> holds, so a value of
the secret store never goes into the digest.  The digest of the same files is
the same before and after F<bin/new_config> resolves their secrets.

C<global_config> and not C<globals>, because C<globals> fills in the defaults
of the code.  A change to a default is a change to the code, which the record
finds through its commit, and not a change to the configuration.

=over 4

=item domain - Str - the domain

=item path - Str - optional: the path of F<recipes.yaml>

=back

Returns Str, 64 hex digits.

    my $digest = Provisioner::Cookbook->configuration_digest('web.test.test');

=cut

sub configuration_digest {
    my ( $class, $domain, $path ) = @_;
    my $conf = $class->as_written($path);

    state $json = Cpanel::JSON::XS->new->canonical->utf8;
    return Digest::SHA::sha256_hex(
        $json->encode(
            {
                recipes => $class->domain_config( $domain, $conf ),
                globals => $class->global_config( $domain, $conf ),
            }
        )
    );
}

=head2 remember($path, $conf)

Stores a copy of C<$conf> as the configuration for C<$path>.  After this, every
request for that configuration gets this copy.  C<$path> defaults as in
C<configuration>.

It has one caller, for one reason.  C<bin/new_config> reads the configuration,
clones it, and resolves every C<secret:> reference in the clone.  The copy that
C<configuration> remembers still says C<secret:group/entry/field>.  Without
this, a recipe that reads the configuration of a sibling through
C<domain_config> gets the reference and not the secret.

It keys by path in the same way as C<configuration>, so both agree on the file.
C<forget> clears it.

=over 4

=item path - Str - optional: the path of F<recipes.yaml>

=item conf - HashRef - the configuration

=back

Returns HashRef, the copy.

    Provisioner::Cookbook->remember( undef, $resolved );

=cut

sub remember {
    my ( $class, $path, $conf ) = @_;

    my $key = Cwd::abs_path( $path // Trog::Config->path('recipes.yaml') );

    $class->use_libdirs( libdirs_in($conf) );

    # A copy, because the caller keeps using its own.  bin/new_config deletes
    # _base from its copy, and every other domain still needs _base.
    return $CONFIGURATION{$key} = clone($conf);
}

=head2 domain_config($domain, $conf)

Returns everything that one domain is configured with, as a hash reference: its
own entry with the C<_base> entry merged in.  Recipes read their options from
this.  A domain that the configuration does not name gets C<_base> alone.
Dies with no C<$domain>.  For C<_base> alone, ask C<base_config>.

C<$conf> is the configuration to work from, and defaults to C<configuration()>.
A caller that already changed one passes it, for example after it resolved the
C<secret:> references.  Then that work stays, and the caller and this method
cannot merge the same file in different ways.  The return value is a copy, so
the caller can change it freely.

A domain overrides C<_base>.  Where both name the same field, the value of the
domain wins.  Nested objects merge key by key, so a domain that sets one thing
for a recipe keeps everything else that C<_base> says about that recipe.

Lists concatenate and do not replace.  A domain that adds to a list in
C<_base> gets both lists.  Every C<Hash::Merge> behavior does this, so know it
before you put a list in C<_base>.

A recipe that a domain names with nothing under it, as C<registrar:> or
C<registrar: ~>, gets what C<_base> says about that recipe.  It is the same as
C<registrar: {}>.  The configuration files spell a recipe with no settings
that way, and F<bin/new_guest> writes it so.  Where C<_base> says nothing about
the recipe, its value stays undef.

C<_global> is not in the result.  It says what the guest is, not what a recipe
takes.  See C<global_config>.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $config = Provisioner::Cookbook->domain_config('web.test.test');

=cut

sub domain_config {
    my ( $class, $domain, $conf ) = @_;
    die "domain_config needs a domain.  base_config returns _base alone.\n" unless defined $domain;
    $conf //= $class->configuration();

    my $own = clone( ( exists $conf->{$domain} ? $conf->{$domain} : {} ) || {} );
    delete $own->{_global};
    my $base = $class->base_config($conf);

    # RIGHT_PRECEDENT puts an undef in place of the hash of _base, so a recipe
    # named with nothing under it becomes {}, as the POD above says.
    $own->{$_} = {} for grep { !defined $own->{$_} && ref $base->{$_} eq 'HASH' } keys %$own;

    # An object, so that a Hash::Merge behavior set elsewhere cannot change it.
    state $merger = Hash::Merge->new('RIGHT_PRECEDENT');
    return $merger->merge( $base, $own );
}

=head2 base_config($conf)

Returns the C<_base> entry without its C<_global>, as a new hash reference.
That is what C<domain_config> gives a domain that says nothing itself.
C<$conf> is as in C<domain_config>.

=over 4

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $base = Provisioner::Cookbook->base_config;

=cut

sub base_config {
    my ( $class, $conf ) = @_;
    $conf //= $class->configuration();

    my $base = clone( $conf->{_base} || {} );
    delete $base->{_global};
    return $base;
}

=head2 host_of($domain, $conf)

Returns the domain whose guest holds C<$domain>, if C<$domain> is layered onto
another.  Returns nothing if it has a machine of its own, or if C<$domain> is
undef.  C<_shared> holds that arrangement: each host, and the domains built
onto it.

Recipes ask for this, and nothing passes it from recipe to recipe.  A guest
runs one of each service for all the domains on it.  So a recipe that reads the
configuration of a sibling asks about the machine, not the domain.  Examples
are the credential of the DNS server and the zone it holds.

C<$conf> is the configuration to work from, and defaults to C<configuration()>.
See C<domain_config> for when a caller passes one.

Call it in scalar context.  For a domain with its own machine, this returns an
empty list and not undef.  In a list, the empty list disappears.  So
C<< is( host_of($d), undef ) >> compares the wrong arguments.

=over 4

=item domain - Str - the domain, or undef

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $host = Provisioner::Cookbook->host_of('blog.test.test');

=cut

sub host_of {
    my ( $class, $domain, $conf ) = @_;
    return unless defined $domain;

    $conf //= $class->configuration();
    my $shared = $conf->{_shared};
    return unless ref $shared eq 'HASH';

    foreach my $host ( keys %{$shared} ) {
        next unless ref $shared->{$host} eq 'ARRAY';
        return $host if List::Util::any { $_ eq $domain } @{ $shared->{$host} };
    }

    return;
}

=head2 machine_of($domain, $conf)

Returns the domain whose guest runs C<$domain>: C<host_of> it, or C<$domain>
itself when it has a machine of its own.  C<$conf> is as for C<host_of>.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $machine = Provisioner::Cookbook->machine_of('blog.test.test');

=cut

sub machine_of {
    my ( $class, $domain, $conf ) = @_;
    return $class->host_of( $domain, $conf ) // $domain;
}

=head2 configures($name, $conf)

True when the configuration has a domain named C<$name>, so that C<$name> is a
guest of this installation and not a host outside it.  C<$conf> is as for
C<host_of>.

=over 4

=item name - Str - the name

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns Bool, 1 or 0.

    my $ours = Provisioner::Cookbook->configures('web.test.test');

=cut

sub configures {
    my ( $class, $name, $conf ) = @_;
    return 0 if !defined $name || $name =~ m/\A_/;
    $conf //= $class->configuration();
    return exists $conf->{$name} ? 1 : 0;
}

=head2 domains($conf)

Returns each domain of the configuration, sorted: each name that C<configures>
accepts.  A section, such as C<_base> or C<_shared>, is not in the list.
C<$conf> is as for C<host_of>.

=over 4

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my \@domains = Provisioner::Cookbook->domains;

=cut

sub domains {
    my ( $class, $conf ) = @_;
    $conf //= $class->configuration();
    my @domains = sort grep { local ($_) = $_; $class->configures( $_, $conf ) } keys %{$conf};
    return @domains;
}

=head2 helo_name_of($domain, $conf)

Returns the name that the machine of C<$domain> announces when it sends mail:
in C<HELO>, as the C<myhostname> of postfix, and as the reverse DNS of its
address.  An address has one reverse DNS, so this is one name for the machine,
whatever domain on it asks, and whatever recipe there sends the mail.

The machine is C<machine_of> the domain.  When the configuration of the machine
itself names L<Provisioner::Recipe::mail>, the name is C<mail.$machine>, which
that recipe publishes.  Otherwise it is C<$machine>.  It is never the bare name
of a domain that takes mail, because postfix puts C<$myhostname> in
C<mydestination>, and so delivers the mail of that name on the guest.
C<$conf> is as for C<host_of>.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $helo = Provisioner::Cookbook->helo_name_of('web.test.test');

=cut

sub helo_name_of {
    my ( $class, $domain, $conf ) = @_;
    my $machine = $class->machine_of( $domain, $conf );
    return exists $class->domain_config( $machine, $conf )->{mail} ? "mail.$machine" : $machine;
}

=head2 $class->needs_recipe($domain, $guest, $recipe, $role)

Dies unless the configuration of C<$guest> names C<$recipe>, where C<$domain>
takes C<$guest> as C<$role>, such as C<the authority of its registrar>.

C<$guest> can be the machine of C<$domain> itself: the domain, or C<host_of>
it.  A guest that serves a domain in such a role is checked and not added to,
whether it is the machine of the domain or another guest.  The message says
which machine the recipe goes on.

=over 4

=item domain - Str - the domain

=item guest - Str - the domain of the guest

=item recipe - Str - the recipe

=item role - Str - what the guest is to C<$domain>, for the message

=back

Returns nothing.

    Provisioner::Cookbook->needs_recipe( 'web.test.test', 'dns.test.test', 'pdns', 'the authority of its registrar' );

=cut

sub needs_recipe {
    my ( $class, $domain, $guest, $recipe, $role ) = @_;
    return if exists $class->domain_config($guest)->{$recipe};

    die "$domain is $role, but runs no $recipe.  Add $recipe to $domain.\n" if $guest eq $domain;
    die "$domain is on $guest, which is $role, but $guest runs no $recipe.  Add $recipe to $guest.\n"
      if $guest eq ( $class->host_of($domain) // q{} );
    die "$domain names $guest as $role, but $guest runs no $recipe in this installation.\n";
}

# Each key that a _global can hold, and the schema of each field that declares
# it: the one in global_schema, and one in each recipe that has the key.
my sub global_properties ($class) {
    my %global = $class->global_schema;
    my %declared;
    push( @{ $declared{$_} }, $global{properties}{$_} ) foreach keys %{ $global{properties} };

    foreach my $name ( $class->names, $class->directors ) {
        my %schema = $class->load($name)->schema;
        my $props  = $schema{properties} // {};
        push( @{ $declared{$_} }, $props->{$_} ) foreach keys %$props;
    }
    return \%declared;
}

# The value of $mark, such as x-weak, on the field on @path below $node, and on
# each field above it that carries one, such as a list of hosts, the highest
# first.  A step that the schema does not declare ends the walk.
my sub marks ( $mark, $node, @path ) {
    my @found = exists $node->{$mark} ? ( $node->{$mark} ) : ();
    foreach my $step (@path) {
        my $props = ref $node->{properties} eq 'HASH' ? $node->{properties} : {};
        my $next =
            $step =~ m/\A\d+\z/ && ref $node->{items} eq 'HASH' ? $node->{items}
          : ref $props->{$step} eq 'HASH'                       ? $props->{$step}
          : ref $node->{additionalProperties} eq 'HASH'         ? $node->{additionalProperties}
          :                                                       last;
        $node = $next;
        push( @found, $node->{$mark} ) if exists $node->{$mark};
    }
    return @found;
}

# Whether a field on @path below $node, or one above it, carries $mark.
my sub marked ( $mark, $node, @path ) {
    return ( any { $_ } marks( $mark, $node, @path ) ) ? 1 : 0;
}

# Whether the field that holds $setting carries $mark.  A recipe block asks the
# schema of that recipe alone.  A key of _global asks every schema that can
# declare it, from $$declared, which is filled the first time it is needed,
# and is marked only when each of them marks it.
my sub setting_marked ( $class, $mark, $setting, $declared ) {
    my ( $block, $key, @path ) = Trog::Utils::slot_steps($setting);
    if ( $block eq '_global' ) {
        $$declared //= global_properties($class);
        my @fields = @{ $$declared->{$key} // [] };
        return ( @fields && List::Util::all { marked( $mark, $_, @path ) } @fields ) ? 1 : 0;
    }
    my %schema = $class->load($block)->schema;
    return marked( $mark, \%schema, $key, @path );
}

# Each domain of $conf, by its name in the form that DNS compares, see
# dns_name in Provisioner::Utils, to its name in $conf.
my sub configured_names ( $class, $conf ) {
    return map { Provisioner::Utils::dns_name($_) => $_ } $class->domains($conf);
}

# Each place in $settings, the block $block of a configuration, whose value
# names a guest of %$configured, as a reliance with guest, setting and why.  A
# guest of %$skip, and a field that the schema marks x-not-guest, name nothing.
my sub named_in ( $class, $block, $settings, $configured, $skip, $declared ) {
    my @named;
    foreach my $slot ( Trog::Utils::slots_in( \$settings, $block ) ) {
        my $value = ${ $slot->[1] };
        next if !defined $value || ref $value || $value eq q{};

        # The host of a URL, or else a value that is a host alone, with
        # or without a port: the whole authority of a URI, with no user.
        my $uri  = URI->new($value);
        my $name = $uri->can('host') ? $uri->host : undef;
        if ( !defined $name || $name eq q{} ) {
            my $bare = URI->new("ssh://$value");
            $name = $bare->authority eq $value && !defined $bare->userinfo ? $bare->host : undef;
        }
        next unless defined $name;

        my $guest = $configured->{ Provisioner::Utils::dns_name($name) };
        next if !defined $guest || $skip->{$guest};
        next if setting_marked( $class, 'x-not-guest', $slot->[0], $declared );
        push( @named, { guest => $guest, setting => $slot->[0], why => "names $guest in $slot->[0]" } );
    }
    return @named;
}

# Whether $reliance uses one of @what.  A reliance whose uses is not weighed yet
# comes from a setting, so it uses a service, and what else x-uses says does not
# matter where this is asked.  See relies_on in Provisioner::Recipe.
my sub reliance_uses ( $reliance, @what ) {
    my @uses = @{ $reliance->{uses} // ['service'] };
    return (
        any {
            my $used = $_;
            any { $_ eq $used } @what
        } @uses
    ) ? 1 : 0;
}

# Whether $reliance orders the build: whether the guest needs the other one
# up, for a service or for its zone.  A reliance that uses the address alone
# does not, because the address of a guest is known before the guest is built.
my sub orders_build ($reliance) {
    return reliance_uses( $reliance, qw{service zone} );
}

# Each reliance of $domain on another guest of $conf, as named_guests returns
# it, without weak and uses where they come from a schema, because to weigh
# them is a walk over schemas, which upstream_order needs only for a cycle.
# They are the reliances that the _global of the domain names, and those that
# relies_on of each of its recipes returns.  A domain on the guest of another,
# see host_of, has the reliances of that guest too, but not a zone, which is
# the zone of that guest alone.
my sub references ( $class, $domain, $conf ) {

    my %configured = configured_names( $class, $conf );
    my $host       = $class->host_of( $domain, $conf ) // q{};

    my ( @reliances, $declared );
    foreach my $guest ( $domain, $host || () ) {
        my $config = $class->domain_config( $guest, $conf );

        my @said = named_in( $class, '_global', $class->global_config( $guest, $conf ), \%configured, { $guest => 1 }, \$declared );
        foreach my $block ( sort grep { local ($_) = $_; $class->has($_) } keys %$config ) {
            my %opts = ref $config->{$block} eq 'HASH' ? %{ $config->{$block} } : ();
            foreach my $reliance ( $class->load($block)->reliances( $guest, $conf, %opts ) ) {
                my $named = $configured{ Provisioner::Utils::dns_name( $reliance->{guest} ) } // next;
                push( @said, { %$reliance, guest => $named, why => $reliance->{why} // "names $named in $reliance->{setting}" } );
            }
        }

        @said = grep { !reliance_uses( $_, 'zone' ) } @said if $guest ne $domain;
        push( @reliances, map { +{ %$_, by => $guest } } grep { $_->{guest} ne $domain && $_->{guest} ne $host } @said );
    }
    return @reliances;
}

# Sets weak and uses on each reliance that has none yet, from the field that
# holds its setting.  A recipe block asks the schema of that recipe alone.  A
# key of _global asks every schema that can declare it, so that walk happens
# once, and only when a reliance is in _global.
#
# What a guest takes from the guest that a setting names is a service, and
# what x-uses adds on the field that holds the setting, or on a field above
# it.  A key of _global takes what any schema that declares it adds, because
# each recipe that declares the key renders it in its own way.
my sub weigh ( $class, @reliances ) {
    my $declared;
    foreach my $reliance (@reliances) {
        $reliance->{weak} //= setting_marked( $class, 'x-weak', $reliance->{setting}, \$declared );
        next if defined $reliance->{uses};

        my ( $block, $key, @path ) = Trog::Utils::slot_steps( $reliance->{setting} );
        my @fields;
        if ( $block eq '_global' ) {
            $declared //= global_properties($class);
            @fields = map { [ $_, @path ] } @{ $declared->{$key} // [] };
        }
        else {
            my %schema = $class->load($block)->schema;
            @fields = ( [ \%schema, $key, @path ] );
        }
        my @uses = map {
            my $field = $_;
            map { @{$_} } marks( 'x-uses', @{$field} )
        } @fields;
        $reliance->{uses} = [ sort( uniq( 'service', @uses ) ) ];
    }
    return;
}

# The order to build the guests that $domain needs, $domain among them, the
# steps of the cycle of strong references that stops the rest, and the
# reliances that order the build, by the guest that has them, as references.
# A guest of @up waits for nothing, because this run does not build it.
my sub upstream_order ( $class, $domain, $conf, @up ) {
    $conf //= $class->configuration();

    # Every guest that the domain needs, however far down, in the order found.
    # A c-style loop, because the list grows while it is walked.
    my @found = ($domain);
    my %seen  = ( $domain => 1 );
    my %named;
    for ( my $i = 0; $i < scalar(@found); $i++ ) {
        my $guest = $found[$i];
        $named{$guest} = [ grep { orders_build($_) } references( $class, $guest, $conf ) ];
        push( @found, grep { !$seen{$_}++ } map { $_->{guest} } @{ $named{$guest} } );
    }

    # Each guest once all it needs is out, in the order found, until none is left
    # or none can go.  Then each guest left waits round a cycle.
    my %up = map { $_ => 1 } @up;
    my ( @order, %out );
    while ( my @left = grep { !$out{$_} } @found ) {

        # What each guest left still waits on: the references to a guest that
        # is not out yet.
        my %waits = map {
            my $guest = $_;
            $guest => [ grep { !$out{ $_->{guest} } } @{ $named{$guest} } ]
        } @left;
        my @ready = grep { $up{$_} || !@{ $waits{$_} } } @left;

        # A cycle with a weak step in it stops nothing: the guest at that step
        # uses the next one when it is up, and builds without it.  So a guest
        # that waits on nothing strong goes next, and of those the one that the
        # others name most, such as a cache, so that they build through it.
        if ( !@ready ) {
            weigh( $class, map { @{ $named{$_} } } @found );
            my %named_by;
            $named_by{ $_->{guest} }++ foreach map { @{ $waits{$_} } } @left;
            my @free = grep {
                !any { !$_->{weak} }
                  @{ $waits{$_} }
            } @left or last;
            @ready = ( List::Util::reduce { ( $named_by{$b} // 0 ) > ( $named_by{$a} // 0 ) ? $b : $a } @free );
        }

        $out{$_} = 1 for @ready;
        push( @order, @ready );
    }
    my @left = grep { !$out{$_} } @found;
    return ( \@order, [], \%named ) unless @left;

    # The cycle that the first guest left reaches, as the strong names that lead
    # round it.  Every guest left waits on a strong name that is left, so the
    # path meets itself.
    my @path = ( $left[0] );
    my @steps;
    my $at;
    while ( !defined $at ) {
        my $next = List::Util::first { !$out{ $_->{guest} } && !$_->{weak} } @{ $named{ $path[-1] } };
        push( @steps, $next );
        $at = List::Util::first { $path[$_] eq $next->{guest} } 0 .. $#path;
        push( @path, $next->{guest} );
    }

    return ( \@order, [ @steps[ $at .. $#steps ] ], \%named );
}

=head2 $class->upstream_domains($domain, $conf, @up)

The domains whose guests must be up before the guest of C<$domain> builds, in
the order to build them: each after the ones it needs itself.  C<$domain> is
not among them.  C<$conf> is as in C<domain_config>.

A domain needs the guest of each reliance that C<named_guests> returns for it,
and each domain that those need in turn.  A reliance that uses only the address
of a guest, see C<relies_on()> of L<Provisioner::Recipe>, orders nothing,
because the address is known before the guest is built.  A domain built onto
the guest of another, see C<host_of>, also needs what that guest needs, but not
the guest itself, which F<bin/provision> builds as the host.

A weak reliance orders the build like any other, so a new fleet gets its cache
before the guests that use it.  But a cycle with a weak step in it stops
nothing, because the guest at that step builds without the guest that it
names.  It is ignored: of the guests that wait round it on weak reliances
alone, the one that the others name most is built first, and the rest follow.
A guest that needs C<$domain> up first, through strong reliances alone, is not
in the list, because it cannot be built before C<$domain>.

C<@up> names guests that are up and that the caller does not build.  Each of
them waits for nothing, so a cycle through them stops nothing.  They are still
in the list, and so are the guests that they need.

Dies on a cycle in which every step is strong, because no order builds each
guest after the ones it needs.  The message names each guest in the cycle and
why it needs the next one, so that a person can change one of those settings.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=item \@up - Str - the guests that are up

=back

Returns a list of Str, the domains.

    my \@first = Provisioner::Cookbook->upstream_domains('web.test.test');

=cut

sub upstream_domains {
    my ( $class, $domain, $conf, @up ) = @_;

    my ( $order, $cycle, $named ) = upstream_order( $class, $domain, $conf, @up );
    die "These guests cannot be built, because each one needs the next one to be up first:\n" . join( q{}, map { "    $_->{by} $_->{why}\n" } @{$cycle} ) . "Change one of these settings so that it does not name the next guest.\n"
      if @{$cycle};

    # The guests that need $domain up before they build: each that reaches it
    # through strong reliances alone.  Only a cycle leads back to $domain, so
    # a fleet with no cycle weighs nothing here.
    my %needs = ( $domain => 1 );
    my $grew  = 1;
    while ($grew) {
        $grew = 0;
        foreach my $guest ( grep { !$needs{$_} } sort keys %$named ) {
            my @toward = grep { $needs{ $_->{guest} } } @{ $named->{$guest} } or next;
            weigh( $class, @toward );
            next if List::Util::all { $_->{weak} } @toward;
            $needs{$guest} = $grew = 1;
        }
    }

    return grep { !$needs{$_} } @{$order};
}

=head2 $class->upstream_cycle($domain, $conf, @up)

The cycle that C<upstream_domains> dies on, and an empty list when there is
none.  Each step is a reliance as C<named_guests> returns it, and the C<by> of
each step is the C<guest> of the step before it.  The arguments are as for
C<upstream_domains>.  With the guests of this cycle added to C<@up>, it returns
the next cycle, if there is one.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=item \@up - Str - the guests that are up

=back

Returns a list of HashRef, the steps.

    my \@steps = Provisioner::Cookbook->upstream_cycle('web.test.test');

=cut

sub upstream_cycle {
    my ( $class, $domain, $conf, @up ) = @_;

    my ( undef, $cycle ) = upstream_order( $class, $domain, $conf, @up );
    return @{$cycle};
}

=head2 $class->direct_upstream_domains($domain, $conf)

The domains whose guests C<$domain> itself needs, as C<named_guests> finds
them, without the ones those guests need in turn.  The guest of C<$domain> has
to reach these, and only these.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns a list of Str, the domains.

    my \@reached = Provisioner::Cookbook->direct_upstream_domains('web.test.test');

=cut

sub direct_upstream_domains {
    my ( $class, $domain, $conf ) = @_;
    return uniq( map { $_->{guest} } $class->named_guests( $domain, $conf ) );
}

=head2 $class->relying_on($domain, $conf)

Each reliance of another domain of C<$conf> on the guest of C<$domain>: the
reliances of C<named_guests> read backward, together with the reliances that
use only the address.  So this is every guest that relies on C<$domain>, and
how.  The reliances come from C<relies_on()> of L<Provisioner::Recipe> on each
recipe of each domain, and from its C<_global>, as for C<named_guests>.

What a caller does with a reliance follows from its C<uses>:

=over 4

=item * C<bin/new_config> asks before it gives the guest a new address while
a reliance uses C<address>, because the guest at the other end keeps the old
address until it is built again.

=item * C<bin/destroy> refuses to destroy the guest while a reliance uses
C<zone>, because the zone above still delegates that zone to the guest.  It
names each other guest that needs a service of it, and goes on.

=item * A build in place changes neither, and asks this nothing.

=back

A domain that is on the guest of another, see C<host_of>, relies on what that
guest relies on, and the C<by> of each such reliance is that guest, as in
C<named_guests>.  A zone does not pass to it that way.  C<$domain> can be
spelled in any case, with or without a trailing dot.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns a list of HashRef, sorted by C<domain>: each reliance as
C<named_guests> returns it, with C<domain>, the domain that relies on
C<$domain>.

    my \@relying = Provisioner::Cookbook->relying_on('web.test.test');
    my \@moved   = grep { grep { $_ eq 'address' } @{ $_->{uses} } } @relying;

=cut

sub relying_on {
    my ( $class, $domain, $conf ) = @_;
    $conf //= $class->configuration();

    my %configured = configured_names( $class, $conf );
    my $name       = $configured{ Provisioner::Utils::dns_name($domain) } // $domain;

    my @relying;
    foreach my $other ( sort grep { $_ ne $name } $class->domains($conf) ) {
        push( @relying, map { +{ %$_, domain => $other } } grep { $_->{guest} eq $name } references( $class, $other, $conf ) );
    }
    weigh( $class, @relying );
    return @relying;
}

=head2 $class->named_guests($domain, $conf)

Each reliance of C<$domain> on the guest of another domain of C<$conf> that
the guest needs up, as a hash reference.  The reliances are what
C<relies_on()> of L<Provisioner::Recipe> returns for each recipe of the
domain, and each setting of its C<_global> that names a guest, with C<by>
added: the domain whose configuration holds it.  A reliance that uses only the
address is left out, see C<relying_on>.  C<$conf> is as in C<domain_config>.

So by default it is each place in the configuration that names a guest.  It
reads every setting of the C<_global> of the domain and of each of its
recipes.  A value names a guest when it is that domain, in any case, the
domain with a port, such as C<logs.example.test:514>, or a URL whose host is
that domain.  An address, an email address, a C<secret:> reference and a host
outside the configuration name nothing.  Neither does the domain itself, nor a
setting whose field the schema marks C<'x-not-guest' =E<gt> 1>, such as a DNS
zone that has the name of a domain.  Then C<setting> is the path of the
setting, such as C<_global.mirror> or C<logshipper.host>, and C<why> is
C<names $guest in $setting>.

C<weak> is true when the schema marks the setting C<'x-weak' =E<gt> 1>: the
guest uses the named guest when it is up, and builds without it when it is not,
as it does through a fetch cache that does not answer.  A reliance from a
setting is strong otherwise, because a setting that nothing marks can be one
that a build needs.  C<uses> is C<service>, and C<address> where the schema
marks the setting C<'x-uses' =E<gt> ['address']>.  A key of C<_global> reaches
each recipe that declares it, so a setting under it is weak only when every
schema that declares the key marks the setting, or a field above it on its
path, and uses the address when any of them marks it.

A domain built onto the guest of another, see C<host_of>, also has the
reliances of that guest, with C<by> set to that guest, except one that uses
C<zone>.  The guest itself does not count.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns a list of HashRef, with C<guest>, C<setting> where a setting holds the
reliance, C<why>, C<weak>, C<uses> and C<by>.

    my \@named = Provisioner::Cookbook->named_guests('web.test.test');

=cut

sub named_guests {
    my ( $class, $domain, $conf ) = @_;
    my @named = grep { orders_build($_) } references( $class, $domain, $conf // $class->configuration() );
    weigh( $class, @named );
    return @named;
}

=head2 $class->guests_named_in($block, \%settings, $conf, @skip)

Each setting of C<%settings>, the block of the recipe C<$block> in a
configuration, whose value names a guest of C<$conf>, as C<named_guests>
describes, as a reliance with C<guest>, C<setting> and C<why>.  It leaves out
C<weak> and C<uses>, which the schema says, and which the caller weighs when it
needs them.  A guest of C<@skip> is left out too.  C<relies_on()> of
L<Provisioner::Recipe> returns this by default.

=over 4

=item block - Str - the recipe that the block configures

=item settings - HashRef - the block

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=item @skip - Str - the guests to leave out, such as the domain itself

=back

Returns a list of HashRef, the reliances.

    my @reliances = Provisioner::Cookbook->guests_named_in( 'logshipper', { host => 'logs.test.test' }, undef, 'web.test.test' );

=cut

sub guests_named_in {
    my ( $class, $block, $settings, $conf, @skip ) = @_;
    $conf //= $class->configuration();

    my %configured = configured_names( $class, $conf );
    my %skip       = map { ( $configured{ Provisioner::Utils::dns_name($_) } // $_ ) => 1 } @skip;
    my $declared;
    return named_in( $class, $block, $settings, \%configured, \%skip, \$declared );
}

=head2 global_config($domain, $conf)

Returns the C<_global> block that a domain is built with, as a new hash
reference.  It is the C<_global> block of C<_base> with the keys of the domain
on top, merged one level deep.  C<$conf> is as in C<domain_config>.  Dies
with no C<$domain>.  For the C<_global> of C<_base> alone, ask
C<base_global>.

C<_global> holds what several recipes share, not what one recipe owns.  So it
merges apart from the recipes, and C<domain_config> leaves it out.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $global = Provisioner::Cookbook->global_config('web.test.test');

=cut

sub global_config {
    my ( $class, $domain, $conf ) = @_;
    die "global_config needs a domain.  base_global returns the _global of _base alone.\n" unless defined $domain;
    $conf //= $class->configuration();

    # exists, because $conf->{$domain}{_global} would add $domain to $conf,
    # which is the remembered configuration that every caller shares.
    my $mine = exists $conf->{$domain} ? $conf->{$domain} : {};
    my $own  = clone( ( $mine || {} )->{_global} || {} );

    return { %{ $class->base_global($conf) }, %$own };
}

=head2 base_global($conf)

Returns the C<_global> block of C<_base>, as a new hash reference.  That is
what C<global_config> gives a domain that says nothing itself.  C<$conf> is as
in C<domain_config>.

=over 4

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $global = Provisioner::Cookbook->base_global;

=cut

sub base_global {
    my ( $class, $conf ) = @_;
    $conf //= $class->configuration();
    return clone( ( $conf->{_base} || {} )->{_global} || {} );
}

=head2 record_global($domain, $key, $value)

C<record_setting> for the C<_global> of the domain.

It is for a setting that a person agreed to rather than typed: the size an
operator accepted for a guest that fitted nowhere else.  See
C<select_for()> of L<Trog::Hypervisors>.

=over 4

=item domain - Str - the domain

=item key - Str - the key

=item value - Any - the value

=back

Returns Str, the path that it wrote.  Dies as C<record_setting> does.

    Provisioner::Cookbook->record_global( 'web.test.test', 'linode_type', 'g6-standard-2' );

=cut

sub record_global {
    my ( $class, $domain, $key, $value ) = @_;
    return $class->record_setting( $domain, '_global', $key, $value );
}

=head2 check_settable($domain, $block, $key)

Dies, naming the file, when F<recipes.yaml> sets C<$block.$key> for the domain,
because a value there wins over the file of the domain, and what
C<record_setting> wrote would not take effect.  Returns 1 otherwise.

It is the first step of C<record_setting>.  A caller that does other work
before it writes asks first, so that it does not do that work for a write that
will be refused.

=over 4

=item domain - Str - the domain

=item block - Str - the block, a recipe or C<_global>

=item key - Str - the key

=back

Returns Int, 1.

    Provisioner::Cookbook->check_settable( 'mail.test.test', 'mail', 'names' );

=cut

sub check_settable {
    my ( $class, $domain, $block, $key ) = @_;

    my $main = Trog::Config->path('recipes.yaml');
    my $held = eval { YAML::XS::Load( File::Slurper::read_binary($main) ) } // {};
    die "$main already sets $block.$key for $domain, and a domain's own file does not override it.\n" . "Change it there.\n"
      if defined $held->{$domain}{$block}{$key};

    return 1;
}

=head2 record_setting($domain, $block, $key, $value)

Writes one setting of the block C<$block> of a domain, such as a recipe or
C<_global>, into the own file of the domain, F<recipes.d/$domain.yaml>.  It
makes the file when there is none, and leaves everything else in it as it was.
Returns the path it wrote.

It is for a setting that a person agreed to at a prompt, so that the next run
does not ask again.  See C<zone_unmanaged()> of L<Provisioner::Recipe::registrar>.

A file of a domain adds to F<recipes.yaml> and does not override it, so a value
in F<recipes.yaml> would win over what this writes.  It refuses rather than
writing something that would not take effect, and says which file to edit.

=over 4

=item domain - Str - the domain

=item block - Str - the block, a recipe or C<_global>

=item key - Str - the key

=item value - Any - the value

=back

Returns Str, the path.  Dies as C<check_settable> does.

    my $path = Provisioner::Cookbook->record_setting( 'web.test.test', 'registrar', 'zone_unmanaged', 1 );

=cut

sub record_setting {
    my ( $class, $domain, $block, $key, $value ) = @_;

    $class->check_settable( $domain, $block, $key );

    my $path = Trog::Config->path("recipes.d/$domain.yaml");
    my $conf = eval { YAML::XS::Load( File::Slurper::read_binary($path) ) } // {};

    $conf->{$domain}{$block}{$key} = $value;
    File::Slurper::Temp::write_binary( $path, YAML::XS::Dump($conf) );

    # What is on disk has changed under the copy this process read.
    $class->forget();

    return $path;
}

=head2 global_schema()

The schema of the settings that describe the installation rather than one
recipe: who administers a guest, how it reaches the network, and where its
addresses come from.  They live in the C<_global> of C<_base> in
F<recipes.yaml>, and a domain overrides one in its own C<_global>.

It is a schema and not six lines of perl because a schema validates, defaults,
coerces and documents, and F<bin/recipes> can print it.  These settings were in
F<ipmap.cfg> until they moved here, where every other setting a guest is built
from already lived.  See C<args()> of L<Provisioner::Recipe> for the same argument
about a recipe.

C<distro> is declared here and not by a recipe, because it decides which distro
recipe there is to ask.

C<additionalProperties> stays on in this schema, because C<_global> also
carries settings that a recipe owns, such as C<cpus> for C<vm> and C<release>
for the distro recipe.  The recipe declares each of those itself.  C<globals>
refuses a key that neither this schema nor a recipe declares.  See
C<declared_globals>.

Takes no arguments.

Returns a list of pairs, the schema.

    my %schema = Provisioner::Cookbook->global_schema;

=cut

sub global_schema {
    my ($class) = @_;
    return (
        type       => 'object',
        required   => [qw{basedir admin_user admin_gecos admin_email}],
        properties => {
            basedir     => { type => 'string', description => 'Where the generated configuration of each domain is written on this machine.' },
            admin_user  => { type => 'string', description => 'The account that administers every guest.  Recipes set ownership to it, and the provisioner reaches a guest as it.' },
            admin_gecos => { type => 'string', description => 'The real name of that account, as the guest records it.' },
            admin_email => { type => 'string', description => 'Where mail for the administrator of a guest goes.' },

            hypervisor       => { type => 'string',             description => 'The hypervisor of hypervisors.conf, by the name of its block, that this guest is built on, whichever one is cheapest or roomiest.  A guest that is up stays where it is, and --hypervisor names another for one run.' },
            linode_type      => { type => 'string',             description => 'What this guest is on Linode: a type, such as g6-standard-2.  A guest that names none is not built on Linode.  `linode-cli linodes types` lists them.' },
            openstack_flavor => { type => 'string',             description => 'What this guest is on an OpenStack cloud: a flavor, by name or id.  A guest that names none is not built on one.  `openstack flavor list` lists them.' },
            solusvm_plan     => { type => [qw{string integer}], description => 'What this guest is on a SolusVM node: a plan, by name or id.  A guest that names none is not built on one.  bin/preflight says how many plans the node offers the project.' },

            distro => {
                type        => 'string',
                enum        => [ $class->distros ],
                default     => 'ubuntu',
                description => 'The distribution a guest is built on, which picks its cloud image, its packager and the version of each recipe that names its packages.  The default is the one every guest ran before this could be named.',
            },

            libdir => { type => 'array', items => { type => 'string' }, description => 'Directories outside this checkout.  bin/new_config puts the lib/ of each on @INC and looks for templates in its templates/ after the ones here.' },

            transfer_user => { type => 'string',  description => 'The account on this machine that a guest fetches its payload as.  Unset is the account running the provision.' },
            transfer_port => { type => 'integer', description => 'The ssh port of this machine, when it is not the one this machine reports.' },
            transfer_ip   => { type => 'string',  format      => 'ipv4', description => 'The address of ours that a guest fetches from, for a machine with several routes to the guest.' },
            guest_keys    => {
                type        => 'string',
                pattern     => "$Trog::Patterns::SSHD_PATH",
                default     => $Trog::Utils::GUEST_KEYS,
                description =>
                  'The directory where bin/provision lets the key of each guest in, and where the sshd of the machine that guests fetch from reads it.  Name a directory of its own, on a share that both machines see at this path, when guests fetch from another machine than the one that runs bin/provision.  scripts/setup_transfer_user takes it as TROG_GUEST_KEYS.  Read from the _global of _base only.  See THE KEYS OF GUESTS in Trog::Local.',
            },

            ip_pool => {
                type                 => 'object',
                description          => 'The bins of addresses that belong to no hypervisor, such as the clients of a VPN.  bin/assign_ip takes one from here and records it in ips.db.  The block of each hypervisor in hypervisors.conf names the bin named guests, a pool and a gateway for each bridge of its static_nics: see nic_pool in Trog::HV.',
                additionalProperties => 0,
                properties           => {
                    bins => {
                        type                 => 'object',
                        description          => 'The parts of the pool, by name, such as vpnclients.  Each hands out only its own addresses, so one cannot use up another.  Only a guest, out of the bin named guests, gets an A record.',
                        propertyNames        => { pattern => "$BIN_NAME", not => { const => 'guests' } },
                        additionalProperties => {
                            type       => 'object',
                            properties => {
                                addresses => { type => [qw{array string}], items => { type => 'string' }, description => 'The addresses, as a list or as one string of them.' },
                                cidr      => { type => [qw{array string}], items => { type => 'string' }, description => 'The networks of the bin, as prefixes.' },
                                via       => { type => 'string', 'x-weak' => 1, 'x-uses' => ['address'], description => 'The guest that routes to the bin, such as the openvpn server whose clients have its addresses.  Every other guest gets a route to the bin through that guest.  A guest builds while that guest is down, because the route needs only its address.' },
                            },
                        },
                    },
                },
            },

            aliases => {
                type        => 'array',
                items       => { type => 'string' },
                description => 'Other names this domain answers to.  It belongs to the _global of a domain rather than to _base, and a certificate covers each one.',
            },

            internal_name => {
                type        => 'string',
                format      => 'hostname',
                description =>
                  'The name that reaches the guest of this domain itself, and never a relay in front of it.  The registrar publishes it as an A record at the address of the guest, for an operator to ssh to.  Per domain: a domain that shares the guest of another has its own.  The default is internal.$domain, which is in the zone of the domain.  Set it in the _global of a domain, not in _base, where it would name every guest alike.  See "The name of the guest itself" in Provisioner::Recipe::registrar.',
            },
        },
    );
}

# Keys of _global that a release took away, each with where the setting is now.
my %RETIRED = ( cache => 'the cache in the block of the hypervisor in hypervisors.conf, see configured_cache in Trog::HV' );

# The keys a _global may set, and the readOnly keys that nothing lets it set,
# each as a set.
my sub global_keys ($class) {
    my $declared = global_properties($class);
    my ( %settable, %computed );
    foreach my $key ( keys %$declared ) {
        my $settable = any { !$_->{readOnly} } @{ $declared->{$key} };
        ( $settable ? \%settable : \%computed )->{$key} = 1;
    }
    return ( \%settable, \%computed );
}

=head2 globals($domain, $conf)

The settings that C<global_schema> declares, for a domain, validated, with the defaults
filled in.  C<$conf> is as in C<domain_config>.  Dies with no C<$domain>.  For
the settings of C<_base> alone, ask C<base_globals>.

Dies naming every setting that is missing or wrong, and the file to fix, rather
than leaving a recipe to interpolate an undef into a path.  That is one refusal
in one place: before this, F<bin/new_config> hand-wrote six of them and nothing
else checked at all.

A key that C<declared_globals> does not list is wrong too.  Either nothing
reads it, or the build works it out and would disagree with it, or a release
moved the setting somewhere else, as it moved C<cache> to the block of the
hypervisor.  The refusal says which, and where a moved setting went.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns HashRef, the settings.

    my $globals = Provisioner::Cookbook->globals('web.test.test');

=cut

sub globals {
    my ( $class, $domain, $conf ) = @_;
    die "globals needs a domain.  base_globals returns the settings of _base alone.\n" unless defined $domain;
    my $said = validated_globals( $class, $class->global_config( $domain, $conf ), " for $domain" );

    # Here, because a schema can say only a fixed default, and this one follows
    # the domain.
    $said->{internal_name} //= "internal.$domain";
    return $said;
}

=head2 base_globals($conf)

The settings of the C<_global> of C<_base>, validated as C<globals> validates
the settings of a domain.  C<$conf> is as in C<domain_config>.

=over 4

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns HashRef, the settings.  Dies as C<globals> does.

    my $globals = Provisioner::Cookbook->base_globals;

=cut

sub base_globals {
    my ( $class, $conf ) = @_;
    return validated_globals( $class, $class->base_global($conf), q{} );
}

=head2 validated_globals($class, \%said, $where)

The check that C<globals> and C<base_globals> share, on the C<_global> block
C<%said>.  Returns it validated, or dies as C<globals> says.  C<$where> goes
into the message after "not valid", for example C< for $domain>.

A function that takes the class first.

=over 4

=item class - Str - the class, C<Provisioner::Cookbook>

=item said - HashRef - the C<_global> block

=item where - Str - what goes into the message

=back

Returns HashRef, C<%said>.

    my $said = Provisioner::Cookbook::validated_globals( 'Provisioner::Cookbook', $global, ' for web.test.test' );

=cut

sub validated_globals {
    my ( $class, $said, $where ) = @_;

    my %schema    = $class->global_schema;
    my $validator = JSON::Validator::Schema::Troglodyne->new;
    $validator->coerce( { %{ $validator->coerce }, defaults => 1 } );

    my @errors = $validator->validate( $said, \%schema );

    my ( $settable, $computed ) = global_keys($class);
    foreach my $key ( grep { !$settable->{$_} } sort keys %$said ) {
        push(
            @errors,
            $RETIRED{$key}      ? "/$key: _global no longer takes this.  It is now $RETIRED{$key}."
            : $computed->{$key} ? "/$key: The build works this out, so _global cannot set it."
            :                     "/$key: Nothing declares this setting, so nothing reads it."
        );
    }

    die "The settings of this installation are not valid" . $where . ":\n" . join( "\n", map { "  $_" } @errors ) . "\nThey are the _global of _base in recipes.yaml, and a domain overrides one in its own _global.\n"
      if @errors;

    return $said;
}

=head2 declared_globals()

Returns, sorted, every key that a C<_global> can hold.  That is each key that
C<global_schema> declares, and each key that the C<schema> of a recipe
declares, the C<directors> and the recipes of each F<libdir> included.  A
recipe receives only the keys of C<_global> that its schema names, so a key
that is not in this list reaches nothing.

A C<readOnly> field is left out.  The build fills it in, as C<vm> does the MAC
of each interface, so a value in C<_global> can only disagree with what the
build uses.

It loads every recipe, and so dies as C<load> does.

Takes no arguments.

Returns a list of Str, the keys.

    my \@keys = Provisioner::Cookbook->declared_globals;

=cut

sub declared_globals {
    my ($class) = @_;

    my ($settable) = global_keys($class);
    my @declared = sort keys %$settable;
    return @declared;
}

=head2 alias_map($conf)

The other names each domain answers to, keyed by domain.  A domain names them
in the C<aliases> of its own C<_global>.

Every domain, not only the one being built: a zone holds the names of the
fleet, and F<templates/files/pdns.zone.tt> writes them.  C<$conf> is as in
C<domain_config>.

=over 4

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns HashRef[ArrayRef[Str]], from each domain to its aliases.

    my $aliases = Provisioner::Cookbook->alias_map;

=cut

sub alias_map {
    my ( $class, $conf ) = @_;
    $conf //= $class->configuration();

    my %aliases;
    foreach my $domain ( $class->domains($conf) ) {
        my $said = $class->global_config( $domain, $conf )->{aliases} or next;
        $aliases{$domain} = Provisioner::Utils::coerce_arrayref($said);
    }

    return \%aliases;
}

=head2 install_dir($domain, $conf)

Returns the directory on the guest where the files of a domain live.  It comes
from C<_global>, not from the C<data> recipe, so a recipe that uses
C<install_dir> does not depend on C<data>.  Returns F</opt/hosts> if the
configuration says nothing.

The default is not F</opt/domains>, the default of C<basedir>.  A guest that
runs the provisioner keeps a directory for each guest that it builds under its
C<basedir>, and a domain installed on that guest must not land among them.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $dir = Provisioner::Cookbook->install_dir('web.test.test');

=cut

sub install_dir {
    my ( $class, $domain, $conf ) = @_;

    my $said = $class->global_config( $domain, $conf )->{install_dir};
    return $said if $said;

    return '/opt/hosts';
}

=head2 $class->admin_home(%globals)

Returns the home directory of C<admin_user> on the guest.  C<%globals> are the
settings of C<_global>, with C<domain>.

When C<user> is C<admin_user>, or is not set, the admin runs the domain.  Then
the home is the directory of the domain, C<install_dir>/C<domain>, so the
settings that a recipe writes there are the settings of the account that runs
the domain.  Otherwise it is F</home/>C<admin_user>.

cloud-init makes the account with this home, before anything else writes to
the directory.  Returns nothing when C<admin_user> is not set, and
F</home/>C<admin_user> when C<install_dir> or C<domain> is not.

=over 4

=item admin_user - Str - optional: the account

=item user - Str - optional: the service account

=item install_dir - Str - optional: as for C<install_dir>

=item domain - Str - optional: the domain

=back

    my $home = Provisioner::Cookbook->admin_home( admin_user => 'admin', install_dir => '/opt/hosts', domain => 'web.test.test' );

=cut

sub admin_home {
    my ( $class, %globals ) = @_;

    my $admin = $globals{admin_user} or return;
    my $runs  = ( $globals{user} // $admin ) eq $admin;
    return "$globals{install_dir}/$globals{domain}" if $runs && $globals{install_dir} && $globals{domain};

    return "/home/$admin";
}

=head2 data_source($domain, $conf)

Returns the directory on the hypervisor that holds what gets shipped to the
guest.  It comes from C<_global>, like C<install_dir>.

This has no default.  A guess for C<install_dir> is harmless, because it is only
a path in a rendered configuration.  But the teardown deletes what is under the
data source.  So if the configuration says nothing, this returns undef, which
means that there is nothing to sweep.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $from = Provisioner::Cookbook->data_source('web.test.test');

=cut

sub data_source {
    my ( $class, $domain, $conf ) = @_;

    my $said = $class->global_config( $domain, $conf )->{data_source};
    return $said if $said;

    return undef;
}

=head2 base_data_source($conf)

The data source that the C<_global> of C<_base> names, or undef, as for
C<data_source>.  It is for a sweep of the whole installation, which has no
domain to ask about.

=over 4

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

Returns Str or undef: the directory.

    my $from = Provisioner::Cookbook->base_data_source;

=cut

sub base_data_source {
    my ( $class, $conf ) = @_;
    return $class->base_global($conf)->{data_source} || undef;
}

=head2 data_dir($domain, $conf)

Returns the directory of the domain under the data source.  Returns undef if
C<$domain> is empty or if nothing names the data source.

C<bin/new_config> makes the data directories of the recipes in it, and writes
into it what it fetched from the last guest.  The guest fetches its payload
from this machine, not from the hypervisor.
C<bin/destroy --purge-data> removes it.

=over 4

=item domain - Str - the domain

=item conf - HashRef - optional: the configuration, C<configuration()> by default

=back

    my $dir = Provisioner::Cookbook->data_dir('web.test.test');

=cut

sub data_dir {
    my ( $class, $domain, $conf ) = @_;
    return undef unless $domain;

    my $from = $class->data_source( $domain, $conf );
    return undef unless $from;

    return "$from/$domain";
}

=head2 forget()

Clears what C<configuration>, C<as_written> and C<remember> hold, and returns 1.  A test uses it
to write a configuration, read it, and write it again.

Takes no arguments.

Returns Int, 1.

    Provisioner::Cookbook->forget;

=cut

sub forget { %CONFIGURATION = (); %AS_WRITTEN = (); return 1 }

=head1 SEE ALSO

L<Provisioner::Recipe>

=cut

1;

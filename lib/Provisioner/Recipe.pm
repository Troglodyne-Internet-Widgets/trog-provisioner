package Provisioner::Recipe;

#ABSTRACT: Base class for provisioner recipes.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use List::Util qw{any uniq};
use Text::Xslate;
use Text::Xslate::Bridge::TT2;
use Clone qw{clone};
use Scalar::Util();
use Socket();
use Cwd();
use File::Basename();
use File::Spec();
use File::Copy();
use File::Slurper::Temp();
use File::Temp();
use IPC::Run3();

use Dist::Conformance::Check::SystemPackages();
use Dist::Conformance::Snapshot();
use Dist::Conformance::Snapshot::Tree();

use JSON::Validator::Schema::Troglodyne;
use Mojo::JSON::Pointer();
use Provisioner::Cookbook();
use Trog::Hypervisors::Config();

=head1 NAME

Provisioner::Recipe - Base class for the recipes, with what every recipe can do and what each one must declare.

=head2 SYNOPSIS

    package Provisioner::Recipe::example;
    use parent qw{Provisioner::Recipe};

    sub deps { qw{nginx-full} }
    sub enrich { my ($self, %opts) = @_; return %opts; }
    sub template_files { ('example.conf.tt' => 'example.conf') }
    sub args { ( type => 'object', required => [qw{fooArg}], properties => { fooArg => { type => 'string', default => 'bar' } } ) }

=head2 DESCRIPTION

A framework that builds deployment makefiles out of templated fragments.  It
supports recipes that depend on other recipes, autoconfiguration and more.

A recipe is one installable thing, for example a web server, a mail stack or a
language runtime.  It answers two questions.  Which packages does it need?
What must the guest run to end up with it configured?  C<bin/new_config> turns
the recipes named for a domain into a makefile, and C<bin/provision> builds a
guest and runs it.
L<docs/CONFIGURATION.md|https://github.com/Troglodyne-Internet-Widgets/trog-provisioner/blob/master/docs/CONFIGURATION.md>
describes what an operator writes to ask for a recipe.

=head3 Naming

The last component of the package name must be lowercase:
C<Provisioner::Recipe::nginx>, never C<::Nginx>.  The makefile has uppercase
targets of its own, and the case keeps a recipe from colliding with one of them.

A recipe can have one specialization per distribution, in a capitalized
namespace named for that distribution.  C<Provisioner::Recipe::Ubuntu::nginx> is
a subclass of C<Provisioner::Recipe::nginx>.  It answers to the same name, and
C<Provisioner::Cookbook/load> finds it from the C<distro> of the domain.  It
shares the fragment of its parent.  A distribution changes C<deps>, and the
makefile it renders stays the same.

=head3 Where the packages are named

C<deps> belongs in the distro subclass, because a package name is a fact about
a distribution and not about the software.  The recipe itself declares no
C<deps> and inherits the empty one below.

This makes one failure quiet.  A recipe that needs packages and has no subclass
for the current distribution installs none of them.  Nothing reports it until a
service does not start.  C<t/recipes.t> catches it: it asserts that every recipe
with packages has them for every distribution.  If you add a distribution and
forget a recipe, that test fails before a guest does.

C<package_sources> and C<package_answers> go in the distro subclass for the same
reason.  An archive publishes for one distribution and names its releases.

=head3 The fragment is a makefile, not a shell script

Each recipe renders C<templates/E<lt>distroE<gt>/E<lt>nameE<gt>.tt> into a
fragment of the makefile that runs on the guest.  Write it with no leading tab,
because the tab is added for you.  Everything else follows the rules of make,
not of a shell.  These differences cause failures:

=over 4

=item * Make removes a single C<$> before the shell sees it.  A shell expansion
therefore needs C<< $$ >>.

=item * Every line runs in its own shell.  A variable set on one line is gone on
the next, and a command that spans lines needs a C<\> at the end of each.  A
heredoc cannot work at all.  Render the script through C<template_files> and
install it.

=item * Recipe lines run under bash: F<makefile.tt> sets C<SHELL := /bin/bash>,
and the first-boot package list installs it.  What make does not run has no
such guarantee.  C<at> hands a job to C</bin/sh>, which is dash on Ubuntu, so a
queued task stays POSIX: dash has no brace expansion, and in dash C<&E<gt>>
starts a background job and then redirects rather than redirecting both
streams.

=item * Make prints each command before it runs it, and F<ubuntu.setup.sh.tt>
keeps what make prints in F</var/log/E<lt>domainE<gt>.setup.log> on the guest.
C<bin/new_config> starts each command that holds a secret with C<@>, through
C<quiet_secrets>, so a fragment does not do that itself.  A secret is a value
from the store, or a value in a field that the schema marks
C<'x-secret' =E<gt> 1>, so mark every such field; see C<secrets_in>.  Start a
command with C<@> yourself when its text names a failure, such as C<|| echo
"could not ...">.  In the log, that text reads as a failure even on a run that
worked.  Put the C<@> on the first line of the command.  Keep a secret out of
argv as well, because C<ps> shows argv to every user on the guest: write it to
a file with C<printf>, which is a shell builtin.  F<docs/APPROACH.md> has the
whole of it.

=back

Fragments must be re-entrant.  A target's last line stamps it, so a target that
fails leaves no stamp, and every line of it runs again on the next C<make> on
that guest.  That is also the purpose of C<deps>: what a recipe needs is declared up
front and installed in one pass, rather than by a target that has to ask
whether it already did so.

The guest runs C<make -j> with one job for each processor: see the C<make> line
in F<ubuntu.setup.sh.tt>.  So targets that do not depend on each other run at
the same time, and only these dependencies order them:

=over 4

=item * Every recipe runs after the global targets, such as C<packages> and
C<ssl>.

=item * A recipe runs after each recipe that names it in C<required_recipes>.
C<resolve_dependencies> in L<Provisioner::Cookbook> returns those dependencies, and
F<bin/new_config> writes them as order-only prerequisites.

=item * C<ufw> runs after every recipe.

=back

Name what a fragment needs in C<required_recipes>.  A recipe that needs another
without saying so runs beside it, and at best it wins the race.

The deferred work keeps the serial order: each target exports its place in it
as C<POSTRUN_SLOT>, and F<scripts/post_install> runs the tasks by that slot.
apt waits for its lock rather than failing, because two targets can call it at
once.

A fragment does not see C<MAKEFLAGS>.  A C<make>, C<cargo> or C<rustc> that it
runs takes its own C<-j>, if it wants one, as it did under a serial C<make>.

=head3 Global and per-domain parts

A guest can host several domains.  Some of what a recipe does is per domain,
and some of it happens once for the machine.  A recipe can have a
C<E<lt>nameE<gt>.global.tt> beside its fragment.  That file runs once, however
many domains the guest holds.  The per-domain fragment runs for each domain.
Configuration for a service with no C<conf.d> directory usually belongs in the
global half, because two domains cannot each rewrite the same file.

L<Provisioner::Recipe::configd> removes that limit for the software it covers.
It gives such a file a fragment directory, and a recipe writes into it per
domain like into any other C<conf.d>.  The global half then keeps only the
facts about the guest, not about a domain.  See how C<mail> splits main.cf:
milters declared per domain make postfix run each of them twice.

=head3 Conventions a recipe must keep

=over 4

=item * Everything the domain owns lives under C<install_dir>, so a backup is
one directory.  Prepend C<install_dir> to every path a fragment names.  If
software insists on a path of its own, symlink that path into C<install_dir>.

=item * Directories and executable files are C<0750 user:admin_user>, and any other
file is C<0640>, which C<chmod u=rwX,g=rX,o=> gives.  C<user> is the
service account that the application runs as.  It defaults to the admin user,
see C<validate>.

=item * A task that needs a shell script goes in C<scripts/>, not in the
fragment.  C<scripts/> is copied to the guest whole.

=back

=head3 Reboot checks

A guest with the C<autorestart> of C<autoupdate> reboots itself after an
update that needs it.  A recipe whose software must not stop at any moment can
hold that reboot.  Its fragment installs a check, an executable in any language,
at F</etc/provisioner/reboot-checks.d/E<lt>recipeE<gt>-E<lt>domainE<gt>>.  The
domain is in the name, so two domains on one guest each keep a check.  Install
it C<0755 root:root>, because root runs it:

    install -D -o root -g root -m 0755 clod-reboot-check /etc/provisioner/reboot-checks.d/clod-[% domain %]

The check exits 0 when a reboot is OK now.  Any other exit holds the reboot.
The first line of its standard output is the reason, such as C<2 Minion jobs
running>.  F<scripts/reboot_if_needed> runs every check, and reboots only when
all of them exit 0.  A check that runs longer than a minute holds the reboot.
The script logs each hold, with the reasons, to syslog under the tag
C<reboot_if_needed>.  It logs a hold again when the reasons change, and
otherwise once an hour.

Render the check through C<template_files>.  F<templates/files/reboot_check.test.tt>
tests it from the guest test of the recipe.  A recipe that has nothing to
protect installs no check.

=head3 Order

The C<data> recipe runs first.  The rest run in the order the depsolver
settles.  A recipe comes before everything it requires, because C<lastuniq>
keeps the last mention of a dependency and each recipe that requires it names
it again.

You cannot ask for a position.  The depsolver settles it, and only the order of
the prerequisites of C<all> in F<makefile.tt> enforces it.  So a recipe may
rely on the recipes that require it having run already, and on nothing else.
That is how the C<perl> target installs from a checkout that C<tcms> made.

If one thing must exist before another and the graph does not already say so,
use C<[% script_dir %]/queue_postrun_task>, which runs after every target, or
wait for it in your own fragment.  Both say what they need, and a position does
not.

=head3 Where a template is looked for

Fragments live in F<templates/E<lt>distroE<gt>/>, because every fragment is
written against apt and systemd today.  F<templates/> holds F<makefile.tt> and
the files that all distributions share, which is most of F<files/> and
F<tests/>.  The directory of the distribution comes first on the search path.
A file there overrides the generic one, and nothing else has to know.

Two mistakes in a template fail silently.  First, an apostrophe in a
C<[%# ... %]> comment opens a string that runs to the next quote and swallows
the text between them.  A second apostrophe closes it only on the same line,
because a string literal cannot span a newline.  C<t/recipes.t> checks each line
of a comment for this.  Second, the whitespace before C<[%#> is emitted.  A
comment indented to match its block therefore also indents the line after it.
In a YAML document, that changes the meaning.

=head3 Recipes you do not intend to publish

Git ignores a C<vendor/> directory in the checkout.  Point the C<libdir>
parameter in the configuration of a domain at it, and recipes there are found
like any other.  See C<bin/new_config> for the search path.

=cut

=head2 STATIC METHODS

=head3 $recipe->recipe_name()

The name this recipe answers to, called on a class or an object.  It is the
last component of the class name.  A distro specialization such as
C<Provisioner::Recipe::Ubuntu::pdns> therefore answers to the same name and uses
the same fragment as the recipe it specializes.  A distro changes the package
list, not the makefile.

Returns undef for a class whose name is not a recipe name.

Returns Str, the name, or undef when the class is not a recipe.

    my $name = Provisioner::Recipe::Ubuntu::pdns->recipe_name;    # 'pdns'

=cut

sub recipe_name {
    my ($self) = @_;
    my ($name) = ( Scalar::Util::blessed($self) // $self ) =~ m/\AProvisioner::Recipe::(?:\w+::)?(\w+)\z/;
    return $name;
}

=head3 $class->xslate_cache(%opts)

The renderer options that say where it keeps compiled templates, as a list to
put into the arguments of C<< Text::Xslate->new >>.  C<bin/new_config> uses it
too, so both agree.

Xslate decides that a compiled template is stale only from the modification
time of the file, at one-second granularity.  With its default directory in
the home of the user, a template that changed in the same second as its
compile is not seen, and every checkout of every user shares the one
directory.  So the directory is C<.xslate_cache> at the root of the checkout,
found from the location of this file and not from the current directory.  Git
ignores it.

C<cache_dir> in C<%opts> names another directory.  C<cache> set to a false
value turns the cache off, so every render reads the file as it is on disk.
If C<cache> is absent, the cache is off when C<HARNESS_ACTIVE> is set, which
C<prove> does for every test, and on otherwise.  A test that wants the cache
passes C<< cache => 1 >>.

=over 4

=item cache - Bool - optional: false turns the cache off

=item cache_dir - Str - optional: the directory of the cache

=back

Returns a list of pairs for C<< Text::Xslate->new >>.

    my %cache = Provisioner::Recipe->xslate_cache( cache => 1 );

=cut

sub xslate_cache ( $, %opts ) {
    my $on = $opts{cache} // ( $ENV{HARNESS_ACTIVE} ? 0 : 1 );
    return ( cache => 0 ) unless $on;

    my $root = File::Spec->catdir( File::Basename::dirname( Cwd::abs_path(__FILE__) ), File::Spec->updir, File::Spec->updir );
    return ( cache => 1, cache_dir => $opts{cache_dir} // File::Spec->catdir( Cwd::abs_path($root), '.xslate_cache' ) );
}

=head3 $class->new(%opts)

Creates a recipe instance.  C<template_dirs> in C<%opts> is the list of
directories that the renderer searches for templates.  C<cache> and
C<cache_dir> say where the renderer keeps compiled templates, see
C<xslate_cache>.

Dies if the class name is not a recipe name, or if the renderer does not start.

=over 4

=item template_dirs - ArrayRef[Str] - the directories that the renderer searches for templates

=item cache - Bool - optional: as for C<xslate_cache>

=item cache_dir - Str - optional: as for C<xslate_cache>

=back

Returns a Provisioner::Recipe object, of the class it is called on.

    my $recipe = Provisioner::Recipe::Ubuntu::nginx->new( template_dirs => ['templates'] );

=cut

sub new {
    my ( $class, %opts ) = @_;

    my $tname = $class->recipe_name;
    die "Could not extract recipe name.  Recipes must be of form Provisioner::Recipe::* or Provisioner::Recipe::<Distro>::*" unless $tname;

    $opts{template}        = "$tname.tt";
    $opts{global_template} = "$tname.global.tt";

    $opts{tt} = Text::Xslate->new(
        {
            path     => $opts{template_dirs},
            syntax   => 'TTerse',
            module   => [qw{Text::Xslate::Bridge::TT2}],
            function => { $class->formatters() },
            $class->xslate_cache(%opts),
        }
    ) || die "Could not initialize template dir";

    return bless( \%opts, $class );
}

=head2 METHODS you can override

=head3 $recipe->is_module()

Returns true if this recipe is one of the modules that the makefile of the
guest is built from.

True for every recipe that installs something, which is nearly all of them.
False for the two that direct the build and do not take part in it:
L<Provisioner::DistroRecipe> and L<Provisioner::Recipe::vm>.  All their work
happens before a guest exists to run a makefile.

C<bin/new_config> depsolves those two like any other recipe, so they are
configured and other recipes can depend on them.  Then it leaves them out of the
module list.  This matters beyond the makefile.  Every template and every recipe
gets C<modules> as the list of what is on this guest, and neither of these two
is on it.

They are also the only two that talk to a L<Trog::HV>.  Each one receives it
from its caller and does not create it, see C<hv()> of L<Provisioner::Recipe::vm>.
Neither loads L<Trog::HV>, and this class has no accessor for it.  That keeps
L<Sys::Virt> out of an ordinary recipe, so C<bin/recipes> does not need libvirt
installed to print a schema.

Takes no arguments.  An override returns a constant, and takes no
configuration.

Returns Bool.

    next unless $recipe->is_module;

=cut

sub is_module { return 1 }

=head3 $recipe->is_multi_tenant()

Returns true if two domains on one guest can both be configured with this
recipe.

True for nearly everything.  A recipe that writes per-domain files, or whose
service reads a C<conf.d>, does not care how many domains the guest holds.
L<Provisioner::Recipe::configd> makes this true for services that keep their
configuration in one file and have no C<conf.d>.

False for a service that can only belong to one domain.  One synapse has one
C<server_name>.  A second domain does not add itself but silently replaces the
first.  C<bin/new_config> refuses to generate such a recipe for a domain layered
onto another.  It does not let the domain provisioned last win.

This is a different question from what belongs in the global half.  The global
half is work done once for the machine, and a recipe with much of it can still
serve several domains.  This method says whether the domains can coexist at
all.

Takes no arguments.  Returns Bool.

    die "one domain only\n" if $layered && !$recipe->is_multi_tenant;

=cut

sub is_multi_tenant { return 1 }

=head3 $recipe->exclusive_with()

The recipes that cannot be on one domain with this one, because both write the
same thing, such as the vhost of the domain.  One of them would silently
replace the other.  C<resolve_dependencies()> of L<Provisioner::Cookbook> refuses a
domain whose recipes, dependencies included, have both.  One side says it, and
the check reads both.

Empty by default.

Takes no arguments.

Returns a list of Str, the names of the recipes, such as C<nginx>.

    my @refused = $recipe->exclusive_with;

=cut

sub exclusive_with { return () }

=head3 $recipe->exclusive_on_machine_with()

The recipes that cannot be on one machine with this one, because both run a
service that owns something of the machine, such as port 25.  So they cannot
be on one domain either, and C<resolve_dependencies()> of L<Provisioner::Cookbook>
refuses that as it refuses C<exclusive_with>.  F<bin/new_config> also refuses a
domain layered onto a host that has the other recipe.  Like the check of
C<is_multi_tenant>, it compares a tenant with its host, not with the other
tenants.  One side says it, and the checks read both.

Empty by default.

Takes no arguments.

Returns a list of Str, the names of the recipes.

    my @refused = $recipe->exclusive_on_machine_with;

=cut

sub exclusive_on_machine_with { return () }

=head3 $recipe->machine_wide(%opts)

The settings of this recipe that its global half applies to the whole
machine, from C<%opts>, the configuration of the recipe for one domain, with
the defaults of the schema in place of what it leaves out.

The global half runs once on a machine, with the configuration of the domain
that built it first.  A tenant that names the recipe with other values for
these settings would get the values of its host, and nothing would say so.  So
F<bin/new_config> refuses a tenant whose settings here differ from those of its
host, and names each setting, with both values.  A tenant with the same values,
for example values that both inherit from C<_base>, generates.

Empty by default, which compares nothing.  A recipe that is not
C<is_multi_tenant> needs none, because its tenant is refused anyway.

=over 4

=item opts - HASH - the configuration of the recipe for one domain, with
the defaults of the schema in place

=back

Returns a list of pairs, from the name of each setting to its value.

    my %settings = $recipe->machine_wide(%config);

=cut

sub machine_wide { return () }

=head3 $recipe->args()

Declares the arguments of the recipe as a hash for the schema() method of
L<JSON::Validator>.  The schema must be openapiv3.

Four keys of a field are ours, and the validator ignores them.
C<'x-secret' =E<gt> 1> marks a password, a token or a key; see C<secrets_in>.
C<'x-not-guest' =E<gt> 1> marks a field whose value is a host name that is not
a guest, such as a DNS zone, which can have the name of a domain of the
installation.  C<named_guests()> of L<Provisioner::Cookbook> then does not take it for
a reference to that guest.
C<'x-weak' =E<gt> 1> marks a field that can name another guest of the
installation, when the guest builds and runs without that guest, as through a
fetch cache that is down, and starts to use it on its own once it is up, or
needs it only to save time while it builds.
C<named_guests()> of L<Provisioner::Cookbook> reads it, and F<bin/provision> then
ignores a loop of guests that has such a field in it, because the loop resolves
itself once all of them are up.  Leave it off a field whose guest a build needs,
such as a repository to clone, and off one that the guest reads only when it is
built, which would need a rebuild to take effect.
A mark covers each field below the one that carries it, and nothing marks one
of those strong again.  So put it on a field that holds a name or a list of
names, never on an object, and mark each weak member of an object instead.
F<t/recipes.t> refuses a mark on a field that holds fields.
C<'x-uses' =E<gt> ['address']> marks a field that can name another guest,
when this recipe writes the address of that guest into the configuration of
this one, as C<fleet_address()> of L<Provisioner::Utils> and C<ipmap> do.  The
guest then keeps that address until it is built again, so F<bin/new_config>
asks before the other guest gets a new address.  See C<relies_on>: a setting
that names a guest uses a service of it, and this adds what else it uses.
C<address> is the only word that a schema can add.  C<zone> follows from more
than one setting, so code says it, in the C<relies_on> of
L<Provisioner::Recipe::registrar>.  Put it on the field that holds the name,
as C<x-weak>.  F<t/recipes.t> refuses a recipe that reads C<ipmap> or
C<fleet_address> and says neither this nor its own C<relies_on>.

Takes no arguments.  An override is called on the class as well as on an
object, so it reads nothing of the object.

Returns a list of pairs: the keys of an openapiv3 schema of type C<object>,
such as C<type>, C<properties> and C<required>.

    my %args = Provisioner::Recipe::Ubuntu::nginx->args;

    # in a recipe
    sub args {
        return (
            type       => 'object',
            properties => { port => { type => 'integer', default => 8080 } },
        );
    }

=cut

sub args {
    my ($self) = @_;
    return ();
}

=head3 $recipe->global_args()

The settings that every recipe receives, declared in one place.

C<bin/new_config> builds one hash per domain from the C<_global> of the domain,
the address pool and the machine it runs on.  It gives that
hash to every recipe it renders.  None of these keys belongs to one recipe, so
no recipe declares them in its C<args()>.  They are declared here, and C<schema>
puts them under what the recipe declares for itself.

Under, because a recipe that declares a key of the same name describes a
different thing, and the recipe knows what it means.  The C<user> of
L<Provisioner::Recipe::registrar> is the account at the registrar, and its
default is empty.  That empty default stops C<validate> from copying
C<admin_user> into it.  Without it, the lexicon shortcut exports an
C<AUTH_USERNAME> for a registrar that authenticates with a token alone.  The
C<admin_user> of L<Provisioner::Recipe::matrix> is the Synapse account.

Nothing here declares a default, and nothing here is required, for three
reasons:

=over 4

=item * A default satisfies a recipe that requires the key.  koan requires
C<user>.  A default of the admin account counts as an answer on every domain
that names no service account.

=item * C<validate> copies C<admin_user> into C<user> after validation, so that
fallback cannot satisfy a required field.  Also, C<forget_undefs> drops an
empty key only where a default is declared.  A default here turns C<user:> with
no value into the same silent fallback.

=item * C<bin/new_config> always writes C<users>, C<resolvers> and the
addressing block over whatever C<_global> said.  A default here can never take
effect, and it documents an intention that never happens.

=back

C<size> is not here.  For L<Provisioner::Recipe::vm>, it is the guest disk in
bytes.  For L<Provisioner::Recipe::tmpfs>, it is a sizing string like C<50%>.
One word has two meanings, and neither is a setting that every recipe receives.
C<vm> already declares its own, and C<bin/recipes vm> prints it.  C<cpus> and
C<memory> stay out for the same reason.  C<distro>, C<mirror> and C<cache> stay
out because C<args()> of L<Provisioner::DistroRecipe> declares them.

C<libdir> travels in the same hash and is not declared here either.  It lists
the extra library directories that an operator names in C<_global>, so that
recipes outside this checkout are found.  L<Provisioner::Cookbook> uses it
when it reads the configuration, before any recipe exists.  See
C<use_libdirs()> of L<Provisioner::Cookbook>.  C<bin/new_config> also gives it to
C<template_dirs()> of L<Provisioner::Cookbook>.

No recipe receives a setting that it does not declare.  C<takes> gives each
recipe only the keys that its own C<schema> names, so that schema can refuse
everything else.  A setting left out here stays out of the hash.  A setting
that a recipe declares still arrives.

Takes no arguments.

Returns a list of pairs: an openapiv3 schema of type C<object>, whose
C<properties> are the settings above.

    my %global = Provisioner::Recipe->global_args;

=cut

sub global_args {
    return (
        type       => 'object',
        properties => {
            domain      => { type => 'string', description => 'The fully qualified domain this recipe is being rendered for.' },
            tld         => { type => 'string', description => 'Everything after the first label of that domain.' },
            install_dir => { type => 'string', description => "Where this domain's files live on the guest." },
            data_source => { type => 'string', description => 'Where on this machine the payload shipped to the guest comes from.' },
            script_dir  => { type => 'string', description => 'Where the generated helper scripts land on the guest.' },

            user        => { type => 'string', description => 'The service account the application runs as and recipes set ownership to.  Falls back to admin_user, which is a fallback rather than the intended configuration.' },
            admin_user  => { type => 'string', description => 'The account that administers the guest.' },
            admin_home  => { type => 'string', readOnly    => 1, description => 'The home of admin_user on the guest: the directory of the domain when user is admin_user, and /home/admin_user otherwise.  See Provisioner::Cookbook->admin_home.' },
            admin_email => { type => 'string', description => 'Where mail for the administrator goes.' },
            admin_keys  => { type => 'array',  items       => { type => 'string' }, description => "The administrator's ssh keys, read from admin_authorized_keys beside the rest of the configuration and written straight into the guest." },

            # A hypervisor that addresses its own guests gives out no address of
            # ours, has no NAT bridge to reach, and leaves the guest no gateway
            # of ours.  So tld_ip and gateway are absent there, and main_ip is
            # the address that the hypervisor gave the guest.  bin/new_config
            # guards them on manages_addresses, and
            # Provisioner::Recipe::ubuntu wants a gateway only where there are
            # ips of ours to go with it.
            gateway => { type => 'string', nullable => 1, readOnly    => 1, description => 'The IPv4 gateway of a guest with an address from the pool: the one that the block of its hypervisor in hypervisors.conf names.  Nothing where the platform provides one.  bin/new_config writes it, so _global cannot set it.' },
            main_ip => { type => 'string', nullable => 1, description => "The guest's static address: from the pool, or the one that a hypervisor that allocates addresses gave the guest.  Nothing where the guest has none yet." },
            tld_ip  => { type => 'string', nullable => 1, description => "The hypervisor's NAT bridge address, or nothing where it has none." },

            transfer_ip   => { type => 'string',  description => 'The address of this machine the guest rsyncs its payload from.' },
            transfer_ips  => { type => 'array',   items       => { type => 'string' }, description => 'Every address of ours that reaches the guest, the fetch address first.' },
            transfer_user => { type => 'string',  description => 'The account on this machine the guest fetches as.' },
            transfer_port => { type => 'integer', description => 'The ssh port on this machine.' },

            cache_ip => { type => 'string', description => 'The fetch cache, as an address, or empty for none.' },

            resolvers => { type => 'array', items => { type => 'string' }, readOnly    => 1, description => 'The nameservers that the guest asks, in order: those that the block of its hypervisor in hypervisors.conf names.  bin/new_config writes it, so _global cannot set it.' },
            modules   => { type => 'array', items => { type => 'string' }, description => 'The recipes on this guest, in the order the makefile runs them.' },

            ipmap         => { type => 'object', additionalProperties => { type => 'string' }, description => 'Every guest of this installation with an address of the pool, or with one that its hypervisor gave it, to that address.' },
            network_peers => { type => 'array',  items                => { type => 'string' }, description => 'The guests whose network a recipe of this domain joins, see joins_network_of, and that are up on the network of this guest.' },
            disk_devices  => { type => 'array',  items                => { type => 'string' }, description => 'The names that the guest gives its disks, as udev KERNEL globs.  The hypervisor says, see guest_disks in Trog::HV.' },
            ip_pool       => {
                type        => 'object',
                description => 'The addresses that the guest and its neighbors take, and the networks they are on: the bins of the ip_pool of _global, and at the top, as the bin named guests, the pool of the hypervisor of the guest.  See pool_of in Provisioner::IPPool.',
                properties  => {
                    addresses => { type => [qw{array string}], items => { type => 'string' } },
                    cidr      => { type => [qw{array string}], items => { type => 'string' } },
                    bins      => {
                        type                 => 'object',
                        additionalProperties => {
                            type       => 'object',
                            properties => {
                                addresses => { type => [qw{array string}], items    => { type => 'string' } },
                                cidr      => { type => [qw{array string}], items    => { type => 'string' } },
                                via       => { type => 'string',           'x-weak' => 1, 'x-uses' => ['address'] },
                            },
                        },
                    },
                },
            },
            aliases => { type => 'object', additionalProperties => { type => 'array', items => { type => 'string' } }, description => 'Every domain in the map, and the names that also answer for it.' },

            users => {
                type        => 'array',
                description => "The accounts cloud-init creates on the guest: the administrator, plus whatever the domain's users.yaml adds.",
                items       => {
                    type       => 'object',
                    properties => {
                        name          => { type => 'string' },
                        gecos         => { type => 'string' },
                        shell         => { type => 'string' },
                        sudo          => { type => 'string' },
                        ssh_import_id => { type => 'array', items => { type => 'string' } },
                    },
                },
            },

            packager_invocation        => { type => 'string', description => 'What installs a package on this distribution.' },
            packager_up_invocation     => { type => 'string', description => 'What upgrades one.' },
            packager_remove_invocation => { type => 'string', description => 'What removes one.' },
        },
    );
}

=head3 $recipe->schema()

Returns what C<validate> checks against.  That is the C<args()> of this recipe,
with C<global_args> under its C<properties>.  The schema refuses every key that
neither of them declares.

Only the properties merge.  Every other key in a schema, such as C<required> or
C<oneOf>, belongs to the recipe alone.  Many recipes declare a C<required> list,
and L<Hash::Merge> concatenates arrays under every behavior it has.  A merge of
C<required> gives koan a list with two C<user> entries.

This method sets C<additionalProperties>, and a recipe does not choose it.  It
makes a key that nothing declares an error, not a value that nobody reads.  A
recipe must therefore receive only what it declares, and C<takes> does that.
C<bin/new_config> keeps the settings that a recipe does not declare out of the
hash it validates, so recipes do not have to declare them all.

The global settings are not folded into C<args()>, on purpose.
L<Provisioner::Cookbook/spec> calls C<args()>.  C<bin/recipes>,
C<bin/new_guest --scaffold>, C<defaults()> of L<Provisioner::Cookbook>,
C<global_defaults()> of L<Provisioner::DistroRecipe> and the C<hv_settings> of
C<bin/new_config> all read what it returns.  A global declared there appears as
a field of every recipe to scaffold.  Two of those callers read it directly and
not through C<properties()> of L<Provisioner::Cookbook>, so hiding global settings at
display time does not work either.

Takes no arguments.

Returns a list of pairs, the schema, as C<args> returns it.

    my %schema = $recipe->schema;

=cut

sub schema {
    my ($self) = @_;

    my %args   = $self->args();
    my %global = $self->global_args();

    return ( %args, additionalProperties => 0, properties => { %{ $global{properties} // {} }, %{ $args{properties} // {} } } );
}

=head3 $recipe->takes(%offered)

Returns the pairs of C<%offered> that the C<schema> of this recipe declares, and
nothing else.

C<bin/new_config> calls it, because it gives every recipe one hash of settings
per domain.  Some of what travels in that hash does not concern any recipe.
C<libdir> goes onto C<@INC> before any recipe exists, and C<size> belongs to the
hypervisor.  C<schema> refuses what it does not declare, so passing one of those
on causes a refusal.

This filter keeps C<global_args> honest.  It lists what a recipe acts on, not
everything that travels beside it.

The configuration of a recipe does not pass through here.  An unknown key there
is a mistake by the operator, and the schema must refuse it.

=over 4

=item offered - HASH - the settings that one domain offers every recipe

=back

Returns a list of pairs, the settings that the schema declares.

    my %mine = $recipe->takes( domain => 'web.test.test', libdir => ['lib'] );

=cut

sub takes {
    my ( $self, %offered ) = @_;

    my %schema = $self->schema();
    my $props  = $schema{properties} // {};

    return map { exists $offered{$_} ? ( $_ => $offered{$_} ) : () } keys %$props;
}

=head3 $recipe->formatters()

Declares custom template formatters, for use in makefile fragments and in
generated files.

Takes no arguments.  An override is called on the class, from C<new>.

Returns a list of pairs, from the name of each formatter to a CodeRef, as
the C<function> option of L<Text::Xslate> takes them.

    my %fmts = Provisioner::Recipe::Ubuntu::nginx->formatters;

=cut

sub formatters {
    return ();
}

=head3 $recipe->deps(%opts)

The system packages that this recipe needs installed.

C<%opts> is the configuration of this recipe for the domain, with
C<distro_release> added: the release of the domain, such as C<noble>, which
C<bin/new_config> gets from the distro recipe.  It also has C<domain>, except
when a caller asks without one, as C<t/recipes.t> does.  C<package_sources>,
C<package_answers> and C<dep_conflicts> get the same.

Override this in the distro subclass, not in the recipe.  See L</Where the
packages are named>.  A recipe whose packages are the same on every
distribution answers here instead.  C<adminconfig> is one, because the operator
supplies its list.

Empty by default, which is correct for a recipe that installs nothing.

=over 4

=item opts - HASH - the configuration of the recipe for the domain

=back

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps( %config, distro_release => 'noble' );

=cut

sub deps {
    return ();
}

=head3 $recipe->package_sources(%opts)

The vendor archives that C<deps> installs from, in the terms of the packager of
the distribution, which L<Provisioner::Packager> chooses.  For Ubuntu that is
L<Provisioner::Packager::Deb/A source>.  Override it in the distro subclass,
beside C<deps>.  An archive whose suites follow the release of the
distribution names its suite from C<distro_release>.  See C<deps>.

The guest has these archives before it installs its packages at first boot, so
a package from a vendor goes in C<deps> like any other.  A fragment does not
add an archive, or install from one.

Empty by default.

=over 4

=item opts - HASH - as for C<deps>

=back

Returns a list of HashRef, one source each, in the form that the packager
takes.

    my @sources = $recipe->package_sources( %config, distro_release => 'noble' );

=cut

sub package_sources {
    return ();
}

=head3 $recipe->package_deps_declared_for_repo($host, $repo, $branch)

What F<metamerge.yml> on C<$branch> of the git repository C<$repo> declares
for C<$host>, as C<resolve()> of L<Dist::Conformance::Check::SystemPackages>
returns it: C<needs>, C<packages>, C<sources>, C<programs> and C<unresolved>,
which is empty.  Each source has its C<fingerprint>, which
L<Provisioner::Packager::Deb> holds its key to.  A recipe that installs a
project which declares its system packages there, under C<x_system_packages>,
answers C<deps> and C<package_sources> of its distro subclass with it, and
names none of those packages itself.

It reads the file once for each repository and branch in each process, with
C<fetch_repo_meta>, and resolves it for each call.  So the packages are those
that the branch declares when the configuration is generated, and not those of
the commit that a guest checks out later.

It dies rather than return no packages, because a project that declares its
packages does not run without them, and a guest without them fails long after
the generation.  A dependency that the declaration gives no package on the
host, with a null, is not an error, because the declaration says so for that
host.

=over 4

=item host - HashRef - what C<resolve> takes, as C<declaration_host> of
L<Provisioner::DistroRecipe> returns it

=item repo - Str - the URL of the repository

=item branch - Str - the branch

=back

Returns HashRef, the resolved declaration.

Dies when the file cannot be read, with what git said; when the branch has no
F<metamerge.yml>; when the declaration is not valid, or cannot be resolved for
the host, with what L<Dist::Conformance::Check::SystemPackages> said about it;
when it declares no dependency at all; and when a dependency has no package of
the packager for the host, naming each.  Each message starts with the name of
the recipe, and names the project by the last part of C<$repo>.

    my $host     = Provisioner::Recipe::ubuntu->declaration_host( release => 'noble' );
    my $resolved = $recipe->package_deps_declared_for_repo( $host, 'https://git.test.test/tCMS.git', 'master' );

=cut

sub package_deps_declared_for_repo ( $self, $host, $repo, $branch ) {
    my $name    = $self->recipe_name;
    my $project = File::Basename::basename( $repo, '.git' );
    my $where   = "$Dist::Conformance::Check::SystemPackages::FILE on $branch of $repo";

    state %declared;
    my $declaration = $declared{"$repo\n$branch"} //= do {
        my $content  = $self->fetch_repo_meta( $repo, $branch ) // die "$name: there is no $where, so $project declares no system packages, and the guest would install none of what it needs.\n";
        my $snapshot = Dist::Conformance::Snapshot::Tree->new(
            paths => { $Dist::Conformance::Check::SystemPackages::FILE => Dist::Conformance::Snapshot::blob_sha($content) },
            fetch => sub ($) { return $content },
        );
        eval { Dist::Conformance::Check::SystemPackages->declared($snapshot) } // die "$name: the system packages of $project at $where: $@";
    };

    die "$name: $where declares no system packages, so the guest would install none of what $project needs.\n" unless %{ $declaration->{packages} };
    my $resolved = eval { Dist::Conformance::Check::SystemPackages->resolve( $declaration, %$host ) } // die "$name: the system packages of $project at $where: $@";
    die "$name: $where names no $host->{packager} package for $host->{distro} $host->{release} for " . join( ', ', @{ $resolved->{unresolved} } ) . ", so the guest would lack what $project needs.\n"
      if @{ $resolved->{unresolved} };
    return $resolved;
}

=head3 $recipe->fetch_repo_meta($repo, $branch)

The content of F<metamerge.yml> on C<$branch> of the git repository C<$repo>,
for C<package_deps_declared_for_repo>.  It clones the branch with git, one
commit deep, with no checkout and no other file, so it reads from any host that
git reaches.  git asks no password, because nobody is there to answer.

It is a method, and not a lexical sub, so that a test or a recipe can override
it.  A test does, because it reaches the network.  A recipe does when it
delivers a conforming project by means other than its git repository.

=over 4

=item repo - Str - the URL of the git repository

=item branch - Str - the branch to read

=back

Returns Str or Undef, the content, or undef when the branch has no
F<metamerge.yml>.

Dies with what git said when it cannot clone the branch or read the file.

    my $content = $recipe->fetch_repo_meta( 'https://git.test.test/tCMS.git', 'master' );

=cut

sub fetch_repo_meta ( $self, $repo, $branch ) {
    local $ENV{GIT_TERMINAL_PROMPT} = 0;
    my $name = $self->recipe_name;
    my $dir  = File::Temp->newdir;
    my $file = $Dist::Conformance::Check::SystemPackages::FILE;
    my $err  = q{};

    IPC::Run3::run3( [ qw{git clone --quiet --depth 1 --single-branch --no-checkout --filter=blob:none --branch}, $branch, '--', $repo, "$dir/repo" ], \undef, \undef, \$err );
    die "$name: could not clone $branch of $repo: " . ( ( split m/\n/, $err )[0] // 'git exited with ' . ( $? >> 8 ) ) . "\n" if $?;

    IPC::Run3::run3( [ 'git', '-C', "$dir/repo", 'cat-file', '-e', "HEAD:$file" ], \undef, \undef, \undef );
    return if $?;

    IPC::Run3::run3( [ 'git', '-C', "$dir/repo", 'show', "HEAD:$file" ], \undef, \my $content, \$err );
    die "$name: could not read $file on $branch of $repo: " . ( ( split m/\n/, $err )[0] // q{} ) . "\n" if $?;
    return $content;
}

=head3 $recipe->package_answers(%opts)

Answers for the questions that the packages of C<deps> ask when they install,
in the form that the packager takes them.  For Ubuntu that is a line that
C<debconf-set-selections> reads.  The guest has them before it installs
anything.  A packager whose packages ask nothing ignores them.

Empty by default.

=over 4

=item opts - HASH - as for C<deps>

=back

Returns a list of Str, one answer each.

    my @answers = $recipe->package_answers( %config, distro_release => 'noble' );

=cut

sub package_answers {
    return ();
}

=head3 $recipe->dep_conflicts(%opts)

Packages that conflict with this recipe.  They come from another recipe, or
the distribution installs them by default, such as sendmail against postfix.

Every package returned here is removed from the dependency list, and the
packager keeps any other package from bringing it in at first boot.  So a
fragment does not remove it.

=over 4

=item opts - HASH - as for C<deps>

=back

Returns a list of Str, the names of the packages.

    my @conflicts = $recipe->dep_conflicts( %config, distro_release => 'noble' );

=cut

sub dep_conflicts {
    return ();
}

=head3 $recipe->distro_packager()

The name of the packager of the distribution, such as C<deb>, for a recipe
that installs packages on the running guest, after first boot.  The subclass
of the recipe for each distribution answers it, from its distro recipe, as
L<Provisioner::Recipe::Ubuntu::clod> does.  This class dies.

Takes no arguments.

Returns Str, the name of the packager, from an override.  This class dies, and
names the class, which does not say which packager its distribution has.

    my $packager = $recipe->distro_packager;    # such as deb

=cut

sub distro_packager {
    my ($self) = @_;
    die( ( ref $self || $self ) . " does not say which packager its distribution has, so it cannot install packages on the guest there.\n" );
}

=head3 $recipe->fetch_hosts(%opts)

The hosts that this recipe downloads from on the guest, by name, such as
C<www.cpan.org> or C<codeload.github.com>.

C<bin/new_config> passes the configuration of the recipe for one domain.  The
method must also answer with no configuration, because
L<Provisioner::Cookbook/fetch_hosts> asks the class.  That answer is what
L<Provisioner::Recipe::fetchcache> fetches from by default.

Every recipe that downloads anything must declare this.  A recipe that fetches
a tarball, clones a checkout or pulls a key and names no host here gets none of
the cache.  It is slower than its neighbors, and it fails when the upstream
fails.  C<t/recipes.t> checks the hosts that it can see.

The test cannot see a host that a program reaches on its own.
C<nvm install --lts> downloads from C<nodejs.org>, and no template names it.  So
the test catches an omission that is written down, and the recipe must still
account for the others.

Leave out the Ubuntu archive.  A guest reaches it through the mirrorlist of
L<Provisioner::Recipe::aptmirror>, which is a mirror and not a cache.  Include a
third-party apt repository, because nothing else fetches from it.
C<apt_repo_classes> is how a recipe adds one.

For a host that the configuration names, such as a C<repo_url> or an
C<api_url>, return that host when C<%opts> gives it.  Return the
default host when it does not.

Empty by default.  On a guest with a C<cache>, each host that its recipes name
points at the cache while the guest provisions.  The cache serves what it kept,
and it serves what it kept last time when the upstream fails.  Name a host only
for downloads that anybody can fetch, because the cache fetches without
credentials.  Do not name a host that a download only redirects to, because the
cache follows the redirect itself, see L<Provisioner::Recipe::fetchcache/Redirects
are followed here>.

=over 4

=item opts - HASH - optional: the configuration of the recipe for one domain

=back

Returns a list of Str, the host names.

    my @hosts = Provisioner::Recipe::Ubuntu::clod->fetch_hosts;
    my @mine  = $recipe->fetch_hosts( repo_url => 'https://git.test.test/app.git' );

=cut

sub fetch_hosts {
    return ();
}

=head3 $recipe->cache_classes()

How long L<Provisioner::Recipe::fetchcache> can keep what this recipe
downloads, as a list of C<{ class =E<gt> ..., pattern =E<gt> ... }>.  C<class>
is C<index> for a URL that says which version is current.  It is C<immutable>
for a URL that a version or a commit names, and C<aptindex> for the indexes of
an apt repository, see C<apt_repo_classes>.  A URL that no entry describes gets
the C<default> class of the cache.  C<pattern> is a regex matched against
C<HOST/PATH>.

Empty by default, which gives the default freshness.

This method sits beside C<fetch_hosts> for the same reason.  Which URLs under a
host never change is a fact about that upstream, and the recipe that downloads
from it knows that fact.  If the cache held the list itself, every new upstream
in a recipe means an edit to the cache.

Takes no arguments.  An override is called on the class.

Returns a list of HashRef, each with C<class> and C<pattern>.

    my @classes = Provisioner::Recipe::gogs->cache_classes;

=cut

sub cache_classes {
    return ();
}

=head3 $recipe->github_release_classes()

The C<cache_classes> entries for a recipe that downloads a GitHub release.  A
release asset and a source archive named by tag or commit never change.
C<releases/latest> is the link that says which release is current.

These live here, not in each recipe, because the layout belongs to one
upstream.  Without this, gogs, roundcube and matrix each carry a copy, and the
copies drift apart when GitHub changes it.

Takes no arguments.

Returns a list of HashRef, each with C<class> and C<pattern>.

    sub cache_classes ($self) { return $self->github_release_classes }

=cut

sub github_release_classes {
    return (
        { class => 'index',     pattern => '[^/]+/[^/]+/[^/]+/releases/latest(?:/|$)' },                 ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
        { class => 'immutable', pattern => '[^/]+/[^/]+/[^/]+/releases/download/' },                     ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
        { class => 'immutable', pattern => '[^/]+/[^/]+/[^/]+/archive/(?:[0-9a-f]{40}|refs/tags/)' },    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
    );
}

=head3 $recipe->apt_repo_classes($host)

The C<cache_classes> entries for a third-party apt repository on C<$host>.  The
indexes are under F<dists/>.  The packages are under F<pool/>, and because a
version names each one, they never change.

These live here, not in each recipe, because several recipes add an apt source
and the layout belongs to apt.  The indexes get their own class because the
cache must never serve them stale.  C<InRelease> lists the hashes of the
C<Packages> beside it.  A stale copy of one with a fresh copy of the other
causes a hash sum mismatch.  No repository that this fleet uses publishes
C<Acquire-By-Hash>, which makes the indexes content-addressed and removes the
problem.  So the C<aptindex> class turns C<proxy_cache_use_stale> off.

=over 4

=item host - Str - the host name of the repository

=back

Returns a list of HashRef, each with C<class> and C<pattern>.

    my @classes = $recipe->apt_repo_classes('apt.test.test');

=cut

sub apt_repo_classes {
    my ( $self, $host ) = @_;

    my $h = quotemeta $host;
    return (
        { class => 'aptindex',  pattern => "$h/(?:[^/]+/)*dists/(?!.*/by-hash/)" },    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
        { class => 'immutable', pattern => "$h/(?:[^/]+/)*(?:pool|by-hash)/" },        ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
    );
}

=head3 $recipe->required_recipes(%opts)

The recipes that this recipe depends on, as pairs of a recipe name and a sub.
C<bin/new_config> builds each one as a synthetic recipe and adds it to the list
of things to provision.

Example output:

    my %out = (
        nginxproxy => sub { # returns hash, expects same %opts as validate() },
    );

This lets you configure a dependency inside the recipe that depends on it, not
separately.

Example usage in a recipe conf:

    tcms:
        nginxproxy: ...
        ...

The sub returns options for the dependency.  It fills in mandatory options that
the configuration leaves out.  In some cases, you can then leave the dependency
out of the configuration entirely.

An override is not expected to append to the list of the base class.
C<resolve_dependencies()> of L<Provisioner::Cookbook>, which C<bin/new_config> and
C<bin/new_guest> use, calls this version directly as a function on each recipe,
not as a method.  Then it calls the method of the recipe, and merges the two
lists.  So an override returns what its own recipe requires, and the base class
still adds its part when the override does not call
C<SUPER::required_recipes>.  A call to C<SUPER> adds nothing, because the same
pairs then come back twice.  See
L<Provisioner::Cookbook/Two sources, on purpose>.

The base class requires C<ufw> when C<rate_limits> or C<listens> names a port,
C<fail2ban> when C<jails> returns jails, and C<data> when C<restores> returns
something.  It requires L<Provisioner::Recipe::mailsender> for every recipe,
because every guest sends mail of its own.

The base class requires L<Provisioner::Recipe::registrar> and
L<Provisioner::Recipe::letsencrypt> for a recipe that serves a name, and hands
each the names in its C<hostnames> option.  See C<served_names> below.

=over 4

=item opts - HASH - the configuration of the recipe for the domain, with C<domain>
and C<modules>.  C<modules> is the list of recipes that the walk of
C<resolve_dependencies> in L<Provisioner::Cookbook> reached so far.  It starts
with the recipes named for the domain, and a dependency joins it when the walk
reaches it.

=back

Returns a list of pairs, from the name of each recipe that this one needs
to a CodeRef that returns the options for it.

    my %required = $recipe->required_recipes( %config, domain => 'web.test.test' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;

    my @required;

    # A recipe that names limits listens, and something must apply them.
    # Declaring the dependency here means that ufw does not have to know every
    # recipe that listens.  Each address it binds on each port is claimed under
    # its name, and ufw's schema allows one name to an address.
    my %limits    = $self->rate_limits(%opts);
    my %listeners = $self->claims(%opts);
    push( @required, ufw => sub { return ( rate_limits => \%limits, listeners => \%listeners ) } ) if %listeners;

    # Likewise for the jails of fail2ban.
    my %jails = $self->jails(%opts);
    push( @required, fail2ban => sub { return ( jails => \%jails ) } ) if %jails;

    # Likewise for state: a recipe that says where its salvage goes back
    # depends on data, which walks what every dependent gave it.
    # Provisioner::Cookbook always passes the domain, which letsencrypt and pdns
    # interpolate into the paths they restore.
    my %restores = $self->restores(%opts);
    push( @required, data => sub { return ( restores => \%restores ) } ) if %restores;

    # Every guest sends mail of its own, such as the output of cron.  On a guest
    # with a mail server, mailsender installs nothing.
    push( @required, mailsender => sub { return () } );

    # Likewise for a name: the registrar publishes a record of each name that
    # a recipe serves, and letsencrypt puts it on the certificate.
    my @hostnames = $self->served_names(%opts);
    push(
        @required,
        map {
            $_ => sub { return ( hostnames => [@hostnames] ) }
        } qw{registrar letsencrypt}
    ) if @hostnames;

    return @required;
}

=head3 $recipe->reconcile($merged, $incoming)

Settles what two dependents disagree about.  Returns C<$merged>, changed in
place.

Several recipes can depend on one recipe.  It is configured once, from what each
of them asked for.  If two of them ask for different values in the same field,
the merge silently picks one, by an order that nobody chose.  This method walks
the two structures and gives each such collision to C<resolve_conflict>.  It
writes back what that method decides.

It looks only at fields that hold plain scalars in both structures.  It follows
nested hashes and leaves arrays to the merge.  Call it with the merged result
and the contribution that just arrived.  One call per contribution gives the
same answer as a look at all of them at once.

=over 4

=item merged - HashRef - the configuration merged so far

=item incoming - HashRef - the contribution that just arrived

=back

Returns HashRef, C<$merged>, or C<$merged> as it came when either argument
is not a hash reference.

    my $merged = $recipe->reconcile( $merged, { port => 8080 } );

=cut

sub reconcile {
    my ( $self, $merged, $incoming ) = @_;
    return $merged unless ref $merged eq 'HASH' && ref $incoming eq 'HASH';

    # Each pair of hashes at one path, the nested ones added as they are found.
    my @todo = ( [ $merged, $incoming, [] ] );
    for ( my $i = 0; $i < scalar(@todo); $i++ ) {
        my ( $into, $from, $path ) = @{ $todo[$i] };

        foreach my $field ( sort keys %$from ) {
            my $theirs = $from->{$field};
            my $mine   = $into->{$field};

            if ( ref $theirs eq 'HASH' && ref $mine eq 'HASH' ) {
                push( @todo, [ $mine, $theirs, [ @$path, $field ] ] );
                next;
            }

            # The merge already kept one of the two, so a field that only one of
            # them named needs nothing done to it.
            next if !defined $theirs || !defined $mine;
            next if ref $theirs      || ref $mine;
            next if $theirs eq $mine;

            $into->{$field} = $self->resolve_conflict( [ @$path, $field ], $mine, $theirs );
        }
    }

    return $merged;
}

=head3 $recipe->resolve_conflict($path, $mine, $theirs)

Returns the value to use when two dependents ask this recipe for different
values.

C<$path> is the field they disagree about, as an arrayref of keys from the top
of the configuration of the recipe.

Dies by default, and names the field and both values.  This class cannot know
which configuration somebody meant.  If it silently takes one, the guest gets a
configuration that nobody wrote.  Override it only where the recipe does know.
C<Provisioner::Recipe::ufw> is the example: two recipes that listen on one port
both get the higher of their limits.  An override must say why it is safe.

=over 4

=item path - ArrayRef[Str] - the keys from the top of the configuration to the field

=item mine - Str - the value merged so far

=item theirs - Str - the value that the other dependent asks for

=back

Returns Str, the value to use, from an override.

Dies by default, with the field, both values and the recipe.

    my $value = $recipe->resolve_conflict( [ 'rate_limits', '22' ], 6, 10 );

=cut

sub resolve_conflict {
    my ( $self, $path, $mine, $theirs ) = @_;

    # The distro namespace comes off too.  This names the key that an operator
    # must set, and the configuration only ever says 'ufw', never 'Ubuntu::ufw'.
    my $recipe = Scalar::Util::blessed($self) || $self;
    $recipe =~ s/\AProvisioner::Recipe::(?:\w+::)?//;
    my $field = join( '.', @$path );

    die <<"CONFLICT";
Two recipes want different things from $recipe: $field is '$mine' to one of them and '$theirs' to another.
Nothing here can tell which you meant, so set $field explicitly under $recipe for this domain.
CONFLICT
}

=head3 $recipe->rate_limits(%opts)

The ports that this recipe listens on.  For each port, the number of new
connections per second from one source that it accepts before it drops more.

A key is a port, optionally followed by a slash and a protocol, such as
C<1194/udp>.  That is how a ufw application profile writes it.  A bare port
means tcp.  A service that uses both protocols names both, because each rule
covers one protocol.  A bare port alone leaves the C<udp> half of such a
service unlimited while it looks limited.

Empty by default.  Most recipes listen on nothing, or reach the network through
something that does.  C<nginx> covers an application behind C<nginxproxy>, not
the application itself.  A recipe that overrides this gets C<ufw> in its
C<required_recipes>.  Its limits merge into the configuration of C<ufw>, which
turns them into firewall rules.

The numbers are a threshold for abuse, not a capacity plan.  Set them well above
what a busy legitimate source does, because a lower limit throttles real users.
This method runs before validation, so read C<%opts> with the same defaults
that the schema declares.

If two recipes name a limit for the same port, the higher one applies.  See
C<resolve_conflict> in L<Provisioner::Recipe::ufw>.  The port and the protocol
together are the key.  C<53> and C<53/udp> are two limits, and neither merges
into the other.  A key has no address, because a limit applies to the port on
every address.  The recipe claims the port on every address, unless C<listens>
names the port with an address.  See C<listens>.

=over 4

=item opts - HASH - the configuration of the recipe for the domain, before validation

=back

Returns a list of pairs, from each port, as Str, to Int, the connections per
second.

    my %limits = $recipe->rate_limits(%config);    # ( 22 => 6, '1194/udp' => 10 )

=cut

sub rate_limits {
    return ();
}

=head3 $recipe->listens(%opts)

The sockets that the services of this recipe bind.  Each claim is a port with
an optional address before it, and an optional protocol after it:

    3000                  every address, TCP
    127.0.0.1:3000        one IPv4 address
    [::1]:8008            one IPv6 address, in brackets
    [::1]:323/udp         UDP

A claim with no address is on every address.  So is a claim on C<0.0.0.0> or
C<[::]>.  A range is each of its ports.

Empty by default.  The claims that this returns and the keys of C<rate_limits>
are together the claims of the recipe.  A port that C<rate_limits> names is on
every address, unless this method names that port with an address.  So a
service with a rate limit on one address, such as redis on C<bind>, names its
address here.

C<required_recipes> hands the claims to C<ufw> as C<listeners>, keyed on the
port, then the address, then the name of the recipe.  ufw refuses a
configuration in which two recipes claim one address on one port, or in which
one recipe claims every address on a port and another recipe claims any
address on it.  A claim with no rate limit therefore still reaches ufw, and
pulls it in.

This refuses what the kernel refuses, and in one case more.  C<[::]> covers
IPv4 as well unless the socket sets C<IPV6_V6ONLY>, and a claim cannot say
which.  So every address is one claim, C<::>, which collides with any address
of either family.  That includes C<0.0.0.0> beside C<::1>, which the kernel
allows.  Loopback is two addresses, C<127.0.0.1> and C<::1>, and a service that
binds both claims both.

A service that another recipe runs is that recipe's to claim.  An application
behind C<nginxproxy> binds nothing of its own on 80 or 443, which C<nginx>
claims.  This method runs before validation, so read C<%opts> with the same
defaults that the schema declares.

=over 4

=item opts - HASH - the configuration of the recipe for the domain, before validation

=back

Returns a list of Str, the claims.

    my @claims = $recipe->listens(%config);    # ( '127.0.0.1:3000', 8448 )

=cut

sub listens {
    return ();
}

=head3 $recipe->claims(%opts)

The claims of C<listens> and the keys of C<rate_limits>, in the form of ufw's
C<listeners>: port, address, and the name of this recipe.  Every address is
C<::>.  If this recipe claims every address on a port, that is its only claim
on the port.

Dies on a claim that is not a port, an address and a port, or either of them
with a protocol, and on an address that is not an IP address.

=over 4

=item opts - HASH - as for C<listens>

=back

Returns a list of pairs, from each port to a HashRef from each address to
C<< { $recipe_name => 1 } >>.

    my %listeners = $recipe->claims(%config);

=cut

sub claims {
    my ( $self, %opts ) = @_;

    my $name   = $self->recipe_name();
    my %limits = $self->rate_limits(%opts);

    my %on;
    foreach my $claim ( $self->listens(%opts) ) {
        my ( $address, $port, $udp ) = $claim =~ m{\A (?: ( [\d.]+ | \[ [^\]]+ \] ) : )? (\d+) (?: /tcp | (/udp) )? \z}
          or die "The $name recipe claims '$claim' in listens, which is not a port, an address and a port, or either of them with /tcp or /udp.\n";

        # The address in the form that inet_ntop writes, so that one address
        # is one key however a recipe spelled it.
        if ( defined $address ) {
            my $family = ( $address =~ s{\A\[(.*)\]\z}{$1} ) ? Socket::AF_INET6() : Socket::AF_INET();
            my $packed = Socket::inet_pton( $family, $address ) // die "The $name recipe claims a port on '$address', which is not an IP address.\n";
            $address = Socket::inet_ntop( $family, $packed );
        }
        $on{ $port . ( $udp // q{} ) }{ $address // q{::} } = 1;
    }
    $on{s{/tcp\z}{}r} //= { q{::} => 1 } foreach keys %limits;

    my %listeners;
    foreach my $port ( keys %on ) {
        my @addresses = keys %{ $on{$port} };
        @addresses = (q{::}) if any { $_ eq q{::} || $_ eq '0.0.0.0' } @addresses;
        $listeners{$port}{$_} = { $name => 1 } foreach @addresses;
    }

    return %listeners;
}

=head3 $recipe->jails(%opts)

The fail2ban jails that the services of this recipe need, keyed by the name of
the jail.  Each value is a hash of jail options, which the C<fail2ban> recipe
writes into a jail file as C<key = value> lines, under C<enabled = true>.

Empty by default.  A recipe that overrides this gets C<fail2ban> in its
C<required_recipes>, and its jails merge into the configuration of
C<fail2ban>, as C<rate_limits> merge into C<ufw>.  Every jail bans through
ufw, so a ban and a rate limit are in one firewall.

A jail that fail2ban ships, such as C<postfix> or C<nginx-http-auth>, needs no
options: its name enables it, with the filter and the log that fail2ban gives
it.  A jail of our own names a C<logpath> and a C<failregex>, and C<filter> set
to the empty string, so that fail2ban looks for no filter file.

Three things about the options:

=over 4

=item * fail2ban reads C<%> as interpolation, so a literal one is C<%%>.

=item * On Ubuntu, a jail reads the journal unless it says otherwise.  A jail
that reads a log file needs C<backend> set to C<auto>.

=item * The journal that such a jail reads is the system journal.  C<journald>
files what a process with a user ID of 1000 or more writes into the journal of that
user, so a jail for a service that runs as the service user needs C<backend>
set to C<systemd[journalflags=1]>, which reads every journal.

=back

A jail name is shared by every domain on the guest.  Name a jail of your own
after the domain, so that two domains with the same recipe do not collide.

=over 4

=item opts - HASH - the configuration of the recipe for the domain

=back

Returns a list of pairs, from the name of each jail to a HashRef of its options.

    my %jails = $recipe->jails( %config, domain => 'web.test.test' );

=cut

sub jails {
    return ();
}

=head3 $recipe->oom_protect()

The systemd units of this recipe that the OOM killers pass over, by name with
the type, such as C<mariadb.service>.  Empty by default.  It takes no
configuration, because L<Provisioner::Recipe::zswap> calls it on the class.

Name a unit here when a kill by the kernel OOM killer can do damage that a
restart does not repair, such as to the files of a database.

L<Provisioner::Recipe::zswap> reads this from each recipe on its guest.  It
adds the units to its C<protect> list, see L<Provisioner::Recipe::zswap/What is
protected>.  A guest without that recipe protects nothing, so a recipe that
names a unit here does not bring zswap onto the guest.

Takes no arguments.

Returns a list of Str, the names of the units.

    my @units = Provisioner::Recipe::mariadb->oom_protect;

=cut

sub oom_protect {
    return ();
}

=head3 $recipe->oomd_omit()

The systemd units of this recipe that systemd-oomd skips, with no change to
their kernel OOM score.  Empty by default, and it takes no configuration, as
C<oom_protect> does.

Name a unit here, and not in C<oom_protect>, when its children inherit its
score and must not, such as the sessions of sshd.
L<Provisioner::Recipe::zswap/What is protected> has the measurement.

Takes no arguments.

Returns a list of Str, the names of the units.

    my @units = Provisioner::Recipe::sshd->oomd_omit;

=cut

sub oomd_omit {
    return ();
}

=head3 forget_undefs($opts, $schema)

Deletes each field of C<$opts> that is present but undef, where C<$schema>
declares a default for it, so that the default applies.  It also walks
nested hashes.  Returns C<$opts>, changed in place.

The validator fills in a default only when a key is absent.  That is the right
rule for JSON and the wrong one for YAML.  A recipe configuration says

    ntp:
        makestep:

and means "use the default", not "empty".  But it arrives as an explicit undef,
which counts as present.  chronyd does not start with a C<makestep> that has no
arguments, so the difference matters.

A field that declares no default stays undef.  There, a recipe can care about
the difference between unset and absent.

A function, not a method.

=over 4

=item opts - HashRef - the configuration, changed in place

=item schema - HashRef - the schema that describes it

=back

Returns HashRef, C<$opts>.

    Provisioner::Recipe::forget_undefs( \%opts, { $recipe->schema } );

=cut

sub forget_undefs {
    my ( $opts, $schema ) = @_;

    # Each object in the options with the schema that describes it.
    my @todo = ( [ $opts, $schema ] );
    for ( my $i = 0; $i < scalar(@todo); $i++ ) {
        my ( $here, $spec ) = @{ $todo[$i] };
        next unless ref $here eq 'HASH' && ref $spec eq 'HASH';

        my $props = $spec->{properties};
        next unless ref $props eq 'HASH';

        foreach my $key ( keys %$props ) {
            my $prop = $props->{$key};
            next unless ref $prop eq 'HASH';

            delete $here->{$key}
              if exists $here->{$key} && !defined $here->{$key} && exists $prop->{default};

            push( @todo, [ $here->{$key}, $prop ] ) if ref $here->{$key} eq 'HASH';
        }
    }

    return $opts;
}

=head3 $recipe->enrich(%opts)

Sets more options, based on the options already given.  C<validate> calls it
after the schema passes, and returns what it returns.  Put here what a schema
cannot express.

=over 4

=item opts - HASH - the configuration, validated, with its defaults

=back

Returns a list of pairs, the configuration with what this adds.  This class
returns C<%opts> as it came.

    my %vars = $recipe->enrich(%opts);

    # in a recipe
    sub enrich ( $self, %opts ) {
        $opts{url} //= "https://$opts{domain}/";
        return %opts;
    }

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    return %opts;
}

=head3 $recipe->fetch_sources(%opts)

Directories on I<this machine> that the guest rsyncs from, each by the name of
the rsync module that serves it.  C<bin/new_config> serves each one to the guest
as that module, and nothing else of this machine.  The fragment fetches it as
C<transfer_user@transfer_ip::NAME.DOMAIN/>.  So a name must be unique among the
recipes of a domain, and C<data> and C<payload> are taken.  See
C<write_rsyncd_conf> in F<bin/new_config>.  C<bin/preflight> calls this
to make sure that the directories exist before a run starts.

A recipe that ships files of the operator, such as the C<skel> of
C<adminconfig> or the C<cert_dir> of C<openvpnclient>, names a path that nothing
here creates or validates.  The fragment rsyncs it.  If the path is absent, the
target of that recipe fails twenty minutes into a build.  The rsync error does
not say which recipe asked, or for which domain.

This method gets the raw options of the recipe, not the validated ones, before
the build starts.  The configuration can be incomplete.  Return nothing for an
absent field, and do not assume that it exists.

Do not confuse these with C<datadirs>, which this tool creates for the recipe.
Somebody else makes these directories, and the tool only reads them.

=over 4

=item opts - HASH - the raw configuration of the recipe for the domain

=back

Returns a list of pairs, from the name of each rsync module to Str, a directory
on this machine.

    my %paths = $recipe->fetch_sources(%config);

=cut

sub fetch_sources {
    return ();
}

=head3 $recipe->remote_skip()

rsync exclude patterns for paths under C<remote_files> that must not come down.

C<remote_files> salvages directories, not files.  A directory full of state
worth keeping can still hold something that must stay behind.  The example is a
key that makes a stolen database useless.  On the next guest, that key outlives
the machine it was made for.  In a backup beside the database it protects, it
protects nothing.

A matching file stays where it is.  The old guest keeps it, and the rebuilt
guest makes a new one.  That is the intent, and whatever generated the file
must cope with it.

Two rules decide what a pattern means.  A pattern with no slash matches that
basename at any depth.  A pattern with a slash is anchored at the top of the
transfer, not at the root of the filesystem.  Also, the list applies to every
path in the C<remote_files> of the recipe, and a pattern is relative to the
transfer that runs.  So C<secrets.key> keeps that name out of both salvages of
tCMS, not only out of the configuration directory.

To leave a file behind by mistake is the safe error here.  That is why the last
rule needs no workaround.

Takes no arguments.

Returns a list of Str, the patterns.

    my @patterns = $recipe->remote_skip;    # ( 'secrets.key' )

=cut

sub remote_skip {
    return ();
}

=head3 $recipe->remote_mountpoints(%opts)

The mount points on the guest whose files live somewhere other than the guest,
such as a directory of the hypervisor or a bucket.  C<%opts> is as for
C<render_file>.  Nothing here.

The salvage before a rebuild fetches nothing from these, because a rebuild of
the guest does not touch them.  Back them up where they live, with a
C<backup> host.  See C<salvage_around_mounts> in F<bin/new_config>, and
L<Provisioner::Recipe::mounts>, which names them.

=over 4

=item opts - HASH - the configuration, as for C<render_file>

=back

Returns a list of Str, the mount points.

    my @mountpoints = $recipe->remote_mountpoints(%config);

=cut

sub remote_mountpoints {
    return ();
}

=head3 $recipe->guest_secrets($install_dir, $domain, %opts)

Files that the guest must have but that must not travel in the payload.
Returns a map from the path on the guest to how the file gets there:

    "/etc/matrix-synapse/homeserver.signing.key" => {
        ref      => "secret:matrix/$domain-signing-key/password",
        generate => sub { ... },    # returns a new key
        owner    => 'matrix-synapse:matrix-synapse',
        mode     => '0600',
    }

The value lives in the secret store.  C<generate> makes it once, and every
later provision reads it from the store.  C<bin/new_config> writes the
references beside the domain, never the values.  C<bin/provision> resolves them
and puts each file on the guest before the makefile runs.

That is why this is not C<remote_files>.  A secret salvaged off a guest lands
in the domain directory.  From there, it goes into the payload of every rebuild
and into every backup of the domain.  These secrets never do.  Name the file in
C<remote_skip> as well, and the guest is the only place it exists.

A recipe that uses this must not generate the file itself when it is missing.
The file is missing because the store was not reachable.  A new file is a new
identity, and the store exists to prevent that.

C<ref> must name a field that the store keeps: C<password> or C<username>.  The
store keeps a multi-line value and returns it exactly.  So a private key is a
password as far as the store is concerned.

A secret that another guest issues is not one of these.  See C<grants>.

C<%opts> is the configuration of the recipe.  C<bin/new_config> lays it over
the C<_global> of the domain, so an owner can come from a global such as
C<user>.  L<Provisioner::Cookbook> passes the configuration of the recipe
alone, and reads only the references.  If the recipe returns nothing for a
domain, no secret is placed or generated for it.  Most recipes have an
unconditional secret and can ignore C<%opts>.

A recipe with a global half can return a secret of the machine for the domain
of the machine only.  The build of a tenant runs the global half too, so it
places what this returned for its host as well as its own.

C<owner> is the final owner of the file, not the owner it lands with.
Placement happens before the makefile runs, so the account usually belongs to
a package that is not installed yet.  C<mode> keeps the secret private until
the recipe changes the owner, which the recipe must do.  C<bin/provision> prints
a note, not a warning, when the account does not exist yet.  A recipe that never
gives the file away is found after the build, by the guest test
F<t/guest_secrets.t>.  C<bin/new_config> writes it from the entries of every
recipe of the guest, so a recipe adds no test of its own.  It expects C<owner>
and C<mode> as declared, C<root:root> and C<0600> when the entry has none.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=item opts - HASH - the configuration of the recipe

=back

Returns a list of pairs, from each path on the guest to a HashRef as above.

    my %files = $recipe->guest_secrets( '/opt/domains', 'web.test.test', %config );

=cut

sub guest_secrets {
    return ();
}

=head3 $recipe->grants($domain, %opts)

A grant is something that a guest of one recipe issues to another domain, such
as a token, a certificate or a registration, and takes back when that domain
goes away.  The recipe of the domain that holds it declares it here.
The recipe of the guest that issues it says how in C<issue_grant> and
C<revoke_grant>.  From those, this class derives what C<bin/new_config> asks the
other guest for and what C<bin/destroy> takes back, so the two cannot disagree.

This returns what other guests grant C<$domain> because this recipe is on it.  Each grant is
a hash:

    {
        recipe => 'openvpn',              # the recipe that issues it
        guest  => 'vpn.example.test',     # the guest that runs that recipe
        client => 'web.example.test',     # the domain that holds it
    }

The recipe that issues it can ask for more keys, and says which.  C<%opts> is
the configuration of this recipe on C<$domain>.  It is the validated one when
C<bin/new_config> asks, and the one that the file holds when C<bin/destroy>
asks, so a grant must follow from what the operator wrote.  This must have no
side effects, because C<bin/destroy> calls it.  Nothing here, because most
recipes hold nothing.

=over 4

=item domain - Str - the domain that holds the grants

=item opts - HASH - the configuration of this recipe on C<$domain>

=back

Returns a list of HashRef, one grant each.

    my @grants = $recipe->grants( 'web.test.test', %config );

=cut

sub grants {
    return ();
}

=head3 $recipe->joins_network_of(%opts)

The guests whose network this recipe brings the guest onto, such as the VPN
server of a VPN client.  The guest reaches every guest on the network of each
of them, wherever it is placed, so those guests do not limit where it goes.
C<%opts> is the configuration of this recipe on the domain, as the file holds
it.  Nothing here.

=over 4

=item opts - HASH - the configuration of this recipe on the domain

=back

Returns a list of Str, the domains of the guests.

    my @domains = $recipe->joins_network_of(%config);

=cut

sub joins_network_of {
    return ();
}

=head3 $recipe->grant_terms($grant, %opts)

What the issue of C<$grant> needs that the grant does not say, such as an
address or a list of names, for C<issue_grant>.  C<%opts> is as for C<grants>.
Only C<granted_secrets> calls this, so this is where a side effect goes, such
as an address that the pool assigns.  Nothing here.

=over 4

=item grant - HashRef - one grant, as C<grants> returns it

=item opts - HASH - as for C<grants>

=back

Returns a list of pairs, the terms.

    my %terms = $recipe->grant_terms( $grant, %config );

=cut

sub grant_terms {
    return ();
}

=head3 $recipe->issue_grant($grant, %terms)

For the recipe that a grant names: the files that its guest issues for
C<$grant>, with C<issue> in place of C<ref> and C<generate>, as
C<guest_secrets> describes the rest of each entry.  C<issue> is
C<< { guest => $domain, command => $shell } >>.  C<bin/provision> runs the
command as root on that guest, and places what it prints on the guest of the
client.  With C<< file => $path >> in C<issue>, the command writes the secret
to that file on that guest, and prints nothing that matters.  C<bin/provision> reads
the file, and removes it.  Then the command prints no secret when an operator
runs it by hand.  The store never holds it, and the guest must be up first.  This
returns nothing when C<%terms> leave nothing to issue.  Nothing here, because
most recipes issue nothing.

=over 4

=item grant - HashRef - one grant, as C<grants> returns it

=item terms - HASH - what C<grant_terms> of the recipe that holds it returned

=back

Returns a list of pairs, from each path on the guest of the client to a HashRef.

    my %files = Provisioner::Cookbook->load('openvpn')->issue_grant( $grant, %terms );

=cut

sub issue_grant {
    return ();
}

=head3 $recipe->revoke_grant($grant)

For the recipe that a grant names: how C<bin/destroy> takes C<$grant> back from
its guest.

    (
        command => '/usr/local/sbin/openvpn-revoke-client web.example.test',
        doing   => 'revoke the VPN certificate of web.example.test',
        done    => 'Revoked the VPN certificate of web.example.test',
        stays   => 'the certificate and the address of web.example.test stay on it.  Run ...',
    )

C<bin/destroy> runs C<command> as root on the guest of the grant.  It prints
C<done> and the guest when the command succeeds, and C<doing> on a dry run.
When the guest is not up, it warns that C<stays>, so C<stays> says what is left
and how to take it back by hand.  Nothing here.

=over 4

=item grant - HashRef - one grant, as C<grants> returns it

=back

Returns a list of pairs, with C<command>, C<doing>, C<done> and C<stays>, all
Str.

    my %revocation = Provisioner::Cookbook->load('openvpn')->revoke_grant($grant);

=cut

sub revoke_grant {
    return ();
}

=head3 $recipe->granted_secrets($domain, %opts)

The files that other guests issue for the C<grants> of this recipe on
C<$domain>, from the C<issue_grant> of each recipe that issues one.
C<bin/new_config> places them beside what C<guest_secrets> places.

=over 4

=item domain - Str - the domain that holds the grants

=item opts - HASH - the configuration of this recipe on C<$domain>

=back

Returns a list of pairs, from each path on the guest to a HashRef, as
C<issue_grant> returns them.

    my %files = $recipe->granted_secrets( 'web.test.test', %config );

=cut

sub granted_secrets {
    my ( $self, $domain, %opts ) = @_;

    # A lexical, because grant_terms can reach code that writes $_.
    return map {
        local ($_) = $_;
        my $grant = $_;
        Provisioner::Cookbook->load( $grant->{recipe} )->issue_grant( $grant, $self->grant_terms( $grant, %opts ) )
    } $self->grants( $domain, %opts );
}

=head3 $recipe->revocations($domain)

What C<bin/destroy> takes back from other guests when C<$domain> goes away: the
C<revoke_grant> of each of the C<grants> of this recipe, as the configuration
of C<$domain> declares them, with the C<guest> of the grant added.  This is
asked of every recipe, and one that holds nothing returns nothing.

=over 4

=item domain - Str - the domain that goes away

=back

Returns a list of HashRef, the C<revoke_grant> of each grant with its C<guest>.

    my @revocations = $recipe->revocations('web.test.test');

=cut

sub revocations {
    my ( $self, $domain ) = @_;

    my %opts = %{ Provisioner::Cookbook->domain_config($domain)->{ $self->recipe_name } // {} };
    return map { local ($_) = $_; +{ guest => $_->{guest}, Provisioner::Cookbook->load( $_->{recipe} )->revoke_grant($_) } } $self->grants( $domain, %opts );
}

=head3 $recipe->relies_on($domain, $conf, %opts)

The other guests that the guest of C<$domain> relies on because this recipe is
on it, and how.  "Relies on" is one relation, read in two directions:

=over 4

=item * forward, C<named_guests()> of L<Provisioner::Cookbook>, for the order
in which F<bin/provision> builds the guests, and for the networks where
F<bin/new_config> can place this one;

=item * backward, C<relying_on()> of L<Provisioner::Cookbook>, so that
F<bin/new_config> asks before it gives a guest a new address that others use,
and F<bin/destroy> refuses to destroy a guest that holds the zone of another
domain.

=back

Each reliance is a hash reference:

    {
        guest   => 'logs.example.test',   # the guest relied on
        setting => 'logshipper.host',     # where the operator named it, if a setting did
        why     => 'names logs.example.test in logshipper.host',
        weak    => 1,                     # this guest builds and runs without it
        uses    => [qw{address service}], # what this guest takes from it
    }

C<guest> is required, and so is C<setting> or C<why>.  C<why> is a phrase
that follows the name of the domain, as in C<web.example.test names
logs.example.test in logshipper.host>.  With a C<setting>, C<why> can be left
out, and so can C<weak> and C<uses>: then the schema of the field that holds
the setting says them, through C<x-weak> and C<x-uses>, see C<args>.  Without a
C<setting>, the reliance needs C<why>, C<weak> and C<uses>.  A reliance on a
guest that the configuration does not have, or on C<$domain>, counts for
nothing.

C<uses> is a list of these words, and C<reliances> refuses any other:

=over 4

=item C<service> - this guest talks to a service of the other one, when it
builds or when it runs.  So the other one is built first, see C<weak>, and this
guest has to reach it.

=item C<address> - this guest writes the address of the other one into its own
configuration, and keeps it until it is built again.  So a new address of the
other one asks first.  A reliance that uses the address alone orders no build,
because the address is known before the guest is built.

=item C<zone> - the other guest holds the DNS zone of this domain, and the zone
above delegates it there.  So the other one is built first, and it is not
destroyed while it holds the zone.  A domain on the guest of another does not
take this reliance from that guest, because the zone is the zone of one domain.

=back

C<%opts> is the configuration of this recipe on C<$domain>, as the file holds
it.  C<$conf> is the whole configuration, as C<configuration()> of
L<Provisioner::Cookbook> returns it.  As for C<grants>, the reliances must
follow from what the operator wrote, and this must have no side effects,
because C<bin/destroy> calls it.

By default it is C<guests_named_in()> of L<Provisioner::Cookbook>: each setting
of this recipe whose value names a guest of the installation.  So most recipes
need no code here, and say in C<args> what the setting is.  Override it to add
what no setting says, such as a guest whose address a template reads from
C<ipmap>, and return what this returns as well.

=over 4

=item domain - Str - the domain

=item conf - HashRef - the configuration of the installation

=item opts - HASH - the configuration of this recipe on C<$domain>

=back

Returns a list of HashRef, the reliances.

    my @reliances = $recipe->relies_on( 'web.test.test', $conf, host => 'logs.test.test' );

=cut

# What a reliance can use.  See relies_on.
our @USES = qw{address service zone};

sub relies_on ( $self, $domain, $conf, %opts ) {
    return Provisioner::Cookbook->guests_named_in( $self->recipe_name, \%opts, $conf, $domain );
}

=head3 $recipe->reliances($domain, $conf, %opts)

What C<relies_on> returns, each reliance held to its contract, with C<uses>
sorted and once each.  L<Provisioner::Cookbook> asks this and not
C<relies_on>, so that an override that breaks the contract stops the run and
is named, rather than putting a guest in the wrong order or leaving it out of
a question.  The arguments are as for C<relies_on>.

Dies on a reliance that is not a hash reference, that has a key that a reliance
does not have, that names no guest, that says neither its C<setting> nor
C<why>, that has no C<setting> and leaves out C<weak> or C<uses>, whose
C<weak> is not 0 or 1, or whose C<uses> is not a list of the words of
C<relies_on>.

Returns a list of HashRef, the reliances.

    my @reliances = $recipe->reliances( 'web.test.test', $conf, %config );

=cut

# The keys that a reliance can have.  See relies_on.
my %RELIANCE_KEYS = map { $_ => 1 } qw{guest setting why weak uses};

sub reliances ( $self, $domain, $conf, %opts ) {
    my %known = map { $_ => 1 } @USES;

    my @reliances;
    foreach my $reliance ( $self->relies_on( $domain, $conf, %opts ) ) {
        my $said   = ref $reliance eq 'HASH' ? join( ', ', map { "$_ => " . ( $reliance->{$_} // 'undef' ) } sort keys %$reliance ) : $reliance // 'undef';
        my $refuse = sub ($what) {
            die 'relies_on of ' . $self->recipe_name . " for $domain returned a reliance that $what: $said\n";
        };
        $refuse->('is not a hash reference') if ref $reliance ne 'HASH';

        my @unknown = sort grep { !$RELIANCE_KEYS{$_} } keys %$reliance;
        $refuse->( 'has keys that a reliance does not have: ' . join( ', ', @unknown ) ) if @unknown;
        $refuse->('names no guest')                                                      if !defined $reliance->{guest} || ref $reliance->{guest} || $reliance->{guest} eq q{};
        $refuse->('says neither its setting nor why')                                    if !defined $reliance->{setting} && !defined $reliance->{why};
        $refuse->('has no setting, and so needs weak and uses')                          if !defined $reliance->{setting} && ( !defined $reliance->{weak} || !defined $reliance->{uses} );
        $refuse->('has a weak that is neither 0 nor 1')                                  if defined $reliance->{weak}     && $reliance->{weak} !~ m/\A[01]\z/;
        $refuse->('has uses that is not a list of what it uses')                         if defined $reliance->{uses}     && ( ref $reliance->{uses} ne 'ARRAY' || !@{ $reliance->{uses} } );
        $refuse->( 'uses what no reliance can use, not one of ' . join( ', ', @USES ) )  if defined $reliance->{uses}     && any { !defined || !$known{$_} } @{ $reliance->{uses} };

        push( @reliances, { %$reliance, ( defined $reliance->{uses} ? ( uses => [ sort( uniq( @{ $reliance->{uses} } ) ) ] ) : () ) } );
    }
    return @reliances;
}

=head3 $recipe->outside_steps($domain, %opts)

What this recipe needs done on a machine that is not the guest of C<$domain>,
such as an account on a hypervisor, or a key in an F<authorized_keys> there.
F<bin/provision> does each step, and F<bin/destroy> undoes it, through
L<Trog::Steps>.  A makefile cannot do this, because it runs on the guest.

A grant is the special case of this where another I<guest> issues something,
and its product is a file on the guest of C<$domain>.  Use C<grants> for that,
because it puts the file in place before the makefile runs.  Use this when the
product is a change to the other machine, and the guest gets nothing.

Each step is a hash:

    {
        id      => 'trogrunner:key:hv1',        # optional
        machine => { hypervisor => 'hv1' },     # see Trog::Steps
        when    => 'secrets',                   # or 'built'
        apply   => sub ( $machine, %context ) { return @actions },
        revert  => sub ( $machine, %context ) { return @actions },   # optional
    }

Either code reference can be left out.  A step with only a C<revert> takes
back what a provision made under an earlier configuration, such as a key that
a hypervisor still trusts after the configuration took the access away.

C<when> is the moment in F<bin/provision>.  C<secrets> is after the secrets of
the guest are on it and before its makefile starts, so the makefile can use
what the step made.  C<built> is after the makefile succeeded.  Two steps with
one C<id> run once, so that two recipes that ask for the same change get it
once.

An action is C<< { what => $sentence, done => sub {...}, do => sub {...} } >>.
C<done> asks the machine whether the change is there, and C<do> makes it.  So a
second provision changes nothing, and a dry run can say what would change.
C<what> starts with a verb, because the runner prints it after "now", "would"
or "ok".  C<do> dies when the change failed and the guest needs it.  When the
guest works without it, C<do> warns and returns instead.

C<%context> has C<domain>, C<domain_dir> (the directory of the domain on this
machine), C<dryrun>, C<secrets> and C<address>.  C<secrets> maps each C<ref> of
C<guest_secrets> to its value, from the one time that F<bin/provision> opens
the store.  It is empty on a dry run and in a C<revert>, because neither opens
the store.  So C<revert> must find what it needs elsewhere, such as in a public
file that C<apply> left in C<domain_dir>.  C<address> is the address of the
guest, and only C<built> has it.

C<%opts> is the configuration of this recipe as the file holds it, as for
C<grants>, and this must have no side effects, because F<bin/destroy> calls it.
Do the work in the code references.

Nothing here, because most recipes need nothing outside their guest.  The
reverse DNS of a guest that C<sends_mail> is not a step of this method, so an
override cannot lose it.  C<of> in L<Trog::Steps> adds that step for each
recipe that sends mail.

=over 4

=item domain - Str - the domain

=item opts - HASH - the configuration of this recipe as the file holds it

=back

Returns a list of HashRef, one step each.

    my @steps = $recipe->outside_steps( 'web.test.test', %config );

=cut

sub outside_steps {
    return ();
}

=head3 $recipe->hvconf()

Returns the path of the fleet definition that this guest was placed from, as
given to the constructor, or the F<hypervisors.conf> of the configuration
directory.  C<bin/new_config> gives every builder the file of its
C<--hvconf>, so a recipe that reads the fleet reads the file that placement
read.

Takes no arguments.

Returns Str, the path.

    my $fleet = Trog::Hypervisors->load( $recipe->hvconf );

=cut

sub hvconf {
    my ($self) = @_;

    return $self->{hvconf} // Trog::Hypervisors::Config->default_path;
}

=head3 $recipe->hv()

Returns the hypervisor that this guest is built for, as given to the
constructor.  Dies if the constructor got none.

A recipe does not call C<Trog::HV-E<gt>new()> itself.  That puts the recipe
layer before the machine layer in the load order, and an ordinary recipe then
loads L<Sys::Virt>.  Nothing here loads L<Trog::HV>.  It only uses its
interface.

C<bin/new_config> gives one to every builder it makes.  C<bin/provision> and
C<Trog::HV::Libvirt::provision_guest> give one to the builder that each makes
itself.  There is no default, because a hypervisor chosen here is a second
answer to a question that placement settled.

Takes no arguments.

Returns the Trog::HV object, the hypervisor.

    my $hv = $recipe->hv;

=cut

sub hv {
    my ($self) = @_;

    return $self->{hv} // die ref($self) . " was built without a hypervisor: whoever builds it has to hand one over\n";
}

=head3 $recipe->datadirs()

Directories under the C<install_dir> of the domain that this recipe needs.

They are made before the fragment runs, with the same ownership as everything
else the domain owns.  A fragment therefore does not need to start with a run
of C<mkdir -p>.

Takes no arguments.

Returns a list of Str, the directories, relative to the directory of the domain.

    my @dirs = $recipe->datadirs;

=cut

sub datadirs {
    return ();
}

=head3 $recipe->subdomains()

The names under the domain that this recipe serves, as labels rather than whole
names: C<www>, not C<www.$domain>.

Empty by default, which is the ordinary answer: a recipe reached at the domain
itself declares nothing.

Takes no arguments.

Returns a list of Str, the labels.

    my @names = $recipe->subdomains;    # ( 'www' )

=cut

sub subdomains {
    return ();
}

=head3 $recipe->sends_mail

True when this recipe runs a mail server that delivers mail to other servers.
A receiver checks that the reverse DNS of the address of the sender gives the
name that the sender announces, so F<bin/provision> sets the reverse DNS of a
guest that runs such a recipe, with C<reverse_dns_step> in L<Trog::Steps>.
Overriding C<outside_steps> does not change that.  The name is C<helo_name_of> in
L<Provisioner::Cookbook>, and the recipe puts the same name in its
configuration of postfix.  False here, because most recipes send no mail.

Takes no arguments.

Returns Bool.

    my $rdns = $recipe->sends_mail;

=cut

sub sends_mail {
    return 0;
}

=head3 $recipe->served_names(%opts)

The C<subdomains> of this recipe, qualified with C<$opts{domain}>.

The base class requires L<Provisioner::Recipe::registrar> and
L<Provisioner::Recipe::letsencrypt> for a recipe that serves a name, and hands
each of them these names in their C<hostnames> option.  So the zone and the
certificate of a domain name what its recipes serve, whichever server holds the
zone.

=over 4

=item domain - Str - the domain

=back

Returns a list of Str, the names.

    my @names = $recipe->served_names( domain => 'web.test.test' );    # ( 'www.web.test.test' )

=cut

sub served_names {
    my ( $self, %opts ) = @_;
    return map { "$_.$opts{domain}" } $self->subdomains;
}

=head3 $recipe->addressed_names(%opts)

The names of this recipe that a record of another type names as its target,
such as an C<MX> or an C<SRV>.  RFC 2181 and RFC 2782 forbid such a target to
be a C<CNAME>, so the zone of the domain holds each of these as an C<A> record
at the address of the domain.  See C<zone_address_names> in
L<Provisioner::Recipe::registrar>.  None here.  It reads only
C<$opts{domain}>.

=over 4

=item domain - Str - the domain

=back

Returns a list of Str, the names.  This class returns nothing.

    my @names = $recipe->addressed_names( domain => 'mail.test.test' );

=cut

sub addressed_names {
    return;
}

=head3 $recipe->needs_address(%opts)

True when this recipe writes the address of the guest into a record, so that
it cannot work where the installation assigns the guest no address.  That is a
recipe with C<addressed_names>, because each of those names is an C<A> record
at the address.  F<bin/new_config> refuses such a domain on a hypervisor whose
block names no address pool, where the guest has only a lease on its NAT
network.  It reads only C<$opts{domain}>.

=over 4

=item domain - Str - the domain

=back

Returns Bool, 1 or 0.

    die "needs an address\n" if $recipe->needs_address( domain => 'mail.test.test' );

=cut

sub needs_address {
    my ( $self, %opts ) = @_;
    my @names = $self->addressed_names(%opts);
    return @names ? 1 : 0;
}

=head3 $recipe->dns_records(%opts)

The records of this recipe in the zone of the domain, other than its names.
Each is a hashref with C<type>, C<name>, the whole name, and C<content>, the
whole data of the record, as lexicon takes it.  The content of an C<MX> starts with its
priority, as in C<10 mail.DOMAIN.>.  A record that shares its name and type
with records of other owners, such as the C<TXT> of SPF at the apex, also has
C<match>, the start of the content that marks it as the record of this recipe.
An empty C<match> marks every record of that type at that name as the record
of this recipe.  Without C<match>, a record is the record of this recipe only
where its content is the same.  The publisher updates one record that the
match marks, and reports each other one as a failure of the postrun, with the
command that deletes it.  It deletes none of them.  See C<zone_records> in
L<Provisioner::Recipe::registrar>.  None here.  It reads
only C<$opts{domain}>.

=over 4

=item domain - Str - the domain

=back

Returns a list of HashRef, one record each.  This class returns nothing.

    my @records = $recipe->dns_records( domain => 'mail.test.test' );

=cut

sub dns_records {
    return;
}

=head3 $recipe->domain_aliases(%opts)

Every name that this recipe answers for besides the domain itself: the aliases
that the operator configured for the domain, in their order, then the names of
this recipe and the C<hostnames> option that other recipes handed it, sorted.  Each
name comes once.

=over 4

=item domain - Str - the domain

=item aliases - HashRef[ArrayRef[Str]] - optional: the aliases of each domain

=item hostnames - ArrayRef[Str] - optional: the names that other recipes handed this one

=back

Returns a list of Str, the names.

    my @aliases = $recipe->domain_aliases( domain => 'web.test.test', aliases => { 'web.test.test' => ['www.test.test'] } );

=cut

sub domain_aliases {
    my ( $self, %opts ) = @_;

    my $configured = $opts{aliases}{ $opts{domain} } // [];
    my @served     = sort { $a cmp $b } $self->served_names(%opts), @{ $opts{hostnames} // [] };
    return grep { $_ ne $opts{domain} } uniq( @$configured, @served );
}

=head3 $recipe->remote_prepare($install_dir, $domain, %opts)

Shell commands for the guest to run as root immediately before its
C<remote_files> are fetched.

A salvage is only as fresh as whatever wrote it.  A nightly database dump, an
hourly LDIF export, or a snapshot of something that cannot be copied while
open, is old by the time somebody rebuilds the guest.  This closes that gap.
The recipe asks for a new copy now, C<bin/new_config> runs the command, and the
fetch carries the current state of the guest.

    sub remote_prepare { return ('/usr/local/sbin/mariadb-backup.sh') }

A command that fails gives a warning, not an error.  The guest can lack the
script, because its first provision has not run yet.  Last night's dump is
better than no dump, and a die leaves no dump.  The warning must still appear,
because somebody later restores from a salvage that nobody refreshed.  See
C<refresh_salvage> in C<bin/new_config> for when a failure dies.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=item opts - HASH - optional: the configuration, as for C<remote_files>

=back

Returns a list of Str, the commands.  The default is what C<kept_prepare>
returns.

    my @commands = $recipe->remote_prepare( '/opt/domains', 'web.test.test' );

=cut

sub remote_prepare {
    my ( $self, $install_dir, $domain ) = @_;
    return $self->kept_prepare( $install_dir, $domain );
}

=head3 $recipe->restores(%opts)

Where the state that this recipe salvaged must go back.  Returns a map from the
destination on the guest to how to get it there:

    "/var/lib/deluged/config/state" => {
        from  => "$install_dir/$domain/deluged/state",
        owner => 'debian-deluged:debian-deluged',   # optional
        mode  => '0750',                            # optional
        private => 1,                               # optional
    }

Give C<private> to a salvage that holds a secret, such as a database of tokens.
The salvage passes through the domain directory, which the service user owns.
A restore removes it from there, and so does a restore that declines because
the destination has state.  Without C<private>, a declined salvage stays there
for somebody to examine.

The method gets the whole configuration, not a path and a domain.  The owner of
a destination is often another setting, such as C<admin_user> or the service
C<user>, and the recipe then has it in hand.

C<data> walks this map, so the fragment does not call C<restore_state> itself.
The map is keyed on the destination, because the destination must be unique.
Two recipes that restore different things to one path disagree, and
C<reconcile> settles that openly.

This map is not derived from C<remote_files>.  It looks like the inverse, and
it often is, but not always.  A recipe can salvage a directory whole and put
only part of it back, or put it back at another path.  A restore to the wrong
place destroys data, so each recipe states its map.

Leave it empty for a recipe whose salvage lands in the domain directory that
the service already reads.  The C<data> target already puts the salvage there.
The default is what C<kept_restores> returns, which is empty for a recipe that
keeps nothing.

A recipe cannot use this if a service owns the destination and runs before the
makefile starts.  Then the restore must happen between a stop and a start in
the target of that recipe.  C<redis>, C<plexmediaserver> and C<deluged> are
the three, and they keep their own C<restore_state> calls.

=over 4

=item opts - HASH - the configuration of the recipe for the domain, with C<domain>

=back

Returns a list of pairs, from each destination on the guest to a HashRef as above.

    my %restores = $recipe->restores( %config, domain => 'web.test.test' );

=cut

sub restores {
    my ( $self, %opts ) = @_;
    return $self->kept_restores(%opts);
}

=head3 $recipe->remote_files($install_dir, $domain, %opts)

What to salvage off a guest that already runs this recipe.  Returns a map from
the path on the guest to where it lands in the data directory.

Each path is a directory, because the fetch copies a directory tree, see
C<get_dir> in L<Trog::Machine>.  To salvage one file, copy it into a directory
of its own in C<remote_prepare>, and salvage that directory.

This is how a recipe survives a rebuild of the guest.  State that the guest
generated, not configured, comes back down into the data directory.  Examples
are a database dump, keys that somebody accepted, or a spool.  It goes back up
when the guest is built again.  Do not list anything that the recipe can
regenerate.

If you run C<bin/new_config> from cron and archive what it collects, you have a
backup strategy.  See
L<docs/BACKUPS.md|https://github.com/Troglodyne-Internet-Widgets/trog-provisioner/blob/master/docs/BACKUPS.md>.

That is also why C<remote_skip> exists.  A directory salvaged whole ends up in
that archive, and some of its contents must stay on the machine that made them.

    my %path_map = $recipe->remote_files($install_dir, $domain);

=head4 Naming a path is not enough

What C<remote_files> names comes down and goes back up.  It lands under
C<install_dir/domain> with everything else in the data directory.  If the
service reads it from another place, C<restores> must say where it goes.  The
C<data> target then puts it there with C<restore_state>, which does nothing in
three cases:

=over 4

=item * Nothing was salvaged.

=item * The salvage is empty, which is what a fetch leaves when it cannot read
the directory.

=item * The destination already holds state.  This keeps a re-provision of a
live guest from writing a partial copy over the real state.

=back

A recipe whose state already lives under C<install_dir/domain> needs none of
this.  The data target puts the state back where it came from.  So keep state
there when the software allows it.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=item opts - HASH - optional: the configuration of the recipe for the domain, with
the settings of C<_global>.  C<bin/new_config> passes it, with C<admin_home> set
to the home of the admin on the guest that it salvages from.  A caller that
passes only C<install_dir> and C<domain> gets what the recipe can salvage
without it.

=back

Returns a list of pairs of Str, from each directory on the guest to where it
lands.  The default is what C<kept_files> returns.

Do not name a live SQLite database here, or a directory only for the database
in it.  Name it in C<kept>.

    my %path_map = $recipe->remote_files( '/opt/domains', 'web.test.test' );

=cut

sub remote_files {
    my ( $self, $install_dir, $domain ) = @_;
    return $self->kept_files( $install_dir, $domain );
}

=head3 $recipe->kept(%opts)

The state of the recipe that a rebuild keeps, declared in one place.  A recipe
that keeps an SQLite database names it here, and never lists the live database
in C<remote_files>.  The salvage then takes a consistent copy of it, and
the rebuilt guest gets it back:

=over 4

=item * C<kept_prepare> copies each path into C<kept_stage>, before the fetch.
An SQLite database gets the C<.backup> of C<sqlite3>.  A plain copy of a
database that a service writes can take half of a transaction.  A copy of a
database in WAL mode misses what is still in the log.

=item * C<kept_files> names the stage, and the salvage fetches it into
C<kept_salvage> in the data directory.

=item * C<kept_restores> puts each copy back at its path, with its owner and
its mode.

=item * C<kept_hide> keeps the live database out of a tree that
C<remote_files> fetches whole, such as a checkout that holds a database.  So
the fetch never takes the live database, and the data target never sends a
torn copy over the copy of the stage.

=back

The default C<remote_prepare>, C<remote_files> and C<restores> return what the
C<kept_> methods return.  A recipe that also has other state overrides them,
and adds the C<kept_> methods to what it returns.  C<t/recipes.t> refuses a
recipe that leaves one out.

Each pair is the name of the copy in the stage, and a HashRef:

=over 4

=item path - Str - where the state is on the guest

=item sqlite - Bool - optional: the path is an SQLite database, which
C<.backup> copies

=item owner - Str - optional: the C<owner[:group]> of the path after the
restore

=item mode - Str - optional: the mode of the path after the restore, as
C<chmod -R> takes it

=item private - Bool - optional: the copy holds a secret.  See C<restores>.

=back

    sub kept {
        my ( $self, %opts ) = @_;
        return ( 'app.db' => { path => "$opts{install_dir}/$opts{domain}/app/app.db", sqlite => 1, mode => '0600', private => 1 } );
    }

The method always gets C<install_dir> and C<domain>.  C<restores> passes the
whole configuration too, and the salvage passes only these two.  So a recipe
whose owner comes from the configuration, such as C<user>, can leave the owner
out when the configuration is not there.  The salvage needs no owner, because
C<sqlite3> runs as the user that owns the database on the guest.

The name of each copy is a file name, with no slash.  A path and a name hold no
single quote, and a path that a tree of C<remote_files> holds has none of
C<*?[\> either.

=over 4

=item opts - HASH - C<install_dir> and C<domain>, and the configuration of the recipe when C<restores> asks

=back

Returns a list of pairs, from the name of each copy to a HashRef as above.  The
default is an empty list.

    my %kept = $recipe->kept( install_dir => '/opt/domains', domain => 'web.test.test' );

=cut

sub kept {
    my ( $self, undef ) = @_;
    return ();
}

=head3 $recipe->kept_stage()

The directory on the guest where C<kept_prepare> copies what C<kept> names.
Only root can open it.  The default is F</var/spool/salvage/> and the name of
the recipe.  It is not in a directory that the service user can write, because
root makes it and writes into it.

It sorts after most paths of C<remote_files>, so the stage gets the next number
in the targets of the backup recipe, and the targets that a recipe had keep
their names.

Returns Str, the path, with no slash at the end.

    my $stage = $recipe->kept_stage;    # '/var/spool/salvage/pdns'

=cut

sub kept_stage {
    my ($self) = @_;
    return '/var/spool/salvage/' . $self->recipe_name;
}

=head3 $recipe->kept_salvage()

Where the stage lands in the data directory of the domain, and so in the domain
directory on the rebuilt guest.  The default is the name of the recipe and
C<-salvage>.  A recipe that salvaged into another name before overrides it, so
that the salvage that the data directory holds still counts.

Returns Str, the path relative to the data directory, with no slash at the end.

    my $salvaged = $recipe->kept_salvage;    # 'pdns-salvage'

=cut

sub kept_salvage {
    my ($self) = @_;
    return $self->recipe_name . '-salvage';
}

=head3 $recipe->kept_prepare($install_dir, $domain)

A command for each path of C<kept>, which copies it into C<kept_stage>.  See
C<remote_prepare>.

An SQLite database gets the C<.backup> of C<sqlite3>, as the user that owns the
database.  So root makes no C<-wal> or C<-shm> file that the service then
cannot open.  The backup goes to a file beside the database, because the owner
can write there, and root copies it into the stage.  The owner can put anything
at that path, so root takes it only when it is a regular file, and never
through a link.  The command runs as root with the umask C<077>, so each copy
is C<0600> and the stage is C<0700>, both of root.

Each copy is made under a new name first, so a copy that fails keeps the last
good one, and the command fails.  A path that the guest does not have keeps the
copy that the stage has.

The commands are written out here and not installed on the guest, so a guest
built before its recipe kept a path salvages it too.  Each starts with an
C<if> of the shell.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=back

Returns the commands, as a list of Str.

Dies when a path, a name or the stage holds a single quote, because the command
quotes each with single quotes, and when a name holds a slash.

    my @commands = $recipe->kept_prepare( '/opt/domains', 'web.test.test' );

=cut

sub kept_prepare {
    my ( $self, $install_dir, $domain ) = @_;

    my %kept = $self->kept( install_dir => $install_dir, domain => $domain );
    return () unless %kept;
    my $stage  = $self->kept_stage;
    my $recipe = $self->recipe_name;

    my @commands;
    foreach my $name ( sort keys %kept ) {
        my $path = $kept{$name}{path};
        die "$recipe: the kept path $path, or its name $name, holds a single quote\n" if index( "$stage$path$name", q{'} ) >= 0;
        die "$recipe: the kept name $name holds a slash\n"                            if index( $name,              '/' ) >= 0;

        my $new = "$stage/$name.new";
        my $copy;
        if ( $kept{$name}{sqlite} ) {
            my $beside = ( $path =~ s{/[^/]+\z}{}r ) . "/.$name.salvage";

            # As the owner, so that root makes no -wal or -shm file that the
            # owner then cannot open.  stat does not follow a link, so a link
            # in place of the database names its own owner, who can read only
            # what that user can.  The owner can put anything at $beside, so
            # root takes only a regular file, and follows no link: cp -P copies
            # a link as a link, and the test after it refuses one.
            $copy = "rm -f '$beside' && runuser -u \"\$(stat -c %U '$path')\" -- sqlite3 '$path' \".backup '$beside'\" && [ -f '$beside' ] && [ ! -L '$beside' ] && cp -P '$beside' '$new' && rm -f '$beside' && [ -f '$new' ] && [ ! -L '$new' ]";
        }
        else {
            $copy = "cp -a '$path' '$new'";
        }

        # An if first, so the command is a test of the shell and not a
        # program, which t/recipes.t would look for on the guest.
        push( @commands, "if [ -e '$path' ]; then umask 077 && mkdir -p '$stage' && chmod 0700 '$stage' && rm -rf '$new' && $copy && rm -rf '$stage/$name' && mv '$new' '$stage/$name'; fi" );
    }

    return @commands;
}

=head3 $recipe->kept_files($install_dir, $domain)

C<kept_stage>, which C<kept_prepare> fills, to C<kept_salvage>.  Nothing when
C<kept> names nothing.  See C<remote_files>.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=back

Returns a list of pairs of Str, from the stage to where it lands.

    my %path_map = $recipe->kept_files( '/opt/domains', 'web.test.test' );

=cut

sub kept_files {
    my ( $self, $install_dir, $domain ) = @_;
    my %kept = $self->kept( install_dir => $install_dir, domain => $domain );
    return () unless %kept;
    return ( $self->kept_stage . '/' => $self->kept_salvage . '/' );
}

=head3 $recipe->kept_restores(%opts)

Each path of C<kept>, from its copy in the salvage, with its owner, its mode
and C<private>.  See C<restores>.

=over 4

=item opts - HASH - the configuration of the recipe, with C<install_dir> and C<domain>

=back

Returns a list of pairs, from each destination on the guest to a HashRef, as
C<restores> says.

    my %restores = $recipe->kept_restores( install_dir => '/opt/domains', domain => 'web.test.test' );

=cut

sub kept_restores {
    my ( $self, %opts ) = @_;

    my %kept = $self->kept(%opts);
    return () unless %kept;
    my $salvaged = "$opts{install_dir}/$opts{domain}/" . $self->kept_salvage;

    my %restores;
    foreach my $name ( sort keys %kept ) {
        my $kept = $kept{$name};
        $restores{ $kept->{path} } = {
            from => "$salvaged/$name",
            map { local ($_) = $_; defined $kept->{$_} ? ( $_ => $kept->{$_} ) : () } qw{owner mode private},
        };
    }

    return %restores;
}

=head3 $recipe->kept_hide($install_dir, $domain)

The rsync patterns that keep each path of C<kept> out of a tree that
C<remote_files> fetches whole.  C<bin/new_config> gives them to C<get_dir> in
L<Trog::Machine> as C<hide>.  A hidden file does not come down, and the copy
that the data directory has of it moves out, as a file that the guest no longer
has does.  So the data target sends no old or torn copy of a database to the
rebuilt guest, and the restore of the copy of the stage does not decline.

An SQLite database hides with its C<-wal>, C<-shm> and C<-journal>.

This is not C<remote_skip>.  A skipped file stays in the data directory, and
goes back up to the next guest.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=back

Returns a list of pairs, from each path of C<remote_files> that holds a kept
path to an ArrayRef of patterns, anchored at the top of that path.

Dies when a kept path that a tree holds has a character that rsync takes as a
wildcard.

    my %hide = $recipe->kept_hide( '/opt/domains', 'web.test.test' );
    # ( '/opt/domains/web.test.test/app/' => [ '/app.db', '/app.db-wal', '/app.db-shm', '/app.db-journal' ] )

=cut

sub kept_hide {
    my ( $self, $install_dir, $domain ) = @_;

    my %kept = $self->kept( install_dir => $install_dir, domain => $domain );
    return () unless %kept;
    my %files = $self->remote_files( $install_dir, $domain );

    my %hide;
    foreach my $remote ( sort keys %files ) {
        my $top = $remote =~ s{/*\z}{/}r;
        foreach my $name ( sort keys %kept ) {
            my $path = $kept{$name}{path};
            next unless index( $path, $top ) == 0;

            my $relative = '/' . substr( $path, length $top );
            die $self->recipe_name . ": the kept path $path has a character that rsync takes as a wildcard\n" if $relative =~ m{[*?\[\\]};
            push( @{ $hide{$remote} }, $kept{$name}{sqlite} ? map { "$relative$_" } ( q{}, qw{-wal -shm -journal} ) : $relative );
        }
    }

    return %hide;
}

=head3 $recipe->template_files(@recipes)

Files that this recipe generates.  Returns a map from the template under
C<templates/files/> to where it is installed, relative to the configuration
directory of the domain.

A name that does not end in C<.tt> is copied, not rendered.  Use that for a
file with no variables in it.  The method gets the loaded recipes, so a recipe
that generates something per service can generate only what this guest needs.
The application profiles of ufw are an example.

The fragment must install every file named here, except a drop-in that
C<resolver_files> names, which the C<resolver> target installs.  A file that nothing installs
is dead.  Either it must be installed and is not, or it must be removed.
Rendering it only leaves a file on the hypervisor that nothing reads.

=over 4

=item @recipes - Str - the names of the recipes on the guest

=back

Returns a list of pairs of Str.

    my %files = $recipe->template_files(qw{nginx ufw});

=cut

sub template_files {
    my ( $self, undef ) = @_;
    return ();
}

=head3 $recipe->resolver_files(%opts)

The drop-ins of systemd-resolved that this recipe generates, as a map from a
file of C<template_files>, as it is named in the configuration directory, to its
name in F</etc/systemd/resolved.conf.d>.  C<%opts> is as for C<render_file>.
Nothing here.

A recipe that changes the resolver of the guest names its drop-in here, and its
fragment neither installs it nor restarts systemd-resolved.  F<bin/new_config>
puts every drop-in into the C<resolver> target, which installs them and
restarts systemd-resolved one time, before any recipe target runs.  A restart
in a recipe target runs beside the other targets under C<make -j>, and a lookup
that one of them makes in that moment fails.

=over 4

=item opts - HASH - the configuration, as for C<render_file>

=back

Returns a list of pairs of Str.

    my %files = $recipe->resolver_files(%config);

=cut

sub resolver_files {
    return ();
}

=head3 $recipe->makefile_vars()

Variables set at the top of the generated makefile.  They apply to the whole
run, not only to the fragment of this recipe.

Override this when a fragment needs a value that make itself expands.  Do not
use it to pass configuration to your own templates.  Use C<args> and the
template variables for that.

Takes no arguments.

Returns a list of pairs, from the name of each variable to its value.

    my %vars = $recipe->makefile_vars;

=cut

sub makefile_vars {
    return ();
}

=head3 $recipe->tests()

Templates under C<templates/tests/> to render and run on the guest after
provisioning finishes.

With these tests, the recipe reports whether it worked.  They run on the guest,
because only the guest has the answer.  Is the service listening?  Did it load
the configuration it was given?  Does it serve what it must serve?  Assert what
the recipe promises, not what it wrote.  A test that only checks that a file
exists passes on a guest where nothing started.

See L<t/TESTING.md|https://github.com/Troglodyne-Internet-Widgets/trog-provisioner/blob/master/t/TESTING.md>.

Takes no arguments.

Returns a list of Str, the names of the templates, relative to C<templates/tests/>.

    my @tests = $recipe->tests;

=cut

sub tests {
    return ();
}

=head3 $recipe->testdeps(@modules)

Perl modules that the tests of this recipe need.

=over 4

=item @modules - Str - the recipes on the guest

=back

Returns a list of Str, the names of the modules.

    my @pms = $recipe->testdeps(qw{nginx ufw});

=cut

sub testdeps {
    my ( $self, undef ) = @_;
    return ();
}

=head2 METHODS you usually do not override

=head3 $recipe->render(%template_vars)

Renders the makefile fragment of the recipe.  See C<render_file>.

=over 4

=item template_vars - HASH - the configuration of the recipe for the domain

=back

Returns Str, the fragment.  Dies as C<render_file> does.

    my $fragment = $recipe->render( %config, domain => 'web.test.test' );

=cut

sub render ( $self, %template_vars ) {
    return $self->render_file( $self->{template}, %template_vars );
}

=head3 $recipe->has_global_template()

Returns true if a C<$recipe.global.tt> exists in any configured template
directory.

Takes no arguments.

Returns Bool.

    print $recipe->render_global(%vars) if $recipe->has_global_template;

=cut

sub has_global_template {
    my ($self) = @_;
    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
    return !!any { -f "$_/$self->{global_template}" } @{ $self->{template_dirs} };
}

=head3 $recipe->has_template()

Returns true if a C<$recipe.tt> exists in any configured template directory.

Takes no arguments.

Returns Bool.

    print $recipe->render(%vars) if $recipe->has_template;

=cut

sub has_template {
    my ($self) = @_;
    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
    return !!any { -f "$_/$self->{template}" } @{ $self->{template_dirs} };
}

=head3 $recipe->render_global(%template_vars)

Renders the global makefile fragment of the recipe (C<$recipe.global.tt>).  Call
this only after C<has_global_template> returns true.

=over 4

=item template_vars - HASH - as for C<render>

=back

Returns Str, the fragment.  Dies as C<render_file> does.

    my $fragment = $recipe->render_global(%vars);

=cut

sub render_global ( $self, %template_vars ) {
    return $self->render_file( $self->{global_template}, %template_vars );
}

=head3 $recipe->render_file($file, %template_vars)

Renders the template C<$file> with the C<vars> of the recipe and
C<%template_vars>, after C<validated> checks them.  Dies if they are not valid.

=over 4

=item file - Str - the name of the template, relative to a directory of C<template_dirs>

=item template_vars - HASH - the configuration of the recipe for the domain

=back

Returns Str, the rendered text.

    my $text = $recipe->render_file( 'files/nginx.conf.tt', %vars );

=cut

sub render_file ( $self, $file, %template_vars ) {
    return $self->render_raw( $file, $self->validated( $self->vars(), %template_vars ) );
}

=head3 $class->fragment_commands($fragment)

The commands of a rendered fragment, one to each element.  A command that
continues onto the next line, with a C<\> at the end, is one element with the
lines joined, newlines included.  Joined back together, the elements are the
fragment.

=over 4

=item fragment - Str - a rendered fragment

=back

Returns a list of Str, the commands.

    my @commands = Provisioner::Recipe->fragment_commands($fragment);

=cut

sub fragment_commands ( $, $fragment ) {
    my ( @commands, $continued );
    foreach my $line ( split m/(?<=\n)/, $fragment ) {
        if ($continued) { $commands[-1] .= $line }
        else            { push( @commands, $line ) }
        $continued = $line =~ m/\\\n\z/;
    }
    return @commands;
}

=head3 $class->quiet_secrets($fragment, @secrets)

Returns the rendered C<$fragment> with an C<@> at the start of each command that
holds one of C<@secrets>, so that make does not print it into the setup log.
C<@secrets> are the values that the C<secret:> references of the configuration
resolved to, each of which C<< Trog::Secrets->lookup >> has already refused to
be empty.  A command matches when it holds a whole value, which is also how a
secret of several lines would appear in one.  A command that already starts
with C<@> is left as it is.

C<bin/new_config> calls this on every fragment it renders.  See L</The fragment
is a makefile, not a shell script>.

=over 4

=item fragment - Str - a rendered fragment

=item @secrets - Str - the values of the secrets

=back

Returns Str, the fragment.

    $fragment = Provisioner::Recipe->quiet_secrets( $fragment, $password );

=cut

sub quiet_secrets ( $class, $fragment, @secrets ) {
    return $fragment if !@secrets;

    my @commands = $class->fragment_commands($fragment);
    foreach my $command (@commands) {
        next if $command =~ m/\A\s*@/;
        next if !any { index( $command, $_ ) >= 0 } @secrets;
        $command =~ s/\A(\s*)/$1@/;
    }
    return join( q{}, @commands );
}

=head3 $recipe->secrets_in(\%config)

Returns a pair C<[ $path, $value ]> for each value in C<%config> that the
C<schema> of this recipe marks C<'x-secret' =E<gt> 1>, and that is a string
with something in it.  C<$path> is spelled as C<slots_in()> of L<Trog::Utils> spells
it, such as C<repos_from[0].token>.  The config is raw: nothing is validated or
defaulted, so this works on a configuration as it is written.

Mark every field whose value is a password, a token or a key that an operator
supplies.  C<bin/new_config> quiets each value found here, written literally or
resolved from the store, and C<bin/preflight> reports each one that is written
literally.  An unmarked secret gets neither.

=over 4

=item config - HashRef - the raw configuration of the recipe

=back

Returns a list of ArrayRef, each C<[ $path, $value ]>.

    my @found = $recipe->secrets_in( { token => 'secret:registrar/token/password' } );

=cut

sub secrets_in ( $self, $config ) {
    my %schema = $self->schema();

    # A stack, popped, with each level pushed in reverse, so the pairs come out
    # in the order of the configuration, as slots_in gives its paths.
    my @stack = ( [ \%schema, $config, q{} ] );
    my @found;
    while ( my $at = pop @stack ) {
        my ( $schema, $data, $path ) = @$at;
        next if ref $schema ne 'HASH';
        if ( $schema->{'x-secret'} ) {
            push( @found, [ $path, $data ] ) if defined $data && !ref $data && $data ne q{};
            next;
        }

        my @below;
        if ( ref $data eq 'HASH' ) {
            my $rest = ref $schema->{additionalProperties} eq 'HASH' ? $schema->{additionalProperties} : undef;
            @below = map { [ $schema->{properties}{$_} // $rest, $data->{$_}, $path eq q{} ? $_ : "$path.$_" ] } sort keys %$data;
        }
        elsif ( ref $data eq 'ARRAY' ) {
            @below = map { [ $schema->{items}, $data->[$_], "$path\[$_]" ] } 0 .. $#$data;
        }
        push( @stack, reverse @below );
    }
    return @found;
}

=head3 $recipe->render_raw($file, %vars)

Renders a template with variables that already went through C<validate>.

Call C<render_file> instead.  This method is for the one caller that cannot:
C<enrich>, which runs inside C<validate>.  From there, C<render_file> re-enters
C<validate>, which calls C<enrich>, which asks for another render.

A recipe needs this when one of its generated files appears inside another.
The cloud-init of a distro carries the setup script by value, in a
C<write_files> entry.  So the script must be rendered before the user-data that
quotes it.  The answer is a template variable, not an order between two
C<template_files> entries, because C<template_files> promises no order.

=over 4

=item file - Str - the name of the template

=item vars - HASH - the validated variables

=back

Returns Str, the rendered text.

    my $script = $self->render_raw( 'files/setup.sh.tt', %opts );

=cut

sub render_raw {
    my ( $self, $file, %vars ) = @_;
    return $self->{tt}->render( $file, \%vars );
}

=head3 $recipe->generate_files($output_dir, %vars)

Renders everything in C<template_files> into C<$output_dir>.  Returns the paths
it wrote, relative to C<$output_dir>.  Dies if it cannot copy a static file.

A name that ends in C<.tt> is rendered, and any other file is copied, as
C<template_files> says.  This method lives here because it has two callers.
C<bin/new_config> generates the files of a recipe while it walks the modules.
C<bin/provision> generates the files that cannot exist until a hypervisor
answers for itself.  See C<Provisioner::Recipe::vm>.

=over 4

=item output_dir - Str - the directory to write into

=item vars - HASH - the configuration of the recipe for the domain, with C<modules>

=back

Returns a list of Str, the paths written.

    my @written = $recipe->generate_files( 'web.test.test/config', %vars );

=cut

sub generate_files {
    my ( $self, $output_dir, %vars ) = @_;

    my %files = $self->template_files( @{ $vars{modules} // [] } );
    my @written;

    foreach my $template ( sort keys %files ) {
        my $destination = "$output_dir/$files{$template}";

        if ( $template =~ m/[.]tt$/ ) {
            File::Slurper::Temp::write_binary( $destination, $self->render_file( "files/$template", %vars ) );
        }
        else {
            my $source = $self->template_path("files/$template");
            File::Copy::copy( $source, $destination ) or die "Could not copy static file $source to $destination: $!\n";
        }

        push( @written, $files{$template} );
    }

    return @written;
}

=head3 $recipe->template_path($file)

Returns the path of a template in C<template_dirs>.  Dies with the list of
directories it searched if none of them has the file.

The renderer finds a template by name on its own.  This method is for a file
that is copied, not rendered, such as a file with no variables in it that
C<template_files> names.  It is also for a caller that must give the path to
something else.

=over 4

=item file - Str - the name of the template, relative to a directory of C<template_dirs>

=back

Returns Str, the path.

    my $path = $recipe->template_path('files/motd');

=cut

sub template_path {
    my ( $self, $file ) = @_;

    foreach my $dir ( @{ $self->{template_dirs} } ) {
        ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
        return "$dir/$file" if -f "$dir/$file";
    }

    die "Could not find the template $file in " . join( ', ', @{ $self->{template_dirs} } ) . "\n";
}

=head3 $recipe->validate(%opts)

Validates the configuration of the recipe, and returns it as C<enrich> returns
it.  Dies with every schema error, and names the recipe and the domain.

An error that counts the properties of an object, such as C<Too many
properties: 2/1>, names none of them, so the keys of that object follow it.
Only the keys: a value can be a password.  A key whose value is an object has
the keys of that object after it, in braces.  So ufw's refusal of two recipes
on one port names each address and the recipe on it:

    /listeners/3000: /anyOf/0 Too many properties: 2/1. (127.0.0.1 {gogs}, :: {grafana})

This method is universal, and a recipe must not override it.  It uses
C<schema>, which combines the own C<args> of the recipe with C<global_args>.  It
runs the schema over the options, and then calls C<enrich>.  A subclass that
replaces this method loses all three, its own C<enrich> too.  Put whatever a
schema cannot express in C<enrich>, which runs afterwards.

C<user> defaults to C<admin_user> here, so a recipe needs no C<enrich> to get
one.  That default is a fallback, not the intended configuration.  The service
user owns the files of the domain and runs the application.  Most recipes
expect a user that is not the admin.  So set it, on a test guest as on a
production host.

C<admin_home> defaults here too, to what C<admin_home()> of L<Provisioner::Cookbook>
returns.  So a template that writes into the home of the admin names
C<admin_home>, and never F</home/>C<admin_user>.

=over 4

=item opts - HASH - the configuration of the recipe for the domain

=back

Returns a list of pairs, the configuration, validated, with defaults, as
C<enrich> returns it.

    my %vars = $recipe->validate( %config, domain => 'web.test.test' );

=cut

sub validate {
    my ( $self, %opts ) = @_;
    my %args = $self->schema();

    # deep copy, so nothing here writes through to the caller's data
    %opts = %{ clone( \%opts ) };

    forget_undefs( \%opts, \%args );

    # Coerce defaults, so that the defaults in the schema apply
    my $validator = JSON::Validator::Schema::Troglodyne->new;
    $validator->coerce( { %{ $validator->coerce }, defaults => 1 } );
    my @errors = $validator->validate( \%opts, \%args );
    if (@errors) {
        my $name  = $self->recipe_name() // ( Scalar::Util::blessed($self) // $self );
        my $where = $opts{domain} ? " for $opts{domain}" : q{};

        my @said;
        foreach my $error (@errors) {
            my ( undef, $keyword ) = @{ $error->details };
            my $at = ( $keyword // '' ) =~ m/\A(?:max|min)Properties\z/ ? Mojo::JSON::Pointer->new( \%opts )->get( $error->path ) : undef;
            if ( ref $at ne 'HASH' ) {
                push( @said, "$error" );
                next;
            }

            my @keys = map { ref $at->{$_} eq 'HASH' ? "$_ {" . join( ', ', sort keys %{ $at->{$_} } ) . '}' : $_ } sort keys %$at;
            push( @said, "$error (" . join( ', ', @keys ) . ')' );
        }

        die "The $name recipe's configuration$where is not valid:\n" . join( "\n", map { "  $_" } @said ) . "\nSee `bin/recipes $name` for what it takes.\n";
    }

    $opts{user} //= $opts{admin_user};
    if ( my $home = Provisioner::Cookbook->admin_home(%opts) ) {
        $opts{admin_home} //= $home;
    }

    return $self->enrich(%opts);
}

=head3 $recipe->validated(%opts)

C<validate>, memoized for the life of the recipe object.

A recipe renders its fragment, then every file in C<template_files>, then each
test.  Each render asks for this, and all of them get the first answer.  So
C<enrich> runs once per recipe object.

One recipe object is one recipe for one domain, and the options are what that
domain merged for it.  C<bin/new_config> builds a recipe once per domain and
renders it once.  C<lastuniq> keeps a module from appearing twice in the list
of a domain.  A dependency that several recipes pull in collects their options
and renders once at the end.  So the first answer is the only answer.

If you call this on one object with different options, you get the answer for
the first set.  That is a bug in the caller, and this method does not handle
it.  If a test needs two configurations, it needs two objects, as
C<new_config> builds them.

The memo is on the object, not in a C<state> variable, because the object has
the right lifetime.  A C<state> variable in a named sub is one variable for the
sub, not one per object, so it outlives the object.  A new recipe with a
configuration that must fail then gets the last valid answer, and never dies.

=over 4

=item opts - HASH - as for C<validate>

=back

Returns a list of pairs, as C<validate> returns them.  Dies as C<validate> does,
the first time.

    my %vars = $recipe->validated(%config);

=cut

sub validated {
    my ( $self, %opts ) = @_;
    $self->{_validated} //= { $self->validate(%opts) };
    return %{ $self->{_validated} };
}

=head3 $recipe->vars()

Default template variables for the recipe.  C<render_file> gives them to
C<validated> before the variables of the caller.

Takes no arguments.

Returns a list of pairs, from the name of each variable to its value.

    my %vars = $recipe->vars;

=cut

sub vars {
    return ();
}

1;

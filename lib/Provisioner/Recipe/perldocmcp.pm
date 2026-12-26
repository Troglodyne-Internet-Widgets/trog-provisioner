package Provisioner::Recipe::perldocmcp;

#ABSTRACT: Serve an index of the POD of the CPAN mirror to agents, as an MCP server over HTTP.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use Provisioner::Recipe::cpanmirror();
use Provisioner::Utils();
use Trog::Patterns();

# One copy for args and fetch_hosts, so that the two do not drift apart.
our $DEFAULT_REPO = 'https://github.com/Troglodyne-Internet-Widgets/perldoc-mcp.git';

=head1 NAME

Provisioner::Recipe::perldocmcp - one index of the POD of CPAN, which every
agent on the network asks over HTTP

=head1 CONFIGURATION

    cpan.test.test:
        perldocmcp:
            workers: 4

=head1 DESCRIPTION

L<Perldoc::MCP> answers questions about the POD of perl and of CPAN from an
index in SQLite.  A first index of all of CPAN takes about half an hour and
about 2.2 GB, so an agent that builds its own spends both.  This recipe builds
one index on the guest of L<Provisioner::Recipe::cpanmirror>, from the mirror
on its disk, and serves it at C<https://$domain/mcp>.  An agent then needs a
URL and nothing else:

    claude mcp add --scope user --transport http perldoc https://cpan.test.test/mcp

The service asks for no authentication.  The documentation is public, every
tool only reads, and the mirror serves the same distributions to anyone who
can reach it.  A browser sends an C<Origin> header, and the application refuses
each origin that C<origins> does not list, so a web page cannot use the server
through the browser of somebody on the network.

=head2 What runs

=over 4

=item * B<The checkout>, at F</opt/perldoc-mcp>, of C<ref> in C<repo_url>.
C<ref> is a commit, so two guests built a month apart run the same code.  The
C<perl> recipe installs what its F<dist.ini> says it needs, and Starman.

=item * B<The server>, F<perldoc-mcp.service>.  Starman runs
F</etc/perldoc-mcp/perldoc-mcp.psgi> with C<workers> workers on a unix socket,
and the vhost of cpanmirror sends C<path> there.  Each worker opens the index
read-only at the first call of a tool.

=item * B<The indexer>, F<perldoc-mcp-index.service>.  A unit of C<Type=oneshot> that runs
C<perldoc-index> over the mirror, the darkpan once it has an index, and the
POD of the perl of the guest.  A drop-in for F<cpanmirror.service> starts it
with C<OnSuccess=>, so it runs after each sync that finished, and never during
one.  A run after a sync that brought nothing new takes seconds.

=back

The indexer writes while the workers read.  SQLite in WAL mode allows that, and
each run checkpoints the WAL at its end.  Both run as the account
C<perldoc-mcp>, which owns F</var/lib/perldoc-mcp>, where the index is.

=head2 The first index does not block the build

The mirror of a new guest is empty until its first sync finishes, hours after
the build.  The indexer starts when that sync finishes.  Until then, a tool
call answers that the index is missing, and C<initialize> and C<tools/list>
work.  To index before a sync, start the unit by hand:

    systemctl start --no-block perldoc-mcp-index.service

A run with no index of the mirror yet still indexes the POD of perl, and it
exits 1 for the missing source.

=head2 Room for the index

C<require_free_gb> defaults to 4: the 2.2 GB of a first index, and room for it
to grow.  The guest test counts the index that is already there as free, so a
full index on a full disk still passes.  The space of the mirror is the
business of C<< cpanmirror.require_free_gb >>.

=head1 METHODS

=head2 $recipe->is_multi_tenant()

False.  One machine holds one mirror, and this recipe indexes it, with one
unit of each kind at a fixed path.

Returns 0.

    my $shared = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

# An https URL that git can clone with no credential in it.
my $REPO = qr{\A https:// [[:alnum:].-]+ / [^\s'"\\\$`@]+ \z};

# The value of an Origin header: a scheme, a host and an optional port.
my $ORIGIN = qr{\A https?:// [[:alnum:].-]+ (?: : [[:digit:]]+ )? \z};

=head2 $recipe->args()

C<bin/recipes perldocmcp> shows each argument, its default and its
description.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            repo_url => {
                type        => 'string',
                default     => $DEFAULT_REPO,
                pattern     => "$REPO",
                description => 'The git repository of perldoc-mcp, over https, with no credential in the URL.',
            },
            ref => {
                type        => 'string',
                default     => 'b7bf7fb7cfbcd90aae567c9672e643924338d71cde6e7326e4e06b51bf97613d',
                pattern     => "$Trog::Patterns::GIT_COMMIT",
                description => 'The commit of repo_url to run, by its full name, of 40 or 64 hex digits.  A commit and not a branch, so that two guests built a month apart run the same code.',
            },
            path => {
                type        => 'string',
                default     => '/mcp',
                pattern     => "$Trog::Patterns::UNQUOTED_PATH",
                description => 'The URL path of the MCP server on the vhost of cpanmirror.',
            },
            workers => {
                type        => 'integer',
                default     => 4,
                minimum     => 1,
                description => 'The workers of Starman.  Each one answers one request at a time, and holds its own handle on the index.',
            },
            origins => {
                type        => 'array',
                default     => [],
                items       => { type => 'string', pattern => "$ORIGIN" },
                description => 'The values of the Origin header that a browser may send, such as https://tools.test.test.  Other clients send none.  The server refuses every other origin, so that a web page cannot reach it through the browser of a reader.',
            },
            require_free_gb => {
                type        => 'integer',
                default     => 4,
                minimum     => 0,
                description => 'The space, in GB, that the guest test asks for under /var/lib/perldoc-mcp, with the index that is already there counted as free.  Zero turns the check off.',
            },
        },
    );
}

=head2 $recipe->required_recipes()

C<cpanmirror>, whose mirror this recipe indexes and whose vhost serves it.
C<perl>, which installs Starman and what the checkout says it needs.

Returns a list of pairs, from the name of each required recipe to a code
reference that takes the options of this recipe and returns the options of
that one.

    my %required = $recipe->required_recipes();
    my %perl     = $required{perl}->();

=cut

sub required_recipes {
    return (
        cpanmirror => sub { return () },
        perl       => sub { return ( cpan_deps => [ { install => ['Starman'] }, { dzil => '/opt/perldoc-mcp' } ] ) },
    );
}

=head2 $recipe->template_files()

The application, the units of the server and of the indexer, the script of the
indexer, the drop-in that starts it after a sync, and the location for the
vhost.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'perldocmcp.psgi.tt'           => 'perldocmcp.psgi',
        'perldocmcp.service.tt'        => 'perldocmcp.service',
        'perldocmcp.index.service.tt'  => 'perldocmcp.index.service',
        'perldocmcp.index.sh.tt'       => 'perldocmcp.index.sh',
        'perldocmcp.onsuccess.conf.tt' => 'perldocmcp.onsuccess.conf',
        'perldocmcp.nginx.conf.tt'     => 'perldocmcp.nginx.conf',
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest: F<perldocmcp.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('perldocmcp.tt') }

=head2 $recipe->enrich(%opts)

Adds C<index_dir>, where the index is, and C<darkpan_dir>, the darkpan of
cpanmirror, for the templates.

Returns C<%opts> with both added.

    my %opts = $recipe->enrich( domain => 'cpan.test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    return ( %opts, index_dir => '/var/lib/perldoc-mcp', darkpan_dir => $Provisioner::Recipe::cpanmirror::DARKPAN_DIR );
}

=head2 $recipe->fetch_hosts(%opts)

The host of C<repo_url>, which the build clones from.

Returns the host name, or an empty list when the URL names none.

    my @hosts = $recipe->fetch_hosts( repo_url => $url );

=cut

sub fetch_hosts {
    my ( $self, %opts ) = @_;
    return Provisioner::Utils::host_of( $opts{repo_url} // $DEFAULT_REPO ) || ();
}

1;

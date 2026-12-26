package Provisioner::Recipe::perllsp;

#ABSTRACT: Install PerlNavigator and configure vim to use it.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};
use Provisioner::Utils();
use Trog::Patterns();

=head1 Provisioner::Recipe::perllsp

=head2 CONFIGURATION

    somedomain:
        perllsp:

    # Or name the perl to use, for example when the perl recipe is not active:
    somedomain:
        perllsp:
            perl_path: /opt/perl5/perl-5.38.0/bin/perl

    # Or install another build of the server, with the SHA-256 of its tarball:
    somedomain:
        perllsp:
            server_url: https://github.com/someone/PerlNavigator/releases/download/v1.2.3/perlnavigator-server-1.2.3.tgz
            server_sha256: "<the 64 hex digits that sha256sum prints for it>"

=head2 DESCRIPTION

Installs L<PerlNavigator|https://github.com/bscan/PerlNavigator>, a Language
Server Protocol (LSP) implementation for Perl.  It also configures vim to use
PerlNavigator through the C<vim-lsp> plugin family.

If a perl exists under C</opt/perl5/*/bin/perl>, the vim configuration gives
that path to PerlNavigator.  The C<perl> recipe puts its build there.
PerlNavigator then analyzes code with that perl and not with the system perl.

The vim plugins go into C<~admin_user/.vim/pack/>.  Vim 8 and later loads
packages from there, so no plugin manager is necessary.  Each plugin is pinned
to a commit, and the recipe fetches the tarball of that commit.  Nothing here
uses the history of a plugin.  The pin makes two guests built a month apart
the same guest.

=head3 The server is the fork

The server is a release of the C<troglodyne> branch of
L<the fork|https://github.com/teodesian/PerlNavigator>, not the
C<perlnavigator-server> of npm.  Nobody maintains the upstream, and the fork
keeps Perl::Critic loaded between checks, so its diagnostics arrive while
Claude Code is still at the line that caused them.

A release of the fork has the tarball that C<npm pack> makes in F<server/>,
built.  npm cannot install the F<server/> directory of a git repository, so
the tarball is the only form that npm can take.  The fragment refuses a tarball
whose SHA-256 is not C<server_sha256>, and then installs it with
C<npm install -g>.  So a new C<server_url> needs its C<server_sha256> too.

=head3 The profile that each file gets

PerlNavigator chooses one C<perlcritic> profile for its whole process.  A client
that sends no settings, such as the PerlNavigator plugin of Claude Code that
L<Provisioner::Recipe::claude> installs, gets F<~/.perlcriticrc> or the default
of PerlNavigator for every file, whatever repository the file is in.

So this recipe installs a wrapper as F</usr/local/sbin/perlnavigator>, ahead of
the F</usr/local/bin/perlnavigator> that C<npm> installs.  The wrapper puts a
C<perl> shim from F</usr/local/lib/perlnavigator-shim> first on the C<PATH> of
the server.  For each C<perlcritic> run, the shim finds the F<.perlcriticrc>
of the linted file: the first one in its directory or above, up to the root of
its checkout.  It gives that file as C<PERLCRITIC>.  A profile that the client
names, such as F</etc/perlcriticrc> in the vim configuration, still wins.

=head3 deps

System packages: C<nodejs>, C<npm>, C<vim>.

=head3 args

No field is required.  The optional fields are:

=over 4

=item perl_path

The absolute path to the perl binary that PerlNavigator uses.  The default is
the system perl (C</usr/bin/perl>).  A perl under C</opt/perl5/> replaces it
when the vim configuration loads.

=item server_url

The HTTPS URL of the tarball of the server.  The default is the release of the
fork that this recipe was last checked against.

=item server_sha256

The SHA-256 of that tarball, in lower-case hex.  The default is that of the
default C<server_url>, so a configuration that names one names the other.

=item vim_plugins

The plugins, keyed by the directory that each one unpacks into under
C<~/.vim/pack/lsp/start/>.  Each plugin is a GitHub C<repo> and the 40-character
commit C<ref> to install.  The vim-lsp family is there by default, one entry at
a time.  So a new name adds a plugin, and the name of a default moves its pin.

    perllsp:
        vim_plugins:
            vim-lsp: { repo: prabirshrestha/vim-lsp, ref: <commit> }

=back

Returns the schema of these fields, as a list of key and value pairs.

    my %schema = $recipe->args();

=head3 template_files

Renders C<perllsp.vimrc.tt> into C<perllsp.vim>, a vimrc snippet.  The fragment
installs it in the C<~/.vim/> directory of the admin user.  Also copies the
wrapper and the shim that L</The profile that each file gets> describes.

Returns a map from each template to the file that it becomes, as a list of
pairs.

    my %files = $recipe->template_files();

=cut

# The full sha of a git commit, in lower case.
my $COMMIT = qr/\A [[:digit:]a-f]{40} \z/;

my $SHA256 = qr/\A [[:digit:]a-f]{64} \z/;

# An https URL with nothing in it that the quotes of the fragment do not hold.
my $TARBALL_URL = qr{\A https:// [^\s[:cntrl:]'\\]+ \z};

# The release of the fork, and the SHA-256 of its tarball.
my $DEFAULT_SERVER_URL    = 'https://github.com/teodesian/PerlNavigator/releases/download/v0.8.21-trog.1/perlnavigator-server-0.8.21.tgz';
my $DEFAULT_SERVER_SHA256 = '3e6fd2cb57f7eb6f2db597308c48a476b8357ee071c857f3828b5e284e4f25ae';

my %PLUGIN = (
    type       => 'object',
    required   => [qw{repo ref}],
    properties => {
        repo => { type => 'string', pattern => "$Trog::Patterns::GITHUB_REPO" },
        ref  => { type => 'string', pattern => "$COMMIT" },
    },
);

# The vim-lsp family, each at the commit it was last checked at.  The POD says
# why a pin is a commit.
my %DEFAULT_PLUGINS = (
    'async'                => { repo => 'prabirshrestha/async.vim',            ref => '2082d13bb195f3203d41a308b89417426a7deca1' },
    'vim-lsp'              => { repo => 'prabirshrestha/vim-lsp',              ref => 'bbffa60cb08a6a2d67e2086a89699ab00a084fe9' },
    'asyncomplete.vim'     => { repo => 'prabirshrestha/asyncomplete.vim',     ref => '17b654a87a834d4e835fb7467e562b4421ad9310' },
    'asyncomplete-lsp.vim' => { repo => 'prabirshrestha/asyncomplete-lsp.vim', ref => '7cf65e7661a6047f02bd1848ad30581d040896e5' },
);

sub args {
    return (
        properties => {
            perl_path  => { type => 'string', default => '/usr/bin/perl' },
            server_url => {
                type        => 'string',
                pattern     => "$TARBALL_URL",
                default     => $DEFAULT_SERVER_URL,
                description => 'The HTTPS URL of the tarball of the PerlNavigator server, as npm pack makes it in server/.  The default is a release of the fork.',
            },
            server_sha256 => {
                type        => 'string',
                pattern     => "$SHA256",
                default     => $DEFAULT_SERVER_SHA256,
                description => 'The SHA-256 of the tarball at server_url.  The default is that of the default server_url, so a configuration that names one names the other.',
            },
            vim_plugins => {
                type                 => 'object',
                default              => {},
                properties           => { map { $_ => { %PLUGIN, default => $DEFAULT_PLUGINS{$_} } } keys %DEFAULT_PLUGINS },
                additionalProperties => \%PLUGIN,
                description          => 'Vim plugins, keyed by the directory each is unpacked into, each a GitHub repo and the 40-character commit to install.  The vim-lsp family is there by default; naming another adds it, and naming a default moves its pin.',
            },
        },
    );
}

=head3 enrich

Turns C<vim_plugins> into C<plugins>, a list sorted by directory.  Each item has
a C<dir>, a C<repo> and a C<ref>.  Dies if a directory name is not one plain
path component, because the fragment empties that directory before it unpacks.

Returns C<%opts> with C<plugins> added.

    my %enriched = $recipe->enrich( vim_plugins => { 'vim-lsp' => { repo => 'someone/vim-lsp', ref => $commit } } );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    my @bad = grep { !m/\A\w[\w.-]*\z/ } keys %{ $opts{vim_plugins} };
    die "perllsp vim_plugins must be keyed by a plain directory name; these are not: @bad\n" if @bad;

    $opts{plugins} = [ map { { dir => $_, %{ $opts{vim_plugins}{$_} } } } sort keys %{ $opts{vim_plugins} } ];

    return %opts;
}

sub template_files {
    return (
        'perllsp.vimrc.tt'      => 'perllsp.vim',
        'perllsp.perlnavigator' => 'perllsp.perlnavigator',
        'perllsp.perl-shim'     => 'perllsp.perl-shim',
    );
}

sub tests {
    return qw{perllsp.tt};
}

=head2 $recipe->fetch_hosts()

C<codeload.github.com>, which serves the pinned tarballs of the vim plugins,
and the host of C<server_url>.

=over 4

=item opts - HASH - optional: the configuration of the recipe for one domain

=back

Returns the host names, as a list.

    my @hosts = $recipe->fetch_hosts( server_url => $url );

=cut

sub fetch_hosts {
    my ( $self, %opts ) = @_;
    return ( 'codeload.github.com', Provisioner::Utils::host_of( $opts{server_url} // $DEFAULT_SERVER_URL ) );
}

=head2 $recipe->cache_classes()

A tarball that codeload serves for a full commit SHA never changes, and
neither does the asset of a GitHub release.

Returns a list of hash references, each with C<class> and C<pattern>.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    my ($self) = @_;
    return ( $self->github_release_classes(), { class => 'immutable', pattern => 'codeload\.github\.com/[^/]+/[^/]+/[^/]+/[0-9a-f]{40}$' } );    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
}

1;

package Provisioner::Recipe::cpanmirror;

#ABSTRACT: Mirror the newest release of each CPAN distribution, and keep a darkpan beside it.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use Trog::Patterns();

=head1 NAME

Provisioner::Recipe::cpanmirror - a guest that holds a copy of CPAN, and a
darkpan that our own distributions are uploaded to.

=head1 CONFIGURATION

    cpan.test.test:
        cpanmirror:
            darkpan:
                uploaders:
                    - name: someone
                      password: secret:darkpan/someone/password

=head1 DESCRIPTION

This recipe keeps two repositories in the layout of CPAN, and serves both over
HTTP and HTTPS:

=over 4

=item * B<The mirror>, at C<path>.  C<minicpan> from L<CPAN::Mini> copies the
newest release of each distribution from C<remote>, on the schedule in
C<refresh>.  A program that reads every distribution of CPAN, such as an index
of its POD, reads this copy and not the servers of MetaCPAN.

=item * B<The darkpan>, at C<< darkpan.path >>.  It holds the distributions
that the uploaders in C<< darkpan.uploaders >> upload, with an index of their
own.  L<OrePAN2::Server> takes each upload.

=back

=head2 What the mirror holds, and what it does not

CPAN::Mini copies only the newest release of each distribution, and it leaves
out the tarballs of perl itself.  That is a small part of a full mirror, for
which the guide to mirroring CPAN gives about 38 GB.  Measure a synced spool
with C<du> before you size a disk by it.  An install that names an older version, such as
C<Module@1.02>, cannot find it here.  So a guest that installs from this mirror
must not pin an older release.

C<require_free_gb> defaults to 10.  The guest test fails on a disk with less
free space than that, which leaves the 40 GB default of the C<vm> recipe
enough.

=head2 Publishing to the darkpan

An upload goes over HTTPS to C</authenquery>, with the name and the password of
an uploader.  L<CPAN::Uploader> speaks that protocol, so C<dzil release> can
publish here.  Give the private distribution a configuration of PAUSE of its
own, so that it cannot reach the real PAUSE:

    ; dist.ini
    [UploadToCPAN]
    upload_uri     = https://cpan.test.test/authenquery
    pause_cfg_file = .pause-darkpan

    # ~/.pause-darkpan
    user     someone
    password the password of the uploader

CPAN::Uploader checks the certificate of the guest.  nginx brings in
letsencrypt, and an upload works once letsencrypt has a certificate for the
domain.  A guest that could not get one keeps a self-signed certificate, and
each upload to it fails.

C<[CheckPrereqsIndexed]> asks the index of the real CPAN.  A distribution that
needs a module that only the darkpan has must leave that plugin out.

Anyone who can reach the guest can read the darkpan.  Only an upload needs a
password.  The upload application takes the file that CPAN::Uploader sends,
under a plain file name, and nothing else.  The server of OrePAN2 can also
fetch a git or http URL, or copy a file of the guest, when a request names one.
The application refuses those requests, because the darkpan is public.

To install from the darkpan, give cpanm both repositories, the darkpan first:

    cpanm --mirror http://cpan.test.test/darkpan --mirror http://cpan.test.test/CPAN --mirror-only Private::Module

=head2 The first sync does not block the build

As with L<Provisioner::Recipe::aptmirror>, the sync is a systemd unit, and the
fragment starts it without a wait.  A new mirror is empty until its first sync
finishes.  C<< curl http://<mirror>/mirror-status >> gives the time of the last
sync that finished, and a 404 before the first one.  The makefile, the cron
entry and an operator all start the same unit, and systemd does not run two
copies of it at once.

=head2 A spool on a share

Mount a share at C<spool> with L<Provisioner::Recipe::mounts>.  The sync starts
only after the spool is mounted, by the C<RequiresMountsFor> in its unit.  For a
local path that does nothing.

The recipe gives the spool to the account C<cpanmirror>.  The owner of a file is
a number, and a share keeps the number and not the name.  A guest makes its
accounts in the order of its targets, so a rebuild that adds a recipe can give
the number of C<cpanmirror> to another account, and the copy with it.  The sync
then cannot write.

An NFS export that maps every client to one account does not depend on those
numbers.  On such an export, set C<own_spool> to false.  The recipe then makes
the directories of the spool as root, and gives nothing away, because a
C<chown> there fails or does nothing.  The export decides who may write.

It still makes those directories writable by every account, with mode 0777.
Before it writes, minicpan refuses a mirror unless the C<-w> of perl says that
it can write there.  That test reads the mode bits, and does not ask the server.  On
the export, the directories belong to the one account, and not to
C<cpanmirror>, so with any narrower mode minicpan refuses a mirror that the
server would let it write.  The mode grants nothing that the export does not
already grant, because every client writes as that one account.

=head2 What a rebuild keeps

The darkpan, and nothing else.  Its distributions exist nowhere but here, so
C<remote_files> salvages F</var/lib/darkpan>, and C<restores> puts it back.
The mirror is a copy of CPAN, and a rebuilt mirror syncs again.  Its spool is
outside C<install_dir> for the reason that aptmirror gives.

=head2 What other recipes serve beside it

Both server blocks of the vhost include each F</etc/nginx/cpanmirror.d/*.conf>.
A recipe that serves something from the same name, such as the MCP server of
L<Provisioner::Recipe::perldocmcp>, writes its C<location> there, and needs no
vhost of its own to collide with this one.

=head2 The firewall

ufw denies outgoing traffic.  The application profile of nginx opens ports 80
and 443 in both directions, and that is what lets the sync reach C<remote>.
So the schema refuses a C<remote> that names any other port.

=head1 METHODS

=head2 $recipe->is_multi_tenant()

False.  A machine holds one mirror and one darkpan, each at a fixed path, with
one unit for each.

Returns 0.

    my $shared = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

# Where the upload application keeps the darkpan, and the file of uploaders that
# it reads.  Fixed, because remote_files gets no configuration.  perldocmcp
# indexes the darkpan, and reads its directory here.
our $DARKPAN_DIR = '/var/lib/darkpan';
my $USERS_FILE = '/etc/cpanmirror/darkpan.users';

# An http or https URL with no port and no user info: see "The firewall".
my $REMOTE = qr{\A https?:// [[:alnum:].-]+ (?: / [^\s'"\\]* )? \z};

# One line, because the file of uploaders holds one uploader on each line.
my $ONE_LINE = qr/\A [^\n]+ \z/;

=head2 $recipe->args()

C<bin/recipes cpanmirror> shows each argument, its default and its description.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            remote => {
                type        => 'string',
                default     => 'https://www.cpan.org/',
                pattern     => "$REMOTE",
                description => 'The CPAN mirror to copy from, over http or https on the default port.  The firewall of the guest opens no other port for the sync.',
            },
            spool => {
                type        => 'string',
                default     => '/var/spool/cpanmirror',
                pattern     => "$Trog::Patterns::UNQUOTED_PATH",
                description => 'Where the copy lives.  Outside install_dir on purpose: the data target walks install_dir recursively on every provision.',
            },
            own_spool => {
                type        => 'boolean',
                default     => 1,
                description => 'Give the spool to the account of the sync.  Set it false for a share that ignores ownership, such as an NFS export that maps every client to one account.',
            },
            path => {
                type        => 'string',
                default     => '/CPAN',
                pattern     => "$Trog::Patterns::UNQUOTED_PATH",
                description => 'The URL path that the mirror is served under.',
            },
            refresh => {
                type        => 'string',
                default     => '41 3 * * *',
                pattern     => "$Trog::Patterns::CRON_SCHEDULE",
                description => 'The cron schedule of the sync, in the five usual fields.  The guide to mirroring CPAN asks a mirror to sync once or twice a day.',
            },
            require_free_gb => {
                type        => 'integer',
                default     => 10,
                minimum     => 0,
                description => 'The free space, in GB, that the guest test asks for under the spool.  Zero turns the check off.',
            },
            ipv6 => {
                type        => 'boolean',
                default     => 1,
                description => 'Listen on IPv6 as well.',
            },
            backlog => {
                type        => 'integer',
                default     => 32768,
                minimum     => 0,
                description => 'The listen() backlog of the vhost.',
            },
            darkpan => {
                type                 => 'object',
                default              => {},
                additionalProperties => 0,
                properties           => {
                    path => {
                        type        => 'string',
                        default     => '/darkpan',
                        pattern     => "$Trog::Patterns::UNQUOTED_PATH",
                        description => 'The URL path that the darkpan is served under.',
                    },
                    max_upload_mb => {
                        type        => 'integer',
                        default     => 64,
                        minimum     => 1,
                        description => 'The largest upload, in MB, that nginx passes to the upload application.',
                    },
                    uploaders => {
                        type        => 'array',
                        default     => [],
                        description => 'The accounts that may upload to the darkpan.  With none, the darkpan takes no upload.',
                        items       => {
                            type                 => 'object',
                            required             => [qw{name password}],
                            additionalProperties => 0,
                            properties           => {
                                name     => { type => 'string', pattern => "$Trog::Patterns::ACCOUNT_NAME", description => 'The name that the uploader gives, as the user of its PAUSE configuration.' },
                                password => { type => 'string', pattern => "$ONE_LINE", 'x-secret' => 1, description => 'The password of the uploader.  One line, because the file of uploaders holds one uploader on each line.' },
                            },
                        },
                    },
                },
            },
        },
    );
}

=head2 $recipe->required_recipes()

C<nginx>, which serves both copies and takes uploads, and which brings in ufw
and letsencrypt.  C<cron>, which installs F<cpanmirror.cron> as
F</etc/cron.d/cpanmirror>.  C<perl>, which installs L<OrePAN2::Server> and
Starman for the upload application.

Returns a list of pairs, from the name of each required recipe to a code
reference that takes the options of this recipe and returns the options of
that one.

    my %required = $recipe->required_recipes();
    my %nginx    = $required{nginx}->( domain => 'cpan.test.test' );

=cut

sub required_recipes {
    return (
        nginx => sub { my (%opts) = @_; return ( sites => [ $opts{domain} ] ) },
        cron  => sub { return ( files     => { cpanmirror => 'cpanmirror.cron' } ) },
        perl  => sub { return ( cpan_deps => [ { install => [qw{Starman OrePAN2::Server}] } ] ) },
    );
}

=head2 $recipe->template_files()

The configuration of minicpan, the unit of the sync, the cron entry, the
vhost, and the upload application with its unit and its file of uploaders.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'cpanmirror.minicpanrc.tt'      => 'cpanmirror.minicpanrc',
        'cpanmirror.service.tt'         => 'cpanmirror.service',
        'cpanmirror.cron.tt'            => 'cpanmirror.cron',
        'cpanmirror.nginx.conf.tt'      => 'cpanmirror.nginx.conf',
        'cpanmirror.darkpan.psgi.tt'    => 'cpanmirror.darkpan.psgi',
        'cpanmirror.darkpan.service.tt' => 'cpanmirror.darkpan.service',
        'cpanmirror.darkpan.users.tt'   => 'cpanmirror.darkpan.users',
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest: F<cpanmirror.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('cpanmirror.tt') }

=head2 $recipe->enrich(%opts)

Adds C<darkpan_dir> and C<users_file>, the paths that the upload application
uses, for the templates.

Returns C<%opts> with both added.

    my %opts = $recipe->enrich( domain => 'cpan.test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    return ( %opts, darkpan_dir => $DARKPAN_DIR, users_file => $USERS_FILE );
}

=head2 $recipe->remote_files($install_dir, $domain)

The darkpan, which holds the only copy of each distribution that was uploaded
to it.  It ignores both arguments.

Returns the pair F</var/lib/darkpan/> and C<darkpan/>.

    my %files = $recipe->remote_files( '/opt/domains', 'cpan.test.test' );

=cut

sub remote_files {
    my ( $self, undef, undef ) = @_;
    return ( "$DARKPAN_DIR/" => 'darkpan/' );
}

=head2 $recipe->restores(%opts)

Puts the salvaged darkpan back at F</var/lib/darkpan>.  The C<data> target does
this before the target of this recipe runs, and the fragment then gives it to
the account of the darkpan.

C<%opts> must hold C<install_dir> and C<domain>.

Returns the pair F</var/lib/darkpan> and a hash reference whose C<from> is the
salvaged directory.

    my %restores = $recipe->restores( install_dir => '/opt/domains', domain => 'cpan.test.test' );

=cut

sub restores {
    my ( $self, %opts ) = @_;
    return ( $DARKPAN_DIR => { from => "$opts{install_dir}/$opts{domain}/darkpan" } );
}

1;

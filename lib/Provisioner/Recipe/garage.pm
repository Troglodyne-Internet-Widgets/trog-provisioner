package Provisioner::Recipe::garage;

#ABSTRACT: Install and configure the Garage S3-compatible object store.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use Crypt::PRNG();

use parent qw{Provisioner::Recipe};

use HTTP::Tiny;
use Cpanel::JSON::XS();

# The version to use when the tag list cannot be read.  It must be a published
# release, because the guest dies on a 404 for any other version.
our $FALLBACK_VERSION = 'v2.4.1';

# What latest_version found; see its POD.
our $LATEST;

my $TAGS = 'https://api.github.com/repos/deuxfleurs-org/garage/tags';

=head1 Provisioner::Recipe::garage

=head2 CONFIGURATION

    somedomain:
        garage:
            version: latest
            data_dir: /var/lib/garage/data
            metadata_dir: /var/lib/garage/meta
            replication_factor: 1
            s3_region: garage
            api_port: 3900
            rpc_port: 3901
            web_port: 3902
            admin_port: 3903
            zone: dc1
            capacity: 1G
            buckets:
                - my-bucket
                - another-bucket

=head2 DESCRIPTION

Installs and configures L<Garage|https://garagehq.deuxfleurs.fr/>, a small
S3-compatible object store that can run on many nodes.

The recipe downloads the statically linked garage binary from
garagehq.deuxfleurs.fr and installs a systemd service.  It writes
C</etc/garage.toml>.  It then runs C<garage_init.sh>, which applies a
single-node layout and makes the buckets that you name.  A cron job takes a
snapshot of the metadata every night.

The packages that garage needs come from the distribution subclass.  See
L<Provisioner::Recipe::Ubuntu::garage>.

=head3 Surviving a rebuild

A rebuild keeps the objects under C<data_dir> and the newest metadata snapshot.
The new node starts with its buckets and their contents, not as an empty
cluster with a new layout.  See C<remote_files> and C<restores> in
L<Provisioner::Recipe>.

C<data_dir> and C<metadata_dir> are C<garage:garage> 0750.  A restore does not
leave them owned by garage, so the fragment changes the owner back after it.
C<garage.service> sets C<UMask=0027>, which is narrower than the systemd
default.

Only the default paths are salvaged.  C<remote_files> does not get the domain
configuration.  If a node keeps its data in another place, the fetch finds
nothing, and you must add that path to the backup targets.  C<restores> gets
the configuration, so the restore uses the configured paths.

=head1 METHODS

=cut

# The newest stable garage release, as its tag, such as C<v2.4.1>.
#
# It reads the tag list on GitHub, not the releases, because that repository is
# a mirror with no releases.  If GitHub does not answer, it warns and returns
# C<$FALLBACK_VERSION>.  Without the warning, an older garage than you asked for
# goes unnoticed.
#
# The answer stays in C<$LATEST> until the process ends.  So every guest that
# one run of C<bin/new_config> builds gets the same version from one request.
# @returns Str  the tag of the release
# @example my $version = Provisioner::Recipe::garage->latest_version();
sub latest_version {
    return $LATEST if defined $LATEST;

    my $res  = HTTP::Tiny->new( timeout => 10 )->get( $TAGS, { headers => { 'Accept' => 'application/vnd.github+json' } } );
    my $tags = $res->{success} ? eval { Cpanel::JSON::XS::decode_json( $res->{content} ) } : undef;

    # The list is newest first, and it also holds -rc, -beta and -internal
    # tags, which are not stable.
    my ($newest) = grep { m{\Av\d+[.]\d+[.]\d+\z} } map { ref $_ eq 'HASH' && defined $_->{name} ? $_->{name} : () } @{ ref $tags eq 'ARRAY' ? $tags : [] };
    return $LATEST = $newest if defined $newest;

    warn "garage: could not read the release tags from $TAGS, falling back to $FALLBACK_VERSION\n";
    return $LATEST = $FALLBACK_VERSION;
}

=head2 $recipe->guest_secrets($install_dir, $domain)

C</etc/garage.rpc_secret>, the 32-byte hex secret that the nodes of a cluster
use to authenticate to each other.  C<bin/provision> puts it on the guest from
the secret store, and C<rpc_secret_file> in C<garage.toml> names it.

So it is the same secret for every provision.  A new one is a rotation, and
the rest of the cluster stops talking to this node.  It is also never in the
domain directory, which goes into every backup.  See C<guest_secrets> in
L<Provisioner::Recipe>.

=over 4

=item install_dir - Str - the directory of the domains on the guest

=item domain - Str - the domain, which names the secret in the store

=back

Returns one pair, from the path on the guest to a hash reference with C<ref>,
the reference in the secret store, C<generate>, a sub that makes a new secret,
C<owner> and C<mode>.

    my %files = $recipe->guest_secrets( '/opt/domains', 'test.test' );

=cut

sub guest_secrets {
    my ( $self, $install_dir, $domain ) = @_;

    return (
        '/etc/garage.rpc_secret' => {
            ref      => "secret:garage/$domain-rpc-secret/password",
            generate => sub { Crypt::PRNG::random_bytes_hex(32) },
            owner    => 'garage:garage',
            mode     => '0600',
        },
    );
}

=head2 $recipe->restores(%opts)

Puts C<data_dir> and the F<snapshots> directory under C<metadata_dir> back from
the salvage of the domain, under C<install_dir> and C<domain> of C<%opts>.  The
two directories default to those of the schema, because C<required_recipes>
calls this before validation.

Returns two pairs, from each path on the guest to a hash reference whose
C<from> is the path of the salvage.

    my %restores = $recipe->restores( install_dir => '/opt/domains', domain => 'test.test' );

=cut

sub restores {
    my ( $self,        %opts )   = @_;
    my ( $install_dir, $domain ) = @opts{qw{install_dir domain}};

    # Defaulted here as well as in args, because required_recipes calls this
    # before validation, with only what the domain wrote.
    my $data     = $opts{data_dir}     // '/var/lib/garage/data';
    my $metadata = $opts{metadata_dir} // '/var/lib/garage/meta';

    return (
        $data                 => { from => "$install_dir/$domain/garage/data" },
        "$metadata/snapshots" => { from => "$install_dir/$domain/garage/snapshots" },
    );
}

=head2 rate_limits()

The ports that the application profile of ufw opens, 3900 to 3903, each at a
limit of 1024.  It takes no options, so the limits do not follow a port that
the configuration moves.

Returns a list of pairs, from each port to its limit.

    my %limits = $recipe->rate_limits();

=cut

sub rate_limits {

    # The ports that templates/files/ufw.garage.tt opens.
    return ( 3900 => 1024, 3901 => 1024, 3902 => 1024, 3903 => 1024 );
}

=head2 $recipe->jails(%opts)

A jail that bans a host that asks the S3 API or the admin API with a key or a
token that garage does not know.  garage logs each refusal to the journal:

    2026-09-19T16:19:53.523536Z  INFO garage_api_common::generic_server: error 403 Forbidden, Forbidden: No such key: GKbogus0000000000000000000 in response to 192.168.122.57:53962 (key GKbogus0000000000000000000) GET /

and C<Invalid bearer token> in place of C<No such key> on the admin API.

The jail watches C<api_port> and C<admin_port> of C<%opts>, which default to
3900 and 3903.

Returns one pair, from C<garage-auth> to the settings of the jail.

    my %jails = $recipe->jails( api_port => 3900, admin_port => 3903 );

=cut

sub jails {
    my ( $self, %opts ) = @_;

    # Defaulted here as well as in args, as restores does.
    my @ports = ( $opts{api_port} // 3900, $opts{admin_port} // 3903 );

    return (
        'garage-auth' => {
            filter       => '',
            backend      => 'systemd',
            journalmatch => '_SYSTEMD_UNIT=garage.service',
            port         => join( ',', @ports ),
            failregex    => 'error 403 Forbidden, Forbidden: (?:No such key|Invalid bearer token)\b.* in response to <HOST>:\d+',
        },
    );
}

=head2 $recipe->is_multi_tenant()

False.  The endpoints this node answers on are one domain's: C<root_domain> is
C<.s3.E<lt>domainE<gt>> and C<.web.E<lt>domainE<gt>> in the single
F</etc/garage.toml> it reads.  A second domain would not be served beside the
first, it would take its place.

Returns 0.

    my $shared = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

=head2 $recipe->args()

The RPC secret is not configured here.  See C<guest_secrets>.

=over 4

=item C<version> (optional, default C<latest>)  The garage release tag to
download, or C<latest> for the newest stable one.  C<enrich> looks that up.

=item C<data_dir> (optional, default C</var/lib/garage/data>)

=item C<metadata_dir> (optional, default C</var/lib/garage/meta>)

=item C<replication_factor> (optional, default C<1>)  1 for a single node.

=item C<s3_region> (optional, default C<garage>)

=item C<api_port> (optional, default C<3900>)  The S3 API port.

=item C<rpc_port> (optional, default C<3901>)  The RPC port between nodes.

=item C<web_port> (optional, default C<3902>)  The S3 static web port.

=item C<admin_port> (optional, default C<3903>)  The admin API port.

=item C<zone> (optional, default C<dc1>)  The zone name for the layout.

=item C<capacity> (optional, default C<1G>)  The storage capacity for the layout.

=item C<nofile_limit> (optional, default C<65536>)  C<LimitNOFILE> for the systemd unit.

=item C<buckets> (optional)  The bucket names to make after garage starts.

=back

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

# latest, or the tag of a release.
my $VERSION_TAG = qr/\A (?: latest | v [[:digit:]]+ [.] [[:digit:]]+ [.] [[:digit:]]+ ) \z/;

sub args {
    my $self = shift;
    return (
        type       => 'object',
        properties => {
            version            => { type => 'string',  default => 'latest', pattern => "$VERSION_TAG" },
            data_dir           => { type => 'string',  default => '/var/lib/garage/data' },
            metadata_dir       => { type => 'string',  default => '/var/lib/garage/meta' },
            replication_factor => { type => 'integer', default => 1 },
            s3_region          => { type => 'string',  default => 'garage' },
            api_port           => { type => 'integer', default => 3900, minimum => 1024 },
            rpc_port           => { type => 'integer', default => 3901, minimum => 1024 },
            web_port           => { type => 'integer', default => 3902, minimum => 1024 },
            admin_port         => { type => 'integer', default => 3903, minimum => 1024 },
            zone               => { type => 'string',  default => 'dc1' },
            capacity           => { type => 'string',  default => '1G' },
            nofile_limit       => { type => 'integer', default => 65536 },
            buckets            => {
                type    => 'array',
                default => [],
                items   => { type => 'string' },
            },
        },
    );
}

=head2 $recipe->enrich(%opts)

Changes a C<version> of C<latest> into the current release.  This is not in
C<args>, so C<bin/recipes>, C<bin/new_guest> and the tests can ask what this
recipe takes without a network request.

Returns the options, as a list of pairs.

    my %opts = $recipe->enrich( version => 'latest' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    $opts{version} = $self->latest_version() if $opts{version} eq 'latest';

    return %opts;
}

=head2 template_files()

The configuration, the unit, the script that sets up the layout and the
buckets, and the snapshot script with its cron file and the logrotate rule of
its log.  It takes no list of
recipes.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'garage.toml.tt'               => 'garage.toml',
        'garage.service.tt'            => 'garage.service',
        'garage_init.sh.tt'            => 'garage_init.sh',
        'garage.snapshot.sh.tt'        => 'garage-snapshot.sh',
        'garage.snapshot.cron.tt'      => 'garage-snapshot.cron',
        'garage.snapshot.logrotate.tt' => 'garage-snapshot.logrotate',
    );
}

=head2 $recipe->required_recipes()

C<cron>, which installs F<garage-snapshot.cron> as F</etc/cron.d/garage-snapshot>.

Returns one pair, from C<cron> to a sub that returns its options.

    my %required = $recipe->required_recipes();

=cut

sub required_recipes {
    return ( cron => sub { return ( files => { 'garage-snapshot' => 'garage-snapshot.cron' } ) } );
}

=head2 $recipe->remote_prepare($install_dir, $domain)

Returns C<garage-snapshot.sh>, which the guest runs before the fetch.  The
metadata says which object is which, so a rebuild needs a snapshot that matches
the objects fetched with it.  The nightly snapshot is older than they are.
It takes no arguments of its own.

    my @commands = $recipe->remote_prepare();

=cut

sub remote_prepare {
    return ('/usr/local/sbin/garage-snapshot.sh');
}

=head2 $recipe->remote_files($install_dir, $domain)

The objects, F</var/lib/garage/data/>, and the metadata snapshots,
F</var/lib/garage/meta/snapshots/>.  Always the default directories, because
the callers do not pass C<data_dir>.  See L</Surviving a rebuild>.

=over 4

=item install_dir - Str - the directory of the domains on the guest

=item domain - Str - the domain

=back

Returns two pairs, from each path on the guest to its path in the salvage.

    my %path_map = $recipe->remote_files( '/opt/domains', 'test.test' );

=cut

sub remote_files {
    my ( $self, undef, undef ) = @_;

    # The objects, and a snapshot of the metadata.  A snapshot, not the metadata
    # itself, because a copy of a live LMDB database has torn pages and
    # restores as if it were good.
    #
    # Always the default directories.  bin/new_config builds the object from the
    # provisioner options only, and backupdestination calls this on the class
    # name, so neither passes data_dir.  An operator who moves either directory
    # must name it in the backup targets.  See "Surviving a rebuild" above.
    return (
        '/var/lib/garage/data/'           => 'garage/data/',
        '/var/lib/garage/meta/snapshots/' => 'garage/snapshots/',
    );
}

=head2 tests()

Returns a list of the test templates that run on the guest: F<garage.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{garage.tt};
}

=head2 $recipe->fetch_hosts()

C<garagehq.deuxfleurs.fr>, which serves garage's binaries.  Not
C<api.github.com>: the version is looked up by C<bin/new_config>, not by the
guest.

Returns the host name.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    return ('garagehq.deuxfleurs.fr');
}

=head2 $recipe->cache_classes()

A published release is that release for good.  The tag list is not: it is what
says which release is current, and C<latest_version> reads it every build.

Returns two hash references, each with C<class> and C<pattern>, the pattern of
nginx for the URLs of that class.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    return (
        { class => 'immutable', pattern => 'garagehq\\.deuxfleurs\\.fr/_releases/' },    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
        { class => 'index',     pattern => 'api\\.github\\.com/' },                      ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
    );
}

1;

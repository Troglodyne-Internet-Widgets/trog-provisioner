package Provisioner::Recipe::matrix;

#ABSTRACT: Install and configure a Matrix Synapse homeserver.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};
use Role::Tiny::With;

use Crypt::PRNG();
use List::Util();
use MIME::Base64();

use Provisioner::Cookbook();
use Provisioner::Recipe::nginx();

my $ED25519_KEY_ID = qr/\A ed25519: \w+ \z/;
my $KEY_BASE64     = qr{\A [[:alnum:]+/]{43} \z};
my $ROOM_ALIAS     = qr/\A [^#:]+ \z/;

=head1 Provisioner::Recipe::matrix

=head2 CONFIGURATION

    somedomain:
        matrix:
            server_name: matrix.example.test
            admin_user: admin
            admin_password: somepassword
            smtp_host: smtp.example.test
            smtp_port: 465
            smtp_user: notifications@example.test
            smtp_pass: smtp_password
            smtp_from: notifications@example.test

=head2 DESCRIPTION

Installs and configures a Matrix Synapse homeserver behind nginx, with the
ketesa admin web interface and Element Web, a client in the browser.

C<server_name> is the identity of the homeserver.  Every account is
C<@user:$server_name>, every room alias ends in C<:$server_name>, and other
servers know this one by that name and its signing key.  It cannot change
after the first start, so the recipe has no default for it.  To take over an
existing homeserver, give the name that it already has.  It cannot be the
domain, C<www.$domain> or an alias of the domain, because the vhost of the
domain answers for those, and the homeserver has a vhost of its own.

=head2 The names of the guest

=over 4

=item * The domain and its aliases serve a page with a link to Element.
C<nginxproxy> serves it from F<www/index.html> in the domain directory, and
sends the rest to synapse.

=item * C<matrix.$domain> is the vhost of the homeserver, in
F<matrix.nginx.conf>.  It serves synapse on 443 and on 8448, the port of
federation.  It answers for C<server_name> too, and serves the two well-known
documents there.  C<server_name> is the name that clients and other servers
use: C</.well-known/matrix/server> says C<$server_name:8448>, and
C</.well-known/matrix/client> says C<https://$server_name:8448>, which is the
C<public_baseurl> of synapse.

=item * C<admin.matrix.$domain> serves the admin interface, and
C<element.matrix.$domain> serves Element, which starts at the homeserver,
C<https://$server_name:8448>.  Both are downloaded from their GitHub releases
on every provision.

=back

The certificate of the domain covers C<matrix.$domain>,
C<admin.matrix.$domain> and C<element.matrix.$domain>, because they are the
C<subdomains> of this recipe.
C<server_name> is on it when it is in the zone of the domain, or in a zone that
an account of L<Provisioner::Recipe::registrar> lists.

=head2 Behind a relay

When the C<nginx> of the domain names a C<relay>, this recipe hands C<nginx>
these C<public_names>: the domain and each of its aliases, for the page,
C<server_name>, for the vhost of the homeserver, and each of the
C<subdomains>, for its own vhost.  So C<matrix.$domain> reaches the homeserver
through the relay as it does without one.  The admin interface is
public as the admin API that it calls is, through C<server_name> on 8448.  The
relay passes them through on 443.  C<server_name> also has the port 8448,
mapped to 8449, so the relay
passes it alone through on 8448 to 8449 of the guest.  The vhost of the
homeserver listens there, with the PROXY protocol.  See
L<Provisioner::Recipe::nginx/Ports of its own>.

ufw lets only the networks of the C<proxy_from> of nginx reach 8449, through
the profile C<matrix-relay> and its file in F</etc/ufw/ingress.d>, as nginx does
for 8443.  A client anywhere else has no PROXY header to send, so its
connection only fills the error log.  8448 stays open to every host, because
other servers federate with this one there.

If C<server_name> is in no zone that the guest can publish and certify,
C<nginx> publishes and certifies C<public.matrix.$domain> in its place.  Then
the operator points C<server_name> at the relay by hand, and the certificate of
the guest does not cover it until it does.  See
L<Provisioner::Recipe::nginx/Names that reach the guest through a proxy>.

=head2 Taking over a homeserver

A homeserver is three things: its signing key, its database and its media
store.  To move one that this recipe did not build onto a guest, put all three
in place before the first build.  Give C<server_name> the name that the old
server has.

=over 4

=item 1. Stop synapse on the old server, so that the database and the media
store do not change while you copy them.

=item 2. Put the signing key of the old server into the secret store.  It is
the file that C<signing_key_path> in the old F<homeserver.yaml> names, one line
of the form C<ed25519 $version $seed>:

    bin/add_secret --group matrix --title $domain-signing-key --stdin < homeserver.signing.key

Add C<--overwrite> if an earlier build already generated a key there.

=item 3. Copy the database into the data directory of the domain, which is
C<$data_source/$domain> on the machine that runs this tool.  See C<data_dir> in
L<Provisioner::Cookbook>.  It goes to F<matrix/homeserver.db> there.  On the old
server, make the copy with the backup command of sqlite3, which writes one
consistent file, and move that file there:

    sqlite3 /path/to/old/homeserver.db ".backup '/path/to/copy/homeserver.db'"

=item 4. Copy the contents of the old C<media_store_path> into F<matrix/media/>
in the same directory.

=item 5. If the old server had keys before its current one, give their public
halves in C<old_signing_keys>, as the C<old_verify_keys> of the old server's
C</_matrix/key/v2/server> lists them.  Synapse keeps publishing them, so other
servers can still check the events that they signed.

=back

The data target brings F<matrix/> onto the guest, and C<restores> moves it to
C<$install_dir/matrix.$domain>, where synapse reads it.  That is the path of a
salvage from a guest that this recipe built.

The recipe takes sqlite3 only.  Synapse's C<synapse_port_db> moves a database
from sqlite3 to PostgreSQL, and synapse ships no tool for the other direction.
So a homeserver on PostgreSQL cannot be taken over.

F<matrix_check_signing_key> reads the newest events that accounts of
C<server_name> sent.  If there are some, and none of them carries a signature
under the ID of the key in the store or of a key in C<old_signing_keys>, the
check fails.  That combination is a restored database with a new key, usually
because step 2 was missed.  Other servers would see a known name with a key
they do not know.  The unit of synapse that the recipe installs runs the check
before every start, so a start by the package, by a reboot or by hand does not
happen either.  The build runs it too, and stops with a message.  Put the right
key in the store, and build again.

The package names are in the subclass for each distribution, for example
L<Provisioner::Recipe::Ubuntu::matrix>.

=cut

# The port of federation, and of the client API at public_baseurl.
our $FEDERATION_PORT = 8448;

# Whether the nginx of $domain sends its public names through a relay.  Not
# relay_of() of Provisioner::Recipe::nginx, which also counts a guest that is
# its own relay: there the stream proxy of the relay would listen on 8448,
# where synapse listens.
my sub relayed ($domain) {
    return defined( ( Provisioner::Cookbook->domain_config($domain)->{nginx} // {} )->{relay} );
}

# The port of the guest where the relay passes federation through, with the
# PROXY protocol.
our $PASSTHROUGH_PORT = 8449;

=head2 $recipe->required_recipes(%opts)

C<nginx>, with C<matrix.$domain>, C<admin.matrix.$domain> and
C<element.matrix.$domain> in C<sites>, and the C<public_names> of
L</Behind a relay> when the domain has a relay.

C<nginxproxy>, with a vhost on port 80 that redirects to SSL, and a vhost on
port 443 that serves the page from F<www> and proxies the rest to synapse on
C<127.0.0.1:8008>.  nginx does not cache the C<_matrix> and C<_synapse/client>
paths.

=over 4

=item opts - HASH - the options of the recipe, with C<domain>

=back

Returns each required recipe mapped to a sub that returns the options for it,
as a list of pairs.

    my %required = $recipe->required_recipes( domain => 'test.test', server_name => 'chat.test.test' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    my $ipv6   = $opts{ipv6} // 1;
    my $domain = $opts{domain};
    return (
        nginx => sub {
            my @sites = map { "$_.$domain" } $self->subdomains();
            return ( sites => [@sites] ) unless relayed($domain);
            my %ours    = map  { $_ => 1 } @sites, $opts{server_name} // ();
            my @aliases = grep { !$ours{$_} } @{ Provisioner::Cookbook->alias_map()->{$domain} // [] };
            return (
                sites        => [@sites],
                public_names => {
                    ( map { $_ => { vhost => $domain } } $domain, @aliases ),
                    ( map { $_ => { vhost => $_ } } @sites ),
                    ( defined $opts{server_name} ? ( $opts{server_name} => { vhost => "matrix.$domain", ports => { $FEDERATION_PORT => $PASSTHROUGH_PORT } } ) : () ),
                },
            );
        },
        nginxproxy => sub {
            (
                vhosts => {
                    80  => { ssl_redirect => 1, ipv6 => $ipv6 },
                    443 => {
                        ssl            => 1,
                        proxy_uri      => 'http://127.0.0.1:8008',
                        static_dir     => 'www',
                        nocache_prefix => '^~ /(_matrix|_synapse/client)/',
                        ipv6           => $ipv6,
                    },
                },
            )
        },
    );
}

=head2 $recipe->listens()

synapse on 8008, on 127.0.0.1 and on ::1, for clients and for federation both.

Returns the two claims, as a list of strings.

    my @claims = $recipe->listens();

=cut

sub listens {
    return qw{127.0.0.1:8008 [::1]:8008};
}

=head2 $recipe->rate_limits(%opts)

8448, where the vhost of the homeserver serves federation, at the limit that
C<nginx> gives 443.  Behind a relay, also the port where the relay passes 8448
through.  See L</Behind a relay>.  The ufw profile C<matrix-homeserver> opens
8448 to every host, and C<matrix-relay> opens the other port to the networks of
C<proxy_from> alone.

=over 4

=item opts - HASH - the options of the recipe, with C<domain>

=back

Returns each port mapped to its limit, as a list of pairs.

    my %limits = $recipe->rate_limits( domain => 'test.test' );

=cut

sub rate_limits {
    my ( $self, %opts ) = @_;
    my %limits = Provisioner::Cookbook->load('nginx')->rate_limits();
    return ( $FEDERATION_PORT => $limits{443}, relayed( $opts{domain} ) ? ( $PASSTHROUGH_PORT => $limits{443} ) : () );
}

=head2 $recipe->is_multi_tenant()

False.  One synapse is one homeserver, and C<server_name> is the identity that
it federates under.  It cannot hold two of them.  The public base URL, the
database and the media store all follow from it.  So a second domain on the
guest does not join this homeserver.  It replaces it.

Returns Bool, always false.

    my $bool = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

=head2 $recipe->subdomains()

C<matrix>, which synapse is reached at, and C<admin.matrix> and
C<element.matrix>, which the admin interface and Element are reached at.

Returns the three names, as a list.

    my @names = $recipe->subdomains();

=cut

sub subdomains {
    return qw{matrix admin.matrix element.matrix};
}

=head2 $recipe->args()

The configuration that this recipe takes.  C<bin/recipes> lists it.

Returns the schema, as a list of key and value pairs.

    my %schema = $recipe->args();

=cut

sub args {
    my ($self) = @_;
    return (
        type       => 'object',
        required   => [qw{server_name admin_password smtp_host smtp_user smtp_pass smtp_from}],
        properties => {
            server_name => { type => 'string', description => 'The permanent name of the homeserver, the part after the colon of every account and room alias.  See DESCRIPTION.' },

            redis_password => { type => 'string', 'x-secret' => 1, description => 'Password for the redis the homeserver caches in.  Unset configures the homeserver without one.' },

            old_signing_keys => {
                type                 => 'object',
                default              => {},
                description          => 'The keys that the homeserver signed with before its current one, by key ID.  See Taking over a homeserver.',
                propertyNames        => { pattern => "$ED25519_KEY_ID" },
                additionalProperties => {
                    type       => 'object',
                    required   => [qw{public expired_ts}],
                    properties => {
                        public     => { type => 'string',  pattern => "$KEY_BASE64", description => 'The public half of the key, in base64 without padding, as /_matrix/key/v2/server published it.' },
                        expired_ts => { type => 'integer', minimum => 0,             description => 'When the key stopped signing, in milliseconds since the epoch.' },
                    },
                },
            },

            channels => {
                type        => 'array',
                default     => ['general'],
                description => 'The rooms that each new account joins.  synapse makes a room that does not exist yet.',
                items       => {
                    type        => 'string',
                    pattern     => "$ROOM_ALIAS",
                    description => 'The local part of a room alias, such as general.  The recipe adds the # and the server name.',
                },
            },
            admin_user                 => { type => 'string', default    => 'admin' },
            admin_password             => { type => 'string', 'x-secret' => 1 },
            smtp_host                  => { type => 'string' },
            smtp_port                  => { type => 'integer', default     => 465, minimum => 0, description => 'The port of smtp_host.  The ufw profile matrix-smtp opens it outbound.' },
            smtp_user                  => { type => 'string',  description => 'The login to smtp_host, which is not always an address.' },
            smtp_pass                  => { type => 'string',  'x-secret'  => 1 },
            smtp_from                  => { type => 'string',  format      => 'email', description => 'The address that notices from the homeserver come from.' },
            require_transport_security => { type => 'boolean', default     => 1 },
            smtp_implicit_tls          => { type => 'boolean', default     => 1, description => 'TLS from the first byte, as port 465 speaks it.  Turn it off for a port that offers STARTTLS, such as 587.  synapse calls it force_tls.' },
            ipv6                       => { type => 'boolean', default     => 1 },

            # Off by default, because the operator decides whether to report
            # usage.  See matrix.homeserver.yaml.tt for why synapse needs it.
            report_stats => { type => 'boolean', default => 0 },
            redis_host   => { type => 'string',  default => '127.0.0.1' },
            redis_port   => { type => 'integer', minimum => 1024, default => 6379 },
        },
    );
}

=head2 $recipe->enrich(%opts)

Adds C<federation_port>, 8448, and C<relayed>, true when the domain has a
relay.  Behind a relay, it also adds C<passthrough_port>, where the relay
passes 8448 through, and C<proxy_from>, the networks that may reach that port:
the C<proxy_from> of nginx, which is the set that nginx believes a PROXY header
from.  See L</Behind a relay>.

Adds C<homeserver_names>, the C<server_name> of the vhost of the homeserver:
C<matrix.$domain>, and C<server_name> without a relay.  Behind one, the file
of the proxy that the vhost includes names C<server_name>, so the vhost does
not name it a second time.

=over 4

=item opts - HASH - the validated options of the recipe, with C<domain> and
C<server_name>

=back

Returns the options with those keys added, as a list of key and value pairs.

Dies when C<server_name> is the domain, C<www.$domain> or an alias of the
domain, because the vhost of the domain answers for those.

    my %vars = $recipe->enrich( domain => 'test.test', server_name => 'chat.test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    my $domain = $opts{domain};

    my %of_domain = map { $_ => 1 } $domain, "www.$domain", @{ Provisioner::Cookbook->alias_map()->{$domain} // [] };
    die "matrix: server_name is $opts{server_name}, which the vhost of $domain answers for.  The homeserver needs a name of its own, which can be the name that it already has.\n"
      if $of_domain{ $opts{server_name} };

    $opts{federation_port} = $FEDERATION_PORT;
    $opts{relayed}         = relayed($domain) ? 1 : 0;
    if ( $opts{relayed} ) {
        $opts{passthrough_port} = $PASSTHROUGH_PORT;
        $opts{proxy_from}       = ( Provisioner::Cookbook->domain_config($domain)->{nginx} // {} )->{proxy_from} // [ Provisioner::Recipe::nginx::tunnel_networks( $opts{ip_pool} ) ];
    }
    $opts{homeserver_names} = [ List::Util::uniq( "matrix.$domain", $opts{relayed} ? () : $opts{server_name} ) ];
    return %opts;
}

=head2 $recipe->template_files()

A map from each template to the name of the file that it renders.  It
ignores the loaded recipes that the caller passes.

Returns the map, as a list of pairs.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ($self) = @_;

    return (
        'matrix.register_admin.sh.tt'   => 'matrix_register_admin.sh',
        'matrix.homeserver.yaml.tt'     => 'homeserver.yaml',
        'matrix.log.yaml.tt'            => 'log.yaml',
        'matrix.admin.nginx.tt'         => 'matrix-admin.nginx.conf',
        'matrix.element.nginx.tt'       => 'matrix-element.nginx.conf',
        'matrix.element.config.json.tt' => 'element.config.json',
        'matrix.nginx.tt'               => 'matrix.nginx.conf',
        'matrix.ufw.conf.tt'            => 'matrix_ufw.conf',
        'matrix.synapse.service.tt'     => 'matrix-synapse.service',
        'matrix.index.html.tt'          => 'matrix.index.html',
    );
}

=head2 $recipe->datadirs()

C<matrix>, the directory in the data directory of the domain where the salvaged
homeserver lands.  C<restores> puts it back from there.

Returns the name C<matrix>, as a list.

    my @dirs = $recipe->datadirs();

=cut

sub datadirs {
    return qw{matrix};
}

=head2 $recipe->guest_secrets($install_dir, $domain)

The signing key of the homeserver and the registration shared secret, each
generated once and kept in the secret store.  The signing key is the identity
that the rest of the federation knows this server by.

The signing key is in the format that C<signedjson> writes.  That is the
algorithm, a short version tag that names this key among any others the server
had, and 32 seed bytes in base64 without padding.  It is made here, not on the
guest, because a guest that makes its own makes a new one on every rebuild.

=over 4

=item install_dir - Str - the install directory of the guest

=item domain - Str - the domain

=back

Returns a map from the path of each secret on the guest to its description,
with C<ref>, C<generate>, C<owner> and C<mode>, as a list of pairs.

    my %files = $recipe->guest_secrets( '/srv/domains', 'test.test' );

=cut

sub guest_secrets {
    my ( $self, $install_dir, $domain ) = @_;

    # Under /etc/matrix-synapse, not the domain directory, for two reasons.  A
    # secret placed where the salvage goes back stops restore_state, which does
    # nothing when its destination already holds a file.  And the data recipe
    # carries the domain directory into every backup.
    return (
        "/etc/matrix-synapse/homeserver.signing.key" => {
            ref      => "secret:matrix/$domain-signing-key/password",
            generate => sub {
                my $version = 'a_' . join( '', map { local ($_) = $_; ( 'a' .. 'z', 'A' .. 'Z' )[ Crypt::PRNG::rand(52) ] } 1 .. 4 );
                my $seed    = MIME::Base64::encode_base64( Crypt::PRNG::random_bytes(32), '' );
                $seed =~ s/=+\z//;

                return "ed25519 $version $seed";
            },
            owner => 'matrix-synapse:matrix-synapse',
            mode  => '0600',
        },
        "/etc/matrix-synapse/registration.shared.secret" => {
            ref      => "secret:matrix/$domain-registration-secret/password",
            generate => sub { Crypt::PRNG::random_bytes_hex(32) },
            owner    => 'matrix-synapse:matrix-synapse',
            mode     => '0600',
        },
    );
}

=head2 $recipe->remote_skip()

C<homeserver.signing.key>.  The key comes from the secret store, so it must not
come back off a guest into the domain directory and its backups.

The key lives under F</etc/matrix-synapse>, which is not salvaged.  A guest built
by an older version of this recipe can still have a copy in its domain
directory, and this keeps a rebuild from fetching it.

Returns the pattern, as a list.

    my @patterns = $recipe->remote_skip();

=cut

sub remote_skip {
    return ('homeserver.signing.key');
}

=head2 $recipe->sqlite_dbs(%opts)

F<homeserver.db> in C<$install_dir/matrix.$domain>, which holds every room,
message and account.  Synapse holds it open and writes it in WAL mode, so the
salvage takes the C<.backup> of C<sqlite3>.  See C<sqlite_dbs> in
L<Provisioner::RecipeRole::SQLiteSalvage>.  It holds the hashes of the
passwords and the access tokens, so the copy is private.

It has no owner and no mode, because the C<chown -R> and C<chmod -R> of this
recipe cover it with the rest of the tree.

=over 4

=item opts - HASH - C<install_dir> and C<domain>

=back

Returns one pair, from C<homeserver.db> to the path of the database.

    my %dbs = $recipe->sqlite_dbs( install_dir => '/srv/domains', domain => 'test.test' );

=cut

sub sqlite_dbs {
    my ( $self, %opts ) = @_;
    return ( 'homeserver.db' => { path => "$opts{install_dir}/matrix.$opts{domain}/homeserver.db", private => 1 } );
}

=head2 $recipe->restores(%opts)

Puts the salvaged homeserver back at C<$install_dir/matrix.$domain>.  That is
the media store.  The role puts the database back from the copy in the stage.

=over 4

=item opts - HASH - the options of the recipe, with C<install_dir> and
C<domain>

=back

Returns the destination mapped to where it comes from, as a list of one pair.

    my %restores = $recipe->restores( install_dir => '/srv/domains', domain => 'test.test' );

=cut

sub restores {
    my ( $self,        %opts )   = @_;
    my ( $install_dir, $domain ) = @opts{qw{install_dir domain}};

    # No owner: the fragment chowns the whole tree after it installs synapse.
    return ( "$install_dir/matrix.$domain" => { from => "$install_dir/$domain/matrix" } );
}

=head2 $recipe->remote_files($install_dir, $domain)

The homeserver directory, which is everything this server is, and the stage of
C<sqlite_dbs>.  The database comes down only as the copy in the stage.  A guest
rebuilt without them starts empty.  C<restores> puts them back before synapse
starts.

The admin interface is not salvaged.  The fragment downloads it from its GitHub
release on every provision.

=over 4

=item install_dir - Str - the install directory of the guest

=item domain - Str - the domain

=back

Returns the path on the guest mapped to the path in the data directory, as a
list of one pair.

    my %path_map = $recipe->remote_files( '/srv/domains', 'test.test' );

=cut

sub remote_files {
    my ( $self, $install_dir, $domain ) = @_;

    return (
        "$install_dir/matrix.$domain/" => 'matrix/',
    );
}

=head2 $recipe->tests()

F<matrix.tt>, the test that runs on the guest.

Returns the name of the test, as a list.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{matrix.tt};
}

=head2 $recipe->jails()

A jail that bans a host whose logins fail too often.  synapse answers a failed
login with a 403, and its access log names the address that nginx forwarded:

    2026-09-19 16:18:06,793 - synapse.access.http.8008 - 643 - INFO - POST-3 - 192.168.122.50 - 8008 - {None} Processed request: 0.003sec/0.001sec ru=(0.001sec, 0.000sec) db=(0.000sec/0.000sec/1) 64B 403 "POST /_matrix/client/v3/login HTTP/1.1" "curl/8.5.0" [0 dbevts]

After three of those in a row, synapse answers with a 429 of its own, and the
jail counts that too.  A host that stopped at the 429 would never reach the
ban.  fail2ban ships no filter for synapse.

Returns the name of the jail mapped to its settings, as a list of one pair.

    my %jails = $recipe->jails();

=cut

sub jails {
    return (
        'matrix-login' => {
            filter    => '',
            backend   => 'auto',
            port      => 'http,https',
            logpath   => '/var/log/matrix-synapse/homeserver.log',
            failregex => '^ - synapse\.access\.http\.\d+ - \d+ - INFO - \S+ - <HOST> - \d+ - \{\S*\} Processed request: .* (?:403|429) "POST /_matrix/client/(?:r0|v3)/login HTTP',
        },
    );
}

=head2 $recipe->fetch_hosts()

C<packages.matrix.org>, which serves the synapse package.  Also
C<github.com>, which serves the ketesa admin interface as a release.

Returns the hosts, as a list.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    return qw{packages.matrix.org github.com};
}

=head2 $recipe->cache_classes()

The classes for the apt repository at C<packages.matrix.org>, and the classes
for GitHub.  L<Provisioner::Recipe> keeps both, so that each recipe does not
carry its own copy.

Returns the classes, as a list.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    my ($class) = @_;
    return ( $class->apt_repo_classes('packages.matrix.org'), $class->github_release_classes );
}

with 'Provisioner::RecipeRole::SQLiteSalvage';

1;

package Provisioner::Recipe::nginxrelay;

#ABSTRACT: Proxy the public names of other guests to them, by name.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Provisioner::Vars();

use parent qw{Provisioner::RelayRecipe};

=head1 Provisioner::Recipe::nginxrelay

=head2 CONFIGURATION

    relay.somedomain:
        nginxrelay:

    internal.somedomain:
        nginx:
            relay: relay.somedomain
            public_names:
                shop.internal.somedomain:
                    vhost: internal.somedomain

=head2 DESCRIPTION

Makes this guest the front of the guests that name it as their C<relay>, for
the web of the internet.  The public names of those guests point at this
guest.  The mail of those guests is the business of
L<Provisioner::Recipe::mailrelay>, which a guest runs beside this one or
without it.

A TLS connection on 443 goes to the guest that registered its SNI name, on its
port 8443, with the PROXY protocol.  The connection stays encrypted, so the
guest keeps its own certificate, and this guest holds no key of it.  A request
on 80 goes to the guest that registered its C<Host> header, on its port 8080,
with the address of the client in C<X-Forwarded-For>.  From outside, a name
that no guest registered gets no reply, except a name of a vhost of this guest
on 80.  This guest registers its own public names with itself.  See L</Ports>
and L</The names of this guest>.

See L<Provisioner::Recipe::nginx/Names that reach the guest through a proxy>
for what the guest does on those ports.

=head2 Registration

Nothing in the configuration of this guest names the guests behind it.  Each
guest registers its own names when it is built, through C<relay_client nginx
register>, which C<bin/provision> runs here as root.  The command writes the
key that it issues to a file, which C<bin/provision> reads and removes, and
prints nothing, so the key is in no log of a run.  C<bin/destroy> runs
C<relay_client nginx release> when the guest goes away.  See
F<scripts/relay_client>.

So this guest is built first, and a guest that names it fails to build while it
is down.  A rebuild of this guest does not need the guests behind it, because
the registrations in F</etc/nginx/nginxrelay.d> are salvaged.

Two guests cannot register one name.  The second one fails to build, and the
error names the domain that holds it.

=head2 The names of this guest

The ufw forward sends the names of this guest to the stream proxy as well, so
this guest registers its own public names, as a guest behind it does.  The
recipes that serve a name, such as the C<dnsapi.$domain> of
L<Provisioner::Recipe::pdns>, make it public on this guest, because this guest
is its own relay.  This recipe hands nginx C<tls_port> as C<own_relay_port>,
and the postrun of the build runs C<relay_client nginx register> for those
names, with the upstreams C<127.0.0.1:8443> and C<127.0.0.1:8080>.  nginx
believes the PROXY header from 127.0.0.1.  So a vhost of this guest sees the
address of the client, and pdns lets in from outside the addresses that it lets
in on the guest.  The registration names no C<--key-file>, so it issues no
key, because a ban by ufw here already drops a client of these names.  See
L<Provisioner::Recipe::nginx/The names of a relay guest>.

=head2 Media names

A guest can also register a media name, such as C<media.$domain>, from which
readers fetch its uploaded files.  This guest does not pass a media name
through.  It ends TLS for it, and caches what readers fetch, so a file crosses
the link to the guest once, not on each request.

The stream proxy sends a media name to a server of this guest on the socket
C<$MEDIA_SOCKET>, with the PROXY protocol.  That server:

=over 4

=item * presents the certificate of the SNI name from
F</etc/nginx/nginxrelay.d/media>.  The guest gets that certificate itself, by
DNS-01, and sends it here with a key that can run only C<relay_client nginx
cert>.  So this guest holds the key of each media name, and of no name that
passes through.  Until the certificate arrives, a TLS connection for the name
fails its handshake.

=item * fetches what it does not hold from the HTTP port of the guest, with the
media name as the C<Host>.

=item * caches each file in slices of one megabyte, so a reader who seeks in a
video makes it fetch one slice.  The cache is in
F</var/cache/nginx/nginxrelay-media>, at most C<media_cache_size>, and it keeps a
file for C<media_cache_valid>, whatever the guest says.  nginx removes the
least recently used files when the cache is larger than that.  It does so
lazily, so the cache can go over the limit for a short time.  The caches are on
the root disk, so nginx also removes files when that disk has less than
C<cache_min_free> free.

=item * drops the C<Cookie> of the reader and the C<Set-Cookie> of the guest,
so every reader gets the same file.

=item * asks the guest for each file uncompressed, and compresses text with
C<gzip> for a reader that asks, with C<Vary: Accept-Encoding>.  The cache key has
no C<Accept-Encoding>, so the cache holds one copy that every reader can read.

=item * takes only C<GET> and C<HEAD>.

=item * answers 404 under F</assets/private/> without asking the guest.  The
guest gates that directory on the session of the reader, which this server
never sees.

=item * answers 421 when the C<Host> is not the SNI name.

=back

On 80, a media name redirects to HTTPS.  The bans close C<tls_port> and 80, so
they cover the media names too.  The response header C<X-Relay-Cache> says
whether the cache answered.

=head2 Page names

A guest can also register a page name, usually the domain itself, whose pages
this guest serves and caches as a reader sees them.  The guest then has a
second name, such as C<secure.$domain>, for the pages that need a login, which
passes through as every other name does.  So this guest sees the pages of
readers in the clear, and no password or session.

The stream proxy sends a page name to a server of this guest on the socket
C<$PAGE_SOCKET>.  That server takes its certificate as the media server does,
and also answers 421 when the C<Host> is not the SNI name.  It differs from the
media server in what it caches:

=over 4

=item * It caches a C<GET> or a C<HEAD> with no query string and no C<Cookie>,
for C<page_cache_valid>, whatever the guest says.  Then it asks the guest
whether the page changed, with C<If-Modified-Since> and C<If-None-Match>, so a
page that did not change costs a C<304>.  A response with C<Set-Cookie> is not
cached.

=item * A request with a query string or a C<Cookie> goes to the guest with
its cookie, and its answer is not cached.

=item * Any method other than C<GET> and C<HEAD> gets 404 without asking the
guest.  The forms that take a login are on the secure name, so a form body on
a page name is a mistake.

=item * While the guest does not answer, or answers with an error, readers get
the last page that the cache holds.

=item * It asks the guest for each page uncompressed, and compresses it as the
media server does.

=back

The cache is in F</var/cache/nginx/nginxrelay-pages>, at most
C<page_cache_size>.  On 80, a page name redirects to HTTPS, as a media name
does.

This guest holds the key of each page name and media name, and no other key of
the guest.  The letsencrypt of the guest gives a page name a certificate of its
own, which names nothing else.  See L<Provisioner::Recipe::nginx/Cached names>.

=head2 Bans

A guest behind this relay sends its bans here, as
L<Provisioner::RelayRecipe/Bans> says, and this guest drops the address on 80
and on C<tls_port>.  C<relay_client nginx register> issues the key of each
domain, which F</etc/nginx/nginxrelay.d> keeps.  See
L<Provisioner::Recipe::nginx/Bans through the relay> for what the guest does.

=head2 Ports

The stream proxy listens on C<tls_port>, and ufw forwards 443 there for every
connection that reaches the guest from outside.  A connection that the guest
makes to itself is not forwarded.  So nginx can still serve the vhosts of this
guest on 443 locally, such as the vhost that the letsencrypt guest test asks
for its certificate.  From outside, a name that no guest registered gets no TLS
handshake.  That includes a name of this guest that is not one of its public
names, which it registers itself.  See L</The names of this guest>.

On 80, the server of this recipe is the default server of nginx.  A vhost of
this guest on 80 still answers for its own names, because nginx chooses among
the servers of one port by the C<Host> header.  This recipe takes the default
site of the nginx package away, which would be a second default server.

A guest can also register ports of its own, such as 8448, where matrix
federates.  The stream proxy listens on each while some guest registered it,
and passes a TLS connection there by its SNI name, with the PROXY protocol, to
the port of the guest that registered the name.  A name that did not register
the port gets no upstream, so nginx closes the connection.  The firewall opens
these ports as they are, without a forward, under the bans and a rate limit.
See L<Provisioner::Recipe::nginx/Ports of its own> for the guest, and
L<Provisioner::RelayRecipe/Ports of the guests> for the relay.

=cut

# A size as nginx takes it, in k, m or g.
my $SIZE = qr/\A [1-9] [[:digit:]]* [kmg] \z/;

# A size as nginx takes it, or 0 for none.
my $SIZE_OR_ZERO = qr/\A (?: 0 | [1-9] [[:digit:]]* [kmg] ) \z/;

# A time as nginx takes it, in m, h or d.
my $LONG_TIME = qr/\A [1-9] [[:digit:]]* [mhd] \z/;

# A time as nginx takes it, in s, m or h.
my $SHORT_TIME = qr/\A [1-9] [[:digit:]]* [smh] \z/;

sub args {
    return (
        properties => {
            tls_port => {
                type        => 'integer',
                minimum     => 1024,
                maximum     => 65535,
                default     => 4443,
                description => 'The port of the stream proxy, where ufw forwards 443 from outside.  See "Ports".',
            },
            media_cache_size => {
                type        => 'string',
                pattern     => "$SIZE",
                default     => '1g',
                description => 'The most that the cache of the media names holds on disk, in the units of nginx, such as 512m or 4g.  See "Media names".',
            },
            media_cache_valid => {
                type        => 'string',
                pattern     => "$LONG_TIME",
                default     => '7d',
                description => 'How long the cache of the media names keeps a file, in the units of nginx, such as 12h or 30d.  See "Media names".',
            },
            cache_min_free => {
                type        => 'string',
                pattern     => "$SIZE_OR_ZERO",
                default     => '2g',
                description => 'The free space to leave on the disk of the caches, in the units of nginx.  Below it, nginx removes the least recently used files of both caches, whatever their sizes say.  0 turns it off.  See "Media names".',
            },
            page_cache_size => {
                type        => 'string',
                pattern     => "$SIZE",
                default     => '256m',
                description => 'The most that the cache of the page names holds on disk, in the units of nginx.  See "Page names".',
            },
            page_cache_valid => {
                type        => 'string',
                pattern     => "$SHORT_TIME",
                default     => '1m',
                description => 'How long the cache of the page names serves a page before it asks the guest whether the page changed, in the units of nginx, such as 30s or 5m.  A reader sees a page up to this late.  See "Page names".',
            },
        },
    );
}

# Also in scripts/relay_client, which runs on the relay without these
# libraries.  t/relay_client.t makes sure that the two are equal.
our $MEDIA_SOCKET = '/run/nginxrelay-media.sock';
our $PAGE_SOCKET  = '/run/nginxrelay-pages.sock';

=head2 $recipe->enrich(%opts)

Adds C<media_socket> and C<page_socket>, where the media server and the page
server listen, to what C<enrich()> of L<Provisioner::RelayRecipe> adds.

=over 4

=item opts - HASH - the validated options of the recipe

=back

Returns the options with those keys added, as a list of key and value pairs.

    my %vars = $recipe->enrich( domain => 'relay.test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    return ( $self->SUPER::enrich(%opts), media_socket => $MEDIA_SOCKET, page_socket => $PAGE_SOCKET );
}

# Defaulted here as well as in args, because required_recipes and rate_limits
# run before validation.
my sub tls_port (%opts) {
    return $opts{tls_port} // 4443;
}

=head2 $recipe->required_recipes(%opts)

C<nginx>, with C<own_relay_port>, which is C<tls_port>.  So nginx registers
the public names of this guest with this relay.  See L</The names of this
guest>.  And C<ufw>, which forwards 443 to C<tls_port>.

=over 4

=item opts - HASH - the options of the recipe, which may give C<tls_port>

=back

Returns each required recipe mapped to a sub that returns the options for it,
as a list of pairs.

    my %required = $recipe->required_recipes( tls_port => 4443 );

=cut

sub required_recipes {
    return (
        nginx => sub {
            my (%opts) = @_;
            return ( own_relay_port => tls_port(%opts) );
        },
        ufw => sub {
            my (%opts) = @_;
            return ( port_forwards => [ { from => 443, to => tls_port(%opts) } ] );
        },
    );
}

=head2 $recipe->rate_limits(%opts)

The limit of 443 for C<tls_port>, because the forward happens before the limit
counts a connection.

=over 4

=item opts - HASH - the options of the recipe, which may give C<tls_port>

=back

Returns C<tls_port> and the limit 1024, as a list of one pair.

    my %limits = $recipe->rate_limits( tls_port => 4443 );

=cut

sub rate_limits {
    my ( $self, %opts ) = @_;
    return ( tls_port(%opts) => 1024 );
}

=head2 $recipe->relay_dir()

F</etc/nginx/nginxrelay.d>, which holds the registrations and the ban keys.
See L<Provisioner::RelayRecipe>.

Returns Str, the path of the directory.

    my $dir = $recipe->relay_dir();

=cut

sub relay_dir {
    return '/etc/nginx/nginxrelay.d';
}

=head2 $recipe->banned_ports(%opts)

80 and C<tls_port>, where this guest proxies.  The ban closes C<tls_port> and
not 443, because the forward comes first.

=over 4

=item opts - HASH - the options of the recipe, which may give C<tls_port>

=back

Returns the two ports, as a list.

    my @ports = $recipe->banned_ports( tls_port => 4443 );

=cut

sub banned_ports {
    my ( $self, %opts ) = @_;
    return ( 80, tls_port(%opts) );
}

=head2 $recipe->register_command($client, %terms)

The command F<scripts/relay_client> C<nginx register> that registers the names
of C<$client> with C<%terms>, as C<registration_files> describes them.  The
nginx of a guest that runs this recipe queues it for its own names.  See
L</The names of this guest>.

With C<key_file>, the relay issues a new ban key, and writes it to that file
on the relay.  Without it, the relay issues no key.

=over 4

=item client - Str - the domain that registers

=item terms - HASH - C<upstreams>, C<names>, and C<media>, C<pages>, C<ports> and C<key_file> if it has them

=back

Returns Str, the command.

    my $command = $recipe->register_command(
        'www.test.test',
        upstreams => { tls => '127.0.0.1:8443', http => '127.0.0.1:8080' },
        names     => ['dnsapi.www.test.test'],
    );

=cut

sub register_command {
    my ( $self, $client, %terms ) = @_;
    return join(
        q{ },
        "$Provisioner::Vars::SCRIPT_DIR/relay_client nginx register",
        $client,
        @{ $terms{upstreams} }{qw{tls http}},
        @{ $terms{names} },
        ( map { ( '--media', $_ ) } @{ $terms{media} // [] } ),
        ( map { ( '--page',  $_ ) } @{ $terms{pages} // [] } ),
        Provisioner::RelayRecipe::port_args( $terms{ports} // {} ),
        ( defined $terms{key_file} ? ( '--key-file', $terms{key_file} ) : () ),
    );
}

=head2 $recipe->registration_files($grant, %terms)

The ban key that the relay issues when it registers the names of the client of
C<$grant>, at C<key_path> of the client.  C<issue_grant()> of L<Provisioner::RelayRecipe>
adds the host key of the relay.  C<%terms> has
C<< upstreams => { tls => $tls, http => $http } >>, C<< names => \@names >>, and
can have C<< media => \@media >>, C<< pages => \@pages >> and
C<< ports => \%ports >>, which maps each port of its own to each name that
passes on it, mapped to a port of the guest, at the address of C<$tls>.  Each
goes to C<relay_client> as C<--port PORT=GUEST_PORT:NAME,...>.  See L</Ports>.

The command is F<scripts/relay_client> C<nginx register>, which root runs on the
relay.  C<$tls> and C<$http> are each an IPv4 address and a port, where the
relay sends TLS and plain HTTP for C<@names>.  The command writes the key to a
file in F</run> of the relay, which C<file> of the issue names, and prints
nothing.  See L</Registration>.

With C<@media>, the relay also registers each of them as a media name, which
it fetches from C<$http>, and with C<@pages>, each of them as a page name.  If
there is either, it issues the media key as well, at C<media_key_path> of the
client, with which the client sends the certificates of both.  See
L</Media names> and L</Page names>.

=over 4

=item grant - HashRef - the grant, with C<client> and C<guest>

=item terms - HASH - the terms above

=back

Returns a map from each path on the client to the description of the file
that the relay issues there, as a list of pairs.

    my %files = $recipe->registration_files(
        { client => 'www.test.test', guest => 'www.test.test' },
        upstreams => { tls => '192.0.2.10:8443', http => '192.0.2.10:8080' },
        names     => ['www.test.test'],
    );

=cut

sub registration_files {
    my ( $self, $grant, %terms ) = @_;
    my $client = $grant->{client};
    my $script = "$Provisioner::Vars::SCRIPT_DIR/relay_client nginx";

    # Where the relay writes the ban key for bin/provision, which reads it and
    # removes it.  /run is a tmpfs, so the key never reaches a disk there.
    my $issued = "/run/nginxrelay-$client.key.b64";
    my %files  = (
        $self->key_path($client) => {
            issue => { guest => $grant->{guest}, command => $self->register_command( $client, %terms, key_file => $issued ), file => $issued },
            owner => 'root:root',
            mode  => '0600',
        },
    );
    return %files unless @{ $terms{media} // [] } || @{ $terms{pages} // [] };

    my ($address) = split( m/:/, $terms{upstreams}{http} );
    return (
        %files,
        $self->media_key_path($client) => {
            issue => { guest => $grant->{guest}, command => "$script media-key $client $address" },
            owner => 'root:root',
            mode  => '0600',
        },
    );
}

=head2 media_key_path(domain)

Where the media key that this relay issues for C<$domain> is, on the guest of
C<$domain>, in base64.	The guest sends the certificates of its media names and
its page names with it.  See L</Media names>.

=over 4

=item domain - Str - the domain of the guest

=back

Returns Str, the path of the key on that guest.

    my $path = $recipe->media_key_path('www.test.test');

=cut

sub media_key_path {
    my ( $self, $domain ) = @_;
    return '/etc/ssl/' . $self->recipe_name . "/$domain.media.key.b64";
}

=head2 $recipe->revoke_grant($grant)

The release of the names of the client of C<$grant>, by
F<scripts/relay_client> C<nginx release>, as C<revoke_grant> in
L<Provisioner::Recipe> says.  If the relay is not up, the revocation says to
run the command there by hand before another guest gets the address, because
the relay sends the names to whatever answers at it.

=over 4

=item grant - HashRef - the grant, with C<client>

=back

Returns the revocation, with C<command>, C<doing>, C<done> and C<stays>, as a
list of key and value pairs.

    my %revocation = $recipe->revoke_grant( { client => 'www.test.test' } );

=cut

sub revoke_grant {
    my ( $self, $grant ) = @_;
    my $client  = $grant->{client};
    my $command = "$Provisioner::Vars::SCRIPT_DIR/relay_client nginx release $client";
    return (
        command => $command,
        doing   => "release the public names of $client",
        done    => "Released the public names of $client",
        stays   => "it still sends the public names of $client to its old address.  Run $command there before another guest gets the address",
    );
}

sub template_files {
    my ($self) = @_;
    return (
        $self->SUPER::template_files(),
        'nginxrelay.stream.tt'    => 'nginxrelay.stream',
        'nginxrelay.http.conf.tt' => 'nginxrelay.http.conf',
        'nginxrelay.ufw.conf.tt'  => 'nginxrelay_ufw.conf',
    );
}

sub tests {
    return qw{nginxrelay.tt};
}

1;

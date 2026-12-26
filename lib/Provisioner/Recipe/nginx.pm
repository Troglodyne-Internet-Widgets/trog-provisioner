package Provisioner::Recipe::nginx;

#ABSTRACT: Install nginx and its global configuration.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Provisioner::Cookbook();
use Provisioner::IPPool();
use Provisioner::Recipe::letsencrypt();
use Provisioner::Utils();
use Trog::Patterns();
use List::Util();

use parent qw{Provisioner::Recipe};

=head1 Provisioner::Recipe::nginx

=head2 CONFIGURATION

    somedomain:
        nginx:
            backlog: 32768

=head2 DESCRIPTION

Install nginx, set the kernel backlog and worker_connections to C<backlog>, and
install the global configuration of nginx.

With C<syslog>, the default, nginx also sends its access log and its error log
to the syslog of the guest, tagged C<nginx_access> and C<nginx_error>.  So
L<Provisioner::Recipe::logshipper> forwards them.  The files stay, because the
jails of fail2ban read them.  A server block that names its own C<access_log>
replaces the one sent to syslog, so the mirrors of C<aptmirror> and
C<fetchcache> do not send their traffic there.

=head2 USE AS DEPENDENCY

Use this recipe as a dependency of other nginx recipes, not on its own.

=head2 The names that each vhost answers for

nginx gives a name that two server blocks claim to the first one it loads, and
only warns about the other.  So the names of every vhost of a domain are decided
here, in one place.

A recipe that installs a vhost lists the names of its vhost in C<sites>, from
its C<required_recipes>:

    nginx => sub {
        my (%opts) = @_;
        return ( sites => ["webmail.$opts{domain}"] );
    },

A vhost that serves the primary domain being provisioned lists that domain.
That vhost also answers for every alias that the operator configured for the
domain and no other vhost lists, so it does not know its names in advance.  The fragment of this recipe
writes them to F</etc/nginx/names/$domain.conf> as its C<server_name>, and
that vhost includes the file.  A vhost writes the names that it lists itself
in a C<server_name> of its own, such as C<www> beside that file.

A name that two recipes list stops the build, because nginx would serve only
one of them.  So two recipes whose vhosts serve the domain cannot be on one
guest.

=head2 Names that reach the guest through a proxy

C<public_names> maps each name under which the internet reaches this guest,
through a proxy elsewhere such as a relay guest on the VPN, to the C<vhost>
that answers for it.  The proxy passes TLS through by its SNI name, so the
guest keeps its own certificate.  It speaks the PROXY protocol, so the guest
learns the address of the real client.

    internal.somedomain:
        nginx:
            public_names:
                shop.internal.somedomain:
                    vhost: internal.somedomain
                webmail.customer.example:
                    vhost: webmail.internal.somedomain

Each value is a map with C<vhost>, and C<ports> when the name has ports of its
own.  See L</Ports of its own>.

The vhost is named by a name that a recipe lists in C<sites>.  A name that the
vhost of the domain answers for, such as C<www> or an alias, names that vhost.
The build stops when a vhost is in no C<sites>, when a public name is one that
another vhost lists, and when a vhost is outside the zone of the domain, which
is the domain or a name below it.

Each vhost that a public name names also listens on 8443 with TLS and the PROXY
protocol, and on 8080 without TLS, where the proxy connects.  The proxy routes
plain HTTP by its C<Host> header, and nginx can send a PROXY header only from a
proxy that does not read it.  So on 8080 the address of the client comes in
C<X-Forwarded-For>.  Its listeners
on 443 and 80 stay as they are for the LAN.  A vhost that no public name names
does not listen for the proxy at all, and a name that no vhost claims on those
ports gets no answer.  The ufw application profile C<nginx-proxy> opens the two
ports to the networks of C<proxy_from> alone, through its file in
F</etc/ufw/ingress.d>.  A client anywhere else has no PROXY header to send on
8443, so it only fills the error log, and on 8080 it would reach the vhost past
the bans of the relay.  See F<scripts/setup-ufw-rules>.  The two ports listen
on IPv4 only, because the proxy reaches the guest through the IPv4 tunnel of
openvpn, so they need nothing from a guest that turns IPv6
off.

A public name inside the zone of the domain joins the names that this recipe
serves.  So the registrar publishes it, and letsencrypt puts it on the
certificate, as for any other served name.  Any other public name gets
neither, because the domain writes only its own names, so no DNS-01 challenge
can answer for it.  Then
C<public.VHOST> joins the served names in its place, and its vhost answers for
it.  It is published, certified and proxied, so the path through the proxy
works before the owner of the outside name changes anything.

nginx believes the address in a PROXY header or in C<X-Forwarded-For> only
from C<proxy_from>.  A client anywhere else that sends one keeps its own
address in the logs.  The default of
C<proxy_from> is each network of C<ip_pool> that a bin routes through an
openvpn server, which is where the relay gets its address.  See
L<Provisioner::IPPool/BINS>.

The servers that refuse an unknown name, and the networks that nginx believes,
go in F</etc/nginx/conf.d/proxied.conf>.  Every domain of the machine that has
public names writes the same file, so a tenant with public names gets them on a
host without any.  No build removes the file.  The files that a vhost includes
are in F</etc/nginx/proxied/>, and the build of a domain replaces those of its
own vhosts only.

=head2 Registration with a relay guest

    internal.somedomain:
        nginx:
            relay: relay.somedomain
            public_names:
                shop.internal.somedomain:
                    vhost: internal.somedomain

C<relay> names the guest that runs L<Provisioner::Recipe::nginxrelay>.  When
this domain has public names, C<bin/provision> registers them there before the
makefile starts, so the relay must be up first.  The relay sends each name in
C<proxied_names> to the address of this guest in the address pool, on the ports
of C<proxy_ports>.  A domain built onto another guest registers the address of
that guest.

The relay refuses a name that another domain registered.  It issues a key for
this domain, which lands at F</etc/fail2ban/nginxrelay/DOMAIN.key.b64>.

C<bin/destroy> releases the names on the relay.  If the relay is not up then, it
warns and says what to run there.  Until then, the relay sends those names to an
address that the pool can give to the next guest.

=head2 The names of a relay guest

    relay.somedomain:
        nginxrelay:
        pdns: {}

A guest that runs L<Provisioner::Recipe::nginxrelay> is its own relay.  ufw
sends every connection on 443 from outside to the stream proxy of the relay,
and that proxy passes only the names that are registered there.  So this guest
registers its own public names with itself, as a guest behind it does, and
takes no C<relay>.

nginxrelay hands this recipe C<own_relay_port>, the port of its stream proxy.
With it, the build queues C<relay_client nginx register> for the public names
of the domain in the postrun, when the relay is in place, with
C<127.0.0.1:8443> and C<127.0.0.1:8080> as the upstreams.  C<bin/provision>
cannot register them before the makefile, because the relay is not up then.
A client of these names connects to this guest itself, so a ban here by ufw
drops it, and the jails need no ban through a relay.  127.0.0.1 joins C<proxy_from>,
because the stream proxy connects from there.

A recipe that serves a name of its own, such as L<Provisioner::Recipe::pdns>,
L<Provisioner::Recipe::roundcube> or L<Provisioner::Recipe::mail>, makes the
name public when C<relay_of()> names a relay, and that is this guest itself on
a relay.  So C<dnsapi.$domain> reaches pdns from outside.  A name that is not
public still gets no TLS handshake from outside.  Nor does a media name or a
cached name, which needs a relay on another guest.  C<relay> on a guest that
runs nginxrelay stops the build.

=head2 Ports of its own

    internal.somedomain:
        nginx:
            relay: relay.somedomain
            public_names:
                hs.internal.somedomain:
                    vhost: matrix.internal.somedomain
                    ports:
                        8448: 8449

C<ports> of a public name maps each port besides 443 on which the relay passes
that name through to the port of this guest where the relay connects for it,
with the PROXY protocol.  A port is from 1024 to 65535.  The relay listens on
such a port only while a guest registered it, and passes it only for the names
that list it.  Nothing on this guest listens there unless a recipe does it
itself, so the recipe that listens hands the port over, as
L<Provisioner::Recipe::matrix> does for federation.  See
L<Provisioner::Recipe::nginxrelay/Ports>.

=head2 Media names

    internal.somedomain:
        nginx:
            relay: relay.somedomain
            media_names:
                media.internal.somedomain: internal.somedomain

C<media_names> maps each name from which readers fetch the uploaded files of
this guest to the vhost that serves them, as C<public_names> does.  The relay
does not pass a media name through.  It ends TLS for it and caches what readers
fetch, so a file crosses the link to this guest once.  See
L<Provisioner::Recipe::nginxrelay/Media names> for what the relay does.

=over 4

=item * C<bin/provision> registers the media names on the relay with the public
names, and the relay issues a second key, the media key, at
C<media_key_path()> of L<Provisioner::Recipe::nginxrelay>.

=item * The vhost answers for a media name on 8080, where the relay fetches,
and not on 8443, because nothing passes it through.

=item * The registrar publishes the name, at the address of the domain, which
is the relay when the zone points the domain there.

=item * letsencrypt gives each media name a certificate and a key of its own,
apart from the certificate of the domain, by DNS-01 as for any other name.  So
the relay holds a key for the media name, and none for a name that carries a
login.  See L<Provisioner::Recipe::letsencrypt/Certificates of their own>.

=item * The command at C<cert_deployer> sends that certificate to the relay
with the media key, and the relay checks it again.  letsencrypt runs the
command after each run of dehydrated, so a renewal reaches the relay the same
night, and so does a certificate that the salvage put back.  This recipe
requires letsencrypt, so the target of letsencrypt runs after the target of
this recipe, and C<get_cert> finds the command in place at build time.

=back

A media name needs C<relay>, and it must be in the zone of the domain, because
the relay has no stand-in name to serve.  A name cannot be both a public name and a media name,
and no vhost may list it in C<sites>.

=head2 Cached names

    internal.somedomain:
        nginx:
            relay: relay.somedomain
            public_names:
                secure.internal.somedomain:
                    vhost: internal.somedomain
            cached_names:
                internal.somedomain: internal.somedomain

C<cached_names> maps each name whose pages the relay serves and caches for
readers to the vhost that serves them.  It is usually the domain itself.  The
relay ends TLS for a cached name, as for a media name, so it must never carry
a login.  The pages that need one go on a second name, here
C<secure.internal.somedomain>, which is a public name and passes through.  A
site that runs tCMS says which is which with C<general.hostname> and
C<general.secure_host>.  See L<Provisioner::Recipe::nginxrelay/Page names> for
what the relay does.

A cached name differs from a media name in three ways:

=over 4

=item * It can be a name that its own vhost lists in C<sites>, such as the
domain.  It cannot be one that another vhost lists.

=item * letsencrypt gives it a certificate of its own that names it alone.  For
the domain, that is a second certificate, under an alias, beside the
certificate of the domain, which still holds every name.  The command at
C<cert_deployer> sends only that second certificate, and tells the two apart by
their directories, because dehydrated runs it for both with the name of the
domain.  So the relay never holds a key for the secure name.  See
L<Provisioner::Recipe::letsencrypt/Certificates of their own>.

=item * The relay registers it as a page name, not a media name.

=back

A cached name needs C<relay>, and it must be in the zone of the domain.  It
cannot also be a public name or a media name.

=head2 Bans through the relay

A ban on this guest blocks nothing that comes through the relay, because those
packets come from the relay.  So with C<relay> and a public name, each jail of
this recipe also bans through the action C<nginxrelay-DOMAIN>.  It runs
C<relay_ban> on the relay over ssh, with the key that the relay issued,
and the relay drops the address.  See L<Provisioner::Recipe::nginxrelay/Bans>.

The relay also issues its host key, which this guest pins in
F</etc/fail2ban/nginxrelay/DOMAIN.known_hosts>, so a ban never goes to a guest
that only claims to be the relay.  The jails never ban the address of the
relay.  That address is the one in C<reachable_address()> of L<Provisioner::IPPool>, and it
goes into C<ignoreip> beside loopback.

The jails of other recipes ban through ufw only, unless the recipe names them
in C<proxied_jails>.  A recipe does that for a jail that reads the log of a
vhost that the relay reaches, as L<Provisioner::Recipe::roundcube> does.

=head2 Limits

    somedomain:
        nginx:
            limits:
                rate:        5m
                rate_after:  10m
                connections: 4
                requests:    10
                burst:       20

C<limits> caps what one client gets from the vhost of the domain: every server
block that includes F</etc/nginx/names/DOMAIN.conf>.  The vhosts of
L<Provisioner::Recipe::nginxproxy>, L<Provisioner::Recipe::nginxdirindex> and
L<Provisioner::Recipe::aptmirror> include it.  Each limit is off until it is set.

=over 4

=item *

C<rate> caps the bytes per second of each connection, after the first
C<rate_after> of each response.

=item *

C<connections> caps the requests that one address has in progress at once.
nginx counts a connection only while it serves a request on it, so a connection
that the client keeps open between requests does not count.  Without it, a client that opens many
connections gets C<rate> on each one.

=item *

C<requests> caps the requests per second of one address, with C<burst> more at
once.  Without C<burst>, a request that comes sooner than 1/C<requests> of a
second after the last one gets 429.  A page that loads its assets at once needs
a C<burst> as big as their number.

=back

A request over C<connections> or C<requests> gets 429.  Behind a proxy, nginx
counts the address of the client in the PROXY header, so one client is one
address there too.  See L</Names that reach the guest through a proxy>.  The
relay fetches a media name or a cached name itself, so all the readers of such
a name count as the one address of the relay.

The limits go in F</etc/nginx/limits/DOMAIN.conf>, which each of those server
blocks includes.  The counters of C<connections> and C<requests> are in
F</etc/nginx/conf.d/limits-DOMAIN.conf>, because nginx declares them only at
the level of C<http>.

=head2 Jails for scanners

Two jails of this recipe ban the scanners that probe every site on the
internet.  Like every jail of this recipe, each bans through the relay as well,
when there is one.  See L</Bans through the relay>.

C<nginx-secret-probe> reads the access log, and bans an address after 3
requests within 10 minutes for a path that only a scanner asks for, that nginx
or the application refused with a status of 400 to 499.  The ban lasts a day.
Such a path is a file whose name starts with a dot, other than
F<.well-known>, such as F<.env> or F<.git/config>; F<phpinfo.php> and its
copies; F<wp-config.php> and its copies; F<config.json>, F<config.env> and
names that end in them, such as F<firebase-config.json>; a JSON or env file
whose name has F<service-account>, F<credentials> or F<secrets> in it;
F<error.log>, F<errors.log> and F<debug.log>; and the
paths of the dev server of C<vite>, such as F</@fs/>.  An ordinary miss, such as a
F<robots.txt> or a F<favicon.ico> that the vhost does not have, bans nobody, nor
does a path that the vhost serves.

C<nginx-limit-req-DOMAIN> runs when C<limits> sets C<requests>.  It reads the
error log, and bans an address that the limit of the domain refused
C<limits.ban.maxretry> times within C<limits.ban.findtime> seconds, with the
filter C<nginx-limit-req> that fail2ban ships, for the zone of the domain
alone.  A domain that serves files to download, through
L<Provisioner::Recipe::nginxdirindex> or L<Provisioner::Recipe::aptmirror>,
gets a far higher C<maxretry>, because a download manager opens many
connections at once and is refused often.  C<limits.ban.enabled> turns the
jail off.

=cut

sub rate_limits {
    my ( $self, %opts ) = @_;

    # One page load opens dozens of connections to one origin, and a shared NAT
    # multiplies that by each user behind it.  A thousand a second is not a visitor.
    my %limits = ( 80 => 1024, 443 => 1024 );

    # The proxy carries every client of the public names, so its listeners get
    # the limit of the ports it fronts.
    my %proxy = $self->proxy_ports();
    %limits = ( %limits, map { $proxy{$_} => $limits{$_} } keys %proxy ) if %{ $opts{public_names} // {} };
    return %limits;
}

=head2 proxy_ports

Each port that the proxy fronts, mapped to the port of the guest that the proxy
connects to for it, with the PROXY protocol.  The templates of this recipe
write the same numbers.  See L</Names that reach the guest through a proxy>.

Returns the two ports, 443 mapped to 8443 and 80 mapped to 8080, as a list of
pairs.

    my %ports = $recipe->proxy_ports();

=cut

sub proxy_ports {
    return ( 443 => 8443, 80 => 8080 );
}

=head2 relay_networks($ip_pool)

The default of C<proxy_from>: each network of C<$ip_pool> that a bin routes
through an openvpn server, which is where a relay gets its address.  See
L<Provisioner::IPPool/BINS>.  A function, not a method, for a recipe that
serves a port of its own to a relay, as L<Provisioner::Recipe::matrix> does.

=over 4

=item ip_pool - HashRef - the ip_pool of the guest, or undef for none

=back

Returns the networks as CIDR blocks, as a list of Str.

    my @nets = Provisioner::Recipe::nginx::relay_networks( $opts{ip_pool} );

=cut

sub relay_networks ($ip_pool) {
    my %bins = Provisioner::IPPool::bins( $ip_pool // {} );
    return map { Provisioner::IPPool::blocks( $bins{$_} ) } grep { defined $bins{$_}{via} } sort keys %bins;
}

=head2 proxied_networks($domain, $ip_pool)

The networks of C<proxy_from> for C<$domain>: the C<proxy_from> that the
configuration of its nginx names, or C<relay_networks($ip_pool)> without one.
A function, for a recipe beside nginx that lets only these networks reach a
port of its own, as L<Provisioner::Recipe::matrix> and
L<Provisioner::Recipe::mailrelay> do.

=over 4

=item domain - Str - the domain

=item ip_pool - HashRef - the ip_pool of the guest, or undef for none

=back

Returns the networks as CIDR blocks, as a list of Str.

    my @nets = Provisioner::Recipe::nginx::proxied_networks( $opts{domain}, $opts{ip_pool} );

=cut

sub proxied_networks ( $domain, $ip_pool ) {
    my $named = ( Provisioner::Cookbook->domain_config($domain)->{nginx} // {} )->{proxy_from};
    return defined $named ? @$named : relay_networks($ip_pool);
}

# Where the relay on this guest reaches the vhosts, and where it connects from.
# See "The names of a relay guest".
our $OWN_RELAY_ADDRESS = '127.0.0.1';
our $OWN_RELAY_FROM    = "$OWN_RELAY_ADDRESS/32";

=head2 $recipe->jails(%opts)

The jails that fail2ban ships for nginx: failed basic authentication, and
requests for the paths that bots probe.  Then two of our own, which
L</Jails for scanners> describes: C<nginx-secret-probe>, and
C<nginx-limit-req-DOMAIN> when C<limits> sets C<requests>.  Each reads a log
file of nginx, and not the journal.

This runs before validation, from C<required_recipes>, so it reads C<%opts>
with the defaults of the schema itself.

=over 4

=item opts - HASH - the configuration of the recipe, with C<domain> and C<modules>

=back

Returns a map from the name of each jail to its settings, as a list of pairs.

    my %jails = $recipe->jails( domain => 'test.test', limits => { requests => 10 } );

=cut

# A request for a path that only a scanner asks for, which nginx or the
# application refused with a 4xx: a dot file other than .well-known, phpinfo,
# wp-config, a JSON or env file of credentials or of configuration, an error
# log, or a path of the vite dev server.  A range and not a POSIX class, because fail2ban reads it with
# the re of python.  The datepattern cuts the time out from between the
# brackets.
our $PROBED_PATH = join(
    q{|},
    '[.](?!well-known(?:/|$))[^/" ?]+',
    '[^/" ?]*phpinfo[^/" ?]*',
    'wp-config[^/" ?]*',
    '[^/" ?]*(?:service-account|credentials|secrets?)[^/" ?]*[.](?:json|env)',
    '(?:[^/" ?]*[-_])?config[.](?:json|env)[^/" ?]*',
    '(?:errors?|debug)[.]log',
    '@(?:fs|vite|id)',
);
our $PROBE_FAILREGEX = qq{^<HOST> \\S+ \\S+ \\[[^\\]]*\\] "[A-Z]+ (?:[^" ?]*/)?(?:$PROBED_PATH)(?:[/?][^" ]*)? HTTP/[0-9.]+" 4[0-9][0-9] };

# The defaults of limits.ban, which jails reads before validation.
our %LIMIT_REQ_BAN = ( enabled => 1, findtime => 600 );

# maxretry of the jail of limits.ban, on a vhost of an application and on one
# that serves files to download.
our %LIMIT_REQ_MAXRETRY = ( application => 10, files => 200 );

# The recipes whose vhost serves files to download.
our @FILE_VHOSTS = qw{nginxdirindex aptmirror};

sub jails {
    my ( $self, %opts ) = @_;

    my $limits = $opts{limits} // {};
    my %ban    = ( %LIMIT_REQ_BAN, %{ $limits->{ban} // {} } );
    my %limit_req;
    if ( defined $opts{domain} && $limits->{requests} && $ban{enabled} ) {
        my %modules = map { $_ => 1 } @{ $opts{modules} // [] };
        my $kind    = ( List::Util::any { $modules{$_} } @FILE_VHOSTS ) ? 'files' : 'application';
        my $zone    = "req_$opts{domain}" =~ s/[.]/\\./gr;
        %limit_req = (
            "nginx-limit-req-$opts{domain}" => {
                backend  => 'auto',
                filter   => qq{nginx-limit-req[ngx_limit_req_zones="$zone"]},
                logpath  => '/var/log/nginx/error.log',
                port     => 'http,https',
                maxretry => $ban{maxretry} // $LIMIT_REQ_MAXRETRY{$kind},
                findtime => $ban{findtime},
            },
        );
    }

    return (
        'nginx-http-auth'    => { backend => 'auto' },
        'nginx-botsearch'    => { backend => 'auto' },
        'nginx-secret-probe' => {
            backend   => 'auto',
            filter    => q{},
            logpath   => '/var/log/nginx/access.log',
            port      => 'http,https',
            failregex => $PROBE_FAILREGEX,
            maxretry  => 3,
            findtime  => 600,
            bantime   => 86_400,
        },
        %limit_req,
    );
}

=head2 $recipe->required_recipes(%opts)

C<letsencrypt>, which reloads C<nginx> when it links or renews the certificate
that the vhosts serve.  When C<media_names> or C<cached_names> has a name, it
also asks letsencrypt for a certificate of each such name of its own, and
names C<cert_deployer> of the domain as the command that deploys them.

=over 4

=item opts - HASH - the options of the recipe, with C<domain>

=back

Returns C<letsencrypt> mapped to a sub that returns the options for it, as a
list of one pair.

    my %required = $recipe->required_recipes( domain => 'test.test' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    my @own    = sort( keys %{ $opts{media_names} // {} }, keys %{ $opts{cached_names} // {} } );
    my $domain = $opts{domain};
    return (
        letsencrypt => sub {
            return (
                certificate_readers => ['nginx'],
                @own ? ( own_certificates => [@own], certificate_deployers => [ cert_deployer($domain) ] ) : (),
            );
        }
    );
}

=head2 cert_deployer(domain)

Where the command that sends the certificates of the media names and the cached
names of C<$domain> to the relay is, on the guest.
L<Provisioner::Recipe::letsencrypt> runs it for each certificate.  See L</Media
names> and L</Cached names>.  It is a function, not a method.

=over 4

=item domain - Str - the domain of the guest

=back

Returns Str, the path of the command.

    my $path = Provisioner::Recipe::nginx::cert_deployer('test.test');

=cut

sub cert_deployer {
    my ($domain) = @_;
    return "/etc/dehydrated/deployers/nginxrelay-$domain";
}

=head2 $recipe->listen_backlog(%opts)

The C<backlog> that a vhost of C<domain> gives each of its C<listen> lines.
nginx takes the options of a listening socket once per address and port, and
refuses a second server block that gives them again, even the same ones.  So
on a guest with more than one domain, only the domain of the machine gives
them.  A tenant gives none, and its vhosts share the sockets of the machine.
If the machine has no vhost on a port, nginx listens there with its default
backlog.

=over 4

=item domain - Str - the domain of the vhost

=item backlog - Int - the C<backlog> of its configuration

=back

Returns Int: C<backlog>, or 0 for a tenant.  A vhost gives no C<backlog> for 0.

    my $backlog = $recipe->listen_backlog( domain => 'test.test', backlog => 32768 );

=cut

sub listen_backlog ( $, %opts ) {
    return Provisioner::Cookbook->machine_of( $opts{domain} ) eq $opts{domain} ? $opts{backlog} : 0;
}

sub args {
    return (
        properties => {
            backlog => { type => 'integer', default => 32768, minimum => 0 },

            # A domain name is at most 253 characters.  256 is the next multiple
            # of the cache line size, which nginx aligns this value to.
            server_names_hash_bucket_size => { type => 'integer', default => 256, minimum => 32 },

            syslog => {
                type        => 'boolean',
                default     => 1,
                description => 'Also send the access log and the error log to the syslog of the guest, which logshipper forwards.  The files stay either way, because fail2ban reads them.',
            },

            public_names => {
                type                 => 'object',
                propertyNames        => { format => 'hostname' },
                additionalProperties => {
                    type                 => 'object',
                    required             => ['vhost'],
                    additionalProperties => 0,
                    properties           => {
                        vhost => { type => 'string', format => 'hostname', description => 'A name of the vhost that answers for the public name.' },
                        ports => {
                            type                 => 'object',
                            propertyNames        => { type => 'integer', minimum => 1024, maximum => 65535 },
                            additionalProperties => { type => 'integer', minimum => 1,    maximum => 65535 },
                            default              => {},
                            description          => 'Each port besides 443 on which the relay passes this name through, by SNI and with the PROXY protocol, from 1024 to 65535, mapped to the port of this guest where the relay connects for it.  The recipe that listens there hands it over, as matrix does for 8448.  Needs relay.  See "Ports of its own".',
                        },
                    },
                    'x-errorMessage' => { type => 'is a map of vhost: NAME, and ports: { PUBLIC_PORT: GUEST_PORT } when it has ports of its own, not a bare name of a vhost' },
                },
                default     => {},
                description =>
                  'Each name under which the internet reaches this guest through a proxy that speaks the PROXY protocol, such as a relay guest, mapped to its vhost, a name of the vhost that answers for it, and its ports.  A public name in the zone of the domain is also published and certified.  For any other name, public.VHOST is published and certified instead.  See "Names that reach the guest through a proxy".',
            },

            media_names => {
                type                 => 'object',
                propertyNames        => { format => 'hostname' },
                additionalProperties => { type   => 'string', format => 'hostname' },
                default              => {},
                description          => 'Each name that the relay serves and caches itself for this guest, such as media.DOMAIN, mapped to a name of the vhost that serves its files.  Needs relay.  Each name gets a certificate of its own, which the relay gets too, so it must be in the zone of the domain.  See "Media names".',
            },

            cached_names => {
                type                 => 'object',
                propertyNames        => { format => 'hostname' },
                additionalProperties => { type   => 'string', format => 'hostname' },
                default              => {},
                description          => 'Each name whose pages the relay serves and caches for readers, usually the domain itself, mapped to a name of the vhost that serves them.  Needs relay, and a second name for the pages that need a login, among public_names.  See "Cached names".',
            },

            relay => {
                type        => 'string',
                format      => 'hostname',
                'x-uses'    => ['address'],
                description => 'The guest that runs the nginxrelay recipe, where the public names and the media names of this domain are registered when it is built.  Read only when public_names or media_names has a name.  See "Registration with a relay guest".',
            },

            own_relay_port => {
                type        => 'integer',
                minimum     => 1024,
                maximum     => 65535,
                description => 'The port of the stream proxy of nginxrelay on this guest, which nginxrelay hands over.  With it, the guest registers its public names with itself.  Not for an operator to write.  See "The names of a relay guest".',
            },

            proxied_jails => {
                type        => 'array',
                items       => { type => 'string' },
                default     => [],
                description => 'The jails of other recipes that read the log of a vhost that a public name names, which the recipes that own them hand over.  With relay, they ban through the relay as the jails of nginx do.  See "Bans through the relay".',
            },

            proxy_from => {
                type        => 'array',
                items       => { type => 'string' },
                description => 'The networks, as CIDR blocks, whose PROXY header nginx believes.  The default is each network of ip_pool that a bin routes through an openvpn server.  Read only when public_names has a name.',
            },

            sites => {
                type        => 'array',
                items       => { type => 'string' },
                default     => [],
                description => 'The names that the vhosts of the domain answer for, which the recipes that install them hand over.  The vhost that serves the primary domain being provisioned lists it, and also answers for each alias that no other vhost lists.  See "The names that each vhost answers for".',
            },

            limits => {
                type                 => 'object',
                additionalProperties => 0,
                default              => {},
                description          => 'What one client gets from the vhost of the domain.  Each limit is off until it is set.  See "Limits".',
                properties           => {
                    rate => {
                        type        => 'string',
                        pattern     => "$Trog::Patterns::NGINX_SIZE",
                        description => 'The most bytes per second that one connection gets, as nginx writes a size, such as 512k or 5m.  nginx limit_rate.',
                    },
                    rate_after => {
                        type        => 'string',
                        pattern     => "$Trog::Patterns::NGINX_SIZE",
                        description => 'How much of each response goes at full speed before rate applies, such as 10m.  nginx limit_rate_after.  Read only with rate.',
                    },
                    connections => {
                        type        => 'integer',
                        minimum     => 1,
                        description => 'The most requests that one client address has in progress at once.  Each one more gets 429.  nginx limit_conn.',
                    },
                    requests => {
                        type        => 'integer',
                        minimum     => 1,
                        description => 'The most requests per second that one client address makes.  A request past that and past burst gets 429.  nginx limit_req.',
                    },
                    burst => {
                        type        => 'integer',
                        minimum     => 1,
                        description => 'How many requests one client address can make at once above requests before it gets 429.  They are served at once, not delayed.  Read only with requests.',
                    },
                    ban => {
                        type                 => 'object',
                        additionalProperties => 0,
                        default              => {},
                        description          => 'The jail that bans a client address that requests keeps refusing.  Read only with requests.  See "Jails for scanners".',
                        properties           => {
                            enabled => {
                                type        => 'boolean',
                                default     => $LIMIT_REQ_BAN{enabled},
                                description => 'Whether the jail runs.',
                            },
                            maxretry => {
                                type        => 'integer',
                                minimum     => 1,
                                description => "How many requests that requests refused within findtime ban the address.  $LIMIT_REQ_MAXRETRY{application} by default, and $LIMIT_REQ_MAXRETRY{files} when the vhost of the domain serves files to download, from " . join( ' or ', @FILE_VHOSTS ) . '.',
                            },
                            findtime => {
                                type        => 'integer',
                                minimum     => 1,
                                default     => $LIMIT_REQ_BAN{findtime},
                                description => 'The window of maxretry, in seconds.',
                            },
                        },
                    },
                },
            },
        },
    );
}

# The vhost that answers for $name: the domain for a name of the vhost of the
# domain, www or an alias, because that vhost includes the files of the domain
# only, and otherwise $name.
my sub vhost_of ( $name, %opts ) {
    my %of_domain = map { $_ => 1 } "www.$opts{domain}", @{ $opts{aliases}{ $opts{domain} } // [] };
    return $of_domain{$name} ? $opts{domain} : $name;
}

# The names of %$vhosts, each mapped to a name of its vhost, by the vhost that
# answers for them.
my sub names_by_vhost ( $vhosts, %opts ) {
    my %by_vhost;
    foreach my $name ( sort keys %$vhosts ) {
        push( @{ $by_vhost{ vhost_of( $vhosts->{$name}, %opts ) } }, $name );
    }
    return %by_vhost;
}

# Each public name, mapped to the name of its vhost.  required_recipes asks
# served_names with the configuration before it is validated, so a value of the
# older form, a bare name, is refused here too.
my sub public_vhosts (%opts) {
    my $names = $opts{public_names} // {};
    my @bare  = grep { ref $names->{$_} ne 'HASH' } sort keys %$names;
    die "nginx: public_names gives " . join( ', ', @bare ) . " a bare name of a vhost.  Each value is a map of vhost: NAME, and ports: { PUBLIC_PORT: GUEST_PORT } when it has ports of its own.\n"
      if @bare;
    return { map { $_ => $names->{$_}{vhost} } keys %$names };
}

# Whether a DNS-01 challenge can answer for $name: it is in the zone of the
# domain, which the domain writes.
my sub certifiable ( $name, $domain ) {
    return Provisioner::Utils::in_zone( $name, $domain );
}

# Each vhost that a public name names, mapped to every name that it answers
# for on the ports of the proxy: the public names that it can certify, then
# public.VHOST when a public name is not one, then the others.
my sub proxied_by_vhost (%opts) {
    my %by_vhost = names_by_vhost( public_vhosts(%opts), %opts );
    my %names;
    foreach my $vhost ( keys %by_vhost ) {
        my @inside  = grep { certifiable( $_,  $opts{domain} ) } @{ $by_vhost{$vhost} };
        my @outside = grep { !certifiable( $_, $opts{domain} ) } @{ $by_vhost{$vhost} };
        $names{$vhost} = [ @inside, ( @outside ? "public.$vhost" : () ), @outside ];
    }
    return %names;
}

=head2 $recipe->served_names(%opts)

The names of the base class, then each public name in the zone of the domain,
then C<public.VHOST> for each vhost that answers for a public name outside it,
then each media name and
each cached name.  See L</Names that reach the guest through a proxy>,
L</Media names> and L</Cached names>.

=over 4

=item opts - HASH - the options of the recipe, with C<domain>

=back

Returns the names, as a list.  Dies when a value of C<public_names> is a bare
name and not a map.

    my @names = $recipe->served_names( domain => 'test.test' );

=cut

sub served_names {
    my ( $self, %opts ) = @_;

    my %proxied = proxied_by_vhost(%opts);
    return (
        $self->SUPER::served_names(%opts),
        (
            map {
                grep { certifiable( $_, $opts{domain} ) }
                  @{ $proxied{$_} }
            } sort keys %proxied
        ),
        sort( keys %{ $opts{media_names} // {} }, keys %{ $opts{cached_names} // {} } ),
    );
}

=head2 proxied_names(opts)

Every name that the guest answers for on the ports of the proxy, sorted: each
public name, and C<public.VHOST> for each vhost that answers for a public name
that it cannot certify.  A proxy routes these names to the guest.

=over 4

=item %opts - Any - each option of the recipe: C<public_names>, C<domain>, and the C<aliases> of the domain

=back

Returns the names, sorted, as a list.

Dies when a value of C<public_names> is a bare name and not a map.

    my @names = $recipe->proxied_names( domain => 'test.test', public_names => { 'shop.test.test' => { vhost => 'test.test' } } );

=cut

sub proxied_names {
    my ( $self, %opts ) = @_;

    my %proxied = proxied_by_vhost(%opts);
    my @names   = sort { $a cmp $b } List::Util::uniq( map { @$_ } values %proxied );
    return @names;
}

=head2 $recipe->grants($domain, %opts)

With C<relay> and a public name, the registration of the names of C<$domain> on
the relay, as C<grants> in L<Provisioner::Recipe> says.  The relay issues a key
for it, and releases the names when the domain goes away.  See
C<issue_grant()> of L<Provisioner::Recipe::nginxrelay> and L</Registration with a relay
guest>.

=over 4

=item domain - Str - the domain of the guest

=item opts - HASH - the options of the recipe, which may give C<relay>,
C<public_names>, C<media_names> and C<cached_names>

=back

Returns the grant, a hash reference with C<recipe>, C<guest> and C<client>,
as a list of one, or an empty list.

    my @grants = $recipe->grants( 'test.test', relay => 'relay.test.test', public_names => { 'shop.test.test' => { vhost => 'test.test' } } );

=cut

my sub relay_grant ( $domain, $relay ) {
    return { recipe => 'nginxrelay', guest => $relay, client => $domain };
}

sub grants {
    my ( $self, $domain, %opts ) = @_;
    return () unless defined $opts{relay} && List::Util::any { %{ $opts{$_} // {} } } qw{public_names media_names cached_names};

    return relay_grant( $domain, $opts{relay} );
}

=head2 relay_of(domain)

The relay that the public names of C<$domain> go through, from the
configuration that the operator wrote: the C<relay> of its nginx, or
C<$domain> itself when it runs L<Provisioner::Recipe::nginxrelay>.  A recipe
that serves a name of its own makes the name public when this names a relay,
because that relay gives a name that is not registered no TLS handshake.  See
L</Registration with a relay guest> and L</The names of a relay guest>.  It is
a function, not a method.

=over 4

=item domain - Str - the domain

=back

Returns Str, the domain of the relay, or undef when the domain has none.

    my $relay = Provisioner::Recipe::nginx::relay_of('test.test');

=cut

sub relay_of ($domain) {
    my $config = Provisioner::Cookbook->domain_config($domain);
    return ( $config->{nginx} // {} )->{relay} // ( exists $config->{nginxrelay} ? $domain : undef );
}

=head2 $recipe->revocations($domain)

The release of the names of C<$domain> on the relay whenever the configuration
of C<$domain> names a C<relay>, also with no public name.  The configuration
that C<bin/destroy> reads is what the operator wrote, and another recipe can add
the public names when the build resolves its dependencies, as
L<Provisioner::Recipe::roundcube> does.  A release of a domain that registered
nothing changes nothing.  See C<revocations()> of L<Provisioner::Recipe>.

=over 4

=item domain - Str - the domain that goes away

=back

Returns the revocation, a hash reference with C<guest> and what
C<revoke_grant()> of L<Provisioner::Recipe::nginxrelay> returns, as a list of one, or
an empty list when the domain names no relay.

    my @revocations = $recipe->revocations('test.test');

=cut

sub revocations {
    my ( $self, $domain ) = @_;

    my $relay = ( Provisioner::Cookbook->domain_config($domain)->{ $self->recipe_name } // {} )->{relay};
    return () unless defined $relay;

    return { guest => $relay, Provisioner::Cookbook->load('nginxrelay')->revoke_grant( relay_grant( $domain, $relay ) ) };
}

# What a relay needs to pass the public names of the domain of %opts to the
# guest at $address: the upstreams, the names, and the ports of their own, each
# mapped to each name that lists it, mapped to the port of the guest.
my sub registration_terms ( $self, $address, %opts ) {
    my %port  = $self->proxy_ports();
    my $names = $opts{public_names} // {};
    my %routes;
    foreach my $name ( keys %$names ) {
        my $ports = $names->{$name}{ports} // {};
        $routes{$_}{$name} = $ports->{$_} foreach keys %$ports;
    }

    return (
        upstreams => { tls => "$address:$port{443}", http => "$address:$port{80}" },
        names     => [ $self->proxied_names(%opts) ],
        ports     => \%routes,
    );
}

=head2 $recipe->grant_terms($grant, %opts)

Where the relay sends TLS and plain HTTP for the client of C<$grant>, the names
that it sends there, the media names and the cached names, as page names,
that it serves itself, and the ports of its own of the public names, each
mapped to the names that list it, mapped to the port of the guest, as
C<issue_grant()> of L<Provisioner::Recipe::nginxrelay> takes them.

=over 4

=item grant - HashRef - the grant, with C<client> and C<guest>

=item opts - HASH - the options of the recipe

=back

Returns the terms, with C<upstreams>, C<names>, C<media>, C<pages> and
C<ports>, as a list of key and value pairs.

Dies when the guest of the client has no address in the address pool, because
the relay reaches the guest by that address.

    my %terms = $recipe->grant_terms( { client => 'test.test', guest => 'relay.test.test' }, public_names => {} );

=cut

sub grant_terms {
    my ( $self, $grant, %opts ) = @_;
    my $domain = $grant->{client};

    my ( $guest, $address ) = Provisioner::IPPool::guest_address($domain);
    die "nginx: $domain registers its public names on $grant->{guest}, which reaches them at the address of $guest.  $guest has no address in " . Provisioner::IPPool::db_path() . ".\n"
      unless defined $address;

    return (
        registration_terms( $self, $address, %opts, domain => $domain, aliases => Provisioner::Cookbook->alias_map() ),
        media => [ sort keys %{ $opts{media_names}  // {} } ],
        pages => [ sort keys %{ $opts{cached_names} // {} } ],
    );
}

=head2 $recipe->enrich(%opts)

When a vhost serves the domain, adds C<domain_names>: the domain, and each alias
of it that no vhost lists and that is not a public name.  When C<public_names>
has a name, adds C<proxied>, a map of each vhost that answers for a public name
to the names that it answers for on the ports of the proxy, less the names that
the vhost has already.  Then it fills in C<proxy_from> from C<ip_pool> if it is not set.

Dies when two recipes list one name, when a public name names a vhost that no
recipe lists or one outside the zone of the domain, when another vhost lists a
public name, and when there are public names and no network to believe a PROXY
header from.

With C<relay> and a public name, it also adds C<relay_address>, where this
guest reaches the relay, and C<relay_jails>, the jails that ban through it: its
own and those of C<proxied_jails>.  See
L</Bans through the relay>.

With C<own_relay_port> and a public name, it adds 127.0.0.1 to C<proxy_from>,
and C<own_relay>: the port of the stream proxy, the names, and the command that
registers them with the relay of this guest.  It dies when C<relay> is also
set.  See L</The names of a relay guest>.

=over 4

=item opts - HASH - the validated options of the recipe

=back

Returns the options with those keys added, as a list of key and value pairs.
Dies as said above, and also when there are C<media_names> or C<cached_names>
and no C<relay>, when a media name or a cached name cannot be certified, is
listed by a vhost, or is also a name of another kind.

    my %vars = $recipe->enrich( domain => 'test.test', sites => ['test.test'] );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    my %listed;
    $listed{$_}++ foreach @{ $opts{sites} };
    foreach my $name ( sort keys %listed ) {
        die "nginx: invalid configuration: multiple recipes configured to serve $name\n" if $listed{$name} > 1;
    }

    die "nginx: $opts{domain} runs nginxrelay, so it is its own relay, and relay must not name $opts{relay}.\n"
      if defined $opts{own_relay_port} && defined $opts{relay};

    my %proxied = proxied_by_vhost(%opts);
    if (%proxied) {
        my %by_vhost = names_by_vhost( public_vhosts(%opts), %opts );
        foreach my $vhost ( sort keys %by_vhost ) {
            my $names = join( ', ', @{ $by_vhost{$vhost} } );
            die "nginx: public_names points $names at $vhost, but no recipe on $opts{domain} lists $vhost in sites.\n"
              unless $listed{$vhost};
            die "nginx: public_names points $names at $vhost, but $vhost is outside the zone of $opts{domain}, so public.$vhost cannot be certified.\n"
              unless Provisioner::Utils::in_zone( $vhost, $opts{domain} );
            my @taken = grep { $listed{$_} && vhost_of( $_, %opts ) ne $vhost } @{ $by_vhost{$vhost} };
            die "nginx: public_names points " . join( ', ', @taken ) . " at $vhost, but each is a name that another vhost lists in sites.\n"
              if @taken;
        }
        $opts{proxied} = {
            map {
                my $vhost = $_;
                ( $vhost => [ grep { vhost_of( $_, %opts ) ne $vhost } @{ $proxied{$vhost} } ] )
            } keys %proxied
        };
    }

    my %media = names_by_vhost( $opts{media_names} // {}, %opts );
    if (%media) {
        die "nginx: $opts{domain} has media_names, but no relay to serve them.\n" unless defined $opts{relay};
        my %public = map { $_ => 1 } keys %{ $opts{public_names} // {} };
        foreach my $vhost ( sort keys %media ) {
            my $names = join( ', ', @{ $media{$vhost} } );
            die "nginx: media_names points $names at $vhost, but no recipe on $opts{domain} lists $vhost in sites.\n" unless $listed{$vhost};
            my @uncertified = grep { !certifiable( $_, $opts{domain} ) } @{ $media{$vhost} };
            die "nginx: media_names has " . join( ', ', @uncertified ) . ", which is outside the zone of $opts{domain}, so it cannot get the certificate that the relay serves.\n"
              if @uncertified;
            my @both = grep { $public{$_} } @{ $media{$vhost} };
            die "nginx: " . join( ', ', @both ) . " is both a public name and a media name, but the relay either passes a name through or serves it.\n" if @both;
            my @taken = grep { $listed{$_} } @{ $media{$vhost} };
            die "nginx: media_names has " . join( ', ', @taken ) . ", but each is a name that a vhost lists in sites.\n" if @taken;
        }
    }

    my %cached = names_by_vhost( $opts{cached_names} // {}, %opts );
    if (%cached) {
        die "nginx: $opts{domain} has cached_names, but no relay to serve them.\n" unless defined $opts{relay};
        my %other = map {
            my $field = $_;
            map { $_ => $field } keys %{ $opts{$field} // {} }
        } qw{public_names media_names};
        foreach my $vhost ( sort keys %cached ) {
            my $names = join( ', ', @{ $cached{$vhost} } );
            die "nginx: cached_names points $names at $vhost, but no recipe on $opts{domain} lists $vhost in sites.\n" unless $listed{$vhost};
            my @uncertified = grep { !certifiable( $_, $opts{domain} ) } @{ $cached{$vhost} };
            die "nginx: cached_names has " . join( ', ', @uncertified ) . ", which is outside the zone of $opts{domain}, so it cannot get the certificate that the relay serves.\n"
              if @uncertified;
            foreach my $name ( grep { $other{$_} } @{ $cached{$vhost} } ) {
                my $kind = $other{$name} =~ s/_names\z//r;
                die "nginx: $name is both a $kind name and a cached name, but the relay can treat a name in only one way.\n";
            }
            my @taken = grep { $listed{$_} && vhost_of( $_, %opts ) ne $vhost } @{ $cached{$vhost} };
            die "nginx: cached_names points " . join( ', ', @taken ) . " at $vhost, but another vhost lists each in sites.\n" if @taken;
        }
    }

    # The relay fetches a media name or a cached name on 8080 only, because it
    # ends TLS itself.  A vhost lists a cached name of its own already.
    my %fetched = map {
        my $vhost = $_;
        ( $vhost => [ @{ $media{$vhost} // [] }, grep { !$listed{$_} } @{ $cached{$vhost} // [] } ] )
    } List::Util::uniq( keys %media, keys %cached );
    if ( %proxied || %fetched ) {
        $opts{proxied_http} = { map { $_ => [ @{ ( $opts{proxied} // {} )->{$_} // [] }, @{ $fetched{$_} // [] } ] } List::Util::uniq( keys %proxied, keys %fetched ) };

        $opts{proxy_from} //= [ relay_networks( $opts{ip_pool} ) ];

        # The relay of this guest connects from loopback.
        if ( defined $opts{own_relay_port} ) {
            $opts{proxy_from} = [ List::Util::uniq( $OWN_RELAY_FROM, @{ $opts{proxy_from} } ) ];
            my %terms = registration_terms( $self, $OWN_RELAY_ADDRESS, %opts );
            $opts{own_relay} = {
                port    => $opts{own_relay_port},
                names   => $terms{names},
                command => Provisioner::Cookbook->load('nginxrelay')->register_command( $opts{domain}, %terms ),
            };
        }
        die "nginx: $opts{domain} has public_names, media_names or cached_names, but nothing says where the proxy connects from.  Give a bin of ip_pool a via, or set proxy_from.\n"
          unless @{ $opts{proxy_from} };

        if ( defined $opts{relay} ) {
            my $nginxrelay = Provisioner::Cookbook->load('nginxrelay');
            $opts{relay_address} = Provisioner::IPPool::reachable_address( $opts{relay} );
            $opts{ban_relay}     = $nginxrelay->ban_client( @opts{qw(domain relay_address)} );
            $opts{relay_jails}   = [ sort { $a cmp $b } List::Util::uniq( keys %{ { $self->jails(%opts) } }, @{ $opts{proxied_jails} // [] } ) ];
            my @own = sort map { @$_ } values %media, values %cached;
            $opts{relay_cert} = {
                certs    => [ map { { name => $_, dir => Provisioner::Recipe::letsencrypt::own_certificate_dir( $_, $opts{domain} ) } } @own ],
                key_b64  => $nginxrelay->media_key_path( $opts{domain} ),
                key      => $nginxrelay->media_key_path( $opts{domain} ) =~ s/[.]b64\z//r,
                deployer => cert_deployer( $opts{domain} ),
            } if @own;
        }
    }

    if ( $listed{ $opts{domain} } ) {
        my %public;
        $public{$_} = 1 foreach map { @$_ } values %{ $opts{proxied_http} // {} };
        $opts{domain_names} = [ $opts{domain}, grep { !$listed{$_} && !$public{$_} } $self->domain_aliases(%opts) ];
    }

    return %opts;
}

=head2 template_files()

The global configuration of nginx, its sysctl settings, the ufw application
profile of the proxy ports, the files that ban through the relay and
deploy certificates to it, and the two files of L</Limits>.  It ignores the
loaded recipes that the caller passes.

Returns a map from each template to the file that it renders, as a list of
pairs.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ($self) = @_;

    return (
        'nginx.global.conf.tt'  => 'nginx.global.conf',
        'nginx.proxied.conf.tt' => 'nginx_proxied.conf',
        'nginx.sysctl.conf.tt'  => 'nginx.sysctl.conf',
        'nginx.ufw.conf.tt'     => 'nginx_proxy_ufw.conf',
        'relay.action.tt'       => 'nginx_relay.action',
        'nginx.relay.jail.tt'   => 'nginx_relay.jail',
        'nginx.relay_cert.tt'   => 'nginx_relay_cert',
        'nginx.limits.conf.tt'  => 'nginx_limits.conf',
        'nginx.limit_zones.tt'  => 'nginx_limit_zones.conf',
    );
}

sub tests {
    return qw{nginx.tt};
}

1;

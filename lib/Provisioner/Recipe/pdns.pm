package Provisioner::Recipe::pdns;

#ABSTRACT: Set up the PowerDNS resolver and install DNS records.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};
use Role::Tiny::With;

=head1 Provisioner::Recipe::pdns

=head2 CONFIGURATION

    somedomain:
        pdns:
            extra_records: zonefile_fragment.txt

=head2 DESCRIPTION

Sets up the PowerDNS authoritative server and recursor, and installs a set of
records for the recipes of the domain.  templates/files/pdns.zone.tt lists the
records.

The purpose is simple DNS delegation of subdomains to provisioned machines.

The server uses the sqlite backend.

C<extra_records> names one plain text file that holds a zonefile fragment.  The
recipe appends it to the zone.  A relative path is relative to the directory of
the domain in the data source.

The recursor lets you point a resolver at this guest for fast answers.  It also
reduces the DNS rate limiting that RBLs apply.

=head2 An old answer rather than none

When the authoritative servers of a name fail, the recursor gives the answer
that it had, for up to three days after it expired.  This is
C<serve-stale-extensions>, 8640 extensions of 30 seconds each.  A name that it
never answered still fails.  L<Provisioner::Recipe::mail> and
L<Provisioner::Recipe::fetchcache> ask the recursor on a guest that runs pdns,
in place of L<Provisioner::Recipe::unbound>, and the fetch cache needs this.
See L<Provisioner::Recipe::fetchcache/enrich>.

=head2 Zones of other guests

A guest can name this guest as the C<authority> of its registrar.  See
L<Provisioner::Recipe::registrar>.  Then this guest holds a zone of the name of
that guest, and that guest writes its records here, through the API proxy
below.  C<bin/provision> makes the zone when it builds that guest, with this
domain as its nameserver, and deletes the zone that a build before it made.
See C<issue_grant>.  The recursor of this guest forwards the zone to the
authoritative server, so that the CA of this guest finds the challenges of that
guest, wherever its name is.  A build of this guest forwards each zone that
its database holds again.

The server answers on port 53 of the address of the guest, as well as on
loopback, because the zone above names this domain as the nameserver of each
of those zones.  It answers only for the zones that it holds, and refuses
everything else.  The recursor stays on loopback.

=head2 Zones that it holds for accounts

An account of L<Provisioner::Recipe::registrar> can name this guest as the
C<authority> of its zones.  See
L<Provisioner::Recipe::registrar/Zones that a pdns guest holds>.  This guest
builds each of those zones, as it builds its own: a zone file with an C<SOA>
and C<NS> records, loaded only into a database that does not hold the zone yet.
So a rebuild keeps the records that the guests of the zone wrote.  The
recursor forwards each zone here, with a negative trust anchor, as it does the
zone of the domain.  A domain layered onto this guest does not build them
again.

Unlike a zone of another guest, no build of a guest replaces such a zone,
because several guests can serve names in it.  Each of them gets a token of
its own from C<issue_grant>.

=head2 The API proxy

This guest opens its API to other guests through L<PowerDNS::API::ACL>.  The API itself listens only on a unix socket on
the guest, and its one key can rewrite every zone on the guest.

A client presents a token of its own as its API key.  A grant lets a token read
or write the records of one name, or every name under a name, in one zone, or
create and delete one zone.  The proxy checks each request against the grants,
and passes an allowed one to pdns with the real key.  So a guest can publish
its own records and nothing else.  lexicon on this guest presents a token too,
one for the zone of each domain, so the key stays with pdns, the proxy and
F<scripts/pdns_client>.  See C<socket_credentials>.

The API answers at C<dnsapi.$domain>, over TLS.  That name is a served name of
this recipe, so it gets a record and a certificate as every served name does.
Where the guest runs L<Provisioner::Recipe::acmeca>, the vhost also passes
C</acme/> to that CA, for the guests that name this one as their authority.
See L<Provisioner::Recipe::acmeca/Or on the authority, for the guests that name it>.
The vhost answers only the clients of the API, and not every guest of the
installation.  It allows these addresses, and denies all others:

=over 4

=item * loopback, the addresses of this machine, and the guest itself;

=item * each address of C<api_allow>;

=item * the address of each client that C<api_clients> finds in the
configuration when this guest is built, as C<ipmap> has it;

=item * the address of each client in its file in F</etc/nginx/pdns-api-clients>.

=back

The files are what let in a client that is built after this guest.  The
grant that issues the token of a client allows the address of the client
first: F<scripts/pdns_client> C<allow> writes the file of the client, and has
nginx read it.  So the client needs no build of this guest.  A new build of
the client writes its file again, with its new address.  F<bin/destroy> of the
client deletes the file, with its token.  See C<issue_grant> and
C<revoke_grant>.  A rebuild of this guest keeps the files, also a rebuild on a
new disk.  See L</What survives a rebuild>.

The addresses that come from the configuration are for a client whose token
is older than its file, so that it is not refused until it is built again.

A token that an operator makes by hand with C<pdns-acl> has no grant, so no
file and no address in the configuration.  Its client gets in only through
C<api_allow>.  Put the address of that client there.

Through a relay, nginx takes the address of the client from the PROXY header of
the relay, so the same addresses get in that way.  See
L<Provisioner::Recipe::nginx/The names of a relay guest>.

Starman runs the proxy as the C<pdns> user.  pdns creates its API socket with
its umask, which leaves the group no write, and a client needs to write to a
socket to connect.  So the guest gets a drop-in that sets the umask of pdns to
C<0002>.  Other files that pdns creates become writable by the C<pdns> group
too, which this recipe already makes of everything under
F</var/spool/powerdns>.  The tokens are in F</var/lib/pdns-acl/acl.db>, which
a rebuild keeps.  See L</What survives a rebuild>.

A guest that names this guest as its authority gets a token from this guest
when it is built.  C<bin/provision> runs C<pdns-acl> here over ssh, and puts the
token on the other guest.  See C<issue_grant>.  The token is labeled with the
name that it writes, and a new build of that guest replaces it.  So C<pdns-acl
token list> shows each of them, and C<pdns-acl token remove> revokes one.
C<bin/destroy> of that guest removes the token, the zone and the address.

Make any other token on the guest with C<pdns-acl>, and put the address of its
client in C<api_allow>.  Run C<pdns-acl> as the C<pdns> user so that
the database stays its own.  Name the perl that the perl recipe built:
C<pdns-acl> starts with C</usr/bin/env perl>, and the PATH of C<sudo> finds the
system perl, which has none of the modules.

    sudo -u pdns /opt/perl5/current/bin/perl /opt/perl5/current/bin/pdns-acl \
        token add web1 --zone lab.example.net. --name web1.lab.example.net. --write

=head3 The database of the tokens

F</var/lib/pdns-acl/acl.db> holds the digest of every token, the salt of the
digests and every grant.  So it is owned by C<pdns> with mode C<0600>, and so
are its C<-wal> and C<-shm>.  SQLite makes a new database with mode C<0644>
less the umask of the process that opens it first.  That is the proxy, whose
umask is C<0000> so that nginx can write to its socket.  So the global fragment
makes the file first, with the umask C<077>, and SQLite gives the C<-wal> and
C<-shm> the mode of the database.  The global fragment runs only once on a
guest.  So the fragment of each domain sets the owner and the mode of the three
files again.  That fixes a guest that was built before, when a domain is built
on it.

=head2 Secondaries

A guest with C<secondary_of> serves every zone of the guest that it names, as
a secondary.  Configure two guests the same way, and give the second one
C<secondary_of>:

    ns1.example.net:
        pdns: {}
    ns2.example.net:
        pdns:
            secondary_of: ns1.example.net

C<bin/provision> builds the primary first.  When it builds the secondary, it
asks the primary for a TSIG key, with F<scripts/pdns_client> C<secondary>.  See
C<issue_grant>.  That makes each zone of the primary a primary zone that names
the secondary in its C<NS> set, notifies it, and lets it transfer the zone with
that key.  Only the key admits the transfer, and the address of the secondary
does not.  pdns allows a transfer that either one admits, so an address would
let any request from it transfer every zone unsigned.  A zone that the primary
makes later gets the same settings.
C<bin/destroy> of the secondary takes all of that back from the primary.

The C<NOTIFY> goes out unsigned.  pdns signs a C<NOTIFY> with the first key that
the zone admits, and a secondary refuses a key that it does not hold.  So a
signed C<NOTIFY> reaches only one secondary, and each other one takes a change
only at the refresh of the C<SOA>.  A secondary accepts an unsigned C<NOTIFY>
only from a primary of the zone, and only as a reason to ask that primary for
the C<SOA>.  Then it transfers the zone with its own key.

The primary also serves a catalog zone, C<catalog.invalid> (RFC 9432), that
lists each of its zones.  The secondary consumes it, with
F<scripts/pdns_client> C<follow> in the postrun of its build.  So the
secondary makes each zone that the primary makes, and deletes each zone that
the primary deletes.  It takes a zone only from the catalog, and not from a
C<NOTIFY> of a zone that it does not hold, because pdns never deletes a zone
that the C<NOTIFY> made first.  pdns gives no TSIG key to a zone that it makes
from the catalog, so the timer below gives it the key within a minute, and has
pdns transfer it again.

The secondary builds no zone of its own and holds none for an account.  It
writes its records through its registrar, as any other guest does, for example
to its primary as its C<authority>.
So no registrar names a secondary as its C<authority>: the API of a secondary
cannot write a zone.

The recursor of the secondary forwards each zone that it holds to it, as the
recursor of the primary does.  A timer, F<pdns-forwards.timer>, forwards a zone
that arrives after the build within a minute, and drops the forward of a zone
that the catalog deleted.

=head2 What survives a rebuild

When this guest is built again from nothing, it keeps these:

=over 4

=item * The zones, with every record that lexicon or a person wrote, in
F</var/spool/powerdns/zones.db>.  The database goes back before the global
fragment applies the schema, which it applies only to a database that has
none.  A zone that the build loads from its zonefile is loaded only into a
database that does not hold it yet.

=item * The tokens and their grants, in F</var/lib/pdns-acl/acl.db>.  So each
client keeps writing its records with the token that it has, and a token made
by hand with C<pdns-acl> keeps working.  No client must be built again.

=item * The secondaries of a primary, in F</var/spool/powerdns/secondaries>,
which C<pdns_client secondary> writes.  So the build gives each zone to them
again, and each secondary keeps taking the zones with the key that it has.  The
keys are in F<zones.db>.  No secondary must be built again.

=item * The file of each client of the API, in F</etc/nginx/pdns-api-clients>,
which C<pdns_client allow> writes.  So a client that was built after this
guest, or that an operator allowed by hand, still reaches the API from its
address.  The build has nginx read its configuration again after it restores
them.  No client must be built again.

=back

It does not keep the key of the API, unless C<api_key> sets one.  The guest
makes a new key, and the proxy presents it.  No client holds the key, so no
client notices.

The rest of the spool is not kept, because each build makes it again: the
zonefile and the SQL of each domain, F<run/>, and the sockets of pdns.

C<%SQLITE_DBS> in this module names each database, with its owner and its
mode.  To keep another database, add one line there.  C<remote_prepare> copies
each of them, and the secondaries, into F</var/spool/salvage/pdns>, which the
salvage fetches.  The files of the clients of the API need no copy, because
C<pdns_client allow> writes each whole, and C<remote_files> fetches the
directory.  C<restores> puts each back, in the C<data> target, before this
recipe starts pdns or the proxy.  A restore does nothing on a guest that
already has the database.  See C<restores> in L<Provisioner::Recipe>.

Both databases hold secrets: the tokens, and the keys of zones that pdns signs
or that a transfer uses.  So each copy is private wherever it is:

=over 4

=item * On the guest, the stage and each copy in it belong to root, with the
modes C<0700> and C<0600>.

=item * The fetch keeps those modes in the data directory of the domain on this
machine, and in any backup of the guest.  The backup recipe serves the stage as
the target C<pdns-var-spool-salvage-pdns>, and it is as fresh as the last
salvage.

=item * On the new guest, each copy passes through the domain directory, as
every salvage does.  The C<data> target gives that directory to the service
user, and then at once moves each copy to its path, owned by C<pdns>, with the
mode C<0600> for the tokens and C<0660> for the zones.  If the guest already
has a database, the C<data> target deletes the copy instead of leaving it
there.

=back

No step prints the database or a token.

=cut

use Text::Xslate;
use Net::IP;
use File::Slurper;

use Data::Validate::Domain();
use List::Util  qw{any uniq};
use Time::HiRes qw{time};

use Provisioner::Cookbook();
use Provisioner::IPPool();
use Provisioner::Recipe::nginx();
use Provisioner::Utils();
use Provisioner::Vars();
use Trog::Utils();

# The API socket as the host sees it.  pdns binds /api.sock inside its chroot,
# which is this path from outside.
our $API_SOCKET = '/var/spool/powerdns/api.sock';

# The key of the API, which the global fragment makes on the guest, and which
# only pdns, the proxy and pdns_client read.  See "The API proxy".
our $API_KEY_FILE = '/etc/powerdns/api-key';

# Where the proxy listens.  nginx passes the requests of other guests to it, and
# lexicon on this guest asks it directly.
our $PROXY_SOCKET = '/run/pdns-acl/proxy.sock';

# Where F<scripts/pdns_client> C<allow> writes the address of each client, a
# file for each, which the vhost of the API includes.  See "The API proxy".
our $API_CLIENTS_DIR = '/etc/nginx/pdns-api-clients';

# The databases of the guest that survive a rebuild.  See "What survives a
# rebuild".  Each entry is the name of its copy in the salvage, and the path,
# owner and mode of the database.  private says that the copy must not stay
# behind in the domain directory.
our %SQLITE_DBS = (
    'acl.db'   => { path => '/var/lib/pdns-acl/acl.db',     owner => 'pdns:pdns', mode => '0600', private => 1 },
    'zones.db' => { path => '/var/spool/powerdns/zones.db', owner => 'pdns:pdns', mode => '0660', private => 1 },
);

# The secondaries of a primary, which pdns_client secondary writes whole
# through a rename.  It is in the live spool, which the salvage cannot fetch
# whole, so remote_prepare copies it into the stage.
our $SECONDARIES = '/var/spool/powerdns/secondaries';

# Where remote_prepare copies the databases and the secondaries, and where
# they land in the salvage.  Only root can open it.
our $STAGE_DIR = '/var/spool/salvage/pdns';
our $SALVAGED  = 'pdns-salvage';

sub rate_limits {

    # A resolver asks over udp and asks often, and a recursor in front of this
    # server asks for everybody behind it.  The limit is high enough that only a
    # reflection flood reaches it.
    #
    # tcp is limited too, because a zone transfer and a large answer use it.
    # An unlimited protocol is the one that a flood uses.
    return ( 53 => 4096, '53/udp' => 4096 );
}

=head2 $recipe->listens()

The authoritative server on 2500, on 127.0.0.1, where the recursor on 53 sends
the zones that this guest serves.  C<rate_limits> names 53.

Returns the two claims, as a list of strings.

    my @claims = $recipe->listens();

=cut

sub listens {
    return qw{127.0.0.1:2500 127.0.0.1:2500/udp};
}

=head2 $recipe->subdomains()

C<dnsapi.$domain>, where the API proxy answers.

Returns the name C<dnsapi>, as a list.

    my @names = $recipe->subdomains();

=cut

sub subdomains {
    return qw{dnsapi};
}

=head2 $recipe->needs_address(%opts)

True.  The zone of the domain names the guest at its address, in the C<A>
record of the domain and in that of C<ns1>, the nameserver of the zone.  See
L<Provisioner::Recipe>.

Returns Bool, always true.

    my $bool = $recipe->needs_address( domain => 'test.test' );

=cut

sub needs_address {
    return 1;
}

=head2 $recipe->required_recipes(%opts)

Adds C<nostubresolver> and C<lexicon>, C<perl>, which installs the API proxy,
and C<nginx>, which serves it.  When C<relay_of()> of
L<Provisioner::Recipe::nginx> names a relay, C<dnsapi.$domain> is also a
public name of nginx, so the relay passes it to this guest.  On a guest that
runs L<Provisioner::Recipe::nginxrelay>, that relay is the guest itself.  See
L<Provisioner::Recipe::nginx/The names of a relay guest>.

L<Provisioner::Recipe::lexicon> is the client that writes records into the zone
of this server.

This server is the only thing that answers for the zone of the guest, and the
systemd stub resolver does not ask it.  lexicon looks up the zone through the
system resolver for C<--resolve-zone-name>, and step-ca validates dns-01 through
it.  So on the stub, the guest cannot resolve its own name.

A guest that holds its own zone lists this recipe, and
L<Provisioner::Recipe::registrar> refuses one that does not.  See
C<authority_of()> of L<Provisioner::Recipe::registrar>.

=over 4

=item opts - HASH - the options of the recipe, with C<domain>

=back

Returns each required recipe mapped to a sub that returns the options for it,
as a list of pairs.

    my %required = $recipe->required_recipes( domain => 'test.test' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    my @served = $self->served_names(%opts);
    return (
        nostubresolver => sub { return () },
        lexicon        => sub { return () },

        # The perl target runs after this fragment, so the proxy starts in the
        # postrun, when Starman and the proxy are installed.
        perl  => sub { return ( cpan_deps => [ { install => [ 'Starman', 'PowerDNS::API::ACL~>= 0.002' ] } ] ) },
        nginx => sub {
            return ( sites => [@served] ) unless defined Provisioner::Recipe::nginx::relay_of( $opts{domain} );
            return ( sites => [@served], public_names => { map { $_ => { vhost => $_ } } @served } );
        },
    );
}

# The names of the release trains of the authoritative server and of the
# recursor at repo.powerdns.com.
my $AUTH_KEY = qr/\A auth- [[:digit:]]+ \z/;
my $REC_KEY  = qr/\A rec- [[:digit:]]+ \z/;

sub args {
    return (
        type       => 'object',
        properties => {
            api_key => {
                type        => 'string',
                'x-secret'  => 1,
                description =>
                  'The key of the API on its unix socket, which only pdns, the API proxy and pdns_client present.  Every other client, on this guest as well, presents a token of its own to the proxy.  Made on the guest when nobody sets one, because it is a secret nobody chose rather than a decision an operator has to make; a secret: reference is how you set one deliberately.  It belongs to the server, so it is set on the domain of the guest, and a domain layered onto another guest does not set it.',
            },
            extra_records => { type => 'string' },

            api_allow => {
                type        => 'array',
                items       => { type => 'string' },
                default     => [],
                description =>
                  'More addresses or networks that may reach the API proxy.  The proxy already allows loopback, the addresses of this machine, the guest itself, and each guest that it issues a token to when that guest is built.  So name here the client of each token that an operator made by hand with pdns-acl, which nothing else allows, and the address that a guest arrives from through NAT.',
            },
            api_ipv6 => { type => 'boolean', default => 1, description => 'Whether the vhost of the API proxy listens on IPv6 as well.' },

            # The repo.powerdns.com release train to install from.  A release,
            # not auth-master, which is the development branch.  The API is on a
            # unix socket, and lexicon-pdns-af-unix.patch lets lexicon use it.
            # webserver-address takes a socket path only from PowerDNS 5.0.0.
            # On 4.9, pdns_server does not start and says "Unable to convert
            # presentation address".
            repo_branch => {
                type    => 'string', default => 'auth-51',
                pattern => "$AUTH_KEY"
            },

            # The release train of the recursor, from the same archive.  A
            # release, not a beta or an alpha, which the archive also has.
            rec_branch => {
                type        => 'string', default => 'rec-54',
                pattern     => "$REC_KEY",
                description => 'The release train of the recursor at repo.powerdns.com, such as rec-54.  Ubuntu has an older recursor, which reads no YAML.',
            },

            # Zones to forward to another resolver, as zone => address.
            forward_zones => { type => 'object', default => {} },

            secondary_of => {
                type        => 'string',
                format      => 'hostname',
                'x-uses'    => ['address'],
                description => 'A guest of this installation that runs pdns, whose zones this guest serves as a secondary.  Unset, the default, makes this guest a primary of its own zones.  See "Secondaries".',
            },
        },
    );
}

=head2 socket_credentials(domain)

The credentials with which lexicon on this guest writes the zone of
C<$opts{domain}>, through the API proxy on its unix socket.  See
C<lexicon_credentials()> of L<Provisioner::Recipe::registrar> for the keys that come
back.

The token is in C<key_file>, at C<token_path> of the domain.  The fragment of
the domain makes it in the postrun, with F<scripts/pdns_client> C<own>, because
C<pdns-acl> comes with the perl target.  It writes the zone of the domain and
every name below it, and nothing else on the guest.  So a domain layered onto
another guest cannot write the zone of that guest, and the key of the API is
not in the payload.

C<opts> is C<--resolve-zone-name>, because lexicon reduces a name to its
registrable form with tldextract before it asks for a zone.  A reserved TLD is
not a public suffix, so without the flag lexicon asks for the zone "test" and
gets a 404.

=over 4

=item domain

=back

Returns the credentials, as a list of key and value pairs.

    my %credentials = $recipe->socket_credentials( domain => 'test.test' );

=cut

sub socket_credentials {
    my ( $self, %opts ) = @_;

    return (
        type     => 'powerdns',
        user     => q{},
        key      => q{},
        key_file => $self->token_path( $opts{domain} ),
        opts     => '--resolve-zone-name',
        extra    => [ { key => 'PDNS_SERVER', value => $PROXY_SOCKET } ],
    );
}

=head2 client_credentials(guest, name, client)

What lexicon needs on another guest to write C<$name> through the proxy on
C<$guest>, as C<lexicon_credentials()> of L<Provisioner::Recipe::registrar> returns it.
The token is in C<key_file>, at C<token_path> of C<$client>, where
C<issue_grant> puts it.

C<opts> is C<--resolve-zone-name>, so that lexicon asks the DNS for the zone.
The guest resolves its own zone through C<$guest>.  See
L<Provisioner::Recipe::registrar>.

C<zone> is C<$name>, because C<$guest> holds the zone of that name.  The guest
asks C<$guest> through the stub of systemd-resolved, which answers a name with
no record with the C<SOA> of the root and not of the zone.  So lexicon can find
the zone of C<$name> and not the zone of C<www.$name> before the challenge of
C<www.$name> is written.

=over 4

=item guest - Str - the pdns guest that holds the zone

=item name - Str - the name to write

=item client - Str - optional: the domain that holds the token, C<$name> by default

=back

Returns the credentials, as a list of key and value pairs.

    my %credentials = $recipe->client_credentials( 'dns.test.test', 'test.test', 'www.test.test' );

=cut

sub client_credentials {
    my ( $self, $guest, $name, $client ) = @_;

    return (
        type     => 'powerdns',
        user     => q{},
        key      => q{},
        key_file => $self->token_path( $client // $name ),
        opts     => '--resolve-zone-name',
        zone     => $name,
        extra    => [ { key => 'PDNS_SERVER', value => "https://dnsapi.$guest" } ],
    );
}

=head2 token_path(name)

Where the token of C<$name> is, on the guest that writes C<$name>.

=over 4

=item name - Str - the name that the token writes

=back

Returns Str, the path of the token.

    my $path = $recipe->token_path('www.test.test');

=cut

sub token_path {
    my ( $self, $name ) = @_;
    return "/etc/lexicon/$name.token";
}

=head2 upstream_token_path(name)

Where the token is, on the guest of C<$name>, that writes the delegation of the
zone of C<$name> into the zone above, where a pdns guest holds that zone for an
account.  It is not C<token_path>, because a guest whose zone a pdns guest
holds has that token there already.

=over 4

=item name - Str - the domain whose zone is delegated

=back

Returns Str, the path of the token.

    my $path = $recipe->upstream_token_path('lab.customer.example');

=cut

sub upstream_token_path {
    my ( $self, $name ) = @_;
    return "/etc/lexicon/$name.upstream.token";
}

=head2 $recipe->grants($domain, %opts)

The TSIG key that the primary issues to C<$domain>, where C<secondary_of>
names that primary.  See L</Secondaries>.

Returns the grant, as a list of one hash reference with C<recipe>, C<guest>,
C<client> and C<secondary>, or an empty list.

    my @grants = $recipe->grants( 'ns2.test.test', secondary_of => 'ns1.test.test' );

=cut

sub grants {
    my ( $self, $domain, %opts ) = @_;

    return unless defined $opts{secondary_of};
    return { recipe => 'pdns', guest => Provisioner::Utils::dns_name( $opts{secondary_of} ), client => Provisioner::Utils::dns_name($domain), secondary => 1 };
}

=head2 $recipe->grant_terms($grant, %opts)

For the grant of a secondary, C<address>: the address of the secondary, which
the primary notifies and lets transfer its zones.  It is the address that the
address database records for it.

Returns C<address>, as a list of one pair, or an empty list for another grant.
Dies when the address database has no address of the secondary.

    my %terms = $recipe->grant_terms( { recipe => 'pdns', guest => 'ns1.test.test', client => 'ns2.test.test', secondary => 1 } );

=cut

sub grant_terms {
    my ( $self, $grant, undef ) = @_;

    return unless $grant->{secondary};
    my $client  = $grant->{client};
    my $address = Provisioner::IPPool::assignments()->{$client} // ( Provisioner::IPPool::guest_address($client) )[1];
    die "$client is a secondary of $grant->{guest}, which notifies it at its address, and it has none yet.  Assign it one with bin/assign_ip.\n" unless defined $address;
    return ( address => $address );
}

=head2 tsig_key_path(name)

Where the secret of the TSIG key of the secondary C<$name> is, on the
secondary.  See L</Secondaries>.

=over 4

=item name - Str - the secondary

=back

Returns Str, the path of the secret.

    my $path = $recipe->tsig_key_path('ns2.test.test');

=cut

sub tsig_key_path {
    my ( $self, $name ) = @_;
    return "/etc/powerdns/tsig/$name.key";
}

=head2 $recipe->secondaries_of($guest, $conf)

The guests whose C<secondary_of> names C<$guest>.  See L</Secondaries>.

=over 4

=item guest - Str - the primary

=item conf - HashRef - optional: the configuration, that of L<Provisioner::Cookbook> by default

=back

Returns a list of Str, the names of the secondaries, sorted.

    my @secondaries = $recipe->secondaries_of('ns1.test.test');

=cut

sub secondaries_of ( $, $guest, $conf = undef ) {
    my $primary     = Provisioner::Utils::dns_name($guest);
    my @secondaries = sort grep { local ($_) = $_; Provisioner::Utils::dns_name( Provisioner::Cookbook->domain_config( $_, $conf )->{pdns}{secondary_of} // q{} ) eq $primary } Provisioner::Cookbook->domains($conf);
    return @secondaries;
}

=head2 $recipe->issue_grant($grant, %terms)

The tokens that the guest of C<$grant> issues to its client, as C<issue_grant>
in L<Provisioner::Recipe> says.  A grant to this recipe is one of four kinds.

With C<secondary>, the client is a secondary of the guest, and the file is the
secret of its TSIG key, at C<tsig_key_path> of the client.  C<%terms> has the
C<address> of the client.  The command is F<scripts/pdns_client> C<secondary>,
which leaves the secret in that same path on the guest, for C<bin/provision> to
take.  See L</Secondaries>.

Without C<zones>, the guest holds the zone of the client, and the file is the
token that writes the client and the names below it, at C<token_path> of the
client.  The command is F<scripts/pdns_client> C<issue>.  It replaces the zone
and the token that a build before this one made, so each build starts from an
empty zone, which the guest fills again in its postrun.

With C<< zones => \@zones >>, the guest builds each of C<@zones> because an
account of L<Provisioner::Recipe::registrar> names it as the authority, and
the client is in one of them.  C<%terms> has C<< names => { $zone => \@names } >>
for that zone, and the file is the token that lets the client write only those
names, its own records, and their challenges, at C<token_path> of the client.
The command is F<scripts/pdns_client> C<grant>.  It leaves the zone alone,
because other guests serve names in it.  A zone with no names gets no token.

With C<delegation> as well, the client is delegated, and its zone is below the
one zone of C<zones>.  C<%terms> has C<names> for that zone too, and they are
the nameservers inside the zone of the client, which need glue.  The file is
the token that lets the client write only the C<NS> records at its name and
the C<A> record of each of those names, at C<upstream_token_path> of the
client.  The command is F<scripts/pdns_client> C<delegate>.  A delegation with
no glue gets the token as well, for its C<NS> records.

With C<< address => $address >> in C<%terms>, the command first runs
F<scripts/pdns_client> C<allow>, as C<allowed_first> says, for each kind of
grant but C<secondary>.  So a client that is built after this guest gets in,
without a build of this guest.  A client with no address in the address pool
gets its token and no address, and needs C<api_allow>.

=over 4

=item grant - HashRef - the grant, with C<guest>, C<client>, and maybe C<zones> and C<delegation>

=item terms - HASH - the terms: C<address>, and C<names> for a grant with C<zones>

=back

Returns a map from the path of each token on the client to the description of
how it is issued, as a list of pairs.

Dies as C<checked_names> does, and when C<address> is not one IPv4 or IPv6
address.

    my %files = $recipe->issue_grant( { guest => 'dns.test.test', client => 'www.test.test' } );

=cut

sub issue_grant {
    my ( $self, $grant, %terms ) = @_;
    my ( $guest, $client ) = @{$grant}{qw{guest client}};

    if ( $grant->{secondary} ) {
        $self->checked_names( $guest, $client );
        die "The address of the secondary $client, '" . ( $terms{address} // q{} ) . "', is not an address\n" unless Trog::Utils::is_ipv4( $terms{address} // q{} );
        my $path = $self->tsig_key_path($client);
        return ( $path => { issue => { guest => $guest, command => "$Provisioner::Vars::SCRIPT_DIR/pdns_client secondary $client $terms{address}", file => $path }, owner => 'root:root', mode => '0600' } );
    }

    if ( $grant->{delegation} ) {
        my ($zone) = @{ $grant->{zones} };
        my @names = sort @{ $terms{names}{$zone} // [] };
        $self->checked_names( $guest, $zone, $client, @names );
        my $path    = $self->upstream_token_path($client);
        my $command = join( q{ }, "$Provisioner::Vars::SCRIPT_DIR/pdns_client delegate", $zone, $client, @names );
        return ( $path => { issue => { guest => $guest, command => $self->allowed_first( $guest, $client, $terms{address}, $command ) }, owner => 'root:root', mode => '0600' } );
    }

    my %commands;
    if ( !$grant->{zones} ) {
        $self->checked_names( $guest, $client );
        %commands = ( $client => "$Provisioner::Vars::SCRIPT_DIR/pdns_client issue $client $guest" );
    }
    foreach my $zone ( @{ $grant->{zones} // [] } ) {
        my @names = sort @{ $terms{names}{$zone} // next };
        $self->checked_names( $guest, $zone, $client, @names );
        $commands{$client} = join( q{ }, "$Provisioner::Vars::SCRIPT_DIR/pdns_client grant", $zone, $client, @names );
    }

    return map { local ($_) = $_; $self->token_path($_) => { issue => { guest => $guest, command => $self->allowed_first( $guest, $_, $terms{address}, $commands{$_} ) }, owner => 'root:root', mode => '0600' } } keys %commands;
}

=head2 $recipe->allowed_first($guest, $client, $address, $command)

C<$command>, which makes the token of C<$client> on C<$guest>, behind
F<scripts/pdns_client> C<allow>, so that the vhost of the API allows
C<$client> from C<$address> first.  A client that the vhost does not allow
gets no token.  See L</The API proxy>.

=over 4

=item guest - Str - the pdns guest

=item client - Str - the domain that gets the token

=item address - Str - the address of the client, or undef for none

=item command - Str - the command that makes the token

=back

Returns Str, the command, as it was where C<$address> is undef.

Dies when C<$address> is not one IPv4 or IPv6 address.

    my $command = $recipe->allowed_first( 'dns.test.test', 'www.test.test', '10.0.0.2', 'pdns_client issue www.test.test dns.test.test' );

=cut

sub allowed_first ( $, $guest, $client, $address, $command ) {
    return $command                                                                    unless defined $address;
    die "The vhost of the API of $guest allows addresses, and '$address' is not one\n" unless $address =~ m/\A[[:xdigit:].:]+\z/ && Net::IP->new($address);
    return "$Provisioner::Vars::SCRIPT_DIR/pdns_client allow $client $address && $command";
}

=head2 $recipe->revoke_grant($grant)

How C<bin/destroy> takes C<$grant> back, as C<revoke_grant> in
L<Provisioner::Recipe> says.  With C<secondary>, F<scripts/pdns_client>
C<unsecondary> takes the zones back from the client, and its key.  Without C<zones>, F<scripts/pdns_client>
C<release> deletes the zone of the client and its token.  With C<zones>,
F<scripts/pdns_client> C<revoke> deletes the token of the client in each zone,
and the zones stay.  It asks about every zone of the grant, because a token
that is gone already is no error.  Before either, F<scripts/pdns_client>
C<disallow> deletes the address that C<issue_grant> allowed, so the vhost of
the API no longer answers the client.  If the guest is not up, what it holds stays,
and C<bin/provision> replaces it when the client is built again.

=over 4

=item grant - HashRef - the grant, with C<guest>, C<client>, and maybe C<zones>

=back

Returns the revocation, with C<command>, C<doing>, C<done> and C<stays>, as a
list of key and value pairs.

Dies as C<checked_names> does.

    my %revocation = $recipe->revoke_grant( { guest => 'dns.test.test', client => 'www.test.test' } );

=cut

sub revoke_grant {
    my ( $self,  $grant )  = @_;
    my ( $guest, $client ) = @{$grant}{qw{guest client}};

    my $replaced = "bin/provision replaces them when $client is built again";
    if ( $grant->{secondary} ) {
        $self->checked_names( $guest, $client );
        return (
            command => "$Provisioner::Vars::SCRIPT_DIR/pdns_client unsecondary $client",
            doing   => "stop serving the zones to the secondary $client",
            done    => "Stopped serving the zones to the secondary $client",
            stays   => "its zones still name $client, notify it and let it transfer them.  Run pdns_client unsecondary $client there",
        );
    }

    # First, so that what the command exits with is what the token did.
    my $disallow = "$Provisioner::Vars::SCRIPT_DIR/pdns_client disallow $client";
    if ( !$grant->{zones} ) {
        $self->checked_names( $guest, $client );
        return (
            command => "$disallow ; $Provisioner::Vars::SCRIPT_DIR/pdns_client release $client",
            doing   => "remove the zone, the token and the address of $client",
            done    => "Removed the zone, the token and the address of $client",
            stays   => "the zone, the token and the address of $client stay on it.  $replaced",
        );
    }

    my @zones = @{ $grant->{zones} };
    $self->checked_names( $guest, $client, @zones );
    return (
        command => join( ' ; ', $disallow, map { "$Provisioner::Vars::SCRIPT_DIR/pdns_client revoke $_ $client" } @zones ),
        doing   => "remove the zone tokens and the address of $client",
        done    => "Removed the zone tokens and the address of $client",
        stays   => "the zone tokens and the address of $client stay on it.  $replaced",
    );
}

=head2 checked_names(names)

Makes sure that each of C<@names> is a domain in lower case, as
L<Data::Validate::Domain> judges it, with the reserved TLDs as private ones.
Each of them goes into a command that root runs on a pdns guest.

=over 4

=item @names - Str - each name to check

=back

Returns Int, 1, when every name is a domain.

Dies when a name is undefined, not in lower case, or not a domain.

    $recipe->checked_names( 'test.test', 'www.test.test' );

=cut

sub checked_names {
    my ( $self, @names ) = @_;

    my %private = map { $_ => 1 } Provisioner::Utils::reserved_tlds();
    foreach my $name (@names) {
        die "A command that root runs on a pdns guest takes domains, and '" . ( $name // q{} ) . "' is not one\n"
          unless defined $name && $name eq lc $name && Data::Validate::Domain::is_domain( $name, { domain_private_tld => \%private } );
    }

    return 1;
}

=head2 $recipe->api_clients($domain)

Each domain of the configuration that the guest of C<$domain> grants a token
of its API, as C<grants()> of L<Provisioner::Recipe::registrar> says: a domain
that C<delegated_to()> says is delegated to this guest, and a domain in a zone
that an account names this guest the C<authority> of.  A token that an
operator made by hand with C<pdns-acl> is not in the configuration, so its
client is not here.

Only C<enrich> asks this, and it dies as C<account_zones()> of
L<Provisioner::Recipe::registrar> does.  So nothing that F<bin/destroy> reads
asks it.

=over 4

=item domain - Str - a domain on the pdns guest

=back

Returns the domains, sorted, as a list.

    my @clients = $recipe->api_clients('ns.test.test');

=cut

sub api_clients ( $, $domain ) {
    my $registrar = Provisioner::Cookbook->load('registrar');
    my $server    = Provisioner::Utils::dns_name( Provisioner::Cookbook->machine_of($domain) );
    return grep {
        local ($_) = $_;
        my $client = $_;
        any { $_->{guest} eq $server } $registrar->grants($client);
    } Provisioner::Cookbook->domains();
}

=head2 $recipe->relies_on($domain, $conf, %opts)

The reliances of C<relies_on> in L<Provisioner::Recipe>, and a weak one that
uses the C<address> of each other domain of C<$conf> whose zone this guest
holds: each that C<delegated_to()> of L<Provisioner::Recipe::registrar> says
is delegated to C<$domain>.  C<api_allowed> holds the address that each of
them had when this guest was built.  The grant of the client allows the
address that it has when it is built, so the client does not need this guest
to be built again.  But the address in C<api_allowed> stays until this guest
is built again.  See L</The API proxy>.

A domain that writes its records in a zone that an account names this guest
the authority of calls the API too, as C<account_authority()> of
L<Provisioner::Recipe::registrar> says.  So does a domain that writes the
delegation of its zone into such a zone, as C<upstream_authority()> there
says.  So each gets the same weak reliance, and C<api_allowed> holds its
address as well.

Returns a list of HashRef, the reliances.

    my @reliances = $recipe->relies_on( 'ns.test.test', $conf );

=cut

sub relies_on ( $self, $domain, $conf, %opts ) {
    my $registrar = Provisioner::Cookbook->load('registrar');
    my $name      = Provisioner::Utils::dns_name($domain);
    my @clients   = grep { local ($_) = $_; $_ ne $domain && ( $registrar->delegated_to( $_, $conf ) // q{} ) eq $name } Provisioner::Cookbook->domains($conf);
    foreach my $client ( Provisioner::Cookbook->domains($conf) ) {
        next if $client eq $domain;
        my @writes = ( ( $registrar->account_authority( $client, $conf ) )[0], ( $registrar->upstream_authority( $client, $conf ) )[0] );
        push( @clients, $client ) if any { ( $_ // q{} ) eq $name } @writes;
    }
    return (
        $self->SUPER::relies_on( $domain, $conf, %opts ),
        map { +{ guest => $_, weak => 1, uses => ['address'], why => "holds the zone of $_, and allows the API calls of $_ from the address that $_ had when this guest was built" } } @clients,
    );
}

sub enrich {
    my ( $self, %opts ) = @_;

    my $extras = $opts{extra_records} // '';
    if ($extras) {
        my $is_abs_path = index( $extras, '/' ) == 0;
        $extras = "$opts{data_source}/$opts{domain}/$extras" unless $is_abs_path;
        $opts{extra_records} = File::Slurper::read_text($extras);
    }

    $opts{serial} = int time;

    $opts{api_socket}   = $API_SOCKET;
    $opts{api_key_file} = $API_KEY_FILE;
    $opts{proxy_socket} = $PROXY_SOCKET;
    $opts{token_file}   = $self->token_path( $opts{domain} );

    # For the guest test, which salvages the tokens as bin/new_config does.
    $opts{salvage_command} = join( ' && ', $self->remote_prepare( @opts{qw{install_dir domain}} ) );
    $opts{stage_dir}       = $self->salvage_staging_dir;
    $opts{salvaged}        = $self->salvage_destination_dir;

    # Nobody can ask a server on loopback, and the zone above names this one.
    # The address of the guest, because a domain layered onto it has an
    # address of its own, and the server listens only where its guest does.
    $opts{public_address} = ( Provisioner::IPPool::guest_address( $opts{domain} ) )[1] // $opts{main_ip};

    # A client that is built later gets in through the file that its grant
    # writes into api_clients_dir.  See "The API proxy".
    my @ours = @{ $opts{transfer_ips} // [] };
    push( @ours, $opts{transfer_ip} ) if !@ours && $opts{transfer_ip};
    my @clients = map { local ($_) = $_; $opts{ipmap}{ Provisioner::Cookbook->machine_of($_) } // () } $self->api_clients( $opts{domain} );
    $opts{api_allowed}      = [ uniq( qw{127.0.0.1 ::1}, @ours, $opts{public_address} // (), sort(@clients), @{ $opts{api_allow} } ) ];
    $opts{api_clients_dir}  = $API_CLIENTS_DIR;
    $opts{secondaries_file} = $SECONDARIES;

    $opts{acme_port} = Provisioner::Cookbook->load('acmeca')->port_for( $opts{domain} ) if any { $_ eq 'acmeca' } @{ $opts{modules} // [] };

    # The names that the registrar publishes in the zone of the domain, so the
    # zone file and the publisher agree.  See zone_aliases in
    # Provisioner::Recipe::registrar.
    my $registrar = Provisioner::Cookbook->load('registrar');
    $opts{domain_aliases} = [ $registrar->zone_aliases(%opts) ];
    $opts{address_names}  = [ $registrar->zone_address_names(%opts) ];
    $opts{zone_records}   = [ $registrar->zone_records(%opts) ];

    # The zones that an account of the registrar names this guest the authority
    # of, once for the guest and not again for a domain layered onto it.
    my $server = Provisioner::Utils::dns_name( Provisioner::Cookbook->machine_of( $opts{domain} ) );
    my %zones  = $registrar->configured_zones( $opts{domain} );
    my @held   = $server eq Provisioner::Utils::dns_name( $opts{domain} ) ? sort grep { Provisioner::Utils::dns_name( $zones{$_}{authority} // q{} ) eq $server } keys %zones : ();
    $self->checked_names(@held) if @held;
    $opts{held_zones}      = \@held;
    $opts{held_nameserver} = "ns1.$server";

    # The recursor of this guest answers its lexicon too.  Where the zone above
    # the zone of the domain is a zone of an account that another pdns guest
    # holds, it asks that guest for the zone above, and for the zone of that
    # guest, where its API is.  See upstream_authority in
    # Provisioner::Recipe::registrar.
    my ( $upstream, $above ) = $registrar->serves_itself( $opts{domain} ) ? $registrar->upstream_authority( $opts{domain} ) : ();
    if ( defined $upstream ) {
        my $address = ( $opts{ipmap} // {} )->{$upstream};
        die "$opts{domain} writes the delegation of its zone on $upstream, and the installation gave $upstream no address to ask it at.  Give it an address of the pool, so that its address is recorded.\n"
          unless $address;
        $opts{forward_zones} = { %{ $opts{forward_zones} // {} }, map { $_ => $address } uniq( $above, ( $registrar->serves_itself($upstream) ? $upstream : () ) ) };
    }

    return %opts unless defined $opts{secondary_of};

    # A secondary holds no zone of its own.  It takes the zones of its primary,
    # which notifies it from the address that the address database records.
    # See "Secondaries".
    my $primary = Provisioner::Utils::dns_name( $opts{secondary_of} );
    my ( $kind, $address ) = Provisioner::Utils::fleet_address( $primary, domain => $opts{domain}, ipmap => $opts{ipmap} );
    die "$opts{domain} is a secondary of $primary, which has no address in the address database, and a secondary takes zones only from the address of its primary\n" unless $kind eq 'address' && Trog::Utils::is_ipv4($address);
    $self->checked_names( $primary, Provisioner::Utils::dns_name( $opts{domain} ) );
    $opts{held_zones}      = [];
    $opts{primary_address} = $address;
    $opts{secondary_name}  = Provisioner::Utils::dns_name( $opts{domain} );

    return %opts;
}

=head2 template_files()

The zonefile, the configuration of the authoritative server and of the
recursor, the rule of rsyslog for its log and the logrotate rule of that log,
the files of the API proxy, and the timer that forwards the new zones of a
secondary.  It ignores the loaded recipes that
the caller passes.

Returns a map from each template to the file that it renders, as a list of
pairs.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ($self) = @_;

    return (
        'pdns.zone.tt'             => 'zonefile',
        'pdns.held_zones.tt'       => 'pdns-held-zones.sh',
        'pdns.domain.tt'           => 'pdns-domain.conf',
        'pdns.global.tt'           => 'pdns-global.conf',
        'pdns.recursor.tt'         => 'pdns-recursor-domain.conf',
        'pdns.recursor.lua.tt'     => 'pdns-recursor-domain.lua',
        'pdns.recursor.yml.tt'     => 'pdns-recursor.yml',
        'pdns.rsyslog.tt'          => '10-powerdns.conf',
        'pdns.logrotate.tt'        => 'pdns.logrotate',
        'pdns.api.tt'              => 'pdns-api.conf',
        'pdns.acl.psgi.tt'         => 'pdns-acl.psgi',
        'pdns.api_key.tt'          => 'pdns-api-key',
        'pdns.acl.service.tt'      => 'pdns-acl.service',
        'pdns.acl.nginx.tt'        => 'pdns-acl.nginx.conf',
        'pdns.acl.dropin.tt'       => 'pdns-acl.dropin.conf',
        'pdns.chroot.dropin.tt'    => 'pdns-chroot.dropin.conf',
        'pdns.forwards.service.tt' => 'pdns-forwards.service',
        'pdns.forwards.timer.tt'   => 'pdns-forwards.timer',
    );
}

=head2 $recipe->sqlite_dbs()

C<%SQLITE_DBS>: the tokens and the zones.  See L</What survives a rebuild>,
and C<sqlite_dbs> in L<Provisioner::RecipeRole::SQLiteSalvage>, which makes
the salvage, the fetch and the restore of each.

Returns a list of pairs, from the name of each copy to a HashRef, as
C<sqlite_dbs> in L<Provisioner::RecipeRole::SQLiteSalvage> says.

    my %dbs = $recipe->sqlite_dbs();

=cut

sub sqlite_dbs {
    return %SQLITE_DBS;
}

=head2 $recipe->remote_prepare($install_dir, $domain, %opts)

A command that copies C<$SECONDARIES> into the stage, which the salvage
fetches with the databases.  The role adds the copies of the databases.  A
guest without the file keeps the copy that the stage has.  See
C<remote_prepare> in L<Provisioner::Recipe>.

Returns one Str, the command.

Dies when the path or the stage holds a single quote.

    my @commands = $recipe->remote_prepare( '/opt/domains', 'test.test' );

=cut

sub remote_prepare {
    my ($self) = @_;
    my $stage = $self->salvage_staging_dir;
    die "pdns: $SECONDARIES or $stage holds a single quote\n" if index( "$SECONDARIES$stage", q{'} ) >= 0;

    # The file is written whole through a rename, so a copy is never half of
    # it.  A new name first, so a copy that fails keeps the last good one.
    return ("if [ -e '$SECONDARIES' ]; then umask 077 && mkdir -p '$stage' && chmod 0700 '$stage' && cp -P '$SECONDARIES' '$stage/secondaries.new' && mv '$stage/secondaries.new' '$stage/secondaries'; fi");
}

=head2 $recipe->remote_files($install_dir, $domain, %opts)

C<$API_CLIENTS_DIR>, the file of each client of the API, to
F<pdns-api-clients>.  The role adds the stage.

Returns one pair of Str.

    my %path_map = $recipe->remote_files( '/opt/domains', 'test.test' );

=cut

sub remote_files {
    return ( "$API_CLIENTS_DIR/" => 'pdns-api-clients/' );
}

=head2 $recipe->restores(%opts)

The secondaries, from the stage, and the files of the clients of the API, both
owned by root.  The role adds the databases.  See C<restores> in
L<Provisioner::Recipe>.

=over 4

=item opts - HASH - C<install_dir> and C<domain>

=back

Returns two pairs, from each destination to a HashRef.

    my %restores = $recipe->restores( install_dir => '/opt/domains', domain => 'test.test' );

=cut

sub restores {
    my ( $self, %opts ) = @_;
    my $domain_dir = "$opts{install_dir}/$opts{domain}";
    return (
        $SECONDARIES => { from => "$domain_dir/" . $self->salvage_destination_dir . '/secondaries', owner => 'root:root', mode => '0644' },

        # X keeps the directory searchable and leaves each file unexecutable.
        $API_CLIENTS_DIR => { from => "$domain_dir/pdns-api-clients", owner => 'root:root', mode => 'u=rwX,go=rX' },
    );
}

=head2 $recipe->salvage_staging_dir()

C<$STAGE_DIR>, which C<salvage_staging_dir> in
L<Provisioner::RecipeRole::SQLiteSalvage> describes.

Returns Str, the path.

    my $stage = $recipe->salvage_staging_dir();

=cut

sub salvage_staging_dir {
    return $STAGE_DIR;
}

=head2 $recipe->salvage_destination_dir()

C<$SALVAGED>, which C<salvage_destination_dir> in
L<Provisioner::RecipeRole::SQLiteSalvage> describes.

Returns Str, the path in the data directory.

    my $salvaged = $recipe->salvage_destination_dir();

=cut

sub salvage_destination_dir {
    return $SALVAGED;
}

sub formatters {
    return (
        reverse_ip => Text::Xslate::html_builder(
            sub {
                my $ip = shift;
                return Net::IP->new($ip)->reverse_ip();
            }
        ),
        email_for_dns => Text::Xslate::html_builder(
            sub {
                my $email = shift;
                $email =~ tr/@/./;
                return $email;
            }
        ),
    );
}

sub tests {
    return qw{pdns.tt pdns.acl.tt};
}

=head2 $recipe->fetch_hosts()

The PowerDNS apt repository, which this recipe adds and installs from.

Returns the host of the repository, as a list.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    return qw{repo.powerdns.com};
}

=head2 $recipe->cache_classes()

The classes of the cache for the PowerDNS apt repository, from
C<apt_repo_classes>.

Returns the classes, as a list.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    my ($self) = @_;
    return $self->apt_repo_classes('repo.powerdns.com');
}

with 'Provisioner::RecipeRole::SQLiteSalvage';

1;

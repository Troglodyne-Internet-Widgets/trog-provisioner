package Provisioner::Recipe::registrar;

#ABSTRACT: Which server holds the zone of a domain, how lexicon reaches it, and its records.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use Cpanel::JSON::XS();
use File::Copy();
use File::Slurper::Temp();
use List::Util qw{uniq};

use Provisioner::Cookbook();
use Provisioner::IPPool();
use Provisioner::Utils();
use Provisioner::Vars();
use Trog::Utils();

=head1 Provisioner::Recipe::registrar

=head2 CONFIGURATION

    _base:
        registrar:
            type: easydns
            user: "secret:registrar/easydns_token/username"
            key:  "secret:registrar/easydns_token/password"

    web.lab.example.net:
        registrar:
            authority: ns.example.net

=head2 DESCRIPTION

This recipe is the DNS client of a domain.  It says which server holds the
zone of the domain, it gives lexicon the credentials for that server, and it
publishes the records of the domain there.  So dehydrated can write an
C<_acme-challenge> record into the zone.  Every recipe that serves a name
requires this recipe, and so does L<Provisioner::Recipe::letsencrypt>.

One of three servers holds the zone.  C<authority_of> decides which:

=over 4

=item * The C<pdns> of the guest itself, where C<authority> names the guest, or
where the guest is under a reserved TLD, names no C<authority>, and is in no
zone that an account lists.  No public
registrar holds a zone for C<.test>.  The guest must then run C<pdns>, as
another guest must that C<authority> names.

=item * The C<pdns> of another guest, which C<authority> names.  See below.

=item * The registrar that C<type>, C<user> and C<key> name.  You usually write
those once in C<_base>, and every domain inherits them, because a fleet usually
has one registrar.

=back

A guest that runs pdns does not hold its own zone for that reason alone.  It
can be the authority of other guests while a public registrar holds its own
name.  A guest that does hold its own zone names itself as its C<authority>.

=head2 A pdns guest can be the registrar

C<authority> names a guest of this installation that runs
L<Provisioner::Recipe::pdns>.  That guest then holds a zone of the name of this
domain, and this domain writes its records there, through the API proxy of that
guest, with a token of its own.  See L<Provisioner::Recipe::pdns/Zones of other
guests>.  C<bin/provision> makes the zone and the token when it builds this
guest, and C<bin/destroy> removes them.  This domain relies on that guest,
see C<relies_on>, so C<bin/provision> builds that guest first.  See
C<named_guests()> of L<Provisioner::Cookbook>.

The guest asks the authority for the names in its own zone, and for the names
of the authority itself where the authority holds its own zone.  A drop-in of
systemd-resolved routes those names there.  So lexicon finds the API of the
authority, and the zone of a name, before any public resolver knows of them,
and also under a reserved TLD.

A pdns guest under a reserved TLD serves the API with a certificate from its own
CA, which the fleet authority signs.  See L<Provisioner::Recipe::acmeca>.  So a
domain whose authority is such a guest gets that authority as a trust anchor,
at the path where acmeca installs it.

=head2 The zone above delegates the zone

Where a pdns of this installation holds the zone of a domain, on the guest
itself or on another guest, the zone of the registered domain delegates it with
an C<NS> record.  The record names the authority, or C<ns1> of a guest that
holds its own zone.  Where that name is inside the zone, as C<ns1> is, an C<A>
record of it in the zone above tells a resolver where to ask.  That record is
glue in the zone above, not at the registry.  The guest writes both through
the registrar that C<type>, C<user> and C<key> name, which is usually the one
of C<_base>.  It writes them first in its postrun, in slot 0, which is before
the tasks of every target.  The fetcher of L<Provisioner::Recipe::letsencrypt>
runs in the postrun as well, and the CA looks for the challenge through the
zone above.  letsencrypt requires this recipe, so the fetcher otherwise runs
first, and the CA finds no zone.  The delegation needs only lexicon and the
shortcut of the zone above, and both are on the guest before the postrun
starts.  Under a reserved TLD there is no zone above to write to, and the
guest writes none.

C<bin/destroy> takes the delegation back before the guest goes, through the
same shortcut on the guest: the C<NS> record that names the nameserver of the
domain, and the glue, each only where it still has the content that the guest
wrote.  An C<NS> record of another nameserver, or another address of the name,
stays.  If the guest is not up, the delegation stays, and C<bin/destroy> says
what to run.  See C<undelegation>.

A guest that is the authority of other domains holds their zones, and the zone
above each of them delegates it to that guest.  So C<bin/destroy> refuses to
destroy the guest while the configuration names it as the authority of a
domain.  It names those domains.  With C<--undelegate-zones>, it takes the
delegation of each of them back, on the guest of each domain, and then
destroys the guest.  Those domains are the ones whose C<relies_on> uses the
C<zone> of the guest, as C<relying_on()> of L<Provisioner::Cookbook> finds them.

So the domain needs at least three labels, as C<web.example.net> does.  A
registered domain itself is delegated at the registry, with glue records, which
most registrars have no API for.  So the recipe refuses a domain of two labels
outside a reserved TLD.

=head2 Accounts, and the zones that they hold

C<accounts> names each registrar account of this installation once, with the
C<type>, C<user> and C<key> of its registrar, and lists the zones that it
holds:

    _base:
        registrar:
            accounts:
                ours:
                    type: easydns
                    user: "secret:registrar/ours/username"
                    key:  "secret:registrar/ours/password"
                    zones: [ ours.example, other.example ]
                customer:
                    type: route53
                    key:  "secret:registrar/customer/token"
                    zones: [ customer.example ]

A domain in one of these zones writes its own records with that account: the
domain is the zone, or a name under it.  So an installation whose zones are at
several accounts, or behind tokens scoped to one domain each, lists each zone
once here, and a domain needs no C<type>, C<user> or C<key> of its own.  The
account comes before the C<type>, C<user> and C<key> of the registrar, which
are for a domain in a zone that no account lists.  Where two listed zones hold
the domain, the longer one does.  A zone is at one registrar, so the recipe
refuses a zone that two accounts list.

Each domain writes only its own names, through its own lexicon shortcut,
F</opt/lexicon/DOMAIN>.  A served name outside the domain, such as a public
name of L<Provisioner::Recipe::nginx> in another zone, is not written by this
guest at all.  See
L<Provisioner::Recipe::nginx/Names that reach the guest through a proxy>.

=head2 Zones that a pdns guest holds

An account can name an C<authority> in place of C<type>, C<user> and C<key>:
a guest of this installation that runs pdns.  Its zones are zones that the
owner delegated to our nameservers at their own registrar, so that pdns
answers for them:

    _base:
        registrar:
            accounts:
                ours:
                    authority: ns.ours.example
                    zones: [ customer.example ]

The authority builds each of these zones, with an C<SOA> record and an C<NS>
record that name its C<ns1>, which is the one nameserver of the zone.  A
rebuild keeps a zone that its database holds already.  See L<Provisioner::Recipe::pdns/Zones that it holds for accounts>.

A domain that is one of these zones, or a name under one, writes its own names
there through its own lexicon shortcut, with a token that the authority grants
it.  See C<grants>.  The token can write the names that the domain serves in
the zone, the records of the domain at and below its own name, and the
challenges of those names, and nothing else.  So several guests can have
domains in one zone, and none of them can change the names of another.
F<bin/destroy> removes the token of a domain, and leaves the zone.

Such a domain relies on the authority, as C<account_reliance> says.  So
C<bin/provision> builds the authority first, and C<bin/destroy> refuses to
destroy the authority while a domain writes in one of its zones, and names
that domain.  A domain whose own C<authority> names a guest writes there and
not in the zone of the account.

The domain reaches the authority as a domain that names it as its
C<authority> does.  Its drop-in of systemd-resolved routes the zone of the
account, and the zone of the authority where the authority holds its own, to
the address of the authority.  So lexicon finds the API of the authority, and
the zone, before any public resolver knows of them.  Its lexicon shortcut
names the zone of the account, so lexicon writes there.  An authority under a
reserved TLD gives its trust anchor as well.  See C<authority_route>.

This holds under a reserved TLD too.  A zone that an account lists comes
before the default that a guest under a reserved TLD holds its own zone.

The owner delegates the zone before its names are built, because the CA asks
the delegated nameservers for each challenge.  F<bin/check_delegation> says
whether the delegation is in place.  F<docs/PUBLIC_NAMES.md> has the whole
procedure.

Write these accounts in C<_base>.  The authority reads them from its own
configuration, and a domain sees them in its own.

=head2 A zone that nothing here can write

Sometimes no server of this installation can write the zone of a domain.  You
do not control the zone, or its provider has no API.  Set C<unmanaged> for such
a domain:

    web.example.org:
        registrar:
            unmanaged: 1

Then the guest writes nothing into the zone of the domain.  It publishes none
of the records of the domain, so you make them by hand.  It gets no lexicon
shortcut for the domain, and L<Provisioner::Recipe::letsencrypt> does not set
up dehydrated for it, because dehydrated answers only a C<dns-01> challenge.
So the guest keeps the self-signed certificate that the C<ssl> target makes.

C<bin/new_config> offers to set it.  Where no server of this installation holds
the zone, no account lists a zone that holds the domain, and the registrar
names no C<type>, it asks at the terminal whether to build the domain anyway.
A yes writes C<unmanaged> into the file of the domain.  See C<unmanaged>.

=head2 The name of the guest itself

Every name that the zone holds for a domain behind a relay of
L<Provisioner::Recipe::nginxrelay> reaches the relay, because the relay serves
them.  So the domain has one more name, C<internal_name> in its C<_global>,
which reaches its guest and never the relay.  This recipe publishes it as an
C<A> record at C<main_ip>, the address of the guest, and not at C<address>,
which can be the address of the relay.  The default is C<internal.$domain>.

One rule holds for every domain, relay or not.  The name is per domain: a domain
in C<_shared> has a name of its own, at the address of the guest that it shares.
The name goes in the zone of the domain, and a name outside it is refused,
because the domain writes only its own names.  An RFC 1918 address in a public
zone is ordinary, as C<publication> says.

Where a registrar cannot take a private address, set C<unmanaged>.  The guest
then publishes nothing, and the run reports the record that you have to make by
hand, in the setup log.  Make it in a zone that you control, or in the DNS of
your LAN.

C<ssh> to this name, and not to the public name of the domain.  The public name
reaches the relay, and the host key of the relay must not be accepted under it.

=head2 The SPF record of the domain

Every guest sends mail as C<root@DOMAIN>: the output of cron, at(1) and the
makefile.  A DMARC policy at the domain above, such as C<p=reject>, covers that
name too, and the mail passes only with an SPF record or a DKIM signature of the
name.  So this recipe publishes C<spf> at the domain, as a C<TXT> record that
the publisher matches by its start, C<v=spf1>.  It replaces an SPF record that
somebody made there by hand.

The default, C<v=spf1 a -all>, passes the address of the A record of the
domain.  That is the guest itself, or the relay in front of it, which is where
the mail of a guest behind a relay has to leave from.  Where mail of the domain
also comes from elsewhere, such as a mail provider, set C<spf> to a record that
names both.  A recipe that publishes an SPF record of its own at the domain,
such as L<Provisioner::Recipe::mail>, owns the policy, and this recipe then
publishes none.

=head2 It installs nothing, and publishes the records of the domain

This recipe starts no service.  It supplies the credentials in
C<lexicon_credentials>, and the server that holds the zone is a service of its
own.

It publishes the C<A> record of the domain and a C<CNAME> for each of its
names, through the lexicon shortcut.  See C<publication>, which also says how
to publish another address.

=cut

# An SPF record: the version, then terms with one space before each.  No term
# has a quote or a backslash, so the record goes into a shell line as it is.
my $SPF = qr/\A v=spf1 (?: [ ] [^\s[:cntrl:]"'\\]+ )* \z/;

=head2 $recipe->args()

Returns the schema of the configuration.  The C<description> of each key
documents it.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            type => {
                type        => 'string',
                description =>
                  'The provider name dns-lexicon knows this registrar by -- easydns, route53, cloudflare.  It names the environment variables lexicon reads and the shortcut installed for it, so it has to be what lexicon calls them rather than what you do.  Required where this registrar holds the zone.  Where a pdns of this installation holds it, outside a reserved TLD, it is the registrar that the NS record of the zone of the domain goes to, so it is required there too.',
            },
            authority => {
                type        => 'string',
                format      => 'hostname',
                description =>
                  'A guest of this installation that runs pdns, and holds a zone of the name of this domain.  This domain then writes its records there, and resolves the names of that zone through it.  Where this names the guest itself, its own pdns holds its zone.  Outside a reserved TLD, the domain needs at least three labels, because the zone above delegates its zone with an NS record.  The default is the guest itself under a reserved TLD, and otherwise the registrar of type.',
            },
            hostnames => {
                type        => 'array',
                items       => { type => 'string' },
                default     => [],
                description => 'The names under the domain that the recipes on it serve.  Each recipe hands its own over: see served_names in Provisioner::Recipe.  Not for an operator to write; configure an alias in the aliases of _global.',
            },
            address => {
                type        => 'string',
                format      => 'ipv4',
                description => 'The address that the A record of the domain names.  The default is main_ip, the address the guest was built with.  Set it for a guest that is reached through a port forward on a gateway.',
            },
            spf => {
                type        => 'string',
                pattern     => "$SPF",
                default     => 'v=spf1 a -all',
                description => 'The SPF record of the name of the domain.  The default passes the address of its A record, which is address, and nothing else.  Set it where other servers send mail as the domain too, such as a mail provider elsewhere.  A recipe that publishes an SPF record of its own, such as mail, replaces this.  See "The SPF record of the domain".',
            },
            user => {
                type        => 'string',
                default     => q{},
                description => 'The account, where the provider wants one alongside the token.  Empty is normal: most of them authenticate with a token alone.',
            },
            internal_name => {
                type        => 'string',
                format      => 'hostname',
                description => 'Not for an operator to write here.  The internal_name of the _global of the domain, which Provisioner::Cookbook declares and defaults, arrives in this field.  The guest publishes it as an A record at its own address.  See "The name of the guest itself".',
            },
            unmanaged => {
                type        => 'boolean',
                default     => 0,
                description => 'Nothing of this installation writes the zone of this domain, because you do not control the zone, or its provider has no API.  The guest publishes none of the records of the domain, so you make them by hand, and it keeps its self-signed certificate.  bin/new_config offers to set this where nothing holds the zone.  See "A zone that nothing here can write".',
            },
            accounts => {
                type                 => 'object',
                default              => {},
                additionalProperties => {
                    type                 => 'object',
                    oneOf                => [ { required => ['type'] }, { required => ['authority'] } ],
                    additionalProperties => 0,
                    properties           => {
                        authority => {
                            type        => 'string',
                            format      => 'hostname',
                            description => 'A guest of this installation that runs pdns, in place of type, user and key.  It holds the zones of this account, and builds each of them.  See "Zones that a pdns guest holds".',
                        },
                        type  => { type => 'string', description => 'The provider of this account, as lexicon calls it.' },
                        user  => { type => 'string', default     => q{}, description => 'The account, where the provider wants one.' },
                        key   => { type => 'string', default     => q{}, 'x-secret'  => 1, description => 'The token of this account, as a secret: reference.' },
                        zones => {
                            type        => 'array',
                            items       => { type => 'string', format => 'hostname', 'x-not-guest' => 1 },
                            default     => [],
                            description => 'The zones that this account holds.  A domain that is one of them, or a name under one, writes its own zone with this account.',
                        },
                    },
                },
                description => 'The registrar accounts of this installation, each under a name of your choice, with its type, user and key or its authority, and the zones that it holds.  See "Accounts, and the zones that they hold".',
            },
            key => {
                type        => 'string',
                'x-secret'  => 1,
                default     => q{},
                description => 'The token lexicon authenticates with.  A secret: reference rather than the value, so it lives in the store and not in the configuration.',
            },
        },
    );
}

=head2 $recipe->lexicon_credentials(%opts)

Returns how lexicon gets to the server that holds the zone of
C<$opts{domain}>, as these keys:

=over 4

=item * C<type>: the name of the lexicon provider.  This name also names the
environment variables of the provider and the shortcut installed for it.

=item * C<user>: the account, if the provider wants one.  Usually it is empty,
because most providers take only a token.

=item * C<key>: the token that lexicon authenticates with.

=item * C<key_file>: optional.  A file on the guest that holds the token, in
place of C<key>.

=item * C<opts>: flags that every lexicon command for this provider needs, as a
string.  Usually it is empty.

=item * C<zone>: optional.  The zone that the challenge of every name of this
domain goes into.  The hook and the shortcut give it to lexicon in place of the name, so that
lexicon finds the zone without a query for a name that has no record yet.
Without it, lexicon finds the zone of each name itself.

=item * C<extra>: provider options other than the credential, as a list of
C<{ key =E<gt> ..., value =E<gt> ... }>.  Each one becomes
C<LEXICON_E<lt>TYPEE<gt>_E<lt>KEYE<gt>>.

=back

Where the guest holds the zone, it returns what
C<socket_credentials()> of L<Provisioner::Recipe::pdns> returns for the pdns of the
guest.  Where another guest does, it returns what
C<client_credentials()> of L<Provisioner::Recipe::pdns> returns for that guest.
Otherwise it returns C<domain_credentials>.

A registrar needs only a credential.  lexicon already knows where each of its
providers is, so there is no endpoint.  There are no flags, because the domain
is its own zone here.  C<--resolve-zone-name> spends live queries to find a
zone that is already known.

Dies as C<domain_credentials> does.

    my %credentials = $recipe->lexicon_credentials( %conf, domain => 'example.test' );

=cut

sub lexicon_credentials {
    my ( $self, %opts ) = @_;

    my $domain = $opts{domain};
    my $pdns   = Provisioner::Cookbook->load('pdns');

    return $pdns->socket_credentials( domain => $domain ) if $self->serves_itself($domain);

    my $guest = $self->delegated_to($domain);
    return $pdns->client_credentials( $guest, $domain ) if defined $guest;

    return $self->domain_credentials(%opts);
}

=head2 $recipe->unmanaged($domain)

Returns 1 where nothing of this installation writes the zone of C<$domain>, and
0 where something does.  See L</A zone that nothing here can write>.  It is 0
where a server of this installation holds the zone, as C<authority_of> says,
and otherwise what C<zone_unmanaged> returns for the configuration that
C<configuration_of> reads.

L<Provisioner::Recipe::lexicon>, L<Provisioner::Recipe::letsencrypt> and
L<Provisioner::Recipe::cron> ask this, so that the three agree with C<enrich>.

    my $unmanaged = $recipe->unmanaged('example.test');

=cut

sub unmanaged ( $self, $domain ) {
    return 0 if defined $self->authority_of($domain);
    return $self->zone_unmanaged( %{ $self->configuration_of($domain) }, domain => $domain );
}

=head2 $recipe->zone_unmanaged(%opts)

Whether nothing of this installation writes the zone of C<$opts{domain}>, where
C<%opts> is the configuration of this recipe and no server of this
installation holds the zone.

The answer is 1 where C<%opts> sets C<unmanaged>.  It is 0 where an account
lists a zone that holds the domain, or where C<%opts> names a C<type>.
Otherwise it asks at the terminal whether to build the domain anyway.  A yes
writes C<unmanaged> into the file of the domain with
C<record_setting()> of L<Provisioner::Cookbook>.  So the next run, and every later
caller in this run, gets 1 without a question, because the configuration that
C<configuration_of> reads sets it now.

Dies on a no, or where there is no terminal to ask at.

Returns Bool: 1 where nothing here writes the zone, and 0 otherwise.

    my $unmanaged = $recipe->zone_unmanaged( %conf, domain => 'example.test' );

=cut

sub zone_unmanaged ( $self, %opts ) {
    my $domain = $opts{domain};
    return 1 if $opts{unmanaged};

    my ($zone) = $self->account_for( $domain, \%opts );
    return 0 if defined $zone || $opts{type};
    return 1 if $self->configuration_of($domain)->{unmanaged};

    my $why = "registrar has no type for $domain, and no server of this installation holds its zone.\n";
    die $why . "List its zone under an account of accounts, name the provider that holds the zone, as lexicon calls it, or name an authority.  Where nothing here can write its zone, set unmanaged in the registrar block of $domain.\n"
      unless Trog::Utils::interactive();

    print $why . "It can be built anyway.  Then it publishes none of its records, so you make them by hand, and it keeps its self-signed certificate.\n";
    my $answer = Trog::Utils::prompt("Build $domain with its zone left to you? [y/N]:") // q{};
    die "$domain was not built, because nothing writes its zone.\n" unless "$answer" =~ m/\A\s*y/i;

    my $path = Provisioner::Cookbook->record_setting( $domain, $self->recipe_name, unmanaged => 1 );
    print "Wrote unmanaged: 1 into the registrar block of $domain in $path, so the next run does not ask.\n";
    return 1;
}

=head2 $recipe->domain_credentials(%opts)

The credentials with which C<$opts{domain}> writes its own zone at a
registrar.  They are those of the account whose zone is the domain or holds
it, as C<account_for> finds it, and where that account has an C<authority>,
the token that the authority grants the domain.  Where no account lists such a
zone, they are C<configured_credentials>.  Dies as C<configured_credentials>
does.

Returns the credentials, as a list of key and value pairs, with the keys that
C<lexicon_credentials> describes.

    my %credentials = $recipe->domain_credentials( %conf, domain => 'example.test' );

=cut

sub domain_credentials ( $self, %opts ) {
    my ( $zone, $account ) = $self->account_for( $opts{domain}, \%opts );
    return $self->zone_credentials( $zone, $account, Provisioner::Utils::dns_name( $opts{domain} ) ) if defined $zone;
    return $self->configured_credentials(%opts);
}

=head2 $recipe->parent_credentials(%opts)

The credentials with which C<$opts{domain}> writes the zone above its own,
where the C<NS> record that delegates it goes.  They are those of the account
whose zone holds the domain and is not the domain itself.  Where that account
names an C<authority>, the token is the one of C<upstream_token_path()> in
L<Provisioner::Recipe::pdns>, which the grant of the delegation issues.  See
C<grants>.  Where no account lists such a zone, they are
C<configured_credentials>.

Returns the credentials, as a list of key and value pairs, with the keys that
C<lexicon_credentials> describes.  Dies as C<configured_credentials> does.

    my %credentials = $recipe->parent_credentials( %conf, domain => 'sub.example.test' );

=cut

sub parent_credentials ( $self, %opts ) {
    my ( $zone, $account ) = $self->account_for( $opts{domain}, \%opts, above => 1 );
    return $self->configured_credentials(%opts) unless defined $zone;

    my %credentials = $self->zone_credentials( $zone, $account );
    $credentials{key_file} = Provisioner::Cookbook->load('pdns')->upstream_token_path( Provisioner::Utils::dns_name( $opts{domain} ) ) if defined $account->{authority};
    return %credentials;
}

=head2 $recipe->account_for($domain, \%conf, %how)

=over 4

=item domain - Str - the domain

=item conf - HashRef - the configuration of this recipe, with C<accounts>

=item above - Bool - a named option: when true, a zone that is the domain itself does not count

=back

The zone of C<$conf{accounts}> that is C<$domain> or holds it, and what
C<account_zones> maps that zone to.  Where two zones hold the domain, the longer
one does.

Returns the zone and the hash reference of its account, as a list of two, or
an empty list when no account lists such a zone.  Dies as C<account_zones>
does.

    my ( $zone, $account ) = $recipe->account_for( 'sub.example.test', \%conf, above => 1 );

=cut

sub account_for ( $self, $domain, $conf, %how ) {
    my %zones  = $self->account_zones(%$conf);
    my $name   = Provisioner::Utils::dns_name($domain);
    my @holds  = grep { my $zone = $_; Provisioner::Utils::in_zone( $name, $zone ) && !( $how{above} && $name eq $zone ) } keys %zones;
    my ($zone) = $self->longest_first(@holds) or return;
    return ( $zone, $zones{$zone} );
}

=head2 $recipe->credentials_for(%opts)

C<lexicon_credentials> for C<$opts{domain}>, with the configuration of this
recipe that the domain has, or else the configuration of the guest that the
domain is layered onto.  It reads the configuration that the environment
names, from L<Provisioner::Cookbook>.

L<Provisioner::Recipe::letsencrypt> and L<Provisioner::Recipe::lexicon> ask
this, so that the hook and the shortcut render from one answer.

Returns the credentials, as a list of key and value pairs, with the keys that
C<lexicon_credentials> describes.  Dies as C<lexicon_credentials> does.

    my %credentials = $recipe->credentials_for( domain => 'example.test' );

=cut

sub credentials_for {
    my ( $self, %opts ) = @_;

    return $self->lexicon_credentials( %{ $self->configuration_of( $opts{domain} ) }, domain => $opts{domain} );
}

=head2 $recipe->configuration_of($domain)

The configuration of this recipe that C<$domain> has, or else the configuration
of the guest that C<$domain> is layered onto, from L<Provisioner::Cookbook>.

Returns HashRef: the configuration, or an empty hash reference.

    my $conf = $recipe->configuration_of('example.test');

=cut

sub configuration_of ( $self, $domain ) {
    my $server = Provisioner::Cookbook->machine_of($domain);
    my $name   = $self->recipe_name;
    return Provisioner::Cookbook->domain_config($domain)->{$name} // Provisioner::Cookbook->domain_config($server)->{$name} // {};
}

=head2 $recipe->configured_credentials(%opts)

Returns C<type>, C<user> and C<key> as the operator configured them, with an
empty string for an unset C<user> or C<key>.  C<opts> is empty and C<extra> is
an empty list.  Dies when there is no C<type>.

C<domain_credentials> and C<parent_credentials> fall back to this, where no
account lists the zone.

    my %credentials = $recipe->configured_credentials( type => 'someprovider', key => 'secret:some/entry/password', domain => 'example.test' );

=cut

sub configured_credentials {
    my ( $self, %opts ) = @_;

    die "registrar has no type for $opts{domain}, and no server of this installation holds its zone.  List its zone under an account of accounts, name the provider that holds the zone, as lexicon calls it, or name an authority.\n"
      unless $opts{type};

    return (
        type  => $opts{type},
        user  => $opts{user} // q{},
        key   => $opts{key}  // q{},
        opts  => q{},
        extra => [],
    );
}

=head2 $recipe->longest_first(@zones)

C<@zones>, the longer first, and in order of the name where two are as long.
A zone inside another is longer, so it comes first, as C<account_for> decides.

Returns the sorted zones, as a list.

    my @zones = $recipe->longest_first( 'test', 'example.test' );

=cut

sub longest_first ( $, @zones ) {
    my @sorted = sort { -( length $a <=> length $b ) || $a cmp $b } @zones;
    return @sorted;
}

=head2 $recipe->account_zones(%conf)

Maps each zone that an account of C<$conf{accounts}> lists to the C<type>,
C<user> and C<key> of that account, or to its C<authority>.  Dies on a zone
that two accounts list.  Each zone is in lower case, with no trailing dot.

Returns the map from each zone to a hash reference of its account, as a list of
pairs.

    my %zones = $recipe->account_zones( accounts => { someaccount => { type => 'someprovider', zones => ['example.test'] } } );

=cut

sub account_zones ( $, %conf ) {
    my %accounts = %{ $conf{accounts} // {} };

    my ( %zones, %listed_by );
    foreach my $name ( sort keys %accounts ) {
        foreach my $zone ( map { Provisioner::Utils::dns_name($_) } @{ $accounts{$name}{zones} // [] } ) {
            die "registrar: the accounts $listed_by{$zone} and $name both list the zone $zone.  A zone is at one registrar, so list it under one account.\n"
              if exists $listed_by{$zone};
            $listed_by{$zone} = $name;
            $zones{$zone}     = { map { $_ => $accounts{$name}{$_} } grep { exists $accounts{$name}{$_} } qw{type user key authority} };
        }
    }
    return %zones;
}

=head2 $recipe->configured_zones($domain)

C<account_zones> of the configuration that C<configuration_of> reads for
C<$domain>.

Returns the map from each zone to a hash reference of its account, as a list of
pairs.  Dies as C<account_zones> does.

    my %zones = $recipe->configured_zones('example.test');

=cut

sub configured_zones ( $self, $domain ) {
    return $self->account_zones( %{ $self->configuration_of($domain) } );
}

=head2 $recipe->zone_credentials($zone, \%account, $client)

How lexicon writes C<$zone>, for C<%account>, which is what C<account_zones>
maps C<$zone> to.  For an account with an C<authority>, it is what
C<client_credentials()> of L<Provisioner::Recipe::pdns> returns for that guest,
with the token of C<$client>, which is C<$zone> by default.  Otherwise it is
C<configured_credentials>.

Returns the credentials, as a list of key and value pairs, with the keys that
C<lexicon_credentials> describes.  Dies as C<configured_credentials> does.

    my %credentials = $recipe->zone_credentials( 'example.test', { type => 'someprovider', key => 'secret:some/entry/password' } );

=cut

sub zone_credentials ( $self, $zone, $account, $client = $zone ) {
    return Provisioner::Cookbook->load('pdns')->client_credentials( Provisioner::Utils::dns_name( $account->{authority} ), $zone, $client ) if defined $account->{authority};
    return $self->configured_credentials( %$account, domain => $zone );
}

=head2 $recipe->zone_aliases(%opts)

The names that the zone of C<$opts{domain}> holds as C<CNAME> records of the
domain.

C<domain_aliases> gives every name that the guest serves besides the domain:
the aliases of C<_global>, and the C<hostnames> that the recipes on it hand
over.  This returns those less each name of C<zone_address_names>, which holds
an C<A> record.

Each writer of the zone of the domain asks this: C<publication>, and the zone
file of L<Provisioner::Recipe::pdns>.

Returns the names, as a list.

    my @aliases = $recipe->zone_aliases( %opts, domain => 'example.test' );

=cut

sub zone_aliases ( $self, %opts ) {
    my %addressed = map { $_ => 1 } $self->zone_address_names(%opts);
    return grep { !$addressed{$_} } $self->domain_aliases(%opts);
}

=head2 $recipe->zone_address_names(%opts)

The names that the zone of C<$opts{domain}> holds as C<A> records at the
address of the domain, and not as C<CNAME> records: the C<addressed_names> of
each recipe in C<$opts{modules}>, as L<Provisioner::Recipe> says.  Sorted.

The writers of the zone that ask C<zone_aliases> ask this too.

Returns the names, as a list.

    my @names = $recipe->zone_address_names( domain => 'example.test', modules => ['mail'] );

=cut

sub zone_address_names ( $, %opts ) {
    my @names  = map { local ($_) = $_; Provisioner::Cookbook->load($_)->addressed_names( domain => $opts{domain} ) } @{ $opts{modules} // [] };
    my @sorted = sort( uniq(@names) );
    return @sorted;
}

=head2 $recipe->zone_records(%opts)

The records other than names that the zone of C<$opts{domain}> holds: the
C<dns_records> of each recipe in C<$opts{modules}>, as L<Provisioner::Recipe>
says.  Each comes once, sorted by type, name and content.

The writers of the zone that ask C<zone_aliases> ask this too.

Returns the records, as a list of hash references with C<type>, C<name> and
C<content>.

    my @records = $recipe->zone_records( domain => 'example.test', modules => ['mail'] );

=cut

sub zone_records ( $, %opts ) {
    my @records = map { local ($_) = $_; Provisioner::Cookbook->load($_)->dns_records( domain => $opts{domain} ) } @{ $opts{modules} // [] };
    my %seen;
    my @ours   = grep { !$seen{"$_->{type} $_->{name} $_->{content}"}++ } @records;
    my @sorted = sort { $a->{type} cmp $b->{type} || $a->{name} cmp $b->{name} || $a->{content} cmp $b->{content} } @ours;
    return @sorted;
}

=head2 $recipe->authority_of($domain, $conf)

Returns the guest whose pdns holds the zone of C<$domain>, or undef where the
registrar of C<type> holds it.  For a domain that is layered onto another
guest, that guest is the server of the domain.  The answer is the first of
these:

=over 4

=item * The C<authority> of this recipe for C<$domain>, or else for its server.

=item * undef, if a zone that an account lists holds C<$domain>, as
C<account_zone_of> finds it.  The account says who holds that zone, so the
default below does not apply.  See L</Zones that a pdns guest holds>.

=item * The server, if C<$domain> is under a reserved TLD.

=item * undef.

=back

It reads C<$conf>, or else the configuration that the environment names, from
L<Provisioner::Cookbook>, and not the module list.  The depsolver adds to that
list between C<required_recipes> and C<enrich>, so the two get different
answers from it.

    my $guest = $recipe->authority_of('example.test');

=cut

sub authority_of {
    my ( $self, $domain, $conf ) = @_;

    my $server = Provisioner::Cookbook->machine_of( $domain, $conf );
    my @where  = map { local ($_) = $_; Provisioner::Cookbook->domain_config( $_, $conf ) } uniq( $domain, $server );

    foreach my $conf (@where) {
        my $authority = ( $conf->{ $self->recipe_name } // {} )->{authority};
        return Provisioner::Utils::dns_name($authority) if defined $authority;
    }

    # A zone that an account lists names who holds it, so the default of a
    # reserved TLD is only for a domain that nothing names an authority for.
    return         if $self->account_zone_of( $domain, $conf );
    return $server if Provisioner::Utils::reserved_tld($domain);
    return;
}

=head2 $recipe->account_zone_of($domain, $conf, %how)

What C<account_for> finds for C<$domain>, asked as C<%how> says, with the C<accounts> of the
configuration of this recipe that the domain has, or else that its server
has, as C<configuration_of> chooses.  C<$conf> is as for C<authority_of>.

C<bin/destroy> reads this through C<relies_on> before it changes anything.  So
where C<account_zones> dies on C<accounts>, this warns once with the reason,
and returns an empty list.  C<enrich> asks C<account_zones> itself, so a build
still stops on such accounts.

Returns the zone and the hash reference of its account, as a list of two, or
an empty list.

    my ( $zone, $account ) = $recipe->account_zone_of( 'www.customer.test', $conf );

=cut

sub account_zone_of ( $self, $domain, $conf = undef, %how ) {
    my $name   = $self->recipe_name;
    my $server = Provisioner::Cookbook->machine_of( $domain, $conf );
    my $own    = Provisioner::Cookbook->domain_config( $domain, $conf )->{$name} // Provisioner::Cookbook->domain_config( $server, $conf )->{$name} // {};

    my @found = eval { $self->account_for( $domain, $own, %how ) };
    if ( my $error = $@ ) {
        state %warned;
        warn "registrar relies on no authority of an account until its accounts are fixed: $error" unless $warned{$error}++;
        return;
    }
    return @found;
}

=head2 $recipe->account_authority($domain, $conf)

The guest that holds the zone of an account that C<$domain> writes its
records in, and that zone: where no server of this installation holds the
zone of the domain itself, as C<authority_of> says, and C<account_zone_of>
finds a zone whose account names an C<authority> that is another guest than
the server of the domain.  C<lexicon_credentials> and C<grants> decide in the
same order, so an C<authority> of the domain itself wins over an account.
C<$conf> is as for C<authority_of>.

Returns the guest and the zone, as a list of two, or an empty list.

    my ( $guest, $zone ) = $recipe->account_authority('www.customer.test');

=cut

sub account_authority ( $self, $domain, $conf = undef ) {
    return if defined $self->authority_of( $domain, $conf );
    my ( $zone, $account ) = $self->account_zone_of( $domain, $conf );
    return unless defined $zone && defined $account->{authority};

    my $guest = Provisioner::Utils::dns_name( $account->{authority} );
    return if $guest eq Provisioner::Utils::dns_name( Provisioner::Cookbook->machine_of( $domain, $conf ) );
    return ( $guest, $zone );
}

=head2 $recipe->upstream_authority($domain, $conf)

The guest that holds the zone above the zone of C<$domain>, and that zone, where
C<enrich> delegates the zone of the domain, and the zone above is a zone of an
account whose C<authority> is a guest other than the server of the domain.
C<account_zone_of> finds the zone, with C<above>.  The domain writes the C<NS>
records that delegate its zone, and the glue of its nameservers, into that
zone, through the API of that guest, with a token that C<grants> asks the
guest for.  C<$conf> is as for C<authority_of>.

Returns the guest and the zone, as a list of two, or an empty list.

    my ( $guest, $zone ) = $recipe->upstream_authority('lab.customer.example');

=cut

sub upstream_authority ( $self, $domain, $conf = undef ) {
    return unless defined $self->authority_of( $domain, $conf );
    my $name = Provisioner::Utils::dns_name($domain);
    return if Provisioner::Utils::reserved_tld($name) || ( $name =~ tr/.// ) < 2;

    my ( $zone, $account ) = $self->account_zone_of( $domain, $conf, above => 1 );
    return unless defined $zone && defined $account->{authority};

    my $guest = Provisioner::Utils::dns_name( $account->{authority} );
    return if $guest eq Provisioner::Utils::dns_name( Provisioner::Cookbook->machine_of( $domain, $conf ) );
    return ( $guest, $zone );
}

=head2 $recipe->upstream_reliance($domain, $conf)

The reliance of C<$domain> on the guest that C<upstream_authority> finds.  It is
strong, and uses the C<zone>, the C<service> and the C<address> of that guest,
as C<account_reliance> does, and for the same reasons.  The resolver of the
guest asks that address for the zone above.  See C<enrich>.  C<$conf> is as for
C<authority_of>.

Returns a list of HashRef, the reliance, or an empty list.

    my @reliances = $recipe->upstream_reliance( 'lab.customer.example', $conf );

=cut

sub upstream_reliance ( $self, $domain, $conf ) {
    my ( $guest, $zone ) = $self->upstream_authority( $domain, $conf ) or return;
    return {
        guest => $guest,
        weak  => 0,
        uses  => [qw{address service zone}],
        why   => "writes the delegation of its zone in the zone $zone, which an account of its registrar names $guest the authority of",
    };
}

=head2 $recipe->serves_itself($domain)

True where the pdns of the server of C<$domain> holds its zone, as
C<authority_of> says.

Returns Bool, 1 or 0.

    my $own = $recipe->serves_itself('example.test');

=cut

sub serves_itself {
    my ( $self, $domain ) = @_;

    my $server = Provisioner::Cookbook->machine_of($domain);
    my $holder = $self->authority_of($domain);

    return ( defined $holder && $holder eq $server ) ? 1 : 0;
}

=head2 $recipe->zone_server_for($domain, \@recipes, %walk)

Returns pdns where a guest of C<@recipes> holds its own zone and does not list
pdns, and an empty list otherwise.  The guest holds its own zone where its
recipes bring the registrar and C<serves_itself> is true.  Its recipes are
C<@recipes>, the recipes of the C<base> of C<%walk>, which every domain
inherits, and what C<recipes_with> in L<Provisioner::Cookbook> adds to both,
with C<%walk> as its C<%opts>.  Nothing adds pdns to such a guest, and
C<enrich> refuses it without one, so whatever writes the configuration of a
guest asks this.

    my @recipes = $recipe->zone_server_for( 'example.test', [ 'registrar', 'nginx' ], base => {} );

=cut

sub zone_server_for {
    my ( $self, $domain, $recipes, %walk ) = @_;

    my @named = uniq( @$recipes, grep { !m/\A_/ } keys %{ $walk{base} // {} } );
    return if List::Util::any { $_ eq 'pdns' } @named;
    my $own = $self->recipe_name;
    return unless List::Util::any { $_ eq $own } Provisioner::Cookbook->recipes_with( \@named, %walk, domain => $domain );
    return unless $self->serves_itself($domain);
    return 'pdns';
}

=head2 $recipe->delegated_to($domain, $conf)

Returns what C<authority_of> returns, where that is another guest than the
server of C<$domain>, and undef otherwise.  C<$conf> is as for
C<authority_of>.

    my $guest = $recipe->delegated_to('example.test');

=cut

sub delegated_to {
    my ( $self, $domain, $conf ) = @_;

    my $server = Provisioner::Cookbook->machine_of( $domain, $conf );
    my $holder = $self->authority_of( $domain, $conf );

    return ( defined $holder && $holder ne $server ) ? $holder : undef;
}

=head2 $recipe->account_reliance($domain, $conf)

The reliance of C<$domain> on the authority of an account, where the domain
writes its records in a zone of that account, as C<account_authority> finds
it.  See L</Zones that a pdns guest holds>.  C<$conf> is as for
C<authority_of>.

The reliance is strong.  It uses the C<zone>, the C<service> and the
C<address> of the authority, as the reliance on an C<authority> of the domain
itself does.  The guest writes its records and the challenges of its names in
that zone through the API of the authority, and the authority issues the token
of the guest while the guest builds.  So the authority is built first.  The
owner of the zone delegates it to the authority, so the authority is not
destroyed while a domain writes there.  The drop-in of the resolver holds the
address of the authority, because the guest asks the authority for the names
of the zone, and lexicon finds the zone and the API that way.  See C<enrich>.

Returns a list of HashRef, the reliance, or an empty list.

    my @reliances = $recipe->account_reliance( 'www.customer.test', $conf );

=cut

sub account_reliance ( $self, $domain, $conf ) {
    my ( $guest, $zone ) = $self->account_authority( $domain, $conf ) or return;
    return {
        guest => $guest,
        weak  => 0,
        uses  => [qw{address service zone}],
        why   => "writes its records in the zone $zone, which an account of its registrar names $guest the authority of",
    };
}

=head2 $recipe->relies_on($domain, $conf, %opts)

The reliances of C<relies_on> in L<Provisioner::Recipe>, with the one of
C<authority> said in full: where C<delegated_to> names a guest, C<$domain>
relies on it for its C<zone>, for the C<service> of its API, and for its
C<address>, which the glue of the delegation and the drop-in of the resolver
hold.  That reliance is strong, so the authority is built first.  It comes from
C<delegated_to> and not from the setting alone, because the C<authority> of
the server counts too where the domain names none, and an authority that is
the server of the domain is no other guest.

Otherwise, the reliance of C<account_reliance>, where the domain writes its
records in a zone of an account.  The C<authority> of an account in
C<accounts> is no reliance of its own.  Every domain gets C<accounts> from
C<_base>, and only a domain in a zone of that account relies on its authority.

Returns a list of HashRef, the reliances.

    my @reliances = $recipe->relies_on( 'web.test.test', $conf, authority => 'ns.test.test' );

=cut

sub relies_on ( $self, $domain, $conf, %opts ) {
    my @reliances = grep { $_->{setting} !~ m/\A registrar[.] (?: accounts[.] .+ [.] )? authority \z/ } $self->SUPER::relies_on( $domain, $conf, %opts );
    push( @reliances, $self->account_reliance( $domain, $conf ), $self->upstream_reliance( $domain, $conf ) );
    my $holder = $self->delegated_to( $domain, $conf ) // return @reliances;
    my $where  = defined $opts{authority} ? 'its registrar' : 'the registrar of its host';
    return (
        @reliances,
        {
            guest => $holder,
            ( defined $opts{authority} ? ( setting => 'registrar.authority' ) : () ),
            weak => 0,
            uses => [qw{address service zone}],
            why  => "names $holder as the authority of $where, which holds its zone",
        },
    );
}

=head2 $recipe->grants($domain, %opts)

What the pdns guests that serve C<$domain> grant it, as C<grants> in
L<Provisioner::Recipe> says.  See C<issue_grant()> of L<Provisioner::Recipe::pdns>.

For a domain with an C<authority>, where this recipe holds the zone, the zone
of the domain and its token, on the guest that C<delegated_to> names.
Otherwise, where the account that C<account_for> finds for the domain names an
C<authority>, the token of the domain in the zone of that account, as a grant
with C<zones>.  See L</Zones that a pdns guest holds>.  A domain whose own pdns
holds its zone gets neither.

Where C<upstream_authority> finds a guest, also the token with which the domain
writes the delegation of its zone into the zone above, on that guest, as a
grant with C<zones>, the zone above, and C<delegation>.

Returns the grants, as a list of hash references with C<recipe>, C<guest>,
C<client> and, for a grant in the zone of an account, C<zones>, and
C<delegation> for the grant of the delegation.

    my @grants = $recipe->grants('example.test');

=cut

sub grants {
    my ( $self, $domain, undef ) = @_;

    my $client = Provisioner::Utils::dns_name($domain);

    my ( $upstream, $above ) = $self->upstream_authority($domain);
    my @upstream = defined $upstream ? { recipe => 'pdns', guest => $upstream, client => $client, zones => [$above], delegation => 1 } : ();

    my $own = $self->delegated_to($domain);
    return ( { recipe => 'pdns', guest => $own, client => $client }, @upstream ) if defined $own;
    return @upstream                                                             if defined $self->authority_of($domain);

    my ( $zone, $account ) = $self->account_for( $domain, $self->configuration_of($domain) );
    return unless defined $zone && defined $account->{authority};
    return { recipe => 'pdns', guest => Provisioner::Utils::dns_name( $account->{authority} ), client => $client, zones => [$zone] };
}

=head2 $recipe->grant_terms($grant, %opts)

C<address>: the address of the guest of the domain, as C<guest_address()> of
L<Provisioner::IPPool> gives it, where it has one.  The vhost of the API of the
pdns guest allows the domain from it.  See
L<Provisioner::Recipe::pdns/The API proxy>.

For a grant with C<delegation>, also C<names>: the zone of the grant, mapped
to each nameserver of the delegation that C<delegation> describes that is
inside the zone of the domain, and so needs glue.

For another grant with C<zones>, also C<names>: the zone of the grant, mapped to the
names that the domain writes in it.  They are the domain itself, each of its
C<domain_aliases>, and its C<internal_name>, each where the zone holds it.
The aliases of the domain and its C<internal_name> come from
L<Provisioner::Cookbook> where C<%opts> lacks them, because C<bin/new_config>
gives this the configuration of this recipe alone.

Returns C<address>, a Str, where the guest has an address, and C<names>, a
hash reference from the zone to an array reference of names in lower case,
sorted, for a grant with C<zones>, as a list of pairs.

    my %terms = $recipe->grant_terms( { recipe => 'pdns', guest => 'ns.example.test', client => 'www.other.test', zones => ['other.test'] }, %opts );

=cut

sub grant_terms {
    my ( $self, $grant, %opts ) = @_;
    my $domain = $grant->{client};

    my ( undef, $address ) = Provisioner::IPPool::guest_address($domain);
    my %address = defined $address ? ( address => $address ) : ();
    my ($zone) = @{ $grant->{zones} // return %address };

    if ( $grant->{delegation} ) {
        my %delegation = $self->delegation( $domain, holder => $self->authority_of($domain) );
        my @glued      = grep { Provisioner::Utils::in_zone( $_, $domain ) } $delegation{nameserver}, map { $_->{nameserver} } @{ $delegation{secondaries} };
        return ( %address, names => { $zone => [ sort( uniq(@glued) ) ] } );
    }

    my %served   = ( aliases => Provisioner::Cookbook->alias_map, %opts, domain => $domain );
    my $internal = $opts{internal_name} // Provisioner::Cookbook->globals($domain)->{internal_name};
    my @names    = grep { Provisioner::Utils::in_zone( $_, $zone ) } map { lc } grep { defined } $domain, $self->domain_aliases(%served), $internal;
    return ( %address, names => { $zone => [ sort( uniq(@names) ) ] } );
}

=head2 $recipe->publication(%opts)

What this recipe publishes for C<$opts{domain}>, as options for its templates:
C<address>, C<domain_aliases>, C<address_names>, C<zone_records>,
C<internal_record>, C<spf_record>, C<own_nameserver>, and
C<publish_records>, which is true when there is an address to publish.
C<$opts{own_zone}> is true where the domain holds its own zone.

The records are an C<A> record of the domain at C<address>, and a C<CNAME> for
each name in C<domain_aliases>: the aliases that the operator configured and
the C<hostnames> that the recipes handed over.  The exceptions are the names
of C<address_names>, which C<zone_address_names> gives, such as the target of
an C<MX>.  Each gets an C<A> record at the address.  The records also include
C<zone_records>, such as the C<MX> itself, which F<registrar-records.json>
carries to the publisher.  They include C<spf_record>, the SPF record of the
domain, unless a recipe publishes one, and C<internal_record>, the C<A> record
of C<internal_name>.  See L</The SPF record of the domain>.  Where the domain
holds its own zone, they also include an C<A> record of C<own_nameserver>,
which is C<ns1> of the domain, at the same address.  The target of an C<NS> record must not be a
C<CNAME> either.  F<scripts/publish_dns_records> writes them through the lexicon
shortcut of the domain, in the postrun.  It changes only a record of ours that
has the wrong content, so a rebuild from the same configuration sends nothing.
It deletes one kind of record only: a C<CNAME> of the domain at a name that
now holds an C<A> record.  A second address at a name that it publishes, or a
second record that the C<match> of a record claims, such as a second SPF, it
reports as a failure of the postrun, with the command that deletes it.  Both
answer, so the zone is wrong while they are there, but a hand or an older
server wrote them, and which one is wrong is for the operator to decide.

The address goes up as it is, an RFC 1918 address of a fleet behind NAT
included: a zone that holds internal addresses for internal names is ordinary,
and it is the address that the client needs.  pdns writes C<ns1> into its own
zone at the address of the guest in the installation, and this recipe then
moves it to C<address>, where the glue in the zone above also points.  So a
resolver that asks the zone itself for its nameserver gets the address that
the glue gave it.  A zone that a registrar or another guest holds has
nameservers of its own, and gets no C<ns1>.

On a hypervisor that allocates the address, C<bin/provision> reserves the
guest first, so C<main_ip> is that address when the makefile is written.  See
C<reserve_guest> in L<Trog::HV>.  There is nothing to publish where the guest
has no address yet, as on a backend that cannot reserve, or in a run of
F<bin/new_config> without C<--reserve>.

Returns the options, as a list of key and value pairs.  Dies when
C<$opts{internal_name}> is outside the zone of the domain.

    my %publication = $recipe->publication( %opts, domain => 'example.test', main_ip => '192.0.2.10' );

=cut

sub publication {
    my ( $self, %opts ) = @_;

    my $address = $opts{address} // $opts{main_ip};

    # At the address of the guest, which is main_ip.  The address above is what
    # the public names of the domain get, and a relay can hold it.
    my $internal = $opts{internal_name};
    die "The internal_name of $opts{domain}, $internal, is outside the zone of the domain.  The domain writes only its own names.\n"
      if defined $internal && !Provisioner::Utils::in_zone( $internal, $opts{domain} );

    # An empty match, because the name is ours alone: a guest that moved gets
    # its record updated, and a second address there is reported.
    my @internal = defined $internal && $opts{main_ip} ? ( { type => 'A', name => $internal, content => $opts{main_ip}, match => q{} } ) : ();

    # A recipe that publishes an SPF record of its own at the domain, such as
    # mail, owns the policy there, and two would void each other.
    my @records = $self->zone_records(%opts);
    my $has_spf = grep { $_->{type} eq 'TXT' && lc $_->{name} eq lc $opts{domain} && index( $_->{content}, 'v=spf1' ) == 0 } @records;
    my @spf     = $address && !$has_spf ? ( { type => 'TXT', name => $opts{domain}, content => $opts{spf}, match => 'v=spf1' } ) : ();

    return (
        address         => $address,
        domain_aliases  => [ $self->zone_aliases(%opts) ],
        address_names   => [ $self->zone_address_names(%opts) ],
        zone_records    => [ @records, @spf, @internal ],
        internal_record => $internal[0],
        spf_record      => $spf[0],
        own_nameserver  => $opts{own_zone} ? "ns1.$opts{domain}" : undef,
        publish_records => $address        ? 1                   : 0,
    );
}

=head2 $recipe->enrich(%opts)

Adds what C<publication> says this recipe publishes.

With an C<authority> on another guest, or a zone of an account whose
C<authority> is another guest, adds what C<authority_route> returns for that guest.  An
C<authority> that names the guest itself is dropped.  Dies on C<accounts> that
C<account_zones> refuses.

Where a server of this installation holds the zone, the guest itself or
another guest, and the domain is not under a reserved TLD, also adds what the
zone above needs to delegate the zone: C<upstream>, the credentials of the
registrar of the zone above, and C<parent>, C<nameserver> and C<glue>, as
C<delegation> says.  Where a pdns guest holds the zone above for an account,
also what C<upstream_route> returns.  The address of C<ns1> is the address of the A record of
the domain, as C<publication> says.

Where the registrar of C<type> holds the zone, it asks C<zone_unmanaged>.  Where
that is true, it sets C<unmanaged>, and the guest publishes nothing in the zone
of the domain.  Otherwise it dies when there is no C<type>.  Where a server of
this installation holds the zone, it dies when C<unmanaged> is set, and when
that server runs no pdns, as C<needs_recipe> in L<Provisioner::Cookbook> says.
Outside a reserved TLD, it dies there when the domain has fewer than three
labels.  Dies when the
installation gave an address to neither another guest that holds the zone, nor
a nameserver that needs glue.

Returns the options, with what it adds, as a list of key and value pairs.

    my %enriched = $recipe->enrich( %opts, domain => 'example.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    my $domain = $opts{domain};
    my $server = Provisioner::Cookbook->machine_of($domain);
    my $holder = defined $opts{authority} ? Provisioner::Utils::dns_name( $opts{authority} ) : $self->authority_of($domain);
    delete $opts{authority};

    # authority_of warns and goes on where account_zones dies, so that
    # bin/destroy can read the reliances.  A build stops.
    $self->account_zones(%opts);
    unless ( defined $holder ) {
        $opts{unmanaged} = $self->zone_unmanaged(%opts);
        $self->domain_credentials(%opts) unless $opts{unmanaged};
        my ( $zone, $account ) = $self->account_for( $domain, \%opts );
        my $guest = defined $zone && defined $account->{authority} ? Provisioner::Utils::dns_name( $account->{authority} ) : undef;
        if ( defined $guest && $guest ne $server && !$opts{unmanaged} ) {
            Provisioner::Cookbook->needs_recipe( $domain, $guest, 'pdns', "the authority of the account that lists the zone $zone" );
            my $primary = Provisioner::Cookbook->domain_config($guest)->{pdns}{secondary_of};
            die "The account that lists the zone $zone of $domain names $guest as its authority, but $guest is a secondary of $primary, and the zones of a secondary are written on its primary.  Name $primary.\n" if defined $primary;
            %opts = ( %opts, $self->authority_route( $domain, $guest, $zone, %opts ) );
        }
        return ( %opts, $self->publication(%opts) );
    }
    die "$domain sets unmanaged in its registrar block, but $holder holds its zone, and writes it.  Remove one of the two.\n" if $opts{unmanaged};

    my $delegated = !Provisioner::Utils::reserved_tld($domain);
    die "$domain names $holder as the authority of its registrar, but has fewer than three labels.  Its zone is delegated with an NS record in the zone of a registered domain, and a registered domain itself needs glue at the registry, which most registrars have no API for.\n"
      if $delegated && ( $domain =~ tr/.// ) < 2;
    Provisioner::Cookbook->needs_recipe( $domain, $holder, 'pdns', 'the authority of its registrar' );
    my $primary = Provisioner::Cookbook->domain_config($holder)->{pdns}{secondary_of};
    die "$domain names $holder as the authority of its registrar, but $holder is a secondary of $primary, and the zones of a secondary are written on its primary.  Name $primary.\n" if defined $primary;

    %opts = ( %opts, $self->authority_route( $domain, $holder, $domain, %opts ) ) if $holder ne $server;
    my %publication = $self->publication( %opts, own_zone => $holder eq $domain );
    return ( %opts, %publication ) unless $delegated;

    my %delegation = $self->delegation( $domain, holder => $holder, address => $publication{address}, ipmap => $opts{ipmap} );
    die "$domain is delegated to $delegation{nameserver}, which is inside its zone, and the installation gave $holder no address to publish for it.  Give it an address of the pool, or run bin/new_config for $holder on a hypervisor that gives it one, so that its address is recorded.\n"
      if Provisioner::Utils::in_zone( $delegation{nameserver}, $domain ) && !$delegation{glue};
    foreach my $secondary ( @{ $delegation{secondaries} } ) {
        die "$domain is delegated to the secondary $secondary->{nameserver} as well, which is inside its zone, and the installation gave it no address to publish for it.  Give it an address of the pool, so that its address is recorded.\n"
          if Provisioner::Utils::in_zone( $secondary->{nameserver}, $domain ) && !$secondary->{glue};
    }

    $opts{upstream} = { $self->parent_credentials( %opts, domain => $domain ) };
    return ( %opts, %delegation, %publication, $self->upstream_route( $domain, $holder, %opts ) );
}

=head2 $recipe->upstream_route($domain, $holder, %opts)

The route that the resolver of the guest of C<$domain> takes to the guest that
C<upstream_authority> finds, whose pdns holds the zone above, where the guest
writes the delegation of its zone.  C<$holder> holds the zone of the domain.  C<%opts> are the options of
C<enrich>.

Where C<$holder> is the server of the domain, the recursor of its pdns asks
that guest for the zone above, as C<enrich> of L<Provisioner::Recipe::pdns>
says.  Where C<$holder> is another guest, the drop-in of the resolver routes
the zone above to C<$holder> as well.  So C<$holder> must be that guest, because
the drop-in names one server.

Returns C<upstream_authority>, that guest, C<fleet_anchor>, true where the guest
is under a reserved TLD or C<%opts> has it, and, where C<$holder> is another
guest, C<routing_domains> with the zone above, as a list of key and value pairs,
or an empty list where C<upstream_authority> finds none.  Dies where C<$holder>
is another guest than that one, and where that guest runs no pdns or is a
secondary.

    my %route = $recipe->upstream_route( 'lab.customer.example', 'lab.customer.example', %opts );

=cut

sub upstream_route ( $self, $domain, $holder, %opts ) {
    my ( $guest, $above ) = $self->upstream_authority($domain) or return;
    Provisioner::Cookbook->needs_recipe( $domain, $guest, 'pdns', "the authority of the account that lists the zone $above, where the zone of $domain is delegated" );
    my $primary = Provisioner::Cookbook->domain_config($guest)->{pdns}{secondary_of};
    die "The account that lists the zone $above above $domain names $guest as its authority, but $guest is a secondary of $primary, and the zones of a secondary are written on its primary.  Name $primary.\n" if defined $primary;

    my %route = ( upstream_authority => $guest, fleet_anchor => ( $opts{fleet_anchor} || Provisioner::Utils::reserved_tld($guest) ) ? 1 : 0 );
    return %route if $holder eq Provisioner::Cookbook->machine_of($domain);

    die "$domain names $holder as its authority, and writes the delegation of its zone in $above on $guest.  Its resolver asks one authority for both, so name $guest as its authority, or let it hold its own zone.\n"
      unless $holder eq $guest;
    return ( %route, routing_domains => join( q{ }, uniq( split( m/[ ]/, $opts{routing_domains} // q{} ), "~$above" ) ) );
}

=head2 $recipe->authority_route($domain, $holder, $zone, %opts)

The route that the resolver of the guest of C<$domain> takes to C<$holder>, the
other guest whose pdns holds C<$zone>, in which the domain writes its records.
C<$zone> is the domain itself where the domain names C<$holder> as its
C<authority>, and the zone of an account where the account names it.
C<%opts> are the options of C<enrich>, with C<ipmap>.

The domain itself is a routing domain even where C<$zone> holds it.  The
network of the guest gives the link the domain as a domain to search, and
systemd-resolved sends a name to the server of the longest routing domain that
the name ends in.

Returns C<authority>, C<$holder>; C<authority_address>, its address in
C<ipmap>; C<routing_domains>, the zones that the guest asks it for, as
systemd-resolved spells them, which are C<$domain>, C<$zone>, and the zone of
C<$holder> where it holds its own; and C<fleet_anchor>, which is true where C<$holder> is
under a reserved TLD.  As a list of key and value pairs.  Dies where C<ipmap>
has no address of C<$holder>.

    my %route = $recipe->authority_route( 'www.customer.test', 'ns.test.test', 'customer.test', ipmap => { 'ns.test.test' => '192.0.2.53' } );

=cut

sub authority_route ( $self, $domain, $holder, $zone, %opts ) {
    my $address = ( $opts{ipmap} // {} )->{$holder};
    die "$domain writes its records on $holder, and the installation gave $holder no address to ask it at.  Give it an address of the pool, or run bin/new_config for $holder on a hypervisor that gives it one, so that its address is recorded.\n"
      unless $address;

    return (
        authority         => $holder,
        authority_address => $address,
        routing_domains   => join( q{ }, map { "~$_" } uniq( $domain, $zone, ( $self->serves_itself($holder) ? $holder : () ) ) ),
        fleet_anchor      => Provisioner::Utils::reserved_tld($holder) ? 1 : 0,
    );
}

=head2 $recipe->delegation($domain, %opts)

What the zone above holds to delegate the zone of C<$domain>, which the pdns of
C<$opts{holder}> holds.  See L</The zone above delegates the zone>.

=over 4

=item domain - Str - the domain

=item holder - Str - the guest whose pdns holds the zone, as C<authority_of> names it

=item address - Str|Undef - the address of the A record of the domain

=item ipmap - HashRef|Undef - the address of each guest of the installation

=back

The nameserver is the holder, or C<ns1> of the server of the domain where the
server holds the zone itself, which is the name that F<pdns.zone.tt> gives its
own nameserver.  Its glue is C<$opts{address}> for C<ns1>, because the guest
answers at the address that its A record publishes, and the address of the
holder in C<$opts{ipmap}> otherwise.  A nameserver outside the zone needs no
glue.  C<enrich> gives these to the templates, which delegate the zone, and
C<undelegation> takes back what they wrote.

Each secondary of the holder, as C<secondaries_of()> of
L<Provisioner::Recipe::pdns> names them, is a nameserver of the zone too, so
the zone above names it in an C<NS> record of its own.  Its glue is its address
in C<$opts{ipmap}>, where its name is inside the zone.

Returns C<parent>, the name above the domain, C<nameserver>, the name that the
C<NS> record names, C<glue>, the address of the nameserver where its name is
inside the zone and the address is known, or undef, and C<secondaries>, an
array reference of hash references with C<nameserver> and C<glue> of each
secondary, as a list of key and value pairs.

    my %delegation = $recipe->delegation( 'web.lab.example.test', holder => 'web.lab.example.test', address => '192.0.2.6' );

=cut

sub delegation ( $, $domain, %opts ) {
    my $holder     = $opts{holder};
    my $server     = Provisioner::Cookbook->machine_of($domain);
    my $nameserver = $holder eq $server ? "ns1.$server"  : $holder;
    my $glue       = $holder eq $server ? $opts{address} : ( $opts{ipmap} // {} )->{$holder};

    my @secondaries = map { local ($_) = $_; +{ nameserver => $_, glue => Provisioner::Utils::in_zone( $_, $domain ) ? ( $opts{ipmap} // {} )->{$_} : undef } } Provisioner::Cookbook->load('pdns')->secondaries_of($holder);

    return (
        parent      => ( split m/[.]/, $domain, 2 )[1] // $domain,
        nameserver  => $nameserver,
        glue        => Provisioner::Utils::in_zone( $nameserver, $domain ) ? $glue : undef,
        secondaries => \@secondaries,
    );
}

=head2 $recipe->undelegation($domain)

How F<bin/destroy> takes the delegation of the zone of C<$domain> back out of
the zone above, in the form of a revocation, as C<revoke_grant()> in
L<Provisioner::Recipe> says, with the C<guest> to run it on.

The guest is the server of C<$domain>, because the guest wrote the delegation,
and the shortcut of the registrar of the zone above, with its credentials, is
on it.  The command is F<scripts/publish_dns_records> C<--undelegate>, with the
arguments that the fragment gave C<--delegate>, from C<delegation>.  The glue
is the address that the configuration gives the A record of the domain, or its
address in C<assignments()> of L<Provisioner::IPPool>.  Where neither is known,
the command takes back the C<NS> record alone, because it deletes only what has
the content that it is given.

Returns undef where C<enrich> wrote no delegation: where no pdns of this
installation holds the zone, under a reserved TLD, and for a domain of fewer
than three labels.

Returns HashRef, with C<guest>, C<command>, C<doing>, C<done> and C<stays>, or
undef.  Dies where a name is not a domain, as C<checked_names()> of
L<Provisioner::Recipe::pdns> says, or the glue is not an address.

    my $undelegation = $recipe->undelegation('web.lab.example.test');

=cut

sub undelegation ( $self, $domain ) {
    $domain = Provisioner::Utils::dns_name($domain);
    my $holder = $self->authority_of($domain) // return;
    return if Provisioner::Utils::reserved_tld($domain) || ( $domain =~ tr/.// ) < 2;

    my $ipmap      = Provisioner::IPPool::assignments();
    my $address    = $self->configuration_of($domain)->{address} // $ipmap->{$domain};
    my %delegation = $self->delegation( $domain, holder => $holder, address => $address, ipmap => $ipmap );
    my @glue       = grep { defined } $delegation{glue};

    # Each of them goes into a command that root runs on the guest.
    Provisioner::Cookbook->load('pdns')->checked_names( $domain, $delegation{nameserver} );
    die "The glue of $delegation{nameserver}, '$glue[0]', is not an address\n" if @glue && !Trog::Utils::is_ipv4( $glue[0] );

    foreach my $secondary ( @{ $delegation{secondaries} } ) {
        Provisioner::Cookbook->load('pdns')->checked_names( $secondary->{nameserver} );
        die "The glue of $secondary->{nameserver}, '$secondary->{glue}', is not an address\n" if defined $secondary->{glue} && !Trog::Utils::is_ipv4( $secondary->{glue} );
    }

    my $undelegate = "$Provisioner::Vars::SCRIPT_DIR/publish_dns_records --undelegate --shortcut /opt/lexicon/upstream/$domain";
    my $command    = join(
        ' ; ',
        map {
            local ($_) = $_;
            join( q{ }, $undelegate, $domain, $_->{nameserver}, grep { defined } $_->{glue} )
        } { nameserver => $delegation{nameserver}, glue => $glue[0] },
        @{ $delegation{secondaries} }
    );
    return {
        guest   => Provisioner::Cookbook->machine_of($domain),
        command => $command,
        doing   => "remove the delegation of $domain from the zone above",
        done    => "Removed the delegation of $domain from the zone above",
        stays   => "the zone $delegation{parent} still delegates $domain to $delegation{nameserver}.  Run this where the shortcut of that zone is, or delete the records by hand: $command",
    };
}

=head2 $recipe->generate_files($output_dir, %vars)

Writes the templates, and the C<zone_records> as F<registrar-records.json>
where there are records to publish in the zone of the domain.  Also, where
C<enrich> sets C<fleet_anchor>, the root that the API of the authority chains
to, as F<registrar-anchor.crt>.  The CA of L<Provisioner::Recipe::acmeca> on the
authority issues the certificate of that API:

=over 4

=item * Where this installation configures the authority, it also makes the
intermediate of that CA, so the root is C<issuing_authority> in
L<Provisioner::Recipe::acmeca>, made here if it must be.  A guest and its
authority then agree, whichever of the two this run generates first.

=item * Where another installation configures it, the root is the authority of
the fleet, from C<trusted_root> in L<Provisioner::Recipe::acmeca>, and nothing
is made here.  That dies if the installation has no certificate of the
authority.

=back

Returns the names of the files that it wrote, relative to C<$output_dir>, as a
list.  Dies when it cannot copy the root of the authority.

    my @written = $recipe->generate_files( '/tmp/example.test', %vars );

=cut

sub generate_files {
    my ( $self, $output_dir, %vars ) = @_;

    my @written = $self->SUPER::generate_files( $output_dir, %vars );
    my %opts    = $self->validated(%vars);

    if ( $opts{publish_records} && !$opts{unmanaged} && @{ $opts{zone_records} } ) {
        my $encoder = Cpanel::JSON::XS->new->canonical->pretty;
        File::Slurper::Temp::write_binary( "$output_dir/registrar-records.json", $encoder->encode( $opts{zone_records} ) );
        push( @written, 'registrar-records.json' );
    }
    return @written unless $opts{fleet_anchor};

    my $acmeca = Provisioner::Cookbook->load('acmeca');
    my $anchor = $opts{authority} // $opts{upstream_authority};
    my $here   = grep { $_ eq $anchor } Provisioner::Cookbook->domains();
    my $root   = $here ? $acmeca->issuing_authority()->{cert} : $acmeca->trusted_root();
    File::Copy::copy( $root, "$output_dir/registrar-anchor.crt" )
      or die "Could not give the guest the authority that the API of its pdns guest chains to: $!\n";

    return ( @written, 'registrar-anchor.crt' );
}

sub template_files {
    return (
        'registrar.resolved.tt' => 'registrar-resolved.conf',
        'registrar.upstream.tt' => 'registrar-upstream.sh',
    );
}

=head2 $recipe->resolver_files(%opts)

The drop-in that sends the names of the zone of the authority to it, when the
registrar names an authority.  The C<resolver> target installs it before any
recipe target.  See C<resolver_files()> of L<Provisioner::Recipe>.

Returns the map from the file to the name of the drop-in, as a list of one pair,
or an empty list.

    my %files = $recipe->resolver_files( %opts, domain => 'example.test' );

=cut

sub resolver_files {
    my ( $self, %opts ) = @_;
    my %v = $self->validated(%opts);
    return $v{authority} ? ( 'registrar-resolved.conf' => 'trog-authority.conf' ) : ();
}

sub tests {
    return qw{registrar.tt};
}

=head2 $recipe->required_recipes(%opts)

Returns lexicon, which publishes the records, and which an operator edits the
zone with.  It does not return pdns where the guest holds its own zone.  The
configuration of the guest names pdns there, as it does on another guest that
holds a zone.

    my %required = $recipe->required_recipes(%opts);

=cut

sub required_recipes {
    my ( $self, undef ) = @_;

    return (
        lexicon => sub { return () },
    );
}

1;

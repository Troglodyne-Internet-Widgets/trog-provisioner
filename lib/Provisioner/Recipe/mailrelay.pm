package Provisioner::Recipe::mailrelay;

#ABSTRACT: Relay the mail of other guests, out to the internet and in from it.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Provisioner::Cookbook();
use Provisioner::IPPool();
use Provisioner::Recipe::openvpn();
use Provisioner::Vars();
use Trog::Hypervisors();

use parent qw{Provisioner::RelayRecipe};

=head1 Provisioner::Recipe::mailrelay

=head2 CONFIGURATION

    relay.somedomain:
        mailrelay:

    internal.somedomain:
        mail:
            relay:
                host: relay.somedomain

=head2 DESCRIPTION

Makes this guest the mail server, for the internet, of the guests whose
C<mail.relay.host> names it.  This is for a guest that cannot send
or take mail on port 25 itself, such as one behind an ISP that blocks it.  The
reverse DNS and the SPF of the domain can then name this guest.  See
L<Provisioner::Recipe::mail/Sending through a mail relay>.

It runs a postfix, so it cannot be on one machine with
L<Provisioner::Recipe::mail>.  It does not need
L<Provisioner::Recipe::nginxrelay>, but a guest that fronts the web and the
mail of the guests behind it runs both.  Both are a
L<Provisioner::RelayRecipe>.

=head2 Mail out

When the guest is built, C<relay_client mail register> makes a login for its
domain, with a new password that it does not keep.  It writes the password to
a file, which C<bin/provision> reads and removes, and prints nothing, so the
password is in no log of a run.  The guest places the password as a grant.
F</etc/postfix/mailrelay.d> keeps the hash, for dovecot, which checks the logins for postfix and does nothing else.  It
also keeps the senders that each login owns, which is every address in its
domain.  So a guest cannot send as another domain through this relay.

The relay is postfix on C<relay_port>, bound to the address where the guests
reach this guest, and not to the public address.  When this guest is a client
of an openvpn server, ufw lets only the networks of C<relay_from> reach the
port, through its file in F</etc/ufw/ingress.d>.  These are the networks that
the guests behind the server connect from: its VPN subnet, and each route
that it pushes to its clients, as C<client_networks> of
L<Provisioner::Recipe::openvpn> gives them.  They are not the networks of
C<proxy_from>, which hold the clients of the server, such as this guest, and
not the guests behind it.  A relay that is no client of a VPN server takes
connections on the port from every address, because nothing says where its
clients are.  The package of postfix opens 587 too, where nothing here
listens, so the profile C<Postfix Submission> is outbound only.  465 stays
open, because nginx passes the mail clients there.  It takes mail only over TLS,
only from a login, and only with a sender that the login owns.  It then
delivers the mail itself, on port 25.  C<bin/destroy> runs
C<relay_client mail release>, which removes the login.

=head2 Mail in

The registration of L</Mail out> also makes this guest take the mail of the
domain from the internet, on 25, and relay it to the guest of the domain over
the tunnel.  C<relay_client mail register> gets the address of that guest from
the grant, and writes the domain into C<relay_domains>, its route into
C<transport_maps>, and C<@domain> into C<relay_recipient_maps>.  The guest
delivers any address of its domain to its catchall, so the relay takes every
recipient there.  Mail for any other domain is refused.

The relay makes the checks that a mail guest makes of a client: reverse DNS,
RBLs and C<HELO>, from F<templates/files/postfix.smtpd_restrictions.tt>, which
both include.  The guest then trusts the address of the relay, because only the
relay knows who the client was.  C<trusted_clients> names servers that skip
the checks of the client, as L<Provisioner::Recipe::mail/Trusted clients>
says.  fail2ban bans here an address that fails too
often.  The reverse DNS of the public address of this guest must name it, or
the receivers of what it sends will refuse it.

=head2 Mail clients

The mail clients of a domain behind this relay reach its guest through this
guest, on the ports where TLS starts at once: IMAP on 993, submission on 465
and POP3 on 995.  nginx reads the SNI name of each connection, and passes the
connection to the guest that registered the name, with the PROXY protocol.  The
connection stays encrypted, so the guest keeps its own certificate.  A name
that no guest registered gets no TLS handshake.  The ports where a client starts
TLS later, such as 587 and 143, are not passed, because no name arrives before
the relay must choose a guest.

C<relay_client mail register-clients> registers the names of a domain when its
guest is built, which are the domain and C<mail.DOMAIN>, with the three ports
as ports of its own, each mapped to the port where the guest takes it.  See
L<Provisioner::RelayRecipe/Ports of the guests>.  It refuses a name that
another domain registered, and any other port.  It also issues the domain the
key that its guest sends its bans with, because a failed login on the guest
comes from this guest, and a ban there blocks nothing.  This guest drops a
banned address on the three ports.  See L<Provisioner::RelayRecipe/Bans> and
L<Provisioner::Recipe::mail/Sending through a mail relay>.

A relay built before the ports of the guests kept a map for each service,
such as F<DOMAIN.imaps.map>.  The build runs C<relay_client mail upgrade>,
which moves each into the map of its port, so the guests behind a rebuilt
relay keep their mail clients before they are built again.

=head2 SPF

The guest behind the relay sees the relay as the client of every message that
comes in, so only the relay can check the SPF of the sender.  On 25, before the
message:

=over 4

=item * The SPF policy service, C<policyd-spf>, refuses a sender that fails
SPF.  It adds nothing to the message.

=item * opendkim verifies the signatures, and signs nothing that comes in on
25.  See L</DKIM>.  It removes every
C<Authentication-Results> under the name of this guest that the message
brought in, because the guests behind the relay trust that name.  Without it, a
client could write a pass of its own under that name.

=item * opendmarc then checks SPF against the client, and writes its verdicts
under the name of this guest.

=back

The opendmarc of the guest trusts that name, and takes the SPF verdict of the
relay for DMARC.  It checks DKIM itself, which does not depend on the client.
See L<Provisioner::Recipe::mail/Sending through a mail relay>.  The relay for
the mail of the guests runs neither, because that mail is theirs.

C<policyd-spf> and opendmarc look up the records of SPF with DNS.  The stub of
systemd-resolved answers DNS from F</etc/hosts> first by default.  There
cloud-init puts the name of this guest at C<127.0.1.1>, and
L<Provisioner::Recipe::openvpnclient> puts each guest at its address in the
pool.  Neither is the address that the zone publishes.  So a drop-in turns that
off, and DNS answers come from DNS.  Programs that resolve a name through
C<getaddrinfo>, such as ssh and apt, still read F</etc/hosts>.

=head2 DKIM

opendkim signs the mail that this guest makes itself, as the domain of this
guest: what cron, a local program or C<sendmail> sends, and the bounces and
notices of postfix.  That mail has a C<From> in the domain of this guest, so
the DMARC policy of its parent domain judges it.  It leaves over the tunnel
from an address that no SPF record can name, so without a signature DMARC
fails, and a policy of reject refuses it, also on the mail guest behind this
one.

postfix gives that mail to opendkim through C<non_smtpd_milters>, and
C<internal_mail_filter_classes> adds the bounces and the notices.  opendkim
signs only for a client in its C<InternalHosts>, which is C<127.0.0.1> by
default, so it signs nothing from port 25.  The port of the relay runs no
filter, because the guests sign their own mail.

The key is the one that L<Provisioner::Recipe::mail> keeps for a mail domain,
from the secret store, under the name of this guest, with its two selectors.
C<dns_records> publishes its public half.  So each relay signs with a key of
its own, and nothing on this guest can sign for the domain of a guest behind
it.

postfix splits a line longer than C<smtp_line_length_limit>, 998 bytes, when
it sends a message, which is after opendkim signs it.  That changes the body,
and the signature fails.  A mail program encodes a long line, but a program
that mails plain text, such as at(1) or cron, does not.  So
F<scripts/sendmail_wrapper> takes the place of F</usr/sbin/sendmail> here and
on a mail guest, and encodes such a body as quoted-printable before postfix
takes it.  Mail that comes in over SMTP does not pass through it.

=cut

sub args {
    return (
        properties => {
            relay_port => {
                type        => 'integer',
                minimum     => 1024,
                maximum     => 65535,
                default     => 2587,
                description => 'The port of the relay that the guests behind this one send their mail through.  See "Mail out".',
            },
            trusted_clients => { Provisioner::Cookbook->load('mail')->trusted_clients_arg() },
        },
    );
}

# Defaulted here as well as in args, because rate_limits and relay_port_of run
# before validation, or without it.
my sub relay_port (%opts) {
    return $opts{relay_port} // 2587;
}

# The ports where this guest passes the mail clients to their guests, by the
# service that the guest listens for.  Also in scripts/relay_client, which
# runs on the relay without these libraries.  t/relay_client.t makes sure
# that the two are equal.
our %CLIENT_PORTS = ( imaps => 993, submissions => 465, pop3s => 995 );

sub required_recipes {
    return (
        configd     => sub { return ( languages           => [qw{postfix opendkim opendmarc}] ) },
        letsencrypt => sub { return ( certificate_readers => ['postfix'] ) },
        nginx       => sub { return () },
    );
}

=head2 $recipe->rate_limits(%opts)

The limit of a port of mail for C<relay_port>, and for 25, where the mail of the
internet comes in.  The ports of the mail clients get the same limit from
C<port_rate_limit>.

Returns a map from each port to its limit, as a list.

    my %limits = $recipe->rate_limits( relay_port => 2525 );

=cut

sub rate_limits {
    my ( $self, %opts ) = @_;
    return ( relay_port(%opts) => 64, 25 => 64 );
}

=head2 $recipe->port_rate_limit()

64, the limit of a port of mail, for the ports of the mail clients.  See
L<Provisioner::RelayRecipe/Ports of the guests>.

Returns Int, 64.

    my $hits = $recipe->port_rate_limit();

=cut

sub port_rate_limit {
    return 64;
}

=head2 $recipe->relay_dir()

F</etc/postfix/mailrelay.d>, which holds the registrations and the ban keys.
See L<Provisioner::RelayRecipe>.

Returns Str, the directory.

    my $dir = $recipe->relay_dir();

=cut

sub relay_dir {
    return '/etc/postfix/mailrelay.d';
}

=head2 $recipe->banned_ports(%opts)

None.  The ports of the mail clients are ports of the guests, which the bans
cover as L<Provisioner::RelayRecipe/Ports of the guests> says.  Not 25, because
this guest takes that mail itself, and bans there itself.  See L</Mail clients>.

Returns an empty list.

    my @ports = $recipe->banned_ports();

=cut

sub banned_ports {
    return ();
}

=head2 $recipe->jails()

The jail that fail2ban ships for postfix, because the relay takes mail from the
internet on 25.  It bans here, where the client connects.

Returns the one jail and its settings, as a list of a name and a hash
reference.

    my %jails = $recipe->jails();

=cut

sub jails {
    return ( postfix => {} );
}

=head2 $recipe->enrich(%opts)

Adds C<relay_address>, where the guests reach this guest, as C<reachable_address>
in L<Provisioner::IPPool> gives it, and where the relay listens.  Adds
C<helo_name>, which is C<helo_name_of> in L<Provisioner::Cookbook>, and
C<client_ports>, the port of each service of the mail clients.  Adds
C<relay_from>, the networks that may reach C<relay_port>: C<client_networks> of
L<Provisioner::Recipe::openvpn> for the server that C<reached_through> of
L<Provisioner::IPPool> names, with the fleet of C<hvconf>, or none when the
guest is no client of a VPN server.  Adds what C<enrich()> of
L<Provisioner::RelayRecipe> adds.  Dies as C<client_networks> dies.

Returns the options, as a list of key and value pairs.

    my %opts = $recipe->enrich( domain => 'relay.test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    %opts                = $self->SUPER::enrich(%opts);
    $opts{relay_address} = Provisioner::IPPool::reachable_address( $opts{domain} );
    $opts{helo_name}     = Provisioner::Cookbook->helo_name_of( $opts{domain} );
    $opts{client_ports}  = {%CLIENT_PORTS};

    my $server = Provisioner::IPPool::reached_through( @opts{qw{domain ip_pool}} );
    $opts{relay_from} = defined $server ? [ Provisioner::Recipe::openvpn::client_networks( $server, Trog::Hypervisors->load( $self->hvconf ) ) ] : [];
    return %opts;
}

=head2 $recipe->sends_mail

True, because the relay delivers the mail of the guests to the internet.  See
L<Provisioner::Recipe>.

Returns a Bool, always true.

    my $bool = $recipe->sends_mail();

=cut

sub sends_mail {
    return 1;
}

=head2 $recipe->exclusive_on_machine_with

C<mail>, because the postfix of each answers port 25 of the machine, and a
machine has one postfix.  See L<Provisioner::Recipe>.

Returns the one name, as a list.

    my @names = $recipe->exclusive_on_machine_with();

=cut

sub exclusive_on_machine_with {
    return qw{mail};
}

=head2 relay_port_of(relay)

The C<relay_port> of the guest C<$relay>, from its configuration, or the
default when it sets none.

=over 4

=item relay - Str - the domain of the relay guest

=back

Returns Int, the port.

    my $port = $recipe->relay_port_of('relay.test.test');

=cut

sub relay_port_of {
    my ( $self, $relay ) = @_;
    return relay_port( %{ Provisioner::Cookbook->domain_config($relay)->{mailrelay} // {} } );
}

=head2 login_of(relay, client, recipe)

The login of C<$client> on the mail relay C<$relay>, as the recipe C<$recipe>
of the client uses it: C<address>, where the client reaches the relay, C<port>,
the C<relay_port> of the relay, and C<password>, the path of the password on
the guest of the client.

=over 4

=item relay - Str - the domain of the relay guest

=item client - Str - the domain that holds the login

=item recipe - Str - the recipe of the client, which names it in the error

=back

Returns a HashRef.  Dies when C<$relay> runs no mailrelay.

    my $login = $recipe->login_of( 'relay.test.test', 'client.test.test', 'mailsender' );

=cut

sub login_of {
    my ( $self, $relay, $client, $recipe ) = @_;
    die "$recipe: $client relays through $relay, which is a guest of this installation but runs no mailrelay.  Give $relay the mailrelay recipe.\n"
      unless exists Provisioner::Cookbook->domain_config($relay)->{mailrelay};
    return {
        address  => Provisioner::IPPool::reachable_address($relay),
        port     => $self->relay_port_of($relay),
        password => $self->password_path($client),
    };
}

=head2 password_path(domain)

Where the password of the login that this guest issues for C<$domain> is, on
the guest of C<$domain>.

=over 4

=item domain - Str - the domain of the client

=back

Returns Str, the path.

    my $path = $recipe->password_path('client.test.test');

=cut

sub password_path {
    my ( $self, $domain ) = @_;
    return "/etc/postfix/mailrelay/$domain.password";
}

=head2 $recipe->registration_files($grant, %terms)

What this guest issues to the client of C<$grant> when it registers.
C<issue_grant()> of L<Provisioner::RelayRecipe> adds the host key.

=over 4

=item * The password of its login, at C<password_path> of the client, from
F<scripts/relay_client> C<mail register>.  C<%terms> has
C<< address => $address >>, where the relay sends the mail of the client that
comes in.  See L</Mail out> and L</Mail in>.  Terms without C<address> are a
client that only sends, such as L<Provisioner::Recipe::mailsender>, and get
this file alone, with no route in.

=item * The ban key, at C<key_path> of the client, from C<register-clients>.
C<%terms> has C<< upstreams => \%upstreams >>, the address and the port where
the guest listens for each service of the mail clients, and
C<< names => \@names >>.  The command registers the port of each service as
a port of its own, mapped to the port of the guest.  See L</Mail clients>.

=back

Each command writes its secret to a file in F</run> of the relay, which
C<file> of the issue names, and prints nothing, as C<issue_by_file> of
L<Provisioner::RelayRecipe> says.

Returns a map from each path to how to issue it, as a list of paths and hash
references.

    my %files = $recipe->registration_files( $grant, address => '192.0.2.10', upstreams => \%upstreams, names => ['client.test.test'] );

=cut

sub registration_files {
    my ( $self, $grant, %terms ) = @_;
    my $client = $grant->{client};
    my $script = "$Provisioner::Vars::SCRIPT_DIR/relay_client mail";

    my %password = (
        $self->password_path($client) => {
            issue => $self->issue_by_file( $grant, join( q{ }, "$script register $client", $terms{address} // () ), 'password' ),
            owner => 'root:root',
            mode  => '0600',
        }
    );
    return %password unless defined $terms{address};

    # Every service of the guest is on one address.
    my %upstream = map { ( $_ => [ split( m/:/, $terms{upstreams}{$_} ) ] ) } keys %CLIENT_PORTS;
    my $address  = $upstream{imaps}[0];
    my @ports    = Provisioner::RelayRecipe::port_args(
        {
            map {
                my $guest_port = $upstream{$_}[1];
                ( $CLIENT_PORTS{$_} => { map { $_ => $guest_port } @{ $terms{names} } } )
            } keys %CLIENT_PORTS
        }
    );

    return (
        %password,
        $self->key_path($client) => {
            issue => $self->issue_by_file( $grant, join( q{ }, "$script register-clients", $client, $address, @{ $terms{names} }, @ports ), 'key.b64' ),
            owner => 'root:root',
            mode  => '0600',
        },
    );
}

=head2 $recipe->revoke_grant($grant)

The removal of the login, the route in, the routes of the mail clients and the
ban key of the client of C<$grant>, by F<scripts/relay_client> C<mail release>,
as C<revoke_grant> in L<Provisioner::Recipe> says.

Returns C<command>, C<doing>, C<done> and C<stays>, as a list of key and value
pairs.

    my %revocation = $recipe->revoke_grant( { client => 'client.test.test', guest => 'relay.test.test' } );

=cut

sub revoke_grant {
    my ( $self, $grant ) = @_;
    my $client  = $grant->{client};
    my $command = "$Provisioner::Vars::SCRIPT_DIR/relay_client mail release $client";
    return (
        command => $command,
        doing   => "remove the relay login of $client",
        done    => "Removed the relay login of $client",
        stays   => "its relay still takes mail from the login of $client, and relays the mail and the mail clients of $client to its old address.  Run $command there",
    );
}

sub template_files {
    my ($self) = @_;
    return (
        $self->SUPER::template_files(),
        'mail.opendkim-keytable.tt'     => 'mailrelay.opendkim.KeyTable',
        'mail.opendkim-signingtable.tt' => 'mailrelay.opendkim.SigningTable',
        'mailrelay.postfix.main.tt'     => 'mailrelay.postfix.main',
        'mailrelay.postfix.master.tt'   => 'mailrelay.postfix.master',
        'mailrelay.dovecot.tt'          => 'mailrelay.dovecot.conf',
        'mailrelay.policyd_spf.tt'      => 'mailrelay.policyd_spf',
        'mailrelay.opendkim.tt'         => 'mailrelay.opendkim.conf',
        'mailrelay.opendmarc.tt'        => 'mailrelay.opendmarc.conf',
        'mailrelay.ufw.conf.tt'         => 'mailrelay_ufw.conf',
        'mailrelay.resolved.tt'         => 'mailrelay-resolved.conf',
    );
}

=head2 $recipe->resolver_files(%opts)

The drop-in that keeps F</etc/hosts> out of the answers of DNS.  The
C<resolver> target installs it before any recipe target.  See L</SPF> and
C<resolver_files()> of L<Provisioner::Recipe>.

Returns a map from the file in the configuration directory to its name in
F</etc/systemd/resolved.conf.d>, as a list.

    my %files = $recipe->resolver_files();

=cut

sub resolver_files {
    return ( 'mailrelay-resolved.conf' => 'trog-mailrelay.conf' );
}

=head2 $recipe->dns_records(%opts)

The TXT records of the public half of the DKIM key of this guest, as
C<dkim_records> in L<Provisioner::Recipe::mail> makes them.  See L</DKIM>.  It
reads only C<$opts{domain}>.

Returns the records, as a list of hash references, or an empty list where the
secret store holds no key.

    my @records = $recipe->dns_records( domain => 'relay.test.test' );

=cut

sub dns_records {
    my ( $self, %opts ) = @_;
    return Provisioner::Cookbook->load('mail')->dkim_records( $opts{domain} );
}

=head2 $recipe->guest_secrets($install_dir, $domain)

The DKIM key of this guest, from the secret store, where
C<guest_secrets> in L<Provisioner::Recipe::mail> puts the key of a mail domain.
See L</DKIM>.

Returns the path of the key on the guest and how to get it, as a list of a path
and a hash reference.

    my %files = $recipe->guest_secrets( '/path/to/install', 'relay.test.test' );

=cut

sub guest_secrets {
    my ( $self, $install_dir, $domain ) = @_;
    return Provisioner::Cookbook->load('mail')->guest_secrets( $install_dir, $domain );
}

sub tests {
    my ($self) = @_;
    return ( $self->SUPER::tests(), qw{mailrelay.tt} );
}

1;

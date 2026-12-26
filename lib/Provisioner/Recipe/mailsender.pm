package Provisioner::Recipe::mailsender;

#ABSTRACT: Send the mail of the guest itself, straight out or through a mail relay.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use List::Util qw{any};

use Provisioner::Cookbook();

use parent qw{Provisioner::Recipe};

=head1 Provisioner::Recipe::mailsender

=head2 CONFIGURATION

Every guest runs this recipe, and needs no configuration to send its mail
straight to the internet.  A guest that cannot send on port 25 names a mail
relay:

    internal.somedomain:
        mailsender:
            relay:
                host: relay.somedomain

=head2 DESCRIPTION

A guest sends mail of its own: the output of cron, at(1) and the makefile, to
the aliases of root.  This recipe runs postfix for that, and for nothing else.
postfix listens on the loopback addresses only, so it takes no mail from
another host.  The package of postfix ships the ufw profiles C<Postfix>,
C<Postfix SMTPS> and C<Postfix Submission>, for 25, 465 and 587, which
F<scripts/setup-ufw-rules> would let in from anywhere.  So the fragment gives
each an empty file in F</etc/ufw/ingress.d>, and the firewall lets nothing in
on them either.  It delivers to the guest itself the mail for the name of the
machine, and so applies F</etc/aliases>, which sends the mail of root to the
C<contact_email>.

The greeting on port 25 names the host and C<ESMTP>, and no software, and
C<VRFY> is off, as on a mail guest and a mail relay.  Lynis warns MAIL-8818 on
the default greeting of postfix, which names it.

L<Provisioner::Recipe> requires this recipe for every recipe, as it requires
L<Provisioner::Recipe::ufw> for a recipe that listens.  So every guest gets it,
with no line in the configuration.

=head2 Straight out, or through a mail relay

Without C<relay>, postfix delivers each message to the MX of its recipient, on
port 25, and the firewall lets the guest out on that port.

With C<relay.host>, postfix sends every message to that guest, which must run
L<Provisioner::Recipe::mailrelay>, and the build stops when it does not.  This
is for a guest that cannot send on port 25 itself, such as one behind an ISP
that blocks it.  When the guest is built, the mail relay issues it a password
for a login of its own, as a grant, and the firewall lets the guest out to the
relay on its port only.  postfix sends to the relay only over TLS.  The relay
takes from this login only a sender in the domain of the machine, and takes no
mail for that domain from the internet, because this guest takes none.  See
L<Provisioner::Recipe::mailrelay/Mail out>.  C<bin/destroy> removes the login
on the mail relay.

A receiver checks the SPF record of the name of the guest, which
L<Provisioner::Recipe::registrar> publishes.  Its default passes the address of
the A record of the domain, which is not the relay.  So with C<relay.host>,
this recipe hands the registrar C<spf> as C<v=spf1 a:RELAY -all>, unless the
domain sets C<spf> itself.  A guest without the registrar publishes no records,
and does not gain it here.  See
L<Provisioner::Recipe::registrar/The SPF record of the domain>.

=head2 DKIM

opendkim signs every message that the guest sends, as the name of the machine.
A receiver that checks SPF against the address that a message came from does
not see the relay when it sits behind the relay, such as a mail guest that the
relay reaches over a tunnel.  For such a receiver, the signature is what passes
DMARC.  The relay signs nothing of its logins, because a relay that can sign
for every guest behind it can sign for a guest that it should not.  See
L<Provisioner::Recipe::mailrelay/DKIM>.

The key is the one that L<Provisioner::Recipe::mail> keeps for a mail domain,
from the secret store, under the name of the machine, with its two selectors.
C<dns_records> publishes its public half on a guest that runs the registrar.
opendkim signs what a program of the guest sends to C<sendmail>, what reaches
postfix on the loopback addresses, and the bounces and notices of postfix.
F<scripts/sendmail_wrapper> takes the place of F</usr/sbin/sendmail>, as on a
mail relay, so that postfix does not split a long line after opendkim signs
it.  While opendkim does not answer, postfix keeps each message in its queue,
because the receiver would refuse a message without the signature.

=head2 A guest that runs a mail server

L<Provisioner::Recipe::mail> and L<Provisioner::Recipe::mailrelay> run postfix
for more than this, and send the mail of the guest themselves.  On a guest with
either, this recipe installs nothing.  It refuses C<relay> there, because
C<relay> of L<Provisioner::Recipe::mail> says how such a guest sends.

=head2 Domains that share a guest

The guest has one postfix, for the name of the machine.  So C<relay> is a
setting of the machine, and the login belongs to the domain of the machine.
See C<machine_wide>.

=cut

=head2 $recipe->args()

Returns the schema of the configuration.  The C<description> of each key
documents it.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            relay => {
                type        => 'object',
                default     => {},
                properties  => { host => { type => 'string', format => 'hostname', 'x-uses' => ['address'], description => 'A guest of this installation that runs mailrelay, which every message of this guest goes out through.' } },
                description => 'Where this guest sends its mail.  Without host, postfix delivers each message to the MX of its recipient, on port 25.  See "Straight out, or through a mail relay".',
            },
        },
    );
}

=head2 $recipe->is_multi_tenant()

True.  The domains of a machine share its postfix, which the global half
configures once, with the settings of the machine.

Returns 1.

    my $multi = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 1 }

=head2 $recipe->machine_wide(%opts)

C<relay>, because the one postfix of the machine sends every message the same
way.  So F<bin/new_config> refuses a domain that shares the guest of another
and names another relay.  See C<machine_wide()> of L<Provisioner::Recipe>.

Returns the pair of C<relay> and the host that it names, or the empty string.

    my %settings = $recipe->machine_wide( relay => { host => 'relay.test.test' } );

=cut

sub machine_wide {
    my ( $self, %opts ) = @_;
    return ( relay => ( $opts{relay} // {} )->{host} // q{} );
}

# The mail relay that the configuration of $domain names, or nothing.  A domain
# that shares a guest holds no login, because the machine sends its mail.
my sub relay_of ( $domain, %opts ) {
    my $host = ( $opts{relay} // {} )->{host};
    return unless defined $host && Provisioner::Cookbook->machine_of($domain) eq $domain;
    return $host;
}

# Whether this recipe signs the mail of $domain: the domain of its machine,
# where no mail server keeps a key for it.
my sub signs ($domain) {
    return 0 unless Provisioner::Cookbook->machine_of($domain) eq $domain;
    my $config = Provisioner::Cookbook->domain_config($domain);
    return ( any { exists $config->{$_} } qw{mail mailrelay} ) ? 0 : 1;
}

=head2 $recipe->grants($domain, %opts)

With C<relay.host>, the login of C<$domain> on that guest, as C<grants> in
L<Provisioner::Recipe> says, when C<$domain> is the domain of its machine.  See
L</Straight out, or through a mail relay>.

Returns the grant as a list of one hash reference, or an empty list.

    my @grants = $recipe->grants( 'test.test', relay => { host => 'relay.test.test' } );

=cut

sub grants {
    my ( $self, $domain, %opts ) = @_;
    my $relay = relay_of( $domain, %opts );
    return () unless defined $relay;
    return { recipe => 'mailrelay', guest => $relay, client => $domain };
}

=head2 $recipe->grant_terms($grant, %opts)

Nothing, because the relay takes no mail in for a guest that only sends.  See
C<registration_files> of L<Provisioner::Recipe::mailrelay>.

Returns an empty list.

    my %terms = $recipe->grant_terms( { client => 'test.test', guest => 'relay.test.test' } );

=cut

sub grant_terms {
    return ();
}

=head2 $recipe->required_recipes(%opts)

With C<relay.host>, on a guest that runs L<Provisioner::Recipe::registrar>,
the registrar with C<spf> as C<v=spf1 a:RELAY -all>, unless the domain sets
C<spf> in its registrar block.  Nothing otherwise.

Returns the pair of C<registrar> and a sub that returns its C<spf>, or
nothing.

    my %required = $recipe->required_recipes( domain => 'test.test', relay => { host => 'relay.test.test' } );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    my $relay = relay_of( $opts{domain} // q{}, %opts );
    return () unless defined $relay;

    # A guest that publishes no records has no SPF record to set, and must not
    # gain a registrar for it.
    my $registrar = Provisioner::Cookbook->domain_config( $opts{domain} )->{registrar};
    return () unless defined $registrar || any { $_ eq 'registrar' } @{ $opts{modules} // [] };
    return () if defined( ( $registrar // {} )->{spf} );
    return ( registrar => sub { return ( spf => "v=spf1 a:$relay -all" ) } );
}

=head2 $recipe->guest_secrets($install_dir, $domain)

The DKIM key of C<$domain>, as C<guest_secrets> in
L<Provisioner::Recipe::mail> places it, when C<$domain> is the domain of its
machine and runs no mail server.  See L</DKIM>.

Returns the path of the key on the guest and how to get it, as a list of a path
and a hash reference, or an empty list.

    my %files = $recipe->guest_secrets( '/path/to/install', 'test.test' );

=cut

sub guest_secrets {
    my ( $self, $install_dir, $domain ) = @_;
    return () unless signs($domain);
    return Provisioner::Cookbook->load('mail')->guest_secrets( $install_dir, $domain );
}

=head2 $recipe->dns_records(%opts)

The TXT records of the public half of the key that C<guest_secrets> places, as
C<dkim_records> in L<Provisioner::Recipe::mail> makes them.  It reads only
C<$opts{domain}>.

Returns the records, as a list of hash references, or an empty list.

    my @records = $recipe->dns_records( domain => 'test.test' );

=cut

sub dns_records {
    my ( $self, %opts ) = @_;
    return () unless signs( $opts{domain} );
    return Provisioner::Cookbook->load('mail')->dkim_records( $opts{domain} );
}

=head2 $recipe->template_files()

The F<main.cf> of postfix, the configuration of opendkim, and the profile of
the firewall for the way out.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'mailsender.main.cf.tt'  => 'mailsender.main.cf',
        'mailsender.opendkim.tt' => 'mailsender.opendkim.conf',
        'mailsender.ufw.tt'      => 'mailsender_ufw.conf',
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest:
F<mailsender.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('mailsender.tt') }

=head2 $recipe->enrich(%opts)

Adds C<mail_server>, true on a guest that runs a mail server, where the
templates install nothing, C<machine>, the name of the machine, and with
C<relay.host>, C<login>, as C<login_of> of L<Provisioner::Recipe::mailrelay>
returns it.

Dies when a guest that runs a mail server sets C<relay>, and as C<login_of>
dies.

    my %enriched = $recipe->enrich( domain => 'test.test', modules => ['mailsender'] );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    $opts{mail_server} = ( any { $_ eq 'mail' || $_ eq 'mailrelay' } @{ $opts{modules} // [] } ) ? 1 : 0;
    die "mailsender: $opts{domain} runs a mail server, which sends the mail of the guest itself.  Remove relay from its mailsender block, and set relay of mail instead.\n"
      if $opts{mail_server} && defined $opts{relay}{host};

    $opts{machine} = Provisioner::Cookbook->machine_of( $opts{domain} );
    my $relay = relay_of( $opts{machine}, %opts );
    $opts{login} = Provisioner::Cookbook->load('mailrelay')->login_of( $relay, $opts{machine}, 'mailsender' ) if defined $relay;
    return %opts;
}

1;

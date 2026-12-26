package Provisioner::Recipe::logshipper;

#ABSTRACT: Forward this guest's syslog to somewhere that keeps it.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use Provisioner::Cookbook();
use Provisioner::Utils();

=head1 NAME

Provisioner::Recipe::logshipper - send this guest's logs to a named destination.

=head1 CONFIGURATION

    _base:
        logshipper:
            host: logs.example.test

Or, for one guest that is different:

    dmz.example.test:
        logshipper:
            host: syslog.vendor.example
            selector: '*.warn;auth,authpriv.*'

=head1 DESCRIPTION

Configures rsyslog to forward the log stream of this guest to C<host>.
L<Provisioner::Recipe::logcollector> configures the far end, separately.  A
guest names a destination, and the destination never learns who its senders
are.

=head2 Naming it is the opt-in

C<host> is required and has no default.  There is no "off" setting.  A guest
that does not run this recipe ships nowhere and keeps its own logs, and that is
what off means.  A guest that names the recipe but does not say where to send
is a mistake.  The build fails on it, and does not make a guest that quietly
forwards nothing.

=head2 How C<host> is resolved

If the ip pool has an address for the name, the recipe uses that address.  It
uses any other value as written.  So a destination inside this installation does
not need DNS to receive the logs that tell you DNS is down.  You name an
external syslog service the usual way.

The recipe refuses a URL, because rsyslog takes a host there.  It reads the
transport and the port from C<protocol> and C<port>.

This is deliberately weaker than C<mirror> in L<Provisioner::DistroRecipe>,
which B<dies> on a name that the pool does not know.  The mirror must die,
because cloud-init uses it before the guest has a resolver.  This recipe runs
from the makefile, and by then the resolvers of the guest are configured.

A guest configured to ship to B<itself> ships nowhere, and prints a message that
says so.  The usual way to turn on logging for a fleet is one C<_base> block, and
that block also covers the collector.  A collector that forwards to its own
listener makes a loop.

=head2 It needs the firewall opened outwards, not inwards

A guest that this tool builds denies outgoing traffic by default.
C<scripts/setup-ufw-rules> issues an C<allow out> for every profile in
C</etc/ufw/applications.d>.  So a sender needs a profile that names the
destination port, although it listens on nothing.  Without one, rsyslog cannot
open the connection at all.  From the guest, that failure looks the same as
having nothing to send.

Nothing listens on the port here, so the fragment also writes an empty file of
the profile in F</etc/ufw/ingress.d>, and ufw lets nothing in on it.  See
F<scripts/setup-ufw-rules>.

=head2 RELP, so that a closed connection loses nothing

The forwarder speaks RELP by default, with C<omrelp> on port C<relp_port>.
Over plain TCP, rsyslog counts a message as sent once the kernel takes it.  When
the collector closes the connection, for a reboot or a restart of rsyslog after
an upgrade, the messages that were in flight are gone, and the sender never
learns it.  RELP acknowledges each message, and the sender keeps a message until
the collector says it has it.  So a restart of the collector costs nothing.

C<protocol> can still be C<tcp> or C<udp>, which send with C<omfwd> to C<port>,
for a destination that does not speak RELP, such as a syslog service run by
somebody else.  RELP has its own port, and not C<port>, because a collector
listens for both during the migration.  See
L<Provisioner::Recipe::logcollector/Two listeners, until every guest speaks RELP>.

There is no TLS on either transport.  The guests send over the network of the
installation, as they did before.

=head2 The queue is on disk, so a reboot loses nothing

The action has a disk-assisted queue.  rsyslog keeps up to C<queue_size>
messages in memory, and spills the rest to files in F</var/spool/rsyslog>, up to
C<queue_disk_space>.  With C<queue.saveOnShutdown>, a stop of rsyslog writes the
messages in memory to the same files, and the next start sends them.  So a
guest that reboots, or restarts rsyslog, while the collector is away keeps what
it had not sent.

C<retry> is -1 by default, which retries the destination forever.  The queue
has a bound on disk, so an outage of the collector fills the queue, and then
rsyslog discards new messages, and not the ones it holds.  A finite count
suspends the action after that many tries, and discards what is queued, which
is the loss that the disk queue is for.

The directory is created as user C<syslog>, because Ubuntu ships
C<PrivDropToUser syslog>, and rsyslog cannot write a queue file in a directory
that root owns.

=head2 The failure that the guest test makes visible

From the guest, a misconfigured destination and a working one look the same.
rsyslog queues the messages for a dead destination, and retries it.  It logs
little about any of it, and nothing that a person reads.

So the guest test opens a TCP connection to the port that the guest sends to,
and fails if nothing answers.  That one assertion is the only one that catches a
dead destination.

=head2 Repeated lines are kept

Ubuntu sets C<$RepeatedMsgReduction on> in F</etc/rsyslog.conf>.  Then rsyslog
merges a line that repeats into one line and a C<message repeated N times>
summary, before any action sees it.  A collector would get that summary in
place of the lines.

So the forwarder file turns it off, with C<$RepeatedMsgReduction off>.  rsyslog
reads F</etc/rsyslog.d> after F</etc/rsyslog.conf>, so the later value wins.
The setting is global, and the action syntax has no switch for one action.  So
the local F</var/log/syslog> of the guest also keeps every repeated line.

A guest that is its own destination installs no forwarder.  It keeps the
setting of Ubuntu.

=head2 The legal banner

F</etc/issue> and F</etc/issue.net> say C<banner>: that the system is for
authorized use only, and that what happens on it is logged and monitored.
Lynis asks for both in its tests C<BANN-7126> and C<BANN-7130>.  The C<getty>
of a console shows F</etc/issue> before the login, and F</etc/issue.net> is the
file that a network login can show.

The banner belongs to this recipe because the claim is true where this recipe
runs: the logs of the guest go to a collector.  So every guest whose logs are
collected says so, and a domain can change the text.  A guest that is its own
destination, the collector, keeps its logs, and gets the banner too.

The C<getty> reads a backslash in F</etc/issue> as the start of an escape, such as
C<\n> for the name of the host.  A network login shows the same text as it is.
The two files hold one text, so C<banner> takes no backslash.

sshd shows F</etc/issue.net> before a login, from the drop-in
F</etc/ssh/sshd_config.d/20-logshipper.conf>.  sshd sends it before
authentication, and the ssh client prints it on its standard error.  The fast
lane sshd of L<Provisioner::Recipe::sshfastlane> includes the main
configuration, so it shows the banner too, and F<scripts/reload_sshd> reloads
both.

sshd takes the first C<Banner> that it reads, and no file before this one sets
it.  A client that must not print the banner, such as a script that reads what
ssh says, passes C<-q> or C<-o LogLevel=ERROR>.

=head2 Which logs arrive

Everything that reaches rsyslog.  journald forwards the journal to rsyslog, so
a service that logs to the journal arrives: sshd, postfix, dovecot, roundcube,
garage, openvpn, and synapse, which logs to the console as well as to its
files.

rsyslog does not read other files.  So a service that writes only to a file
also sends its lines to syslog, where its recipe can make it: nginx with
C<syslog> in L<Provisioner::Recipe::nginx>, and tCMS with C<loggers> in
L<Provisioner::Recipe::tpsgi>.  Their jails still read the files.  A service
that can write only to a file is not forwarded.  Issue #321 says how it could
be.

=cut

=head1 METHODS

=head2 $recipe->args()

=over 4

=item * C<host> -- B<required>, no default.  See L</Naming it is the opt-in>.

=item * C<selector> -- which facilities and severities to forward, in the usual
notation of rsyslog.  Defaults to C<*.*>, which is everything.  It is a setting
because somebody must decide the volume and the contents of the whole log stream
of a guest.

=item * C<retry>, C<queue_size> and C<queue_disk_space> -- how hard rsyslog
tries a destination that does not answer, and how much it holds in memory and
on disk in the meantime.  See L</The queue is on disk, so a reboot loses
nothing>.

=item * C<protocol>, C<port> and C<relp_port> -- how the messages go.  See
L</RELP, so that a closed connection loses nothing>.

=item * C<banner> -- the text of F</etc/issue> and F</etc/issue.net>.  See
L</The legal banner>.

=back

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

=head2 $recipe->is_multi_tenant()

True.  The machine has one rsyslog and one
F</etc/rsyslog.d/10-logshipper.conf>, which the global half writes once, with
the settings of the host.  It ships the logs of every domain on the machine.
A tenant that names this recipe, as every tenant does when C<_base> names it,
gets that shipping.  C<machine_wide> names the settings that a tenant must
leave as its host has them.

Returns 1.

    my $multi = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 1 }

=head2 $recipe->machine_wide(%opts)

Every setting, with its default, because each of them goes into the one
forwarder file of the machine.  So F<bin/new_config> refuses a tenant that
asks for another destination, other logs or another queue than its host.  See
C<machine_wide()> of L<Provisioner::Recipe>.

The banner is in it too, because the machine has one F</etc/issue>.

Returns a list of pairs, from each of C<host>, C<port>, C<relp_port>,
C<protocol>, C<selector>, C<retry>, C<queue_size>, C<queue_disk_space> and
C<banner> to its value in C<%opts>, or else its default.

    my %settings = $recipe->machine_wide( host => 'logs.test.test' );

=cut

sub machine_wide {
    my ( $self, %opts ) = @_;

    my %default = Provisioner::Cookbook->defaults('logshipper');
    return map { $_ => $opts{$_} // $default{$_} } qw{host port relp_port protocol selector retry queue_size queue_disk_space banner};
}

=head2 $recipe->required_recipes(%opts)

L<Provisioner::Recipe::ossecagent>, with C<host> as its manager, when an OSSEC
manager on C<host> reads every line of this guest, as
C<watches()> of L<Provisioner::Recipe::ossec> decides.  The agent runs what the
manager cannot learn from the logs.  Nothing otherwise.

Returns the pair of C<ossecagent> and a sub that returns its C<manager>, or
nothing.

    my %required = $recipe->required_recipes( domain => 'test.test', host => 'logs.test.test' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;

    return () unless defined $opts{domain} && Provisioner::Cookbook->load('ossec')->watches( $opts{domain} );
    return ( ossecagent => sub { ( manager => $opts{host} ) } );
}

# A size as rsyslog takes it in queue.maxDiskSpace, in k, m or g.
my $QUEUE_SIZE_ON_DISK = qr/\A [1-9] [[:digit:]]* [kmg] \z/;

# Text with no backslash, which the getty reads as an escape.  See "The legal
# banner".
my $NO_BACKSLASH = qr/\A [^\\]+ \z/;

my $BANNER = <<'BANNER';
Access to this system is restricted to authorized users.  All activity on it
is logged and monitored.  Disconnect now if you are not authorized.
BANNER

sub args {
    return (
        type       => 'object',
        required   => ['host'],
        properties => {
            host => {
                type        => 'string',
                'x-weak'    => 1,
                'x-uses'    => ['address'],
                description => 'Where to send this guest logs.  Required: a guest that does not run this recipe already ships nowhere, so there is no off.  A name the ip pool knows is resolved to its address; anything else is used as written.  A host, not a URL.',
            },
            port => {
                type        => 'integer',
                default     => 514,
                minimum     => 1,
                maximum     => 65535,
                description => 'Port of the plain tcp or udp listener of the destination, for a protocol of tcp or udp.  Must match the logcollector port at the other end.  Not used over relp, which sends to relp_port.',
            },
            relp_port => {
                type        => 'integer',
                default     => 2514,
                minimum     => 1,
                maximum     => 65535,
                description => 'Port of the RELP listener of the destination, for a protocol of relp.  Must match the logcollector relp_port at the other end.  2514, the port of the examples of rsyslog; RELP has no port of its own from IANA.',
            },
            protocol => {
                type        => 'string',
                default     => 'relp',
                enum        => [qw{relp tcp udp}],
                description => 'Transport.  relp, because the collector acknowledges each message, so a restart of the collector loses none that were in flight.  tcp or udp for a destination that does not speak RELP: tcp loses what is in flight when the connection closes, and a udp destination cannot be checked for, so the guest test can say far less about it.',
            },
            selector => {
                type        => 'string',
                default     => '*.*',
                description => 'Which facilities and severities to forward, in rsyslog notation.  Everything, by default.',
            },
            retry => {
                type        => 'integer',
                default     => -1,
                minimum     => -1,
                description => 'How many times rsyslog retries a destination that is refusing before suspending the action and discarding what is queued.  -1, the default, is forever: the queue is bounded on disk by queue_disk_space, so an outage fills it rather than emptying it.',
            },
            queue_size => {
                type        => 'integer',
                default     => 10000,
                minimum     => 1,
                description => 'Messages held in memory while the destination is unreachable, before rsyslog spills to disk.  rsyslog writes them to disk when it stops, so a reboot does not lose them.',
            },
            queue_disk_space => {
                type        => 'string',
                default     => '512m',
                pattern     => "$QUEUE_SIZE_ON_DISK",
                description => 'Most disk the queue may take in /var/spool/rsyslog while the destination is unreachable, as rsyslog writes a size: a number and k, m or g.  Then rsyslog discards new messages.  512m holds days of the logs of a quiet guest, and does not fill its disk.',
            },
            banner => {
                type        => 'string',
                default     => $BANNER,
                pattern     => "$NO_BACKSLASH",
                description => 'The text of /etc/issue and /etc/issue.net: that the system is for authorized use only, and that activity on it is logged and monitored.  No backslash, which the getty of the console reads as an escape.',
            },
        },
    );
}

=head2 $recipe->template_files()

The rsyslog configuration F<logshipper.conf>, the ufw profile
F<logshipper_ufw.conf>, the banner F<logshipper_issue>, and the sshd drop-in
F<logshipper_sshd.conf> that shows it.  They are the same whichever recipes
are loaded, so it takes no list of recipes.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'logshipper.conf.tt' => 'logshipper.conf',

        # The ufw profile for outbound traffic.  See L</It needs the firewall
        # opened outwards, not inwards>.
        'logshipper.ufw.conf.tt' => 'logshipper_ufw.conf',

        # /etc/issue and /etc/issue.net.  See L</The legal banner>.
        'logshipper.issue.tt' => 'logshipper_issue',

        # The Banner of sshd.  See L</The legal banner>.
        'logshipper.sshd.tt' => 'logshipper_sshd.conf',
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest:
F<logshipper.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('logshipper.tt') }

=head2 $recipe->enrich(%opts)

Returns C<%opts> with C<target> added, as the C<target> method returns it, and
C<send_port>, the port that the guest sends to: C<relp_port> over RELP, and
C<port> otherwise.  The templates test C<target> and not C<host>, because
C<target> is empty for a guest that is its own destination.  Dies when C<target>
dies.

    my %enriched = $recipe->enrich( host => 'logs.test.test', domain => 'test.test', protocol => 'relp', relp_port => 2514, port => 514 );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    $opts{target}    = $self->target(%opts);
    $opts{send_port} = $opts{protocol} eq 'relp' ? $opts{relp_port} : $opts{port};
    return %opts;
}

=head2 $recipe->target(%opts)

Takes C<host>, C<domain> and C<ipmap> (domain name to address).  Returns the
address or name to give rsyslog, as L</How C<host> is resolved> says.  For a guest
that is its own destination, prints a message and returns empty.

Returns Str, the address or name, or the empty string.

Dies when C<host> is a URL, because rsyslog takes a host alone, and the
transport and the port from settings of their own.

    my $target = $recipe->target( host => 'logs.test.test', domain => 'test.test', ipmap => {} );

=cut

sub target {
    my ( $self, %opts ) = @_;

    my $domain = $opts{domain} // q{};
    my ( $kind, $value ) = Provisioner::Utils::fleet_address( $opts{host}, domain => $domain, ipmap => $opts{ipmap} );

    if ( $kind eq 'self' ) {
        print "$domain is the log destination, so it keeps its logs rather than forwarding them to itself.\n";
        return q{};
    }

    # The omrelp and omfwd actions of rsyslog take a host name or an address in
    # target=, and the rest of what a URL says from settings of their own.
    die <<"NOPE" if $kind eq 'url';
'$opts{host}' is a URL, and $domain ships its logs to a host.  rsyslog takes the
host alone, and the transport and port from their own settings:

    logshipper:
        host: logs.example.test
        protocol: relp
        relp_port: 2514
NOPE

    return $value;
}

1;

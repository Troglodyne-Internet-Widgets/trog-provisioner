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

=head2 The failure that the guest test makes visible

From the guest, a misconfigured destination and a working one look the same.
Because of C<action.resumeRetryCount> and a memory queue, rsyslog retries a dead
destination, suspends the action and discards the messages.  It logs nothing
about any of it.

So the guest test opens a TCP connection to C<host:port> and fails if nothing
answers.  That one assertion is the only one that catches a dead destination.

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

=item * C<retry> and C<queue_size> -- how hard rsyslog tries a destination that
does not answer, and how much it holds in memory in the meantime.  They are
named here because these two numbers make a total failure invisible.  See
L</The failure that the guest test makes visible>.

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

Returns a list of pairs, from each of C<host>, C<port>, C<protocol>,
C<selector>, C<retry> and C<queue_size> to its value in C<%opts>, or else its
default.

    my %settings = $recipe->machine_wide( host => 'logs.test.test' );

=cut

sub machine_wide {
    my ( $self, %opts ) = @_;

    my %default = Provisioner::Cookbook->defaults('logshipper');
    return map { $_ => $opts{$_} // $default{$_} } qw{host port protocol selector retry queue_size};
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
                description => 'Port the destination listens on.  Must match the logcollector port at the other end.',
            },
            protocol => {
                type        => 'string',
                default     => 'tcp',
                enum        => [qw{tcp udp}],
                description => 'Transport.  tcp, because a dropped log line is not worth the datagram it saved -- and because a udp destination cannot be checked for, so the guest test can say far less about it.',
            },
            selector => {
                type        => 'string',
                default     => '*.*',
                description => 'Which facilities and severities to forward, in rsyslog notation.  Everything, by default.',
            },
            retry => {
                type        => 'integer',
                default     => 100,
                minimum     => -1,
                description => 'How many times rsyslog retries a destination that is refusing before suspending the action.  -1 is forever.',
            },
            queue_size => {
                type        => 'integer',
                default     => 10000,
                minimum     => 1,
                description => 'Messages held in memory while the destination is unreachable.  Not disk-assisted, so this much is what a reboot can lose.',
            },
        },
    );
}

=head2 $recipe->template_files()

The rsyslog configuration F<logshipper.conf> and the ufw profile
F<logshipper_ufw.conf>.  They are the same whichever recipes are loaded, so it
takes no list of recipes.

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
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest:
F<logshipper.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('logshipper.tt') }

=head2 $recipe->enrich(%opts)

Returns C<%opts> with C<target> added, as the C<target> method returns it.  The
templates test C<target> and not C<host>, because C<target> is empty for a guest
that is its own destination.  Dies when C<target> dies.

    my %enriched = $recipe->enrich( host => 'logs.test.test', domain => 'test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    $opts{target} = $self->target(%opts);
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

    # The omfwd action of rsyslog takes a host name or an address in target=,
    # and has protocol= and port= for the rest of what a URL says.
    die <<"NOPE" if $kind eq 'url';
'$opts{host}' is a URL, and $domain ships its logs to a host.  rsyslog takes the
host alone, and the transport and port from their own settings:

    logshipper:
        host: logs.example.test
        protocol: tcp
        port: 514
NOPE

    return $value;
}

1;

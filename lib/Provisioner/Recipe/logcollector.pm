package Provisioner::Recipe::logcollector;

#ABSTRACT: Receive the fleet's logs, one file per sender, and rotate them.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use List::Util qw{uniq};

use parent qw{Provisioner::Recipe};

=head1 NAME

Provisioner::Recipe::logcollector - a guest that keeps everybody else's logs.

=head1 CONFIGURATION

    logs.example.test:
        logcollector:
            retain: 52

and then point the fleet at it:

    _base:
        logshipper:
            host: logs.example.test

=head1 DESCRIPTION

This recipe opens a syslog listener.  It writes the messages that arrive to one
file for each sending host, and it rotates those files.  The sending half is
L<Provisioner::Recipe::logshipper>, which you configure separately.

=head2 Two listeners, until every guest speaks RELP

The collector listens for RELP on C<relp_port>, 2514 by default, with
C<imrelp>.  L<Provisioner::Recipe::logshipper> sends over RELP by default, so
that a restart of this guest loses no message that was in flight.

It also keeps the plain listener on C<port>, over C<protocol>.  A guest built
before the shipper spoke RELP still sends plain TCP to 514, and it does so until
it is built again.  The guests are rebuilt one at a time, so for a while the
collector gets both.  Both inputs go to the one ruleset, so a message is filed,
copied and stopped the same way, whichever way it came.

The plain listener can go when no guest sends to it any more.  To find out, look
for connections to C<port> on the collector, for example with
C<ss -tn state established '( sport = :514 )'>.  When the list stays empty, take
the plain input out of this recipe, with its port in the firewall profile and in
C<rate_limits>.  Until then, a guest whose shipper an operator set to C<tcp> or
C<udp> also needs it.

C<allowed_senders> limits the plain listener only.  rsyslog has no list of
allowed senders for RELP without TLS, so only the firewall limits who can send
over RELP.

=head2 No sender depends on this

No recipe puts C<logcollector> in its C<required_recipes> to ship logs to it.
The relation goes in one direction, through configuration.  A guest names a
destination, and the destination does not know its senders.

This is necessary, not only tidy.  See
L</It cannot know its senders, so it does not try>.

A consumer on the collector itself is a different relation, and this recipe
serves it.  See L</Forwarding a copy, for something on this guest>.

=head2 Forwarding a copy, for something on this guest

C<forward> adds one C<omfwd> action for each destination to the collector
ruleset, above the C<stop>.  The position is necessary.  C<stop> ends the
processing of the message, so an action below it never runs.

The copy goes out as RFC5424 with octet-counted framing.  RFC5424 keeps the
severity, the facility, the host and the application as fields, and the framing
says where each message ends.  RFC3164, which rsyslog sends by default, keeps
neither, and some parsers reject it.

The template is C<RSYSLOG_SyslogProtocol23Format> with one change: it takes
away one space at the start of the message.  The guests send RFC3164, which is
C<tag: text>.  rsyslog keeps the space after the colon in the message, and
C<RSYSLOG_SyslogProtocol23Format> puts its own space in front of the message.
So with the stock template, the message that the reader stores starts with a
space, and a pattern anchored at the start of it matches nothing.  A message
from an RFC5424 sender has no such space, and goes out unchanged.

A recipe that reads the stream requires this recipe and asks for a copy on a
loopback port.  So it gets the logs of the fleet without a second listener on
the network, and this recipe does not need to know what it does with them.

C<forward_text> is the same, in the text format that rsyslog writes to its own
files: an RFC3339 time stamp, the host, the tag and the message.  It goes over
UDP, one message to a datagram, so that a consumer gets one message from each
read.  It is for a consumer that cannot parse RFC5424.
L<Provisioner::Recipe::ossec> asks for it, because the decoders of OSSEC match
the text format and find nothing in RFC5424.  rsyslog puts the priority in front,
in angle brackets, and the syslog listener of OSSEC removes it.

This recipe opens no firewall port for a destination.  A consumer on this guest
listens on loopback.  A consumer on a different guest is a second collector, and
this feature is not for that.

=head2 It cannot know its senders, so it does not try

A collector is built like any other guest, from its own configuration.  Most of
the guests that ship to it do not exist yet at that time.  So it cannot get a
list of them, and it does not route on one:

    template(name="..." type="string" string="<log_dir>/%HOSTNAME:::secpath-replace%.log")

rsyslog evaluates this one template for each message.  A new guest starts to log
here when it is built, and nothing else has to change.

C<secpath-replace> is necessary.  C<%HOSTNAME%> is the name that the sender put
in the message.  Without C<secpath-replace>, a sender can call itself
C<../../etc/cron.d/anything> and choose where this guest writes.

=head2 Remote logs do not land in this guest's own syslog

The listener has its own ruleset, and the per-host action in it ends with
C<stop>.  So each message from the fleet is written once, to the file for its
sender.  It never gets to the default rules, and the C</var/log/syslog> of this
guest contains only its own messages.  Because the C<stop> is in that ruleset
only, the local logs of this guest are not discarded.

For the same reason, a plain C<logger> on this guest does not write to
C<log_dir>, because local messages do not enter that ruleset.  A message sent to
the port does enter it.  The guest test sends one to test the full path.

=head2 Rotation reopens the files

The logrotate configuration ends with a C<postrotate> that signals rsyslog.  This
makes rsyslog reopen the files that logrotate moved.

logrotate creates the new file before the signal, so rsyslog opens a file that
logrotate made.  So C<create> names C<log_owner> as the owner, C<syslog> by
default, the user that rsyslog runs as.  Group C<log_group> can only read, so a
file that root owns is a file that rsyslog cannot write.  It reports
C<open error: Permission denied> to its own log, and loses each message for
that sender until the file is removed.

A change to C<create> applies only to the next file that logrotate makes.  And
C<notifempty> keeps logrotate from rotating a file that nobody can write, so a
file that root owns stays.  So each build also gives every F<*.log> and
F<*.log.N> under C<log_dir> to C<log_owner> and C<log_group>.  The guest test
checks the owner of each file there, and that rsyslog can append to a file that
was there before it ran.

=head2 It wants a guest of its own

This is not a requirement, but know it.  The collector listens on two ports
for the full fleet, one of them privileged.  Its data grows without limit, in proportion to how much
the other guests log.  Only C<retain> and C<rotate> limit the size, and only
C<allowed_senders> limits who can send.

=cut

=head1 METHODS

=head2 $recipe->is_multi_tenant()

False.  The machine has one listener: one port, one ruleset, and one
F</etc/rsyslog.d/09-logcollector.conf>.  A second domain does not add a second
collector.  It rewrites the collector that the fleet already ships to.

Returns 0.

    my $multi = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

=head2 $recipe->args()

Returns the schema.  C<bin/recipes> shows each field, its default and its
description.

C<log_dir> is outside C<install_dir> on purpose.  On each provision, the C<data>
target runs C<chown> and C<chmod> recursively on C<< install_dir/<domain> >>,
and this directory only grows.

    my %schema = $recipe->args();

=cut

# A host and a port, as host:port.
my $HOST_PORT = qr/\A [^:\s]+ : [[:digit:]]+ \z/;

sub args {
    return (
        type       => 'object',
        properties => {
            port => {
                type        => 'integer',
                default     => 514,
                minimum     => 1,
                maximum     => 65535,
                description => 'Port of the plain listener, over protocol.  Must match the logshipper port at the other end.  Kept for the guests built before logshipper sent RELP; see "Two listeners, until every guest speaks RELP".',
            },
            relp_port => {
                type        => 'integer',
                default     => 2514,
                minimum     => 1,
                maximum     => 65535,
                description => 'Port of the RELP listener.  Must match the logshipper relp_port at the other end.  2514, the port of the examples of rsyslog; RELP has no port of its own from IANA.',
            },
            protocol => {
                type        => 'string',
                default     => 'tcp',
                enum        => [qw{tcp udp both}],
                description => 'Transport of the plain listener on port.  tcp by default, which is what logshipper sent before it sent RELP.',
            },
            log_dir => {
                type        => 'string',
                default     => '/var/log/hosts',
                description => 'Where the per-sender log files are written.  Outside install_dir on purpose: the data target walks install_dir recursively on every provision.',
            },
            log_owner => {
                type        => 'string',
                default     => 'syslog',
                description => 'The account that owns each file under log_dir: the account that rsyslog drops its privileges to, as PrivDropToUser in /etc/rsyslog.conf says.  The directory, the create line of the rotation and the repair of the files already there all use it, so that rsyslog can open every file.',
            },
            log_group => {
                type        => 'string',
                default     => 'adm',
                description => 'The group of each file under log_dir.  It can only read them.  adm, the group of /var/log/syslog on the distribution.',
            },
            retain => {
                type        => 'integer',
                default     => 12,
                minimum     => 1,
                description => 'How many rotations to keep.  Twelve weekly rotations is a quarter.',
            },
            rotate => {
                type        => 'string',
                default     => 'weekly',
                enum        => [qw{daily weekly monthly}],
                description => 'How often to rotate.',
            },
            compress => {
                type        => 'boolean',
                default     => 1,
                description => 'Compress rotated files.  Log text compresses to almost nothing, so this is on.',
            },
            allowed_senders => {
                type        => 'array',
                items       => { type => 'string' },
                default     => [],
                description => 'CIDRs allowed to log to the plain listener, as rsyslog AllowedSender entries.  Empty accepts whatever the firewall let through.  RELP has no such list without TLS, so only the firewall limits the RELP listener.',
            },
            forward => {
                type => 'array',

                # Validated here, not in enrich, so that the error names the
                # bad destination and its field.
                items       => { type => 'string', pattern => "$HOST_PORT" },
                default     => [],
                description => 'host:port destinations each received message is copied to, above the ruleset stop, as RFC5424.  For a consumer on this guest.  A bracketed IPv6 literal is refused rather than supported: the consumers this exists for are on loopback.',
            },
            forward_text => {
                type        => 'array',
                items       => { type => 'string', pattern => "$HOST_PORT" },
                default     => [],
                description => 'host:port destinations each received message is copied to over UDP as a line of text, in the format rsyslog writes to its files, rather than as RFC5424.  For a consumer on this guest that cannot parse RFC5424, such as the OSSEC manager that the ossec recipe configures.',
            },
        },
    );
}

=head2 $recipe->enrich(%opts)

Returns C<%opts> with each repeated C<forward> and C<forward_text> destination
removed.

More than one party can ask for the same destination.  For example, an operator
names it, and a recipe that reads the stream asks for it as a dependent.
C<reconcile> settles only scalar fields, and L<Hash::Merge> joins the two arrays.
Without this method, the ruleset gets two identical C<omfwd> actions and sends
each message to that port twice.

    my %enriched = $recipe->enrich( forward => [ 'localhost:5140', 'localhost:5140' ] );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    foreach my $field (qw{forward forward_text}) {
        $opts{$field} = [ uniq @{ $opts{$field} } ] if ref $opts{$field} eq 'ARRAY';
    }

    return %opts;
}

=head2 $recipe->required_recipes(%opts)

C<ossec>, so that every collector runs an OSSEC manager over what it receives,
with its rules and its mail to the admin.  The two require each other, because
C<ossec> asks this recipe for a copy of the stream.  See
L<Provisioner::Cookbook/Recipes that require each other>.

Returns the pair of C<ossec> and a sub that returns no options.

    my %required = $recipe->required_recipes( domain => 'test.test' );

=cut

sub required_recipes {
    return ( ossec => sub { () } );
}

=head2 $recipe->rate_limits(%opts)

Returns a limit of 256 on the configured port and protocol, not on 514, and on
C<relp_port> over tcp.  So a collector on a different port gets the limit where
it listens.  A busy fleet keeps its connections open and does not open one for
each message, so this limit is generous.  C<port> is 514, C<relp_port> is 2514
and C<protocol> is C<tcp> when C<%opts> does not give them.

    my %limits = $recipe->rate_limits( port => 514, relp_port => 2514, protocol => 'both' );

=cut

sub rate_limits {
    my ( $self, %opts ) = @_;

    # Defaulted here and in args, because required_recipes asks for these
    # limits before validation.
    my $port = $opts{port}      // 514;
    my $relp = $opts{relp_port} // 2514;
    my $prot = $opts{protocol}  // 'tcp';

    my %plain =
        $prot eq 'udp'  ? ( "$port/udp" => 256 )
      : $prot eq 'both' ? ( $port => 256, "$port/udp" => 256 )
      :                   ( $port => 256 );
    return ( %plain, $relp => 256 );
}

=head2 $recipe->template_files()

Returns the rsyslog configuration, the logrotate configuration and the ufw
profile, each mapped to the name of the file that it becomes.  They are the
same whichever recipes are loaded, so it takes no list of recipes.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'logcollector.conf.tt'      => 'logcollector.conf',
        'logcollector.logrotate.tt' => 'logcollector.logrotate',

        # Rendered here, not by ufw, because ufw gets only rate_limits and
        # does not know the port that this recipe configured.
        'logcollector.ufw.conf.tt' => 'logcollector_ufw.conf',
    );
}

=head2 $recipe->tests()

Returns the guest test F<logcollector.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('logcollector.tt') }

1;

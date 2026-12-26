package Provisioner::Recipe::ossec;

#ABSTRACT: Run an OSSEC manager on the collector, over the stream of the fleet's logs.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use Provisioner::Cookbook();

=head1 NAME

Provisioner::Recipe::ossec - intrusion detection over the logs that the collector already receives.

=head1 CONFIGURATION

    logs.example.test:
        logcollector: ~

Nobody needs to name this recipe.  L<Provisioner::Recipe::logcollector>
requires it, so every collector runs the manager.  For dashboards over its
alerts, see L<Provisioner::Recipe::grafanaossec>.

=head1 DESCRIPTION

OSSEC is a host intrusion detection system.  Its manager decodes log lines,
matches them against rules, and raises an alert with a level from 0 to 15 for
each match.  This recipe runs the manager on the collector and gives it every
message of the fleet.  It keeps each alert in F</var/ossec/logs/alerts>, and
mails the alerts of the rules that replace the log watchers.

=head2 The path of a message

=over 4

=item 1. L<Provisioner::Recipe::logcollector> receives the message from a guest,
and copies it to C<127.0.0.1:port> as a line of text, one message to a UDP
datagram.  This recipe asks for that copy through C<forward_text>, because the
decoders of OSSEC find nothing in RFC5424, the format of the other C<forward>.

=item 2. The syslog listener of the manager reads it.  The manager keeps the
name of the guest from the line, so an alert names the guest and not the
collector.

The listener reads UDP, and not TCP.  The TCP reader of C<ossec-remoted>
splits only at the first newline of each read from the socket.  It keeps the
rest, and sends it with the next line as one event.  So when several lines
arrive in one read, the manager decodes only the first, and the others raise
no alert.  The UDP reader takes each datagram as one message.  It reads at
most 1024 bytes of a datagram, with the time stamp, the host and the tag, and
cuts the rest.  A message sent while the manager is down is lost, which a TCP
forward would hold in its queue.

=item 3. The manager writes each alert to its log of alerts, and mails the
alerts that L</The rules that replace the log watchers> mark for mail.

=back

Every hop is on loopback, so nothing goes on the wire.

=head2 The restarts of the manager

The package has an init script, and systemd-sysv-generator makes the unit
from it, with C<KillMode=process>.  So on a stop, systemd kills nothing
itself, and C<ossec-control stop> kills each daemon by its pid file.  A daemon
that is still starting has written no pid file yet.  So a restart soon after
a start leaves the old daemon running beside the new one.  A build restarts
the manager three times in a row, and after such a build C<ossec-remoted> was
found not running, with no reason in F<ossec.log>.

A drop-in sets C<KillMode=control-group>.  Then systemd stops every process
that is left in the unit after C<ossec-control stop>, and waits for them,
before the next start.

=head2 What another recipe can add

This recipe sends its alerts nowhere else.  A recipe that consumes them adds
its own fragment to F<ossec.conf.d>, as L</configd makes ossec.conf> says.  It
can add an output there, such as C<syslog_output>, and turn on the daemon of
the manager that serves it.  L<Provisioner::Recipe::grafanaossec> does that.
Such an output must not go back through rsyslog.  If it did, the collector
would copy each alert to the manager like any other message, and the manager
could raise an alert on its own alert.

=head2 The agents

The stream carries what a guest logs, and not what only the guest can find
out.  L<Provisioner::Recipe::ossecagent> runs the agent of OSSEC on a guest for
that.  The agent sends its events to the manager on port 1514/udp, which this
recipe opens in the firewall.  Each message is encrypted with the key of its
agent.

The manager issues each key as a grant, as C<grants> in
L<Provisioner::Recipe> describes.  C<bin/provision> runs
F</usr/local/sbin/ossec-agent-key> here before the makefile of the guest
starts, and places the key on the guest.  Each build of the guest gets a new
key, and the old agent of that name is removed.  The manager counts the
messages of each agent, and refuses a message whose count is not higher than
the last one.  A rebuilt agent counts from zero again, so the old key would
not work.  C<bin/destroy> runs F</usr/local/sbin/ossec-agent-revoke>, which
removes the agent of the guest.

The keys are in F</var/ossec/etc/client.keys>, which C<remote_prepare> and
C<remote_files> salvage when the collector is built again, and C<restores> puts
back.  Without the salvage, a new collector knows no agent until each guest is
built again.  The agents keep their counts, which are higher than any that the
new manager has seen, so it takes their messages.

The check goes the other way too.  Each agent refuses a message of the manager
whose count is not higher than the last one that it took, and reports the
refusal as a wrong key.  So the salvage also keeps
F</var/ossec/queue/rids/sender_counter>, the count of the manager.  The old
manager sends more messages after the salvage, so the build starts the new one
at the next global count, which is higher than any count that the old one
sent.  The agents then take its messages.  A global count goes up once in
9997 messages.

The salvage is in the data
directory of the domain, as the keys of L<Provisioner::Recipe::letsencrypt>
are.  A key there lets its holder send events to the manager in the name of
that one guest.

remoted exits when F<client.keys> names no agent, and the listener of the
stream stops with it.  So the build adds an agent named
C<manager-placeholder>, which nothing runs, when the file has none.

=head2 What is not on yet

Active response is off.  fail2ban stays, and the manager blocks nothing.

The manager mails only the alerts of the rules that do the jobs of the log
watchers.  See L</The rules that replace the log watchers>.

syscheck is off on the manager.  rootcheck is on there, as in the agents.
See L</The rules that replace the log watchers>.

=head2 The rules that replace the log watchers

L<Provisioner::Recipe::cron> runs four scripts on a guest every five minutes.
They read the system log and mail the admin what they find: segfaults, the OOM
killer, new users, and messages that rsyslog dropped.  F<watchers_rules.xml>
has a rule for each.  The configuration adds it after the rule files of the
package, because each rule is a child of rules in those files.  Each rule mails its alert, as the script mailed its finding, to the
C<admin_email> of the collector, through the mail server on loopback port 25.
No alert sends mail but those of these rules.

A guest does not run the four scripts when C<watches> is true for it.

The fifth, F<root_access>, needs facts that only the guest has: the uid of its
admin, and the addresses that the keys of root accept.  So the agent runs it,
and the rule raises an alert on what it prints.  When C<watches> is true, cron
does not run it either.

The agent also runs rootcheck in place of rkhunter.  The manager runs it
too, on the collector, with the same scans, which are the ones that the
configuration of the package names.  One more rule mails what rootcheck finds,
on a guest or on the collector.  The children of rule 510 in the package take
the scan messages and the findings on Windows, so the rule gets the findings on
Linux.
Rule 510 matches a finding only the first time the manager sees it, so a
finding that stays mails once.

The agent runs syscheck too.  Every upgrade of a package changes files that it
watches, so most of its alerts go only to the dashboard of
L<Provisioner::Recipe::grafanaossec>.  One more rule mails the alerts for the
files that rkhunter recorded and no upgrade changes: the programs in
F</usr/local/bin>, F</usr/local/sbin> and C<script_dir>, which no package
owns, and the account files and the files of sudo.  A package that adds an
account changes the account files, and that is rare enough to mail.  The
manager turns on C<alert_new_files>, so a new program there mails too.

The first scan of an agent finds every file, and each is new to the manager.
So F<ossec-agent-key> starts each new agent in the FIM maintenance of the
package, which takes a change without an alert, and marks it to end when that
scan completes.  The manager then raises alerts from the second scan on.
F<ossec-agent-revoke> removes the marker of an agent that never scanned.

=head2 The lines that are not faults

Rule 1002 of the package raises an alert for any line with a word such as
C<error> or C<failed> in it, from any program.  Some programs of the fleet
write such a word in lines that report no fault.  F<noise_rules.xml> has a rule
for each, a child of 1002 at level 0, so that the line raises nothing.  The
configuration adds it after F<watchers_rules.xml>.

=over 4

=item * The periodic statistics of pdns-recursor, because one counter is
named C<failed-host-entries>.

=item * The start and the stop of C<update-notifier-download>, whose
description says "packages that failed at package install time".

=item * The warnings and the suggestions of L<Provisioner::Recipe::lynis>,
which L<Provisioner::Recipe::grafanalynis> shows on its dashboard.

=item * The line C<failure 1> of C<augenrules>.  C<auditctl> prints the setting of
its failure mode, C<-f>, in that form when it loads the rules of auditd.

=item * The line C<[: Illegal number: yes> of C<apparmor.systemd>.  A function
of the C<apparmor> package of Ubuntu compares the word C<yes>, which the kernel
reports when it supports unconfined user namespaces, as a number.  The test is
then false, which is the right answer for C<yes>, and the profiles load after
it.

=item * The start and the stop of C<grub-initrd-fallback>, whose description
is "GRUB failed boot detection".

=back

Each rule names the program and the form of its line, and not only a word.
A line of the same program in another form is still an alert of 1002, such as
an error of pdns-recursor, or C<update-notifier-download> or
C<grub-initrd-fallback> that failed to start.

=head2 The package comes from Atomicorp

OSSEC is not in the Ubuntu archive.  Atomicorp, who maintain OSSEC, publish
C<ossec-hids-server> in an archive of their own, and
L<Provisioner::Recipe::Ubuntu::ossec> takes the package from there.  The archive
can be a release behind the source.

=head2 configd makes ossec.conf

OSSEC reads one F<ossec.conf> and has no directory of configuration.  So
L<Provisioner::Recipe::configd> adopts it with the C<ossec> language of
L<Configd>: the file of the package becomes F<ossec.conf.d/00-original>, this
recipe writes F<ossec.conf.d/50-ossec>, and configd merges the two each time
the manager starts.

The rule list comes from the package that way.  OSSEC loads its rule files in
the order of the list, and a rule can name rules in the files before it, so the
files cannot load in the order of a directory.  The list of the package keeps
its order in the merge, and nothing here names a rule file.  When an upgrade of
the package leaves its new file as F<ossec.conf.dpkg-dist>, configd takes it as
the new F<00-original> at the next start.

The file of the package also configures what this recipe does not want, and
the fragment clears each of those with an empty element: its listeners, active
response that blocks addresses in the firewall of the collector, the log files
of its example, a whitelist of private addresses and mail to an example
address.  The fragment then adds the listeners that this recipe wants.

The C<ossec> language reads XML with L<XML::LibXML>, which is not in core perl,
so L<Provisioner::Recipe::Ubuntu::ossec> installs it with the manager.

=cut

=head1 METHODS

=head2 $recipe->is_multi_tenant()

False.  There is one manager on the machine, and one collector that feeds it.

Returns Bool, always 0.

    my $shared = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

=head2 watches(domain)

True when an OSSEC manager of this installation reads every log line of the
machine of C<$domain>, as C<manager_of> decides.

=over 4

=item domain - Str - the domain

=back

Returns Bool, 1 or 0.

    my $watched = Provisioner::Recipe::ossec->watches('example.test');

=cut

sub watches {
    my ( $class, $domain ) = @_;
    return defined( $class->manager_of($domain) ) ? 1 : 0;
}

=head2 manager_of(domain)

The collector whose OSSEC manager reads every log line of the machine of
C<$domain>, or undef when there is none.  There is one when the machine runs
L<Provisioner::Recipe::logshipper> with the selector C<*.*>, and its C<host> is
another domain of this installation.  That domain runs
L<Provisioner::Recipe::logcollector>, which requires this recipe, so it runs
the manager.

A selector that is not C<*.*> can leave out a facility that a rule needs, so it
gives none.  So does a C<host> that is an address or a name outside this
installation, because nothing here says what runs there.  The collector itself
ships nowhere, so it has none either.

=over 4

=item domain - Str - the domain

=back

Returns Str or Undef, the domain of the collector, or undef (the empty list in
list context) when there is none.

    my $collector = Provisioner::Recipe::ossec->manager_of('example.test');

=cut

sub manager_of {
    my ( $class, $domain ) = @_;

    my $machine = Provisioner::Cookbook->machine_of($domain);
    my $shipper = Provisioner::Cookbook->domain_config($machine)->{logshipper};
    return unless ref $shipper eq 'HASH' && defined $shipper->{host};

    my %default = Provisioner::Cookbook->defaults('logshipper');
    return if ( $shipper->{selector} // $default{selector} ) ne '*.*';

    my $collector = $shipper->{host};
    return if $collector eq $machine;
    return Provisioner::Cookbook->configures($collector) ? $collector : undef;
}

=head2 $recipe->args()

=over 4

=item * C<port>: the loopback UDP port where the manager reads the copy of the
stream.  It is also the port that the collector sends to.

=back

C<alerts_port> and C<datasource> moved to L<Provisioner::Recipe::grafanaossec>.
The schema here refuses them, so a configuration that still names them here
names the recipe and the field.

Returns the schema, as a list of key and value pairs.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            port => {
                type        => 'integer',
                default     => 10514,
                minimum     => 1024,
                maximum     => 65535,
                description => 'Loopback UDP port the OSSEC manager reads the copy of the collector stream on, and the port logcollector is told to copy to.',
            },
        },
    );
}

=head2 $recipe->required_recipes(%opts)

C<logcollector>, with the copy as text that the manager reads, and
C<configd>, which makes F<ossec.conf>.  logcollector requires this recipe too.
See L<Provisioner::Cookbook/Recipes that require each other>.

Returns the map from the name of each recipe to a code reference that gives its
options, as a list of pairs.

    my %required = $recipe->required_recipes( port => 10514 );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;

    # Defaulted here as well as in args, because this runs before validation.
    my $port = $opts{port} // 10514;

    return (
        logcollector => sub { ( forward_text => ["127.0.0.1:$port"] ) },
        configd      => sub { ( languages    => ['ossec'] ) },
    );
}

=head2 $recipe->listens(%opts)

The listener of the manager on C<port>/udp, on 127.0.0.1, and the listener of
the agents on 1514/udp, on every address.

Returns the two claims, as a list of strings.

    my @claims = $recipe->listens( port => 10514 );

=cut

sub listens {
    my ( $self, %opts ) = @_;

    # Defaulted here as well as in args, as required_recipes does.
    return ( '127.0.0.1:' . ( $opts{port} // 10514 ) . '/udp', '1514/udp' );
}

=head2 $recipe->issue_grant($grant)

The key of the agent of the C<client> of C<$grant>, as
F</etc/ossec-client.keys.b64> on that guest: its line of F<client.keys>, in
base64, because C<bin/provision> takes a secret of one word.  The build of the
agent decodes it into F<client.keys>.  It is outside F</var/ossec>, because the
package gives every file in F</var/ossec/etc> to the group C<ossec> each time
it installs.  The manager on the C<guest> of C<$grant>
makes a new one each time.  See L</The agents>.

=over 4

=item grant - HashRef - the grant, with C<guest> and C<client>

=back

Returns the map from the path on the client to a hash reference with C<issue>,
C<owner> and C<mode>, as a list of one pair.

    my %files = $recipe->issue_grant( { recipe => 'ossec', guest => 'logs.example.test', client => 'example.test' } );

=cut

sub issue_grant {
    my ( $self, $grant ) = @_;
    return (
        '/etc/ossec-client.keys.b64' => {
            issue => { guest => $grant->{guest}, command => "/usr/local/sbin/ossec-agent-key $grant->{client}" },
            owner => 'root:root',
            mode  => '0600',
        },
    );
}

=head2 $recipe->remote_prepare()

Copies of F</var/ossec/etc/client.keys>, the keys of the agents, and of
F</var/ossec/queue/rids/sender_counter>, the count of the messages of the
manager, in F</var/lib/ossec-salvage>, because a salvage fetches a directory
and not a file.  The copies stay on the collector, and only root reads them
there.  In the domain directory, the service user could read them.  See
L</The agents>.

A guest that does not run the manager yet has neither file, so each command
then does nothing, and creates no directory.  A directory that a failed command
left behind makes F<bin/new_config> refuse the salvage.

Returns the two shell commands, as a list of strings.

    my @commands = $recipe->remote_prepare();

=cut

sub remote_prepare {
    return map { "if [ -f $_->[0] ]; then install -d -m 0700 /var/lib/ossec-salvage && install -m 0600 $_->[0] /var/lib/ossec-salvage/$_->[1]; fi" } ( [ '/var/ossec/etc/client.keys', 'client.keys' ], [ '/var/ossec/queue/rids/sender_counter', 'sender_counter' ] );
}

=head2 $recipe->remote_files()

The copy that C<remote_prepare> made.

Returns the map from the directory on the guest to the directory of the copy,
as a list of one pair.

    my %path_map = $recipe->remote_files();

=cut

sub remote_files {
    return ( '/var/lib/ossec-salvage/' => 'ossec-salvage/' );
}

=head2 $recipe->restores(%opts)

The keys of the agents, back where the manager reads them, readable by the
manager and nobody else.  The count of the messages of the manager, back where
remoted writes it, owned by the account that remoted runs as.

Returns the map from each path on the guest to a hash reference with C<from>,
C<owner> and C<mode>, as a list of pairs.

    my %restores = $recipe->restores( install_dir => '/opt', domain => 'logs.example.test' );

=cut

sub restores {
    my ( $self,        %opts )   = @_;
    my ( $install_dir, $domain ) = @opts{qw{install_dir domain}};

    return (
        '/var/ossec/etc/client.keys'           => { from => "$install_dir/$domain/ossec-salvage/client.keys",    owner => 'root:ossec',   mode => '0440' },
        '/var/ossec/queue/rids/sender_counter' => { from => "$install_dir/$domain/ossec-salvage/sender_counter", owner => 'ossecr:ossec', mode => '0644' },
    );
}

=head2 $recipe->revoke_grant($grant)

The removal of the agent of the C<client> of C<$grant> from the manager.

=over 4

=item grant - HashRef - the grant, with C<client>

=back

Returns C<command>, C<doing>, C<done> and C<stays>, as a list of key and value
pairs.

    my %revocation = $recipe->revoke_grant( { recipe => 'ossec', guest => 'logs.example.test', client => 'example.test' } );

=cut

sub revoke_grant {
    my ( $self, $grant ) = @_;
    my $client = $grant->{client};
    return (
        command => "/usr/local/sbin/ossec-agent-revoke $client",
        doing   => "remove the OSSEC agent of $client",
        done    => "Removed the OSSEC agent of $client",
        stays   => "the key of the OSSEC agent of $client stays on it.  Run ossec-agent-revoke $client there",
    );
}

=head2 $recipe->fetch_hosts()

The archive of Atomicorp.

Returns the host name, as a list.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    return (qw{updates.atomicorp.com});
}

=head2 $recipe->cache_classes()

The archive, as an apt repository.

Returns the classes, as a list.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    my ($class) = @_;

    return map { local ($_) = $_; $class->apt_repo_classes($_) } $class->fetch_hosts();
}

=head2 $recipe->template_files()

The configuration of the manager, its rules for the log watchers and for the
lines that are not faults, the scripts
that issue and revoke the keys of the agents, and the firewall profile for the
agents.

Returns the map from each template to the file that it renders, as a list of
pairs.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'ossec.conf.tt'            => 'ossec.conf',
        'ossec.rules.tt'           => 'watchers_rules.xml',
        'ossec.noise-rules.tt'     => 'noise_rules.xml',
        'ossec.agent-key.tt'       => 'ossec-agent-key',
        'ossec.agent-revoke.tt'    => 'ossec-agent-revoke',
        'ossec.ufw.conf.tt'        => 'ossec_ufw.conf',
        'ossec.killmode.dropin.tt' => 'ossec-killmode.dropin.conf',
    );
}

=head2 $recipe->tests()

Returns the template for the test that runs on the guest.

    my @tests = $recipe->tests();

=cut

sub tests { return ('ossec.tt') }

1;

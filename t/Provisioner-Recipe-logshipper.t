#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-logshipper.t - where a guest is told to send its logs, and
what it does when told to send them to itself

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Slurper();
use Test::MockModule();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

# These patterns quotemeta a literal on purpose: a fixture string this test
# wrote itself, full of dots and slashes that would otherwise need escaping one
# at a time.  The policy is about production code, where a \Q...\E round
# anything but an interpolated value is usually an accident.
## no critic (RegularExpressions::PreventUselessMetacharacterEscapes)

my $DOMAIN = 'web.test.test';

sub generated {
    my (%extra) = @_;

    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'logshipper', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
    );

    my %vars = (
        domain      => $DOMAIN,
        install_dir => '/opt/domains',
        script_dir  => '/root/bin',
        host        => 'logs.test.test',

        # What bin/new_config hands over as the ip pool's assignments, which is
        # how a destination named by bare domain is resolved to an address.
        ipmap => { 'logs.test.test' => '192.0.2.9' },
        %extra,
    );

    $recipe->generate_files( $dir, %vars );
    return ( $dir, $recipe, \%vars );
}

sub conf { my ($dir) = @_; return File::Slurper::read_text("$dir/logshipper.conf") }

subtest 'a destination the pool knows is pinned to its address' => sub {
    my ($dir) = generated();

    # An address, not the name.  The logs that would tell you DNS is broken
    # should not need DNS to arrive.
    like( conf($dir), qr/\Qtarget="192.0.2.9"\E/, 'resolved out of the ip pool' );
    like( conf($dir), qr/\Qtype="omrelp"\E/,      'over RELP, which the collector acknowledges' );
    like( conf($dir), qr/\Qport="2514"\E/,        'on the RELP port, not the plain one' );
    like( conf($dir), qr/^\Q*.*\E\s+action/m,     'forwarding everything by default' );

    # The collector files a message under the name the sender put in it, and
    # rsyslog sends its short hostname unless told otherwise -- so a fleet with
    # staging.example.test and staging.example.test would file both into
    # staging.log and have neither whole.  Measured on a guest: off gives
    # "logs", on gives "logs.test.test".
    like( conf($dir), qr/\Qglobal(preserveFQDN="on")\E/, 'and sending its full name, so two guests with one short name do not collide' );
};

subtest 'repeated lines are forwarded one by one' => sub {

    # Ubuntu merges repeats in /etc/rsyslog.conf, before any action sees them,
    # so the collector would get one line and a summary.
    my ($dir) = generated();
    like( conf($dir), qr/^\$RepeatedMsgReduction[ ]off$/m, 'the merging is turned off when there is a target' );

    my ($self) = generated( host => $DOMAIN );
    unlike( conf($self), qr/RepeatedMsgReduction/i, 'and left to Ubuntu for a guest that is its own destination' );
};

subtest 'a destination the pool does not know is used as written' => sub {
    my ($dir) = generated( host => 'syslog.vendor.example' );

    # Not fatal, unlike the mirror: this runs from the makefile, where the guest
    # has resolvers, so an external destination named by DNS is a real thing to
    # want rather than a mistake.
    like( conf($dir), qr/\Qtarget="syslog.vendor.example"\E/, 'passed through' );
};

subtest 'a destination named as a URL fails the build' => sub {
    like(
        exception { generated( host => 'tcp://logs.test.test' ) },
        qr/'tcp:\/\/logs[.]test[.]test'[ ]is[ ]a[ ]URL/,
        'rather than handing rsyslog a target with a scheme in it'
    );
};

subtest 'the three constants that were hardcoded are settings now' => sub {
    my ($dir) = generated( port => 5514, protocol => 'udp', selector => '*.warn;auth,authpriv.*' );

    like( conf($dir), qr/\Qtype="omfwd"\E/,   'a plain transport is sent with omfwd' );
    like( conf($dir), qr/\Qport="5514"\E/,    'to the port' );
    like( conf($dir), qr/\Qprotocol="udp"\E/, 'the protocol' );
    unlike( conf($dir), qr/omrelp/, 'and RELP is not loaded for it' );
    like( conf($dir), qr/^\Q*.warn;auth,authpriv.*\E\s+action/m, 'and which facilities are sent at all' );
};

subtest 'the queue outlives a restart and a long outage' => sub {
    my ( $dir, $recipe, $vars ) = generated();
    my $conf = conf($dir);

    # A memory queue is lost when rsyslog stops, and a finite retry count drops
    # the queue when it runs out.  The disk bound is what makes forever safe.
    like( $conf, qr/\Qqueue.filename="logshipper"\E/,                  'the queue spills to files of its own' );
    like( $conf, qr/\Qqueue.spoolDirectory="\/var\/spool\/rsyslog"\E/, 'in the spool of rsyslog' );
    like( $conf, qr/\Qqueue.saveOnShutdown="on"\E/,                    'and the memory part is written there on a stop' );
    like( $conf, qr/\Qqueue.maxDiskSpace="512m"\E/,                    'bounded on disk by default' );
    like( $conf, qr/\Qaction.resumeRetryCount="-1"\E/,                 'so it retries forever rather than discarding the queue' );

    like( conf( ( generated( queue_disk_space => '2g' ) )[0] ), qr/\Qqueue.maxDiskSpace="2g"\E/, 'the bound is a setting' );
    like( exception { generated( queue_disk_space => '2gb' ) }, qr/queue_disk_space/, 'which refuses a size that rsyslog does not read' );
    like( exception { generated( queue_disk_space => '0m' ) },  qr/queue_disk_space/, 'or no disk at all' );

    # Ubuntu runs rsyslog as syslog.  A queue file it cannot create leaves the
    # queue in memory.
    like( $recipe->render_global(%$vars), qr{install[ ]-d[ ]-o[ ]syslog[ ]-g[ ]adm[ ]-m[ ]0700[ ]/var/spool/rsyslog}, 'and the fragment makes the spool writable by rsyslog' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)
};

subtest 'the firewall is opened outwards, which is the half a sender needs' => sub {
    my ( $dir, $recipe, $vars ) = generated( port => 5514, protocol => 'tcp' );

    # These guests default to deny (outgoing), and setup-ufw-rules issues an
    # allow out for every profile in /etc/ufw/applications.d.  Without one
    # naming the destination port rsyslog cannot open the connection at all --
    # and a sender that cannot connect looks exactly like a sender with nothing
    # to say.
    my $profile = File::Slurper::read_text("$dir/logshipper_ufw.conf");
    like( $profile, qr/^\[logshipper\]$/m, 'a profile, not named syslog, which ufw would skip' );
    like( $profile, qr{^ports=5514/tcp$}m, 'naming the port it sends to' );

    like( $recipe->render_global(%$vars), qr{/etc/ufw/applications\.d/logshipper}, 'and the fragment installs it' );

    # RELP is tcp on the wire, to its own port.
    my ($relp) = generated( port => 5514, relp_port => 2600 );
    like( File::Slurper::read_text("$relp/logshipper_ufw.conf"), qr{^ports=2600/tcp$}m, 'over RELP, the RELP port over tcp' );
};

subtest 'a guest that would ship to itself ships nowhere' => sub {

    # The natural way to turn this on for a fleet is one _base block, which
    # necessarily covers the collector as well -- and a collector forwarding to
    # its own listener is a loop.
    my ( $dir, $recipe, $vars ) = generated( host => $DOMAIN );

    is( conf($dir), q{}, 'nothing is configured' );

    my $fragment = $recipe->render_global(%$vars);
    unlike( $fragment, qr{/etc/rsyslog[.]d}, 'and the fragment installs nothing' );
    like( $fragment, qr/keeps[ ]its[ ]logs/, 'saying why rather than silently doing nothing' );
};

subtest 'the legal banner' => sub {
    my ( $dir, $recipe, $vars ) = generated();
    my $issue = File::Slurper::read_text("$dir/logshipper_issue");
    like( $issue, qr/authorized/,               'the default says that the system is for authorized use' );
    like( $issue, qr/logged[ ]and[ ]monitored/, 'and that activity on it is logged and monitored' );

    my $fragment = $recipe->render_global(%$vars);
    like( $fragment, qr{^install[ ].*[ ]logshipper_issue[ ]/etc/issue$}m,       'the fragment installs it as /etc/issue' );
    like( $fragment, qr{^install[ ].*[ ]logshipper_issue[ ]/etc/issue[.]net$}m, 'and as /etc/issue.net' );

    my $sshd = File::Slurper::read_text("$dir/logshipper_sshd.conf");
    like( $sshd,     qr{^Banner[ ]/etc/issue[.]net$}m,                            'sshd shows the banner of /etc/issue.net' );
    like( $fragment, qr{[ ]logshipper_sshd[.]conf[ ]/etc/ssh/sshd_config[.]d/},   'from a drop-in of its own' );
    like( $fragment, qr{^/root/bin/check_sshd_config$}m,                          'that sshd -t checks before the build goes on' );
    like( $fragment, qr{^/root/bin/queue_postrun_task[ ]/root/bin/reload_sshd$}m, 'and every sshd reloads after the build' );

    my ($custom) = generated( banner => q{Keep out, & "mean" it.} );
    is( File::Slurper::read_text("$custom/logshipper_issue"), qq{Keep out, & "mean" it.\n}, 'a domain sets its own text, as written' );

    my ( undef, $collector, $self_vars ) = generated( host => $DOMAIN );
    like( $collector->render_global(%$self_vars), qr{/etc/issue$}m, 'and a guest that is its own destination gets the banner too' );

    like( exception { generated( banner => 'Welcome to \n' ) }, qr/banner/, 'a backslash, which the getty reads as an escape, is refused' );
};

subtest 'naming the recipe without a destination fails the build' => sub {
    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'logshipper', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
    );

    # There is no "off": a guest that does not run this recipe already ships
    # nowhere.  So an unset host is a mistake, not a way of spelling disabled,
    # and it is worth stopping the build over rather than forwarding nothing.
    like(
        exception { $recipe->validate( domain => $DOMAIN ) },
        qr/host:[ ]Missing[ ]property/,
        'host is required, and the build stops naming the field that is absent'
    );
};

subtest 'machine_wide' => sub {
    my ( undef, $recipe ) = generated();

    is_deeply(
        { $recipe->machine_wide( host => 'logs.test.test' ) },
        { host => 'logs.test.test', port => 514, relp_port => 2514, protocol => 'relp', selector => '*.*', retry => -1, queue_size => 10000, queue_disk_space => '512m', banner => { Provisioner::Cookbook->defaults('logshipper') }->{banner} },
        'every setting goes into the one forwarder of the machine, with the defaults of the schema for what is left out'
    );
    is( { $recipe->machine_wide( host => 'logs.test.test', selector => 'auth.*' ) }->{selector}, 'auth.*', 'and what the configuration names' );
};

subtest 'required_recipes' => sub {
    my ( undef, $recipe ) = generated();

    my $ossec = Test::MockModule->new('Provisioner::Recipe::ossec');
    my %asked;
    my $watches;
    $ossec->redefine( watches => sub { my ( undef, $domain ) = @_; $asked{$domain}++; return $watches } );

    $watches = 0;
    my %required = $recipe->required_recipes( domain => $DOMAIN, host => 'logs.test.test' );
    is_deeply( [ sort keys %required ],    [],               'a sender that no OSSEC manager watches needs no other recipe, and no firewall hole' );
    is_deeply( [ $recipe->rate_limits() ], [],               'because it listens on nothing' );
    is_deeply( \%asked,                    { $DOMAIN => 1 }, 'and the recipe asked about this domain' );

    $watches  = 1;
    %required = $recipe->required_recipes( domain => $DOMAIN, host => 'logs.test.test' );
    is_deeply( [ sort keys %required ],       ['ossecagent'],                  'a sender that an OSSEC manager watches gets the agent' );
    is_deeply( { $required{ossecagent}->() }, { manager => 'logs.test.test' }, 'which sends to the manager on the host of the logs' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

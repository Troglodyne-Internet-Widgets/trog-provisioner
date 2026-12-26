#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-logcollector.t - the sink: how it routes without knowing its
senders, and what it deliberately does not do

=cut

use Test::More;
use Test::NoWarnings;
use File::Temp qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use File::Copy();
use IPC::Run3();
use IO::Socket::IP;
use IO::Select;
use Time::HiRes();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

my $DOMAIN = 'logs.test.test';

sub generated {
    my (%extra) = @_;

    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'logcollector', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
    );

    my %vars = (
        domain      => $DOMAIN,
        install_dir => '/opt/domains',
        script_dir  => '/root/bin',
        %extra,
    );

    $recipe->generate_files( $dir, %vars );
    return ( $dir, $recipe, \%vars );
}

sub slurp { my ( $dir, $file ) = @_; return File::Slurper::read_text("$dir/$file") }

subtest 'it routes on the sender, because it cannot know its senders' => sub {
    my ($dir) = generated();
    my $conf = slurp( $dir, 'logcollector.conf' );

    # A collector is built before most of the guests that will ship to it exist,
    # so there is no list to hand it.  One template, evaluated per message, is
    # what lets a new guest start logging here the moment it is built without
    # anything being added anywhere.
    like( $conf, qr/dynaFile="logcollector-perhost"/,                           'one dynamic file rather than a rule per domain' );
    like( $conf, qr{string="/var/log/hosts/%HOSTNAME:::secpath-replace%\.log"}, 'named for whoever sent it' );

    # Not decoration.  HOSTNAME is whatever the sender put in the message, so
    # without this a sender could call itself ../../etc/cron.d/anything and
    # choose where this guest writes.
    like( $conf, qr/secpath-replace/, 'and a sender cannot choose the path' );
};

subtest 'the fleet logs do not also land in this guest own syslog' => sub {
    my ($dir) = generated();
    my $conf = slurp( $dir, 'logcollector.conf' );

    # The stop has to be inside the listener's own ruleset.  An unscoped one
    # would swallow this guest's local logging as well, and a collector that
    # keeps everybody's logs but not its own is a bad trade.
    like( $conf, qr/input\(type="imtcp"[ ]port="514"[ ]ruleset="logcollector"\)/, 'the input has a ruleset of its own' );
    like( $conf, qr/ruleset\(name="logcollector"\)[ ]\{.*\bstop\b.*\}/,           'which ends in stop' );
};

subtest 'it listens for RELP beside the plain listener' => sub {

    # The guests built before logshipper sent RELP still send plain TCP, until
    # they are built again.  Both inputs must reach the one ruleset, or one kind
    # of guest is filed and copied and the other is not.
    my ($dir) = generated( relp_port => 2600 );
    my $conf = slurp( $dir, 'logcollector.conf' );
    like( $conf, qr/module\(load="imrelp"\)/, 'RELP is loaded' );
    my $into = qr/[ ]ruleset="logcollector"\)/;
    like( $conf, qr/input\(type="imrelp"[ ]port="2600"$into/, 'on its port, into the ruleset of the collector' );
    like( $conf, qr/input\(type="imtcp"[ ]port="514"$into/,   'and the plain listener is still there' );
};

subtest 'which transports it opens follows what it was asked for' => sub {
    my ($tcp) = generated();
    like( slurp( $tcp, 'logcollector.conf' ), qr/module\(load="imtcp"\)/, 'tcp by default' );
    unlike( slurp( $tcp, 'logcollector.conf' ), qr/imudp/, 'and only tcp' );

    my ($udp) = generated( protocol => 'udp' );
    like( slurp( $udp, 'logcollector.conf' ), qr/module\(load="imudp"\)/, 'udp when asked' );
    unlike( slurp( $udp, 'logcollector.conf' ), qr/imtcp/, 'and only udp' );

    my ($both) = generated( protocol => 'both' );
    like( slurp( $both, 'logcollector.conf' ), qr/imtcp/, 'both means tcp' );
    like( slurp( $both, 'logcollector.conf' ), qr/imudp/, 'and udp' );
};

subtest 'rotation reopens the files it rotated' => sub {
    my ($dir) = generated( retain => 52, rotate => 'daily' );
    my $conf = slurp( $dir, 'logcollector.logrotate' );

    like( $conf, qr/^\s+rotate[ ]52$/m, 'keeping what it was told to keep' );
    like( $conf, qr/^\s+daily$/m,       'on the schedule it was given' );

    # The configuration this replaced had an empty postrotate/endscript pair, so
    # nothing ever told rsyslog to reopen what had been rotated out from under
    # it and it kept writing to the renamed file forever.
    like( $conf, qr{postrotate\s+/usr/lib/rsyslog/rsyslog-rotate\s+endscript}, 'and signalling rsyslog afterwards' );
};

subtest 'the firewall hole is asked for on the port it actually listens on' => sub {
    my ( undef, $recipe ) = generated();

    my %default = $recipe->rate_limits();
    is_deeply( [ sort keys %default ], [ '2514', '514' ], 'the syslog port and the RELP port by default' );

    # On the configured port, not on 514.  A collector that was moved would
    # otherwise have the limit applied where nothing is listening and none at
    # all where it is.
    my %moved = $recipe->rate_limits( port => 5514, relp_port => 2600 );
    is_deeply( [ sort keys %moved ], [ '2600', '5514' ], 'and on the ports it was moved to' );

    my %both = $recipe->rate_limits( port => 514, protocol => 'both' );
    is_deeply( [ sort keys %both ], [qw{2514 514 514/udp}], 'both transports get a limit, or the unlimited one is the one that gets used' );

    # The base class adds ufw, and Provisioner::Cookbook calls it beside the
    # method of the recipe.  See Provisioner::Recipe/required_recipes.
    my %required = Provisioner::Recipe::required_recipes($recipe);
    ok( exists $required{ufw}, 'which is what pulls ufw in, rather than naming it' );
};

subtest 'required_recipes' => sub {
    my ( undef, $recipe ) = generated();

    my %required = $recipe->required_recipes();
    is_deeply( [ sort keys %required ],  ['ossec'], 'every collector runs the OSSEC manager over what it receives' );
    is_deeply( { $required{ossec}->() }, {},        'with its own settings' );
};

subtest 'the directory is writable by the user rsyslog becomes' => sub {
    my ( $dir, $recipe, $vars ) = generated();
    my $fragment = $recipe->render_global(%$vars);

    # Ubuntu ships PrivDropToUser syslog, so rsyslog is not root by the time it
    # opens anything.  A root-owned directory here means it cannot create a
    # single file and says so once, to its own log, as "open error: Permission
    # denied" -- while everything else about the collector looks healthy.
    like( $fragment, qr{install[ ]-d[ ]-o[ ]syslog[ ]-g[ ]adm[ ]-m[ ]0750[ ]'/var/log/hosts'}, 'created as syslog rather than as root' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)

    # A collector built before the rotation created its files as syslog keeps
    # per-host files that root owns, and notifempty means they never rotate
    # away.  So the fragment gives the files the owner of the directory too.
    like( $fragment, qr{find[ ]'/var/log/hosts'[ ].*-exec[ ]chown[ ]'syslog:adm'}, 'and the files already there are given to syslog' );

    # One owner, read from one place.  The rotation creates the next file as
    # the same account that the fragment gives the files that are there.
    my $conf = slurp( $dir, 'logcollector.logrotate' );
    like( $conf, qr/^\s+create[ ]0640[ ]syslog[ ]adm$/m, 'and the rotation creates the next one as syslog' );
};

subtest 'the profile is one ufw will not silently skip' => sub {
    my ($dir) = generated( port => 5514 );
    my $profile = slurp( $dir, 'logcollector_ufw.conf' );

    # ufw refuses a profile whose section name is also a service name in
    # /etc/services -- syslog is 514/udp there -- and says so only as a warning
    # on stderr, so the profile never makes a rule and nothing fails.
    like( $profile, qr/^\[logcollector\]$/m,          'not named syslog' );
    like( $profile, qr{^ports=5514/tcp[|]2514/tcp$}m, 'on the port this guest configured, and the RELP port' );
};

subtest 'it salvages nothing, and nothing acquires it by shipping to it' => sub {
    my ( undef, $recipe ) = generated();

    # A collector holds the whole fleet's log history.  Salvage lands in the
    # domain's data directory and from there into data.tar.gz and every backup
    # taken of it, which is the wrong place for it by orders of magnitude.
    is_deeply( [ $recipe->remote_files( '/opt/domains', $DOMAIN ) ], [], 'the logs are not pulled off the guest' );
    is_deeply( [ $recipe->restores() ],                              [], 'nor put back onto a rebuilt one' );
    is_deeply( [ $recipe->datadirs() ],                              [], 'and it owns nothing under install_dir, which the data target walks recursively' );

    # Nothing acquires a collector by shipping to one.  That relationship runs
    # one way and through configuration -- a guest names a destination, and the
    # destination never learns who its senders are -- and requiring it would
    # stand a listener for the whole fleet up on whatever guest merely wanted
    # its own logs kept somewhere.
    #
    # Reading the stream is the other direction, and a recipe that does it is
    # allowed to say so: it requires the collector, and asks it for a copy
    # through forward or forward_text, rather than leaving that to be wired up
    # by hand at the far end.  So the exemption is what the recipe asks for,
    # and a recipe that stops consuming the stream loses it.
    my $consumers = 0;
    foreach my $name ( Provisioner::Cookbook->names() ) {
        my $class  = Provisioner::Cookbook->load($name);
        my %theirs = eval { $class->required_recipes() };
        next unless exists $theirs{logcollector};

        my %asks = $theirs{logcollector}->();
        ok( @{ $asks{forward} // [] } || @{ $asks{forward_text} // [] }, "$name requires the collector only to read a copy of the stream" ) or diag explain \%asks;
        $consumers++;
    }
    ok( $consumers, 'and some recipe does, so the loop above tested something' );
};

subtest 'a forwarded copy is written where the ruleset will still reach it' => sub {
    my ($dir) = generated( forward => [qw{127.0.0.1:6514 10.0.0.9:514}] );
    my $conf = slurp( $dir, 'logcollector.conf' );

    my ($ruleset) = $conf =~ m/ruleset\(name="logcollector"\)\s*\{(.*?)\n\}/s;
    ok( $ruleset, 'the collector ruleset is there' ) or return;

    # Above the stop, which ends processing for the message.  Written below it
    # the action is never run, and nothing about the file looks wrong.
    my $stop = index( $ruleset, 'stop' );
    foreach my $host (qw{127.0.0.1 10.0.0.9}) {
        my $at = index( $ruleset, qq{target="$host"} );
        cmp_ok( $at, '>=', 0,     "the copy to $host is an action in the ruleset" );
        cmp_ok( $at, '<',  $stop, "and is above the stop that would otherwise drop it" );
    }

    # RFC5424 with octet-counted framing, which keeps the fields of each
    # message.  The rsyslog default is RFC3164, which keeps none of them.
    like( $ruleset, qr/template="logcollector-rfc5424"/,       'forwarded as RFC5424' );
    like( $conf,    qr/template\(name="logcollector-rfc5424"/, 'with a template that the file defines' );
    like( $ruleset, qr/TCP_Framing="octet-counted"/,           'and framed the way the reader expects' );
};

# The rendered configuration, run by rsyslogd itself.  A message sent as
# "tag: text" must reach the reader of the RFC5424 copy as "text", with no
# space in front, and the copy as text must stay what OSSEC decodes.
subtest 'a message forwarded as RFC5424 starts at its first character' => sub {
    plan skip_all => 'RELEASE_TESTING only' unless $ENV{RELEASE_TESTING};

    # Not the installed binary.  Its AppArmor profile lets it read only the
    # configuration under /etc, so it cannot open the one rendered here.  A copy
    # at another path runs without the profile.
    my $run = tempdir( CLEANUP => 1 );
    File::Copy::copy( '/usr/sbin/rsyslogd', "$run/rsyslogd" ) or plan skip_all => "no rsyslogd here: $!";
    chmod( 0700, "$run/rsyslogd" )                            or die "chmod: $!";

    my $rfc5424 = IO::Socket::IP->new( LocalHost => '127.0.0.1', LocalPort => 0, Listen => 1 )     or die "listen: $!";
    my $text    = IO::Socket::IP->new( LocalHost => '127.0.0.1', LocalPort => 0, Proto  => 'udp' ) or die "bind: $!";
    my $free    = IO::Socket::IP->new( LocalHost => '127.0.0.1', LocalPort => 0, Listen => 1 )     or die "listen: $!";
    my $port    = $free->sockport;
    close($free) or die "close: $!";

    # rsyslog-relp may be absent where this runs.  The guest test covers RELP.
    plan skip_all => 'imrelp is not installed here' unless glob('/usr/lib/*/rsyslog/imrelp.so');

    my $relp      = IO::Socket::IP->new( LocalHost => '127.0.0.1', LocalPort => 0, Listen => 1 ) or die "listen: $!";
    my $relp_port = $relp->sockport;
    close($relp) or die "close: $!";

    my ( $dir, undef ) = generated(
        port         => $port,
        relp_port    => $relp_port,
        log_dir      => tempdir( CLEANUP => 1 ),
        forward      => [ '127.0.0.1:' . $rfc5424->sockport ],
        forward_text => [ '127.0.0.1:' . $text->sockport ],
    );

    File::Slurper::Temp::write_text( "$run/rsyslog.conf", qq{global(workDirectory="$run")\n} . slurp( $dir, 'logcollector.conf' ) );

    # Without -n it detaches, and its parent exits once the daemon is up.
    my $out = q{};
    IPC::Run3::run3( [ "$run/rsyslogd", '-f', "$run/rsyslog.conf", '-i', "$run/pid" ], \undef, \$out, \$out );
    my ($pid) = ( eval { File::Slurper::read_text("$run/pid") } // q{} ) =~ m/\A([1-9][[:digit:]]*)\s*\z/;
    ok( $pid, 'rsyslogd starts on the rendered configuration' ) or return diag $out;

    my ( $sender, $tries ) = ( undef, 50 );
    while ( !$sender && $tries-- > 0 ) {
        $sender = IO::Socket::IP->new( PeerHost => '127.0.0.1', PeerPort => $port ) or Time::HiRes::sleep(0.1);
    }
    my $text_msg = 'hardening_index=1 warnings=0';
    my ( $framed, $as_text ) = ( q{}, q{} );
    if ( ok( $sender, 'and listens on the port of the collector' ) ) {
        print {$sender} "<13>Nov 24 10:00:00 guest1.test.test lynis: $text_msg\n";
        close($sender) or diag "close: $!";
        $framed  = receive($rfc5424);
        $as_text = receive_datagram($text);
    }
    kill( 'TERM', $pid );

    my ( $length, $frame ) = $framed =~ m/\A([[:digit:]]+)[ ](.*)\z/s;
    ok( defined $length, 'the RFC5424 copy is octet-counted' ) or return diag $framed;
    is( length $frame, $length, 'and its count is the length of the frame' );

    # PRI VERSION TIMESTAMP HOSTNAME, then APP-NAME, three nil fields
    # (PROCID MSGID SD), and the message.
    my $head = qr/<13>1[ ]\S+[ ]guest1[.]test[.]test[ ]/;
    my $nils = qr/-[ ]-[ ]-[ ]/;
    my ( $app, $msg ) = $frame =~ m/\A$head(\S+)[ ]$nils(.*?)\n?\z/s;
    is( $app, 'lynis',   'the tag is the APP-NAME' ) or diag $frame;
    is( $msg, $text_msg, 'and the message starts at its first character, with no space in front' );

    my ($after_tag) = $as_text =~ m/[ ]lynis:(.*)\z/s;
    is( $after_tag, " $text_msg", 'the copy as text keeps one space after the tag, in a datagram of its own' ) or diag $as_text;
};

# The first datagram that the socket receives in five seconds.
sub receive_datagram {
    my ($socket) = @_;
    return q{} unless IO::Select->new($socket)->can_read(5);
    $socket->recv( my $got, 65536 ) // return q{};
    return $got;
}

# What one connection to the listener receives before it closes, or in five
# seconds.
sub receive {
    my ($listener) = @_;
    return q{} unless IO::Select->new($listener)->can_read(5);
    my $conn = $listener->accept or return q{};
    my $sel  = IO::Select->new($conn);
    my $got  = q{};
    while ( $sel->can_read(1) ) {
        last unless sysread( $conn, my $buf, 65536 );
        $got .= $buf;
        last if $got =~ m/\n\z/;
    }
    return $got;
}

subtest 'the same destination asked for twice is forwarded to once' => sub {
    my ( undef, $recipe ) = generated();

    # Two dependents naming one destination are concatenated rather than
    # reconciled, arrays being left to Hash::Merge -- so without enrich the
    # ruleset gets the identical omfwd twice and doubles every message.
    my %opts = $recipe->enrich( forward => [qw{127.0.0.1:6514 10.0.0.9:514 127.0.0.1:6514}], forward_text => [qw{127.0.0.1:10514 127.0.0.1:10514}] );
    is_deeply( $opts{forward},      [qw{127.0.0.1:6514 10.0.0.9:514}], 'the repeat is dropped and the order kept' );
    is_deeply( $opts{forward_text}, [qw{127.0.0.1:10514}],             'and the same for a copy as text' );
};

subtest 'a copy as text is the format of the files, above the stop' => sub {
    my ($dir) = generated( forward => [qw{127.0.0.1:6514}], forward_text => [qw{127.0.0.1:10514}] );
    my $conf = slurp( $dir, 'logcollector.conf' );

    my ($ruleset) = $conf =~ m/ruleset\(name="logcollector"\)\s*\{(.*?)\n\}/s;
    ok( $ruleset, 'the collector ruleset is there' ) or return;

    my $omfwd  = qr/action\(type="omfwd"\s+/;
    my $dest   = qr/target="127[.]0[.]0[.]1"\s+port="10514"/;
    my ($text) = $ruleset =~ m/($omfwd$dest.*?\))/s;
    ok( $text, 'the copy as text is an action in the ruleset' ) or return diag $ruleset;
    cmp_ok( index( $ruleset, $text ), '<', index( $ruleset, 'stop' ), 'above the stop' );
    like( $text, qr/template="RSYSLOG_ForwardFormat"/, 'in the format of the files, which OSSEC decodes' );
    like( $text, qr/protocol="udp"/,                   q{over UDP, so that each message comes to the consumer in a read of its own} );
};

Test::NoWarnings::had_no_warnings();

done_testing;

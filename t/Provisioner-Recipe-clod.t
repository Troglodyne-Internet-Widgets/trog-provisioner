#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-clod.t - what the clod recipe hands its dependencies, and the configuration it writes

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use File::Which();
use File::Find();
use File::Path();
use Test::MockModule qw{strict};
use IPC::Run3();
use Cpanel::JSON::XS();
use MIME::Base64();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

my %GLOBALS = ( domain => 'bot.test.test', install_dir => '/bogus', script_dir => '/bogus/bin', admin_user => 'bogus' );
my %BASE    = (
    bot                => 'test-bot',
    github_token       => 'ghp_x',
    claude_oauth_token => 'sk-x',
    spokes             => [ 'test-org/one', 'test-org/two' ],
    dashboard_password => 'not-the-password',
);

sub recipe {
    my ($dir) = @_;
    return Provisioner::Cookbook->load( 'clod', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir // '/nonexistent',
        distro        => 'ubuntu',
    );
}

subtest 'the perl recipe installs the checkout, and the modules of the spokes after it' => sub {
    my %required = recipe()->required_recipes();
    my %perl     = $required{perl}->(%GLOBALS);
    is_deeply( $perl{cpan_deps}, [ { dzil => '/bogus/bot.test.test/App-Clod' }, { install => [qw{App::cpanoutdated Perl::Critic Perl::Tidy Devel::NYTProf}] } ], 'with no spoke_modules, the checkout, cpan-outdated, which clod deps needs, and the programs that a run may use' );

    my %more = $required{perl}->( %GLOBALS, spoke_modules => ['Test2::V0'] );
    is_deeply( $more{cpan_deps}[2], { install => ['Test2::V0'] }, 'and the modules of the spokes, when there are some' );

    my %proxy = $required{nginxproxy}->(%GLOBALS);
    is( $proxy{proxy_uri}, 'run/clod.sock', 'nginxproxy serves the socket of the daemon' );

    is_deeply( { $required{loccount}->(%GLOBALS) }, {}, 'and loccount is installed, for the Code tab of the health page, as its defaults have it' );
};

# App::Clod evaluates the configuration as perl, so this evaluates it too.
subtest 'clod.conf is perl that App::Clod reads' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %BASE, authorized_users => ['someone'], owners => ['test-org'], poll_interval => 120 ) );
    my $conf = do "$dir/clod.conf";
    my $why  = $@ || File::Slurper::read_text("$dir/clod.conf");
    ok( ref $conf eq 'HASH', 'it evaluates to a hash' ) or diag $why;
    is_deeply( $conf->{spokes},                                         $BASE{spokes},                      'with every spoke' );
    is_deeply( [ @{$conf}{qw{authorized_users owners poll_interval}} ], [ ['someone'], ['test-org'], 120 ], 'and who it obeys, what is ours, and the interval' );

    # The hash is what printf %s not-the-password | sha256sum prints.
    is_deeply( $conf->{auth}, { user => 'admin', password_sha256 => '77210af2f1758a49f5d167d60dd8404361f27d652d269625cc88309f2f0080b1' }, 'and basic authentication for the page, with the SHA-256 of the password' );
    is( $conf->{minion},   'sqlite:/bogus/bot.test.test/clod-state/minion.db', 'and the database where the salvage puts it back' );
    is( $conf->{evidence}, '/bogus/bot.test.test/clod-state/evidence',         'and the evidence of failed jobs beside it' );
    unlike( File::Slurper::read_text("$dir/clod.conf"), qr/ghp_x|sk-x|not-the-password/, 'and no token, which goes in clod.env, and not the password itself' );
};

# App::Clod hashes the bytes that basic authentication sends, which a browser
# sends as UTF-8.  The hash is what printf %s on that password gives sha256sum.
subtest 'a password that is not ASCII is hashed as its UTF-8 bytes' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %BASE, dashboard_password => "p\N{LATIN SMALL LETTER A WITH DIAERESIS}ssw\N{LATIN SMALL LETTER O WITH DIAERESIS}rd" ) );
    my $conf = do "$dir/clod.conf";
    is( $conf->{auth}{password_sha256}, '46970bef70aced8123f0d5d094717e2a5cd412041e03b26376049fe65b2834a4', 'the hash is that of the UTF-8 bytes' ) or diag $@;
};

subtest 'the GitHub login reaches clod.conf, and only there' => sub {
    my %login = (
        session_secret  => qq{se"cr'et \$x \@y\\},
        github_oauth    => { client_id => 'Iv1.test', client_secret => 'oauth-s3cret' },
        session_max_age => 600,
    );
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %BASE, %login ) );
    my $conf = do "$dir/clod.conf";
    ok( ref $conf eq 'HASH', 'clod.conf still evaluates to a hash' ) or diag( $@, File::Slurper::read_text("$dir/clod.conf") );
    is_deeply( $conf->{secrets},      [ $login{session_secret} ], 'the session secret is the only entry of secrets, character for character' );
    is_deeply( $conf->{github_oauth}, $login{github_oauth},       'and the OAuth App is there' );
    is( $conf->{session_max_age}, 600,     'and so is the age of a session' );
    is( $conf->{auth}{user},      'admin', 'and basic authentication stays as the fallback' );

    my @leaks;
    foreach my $file ( glob "$dir/*" ) {
        next if $file eq "$dir/clod.conf";
        my $text = File::Slurper::read_binary($file);
        push @leaks, $file if index( $text, 'oauth-s3cret' ) >= 0 || index( $text, $login{session_secret} ) >= 0;
    }
    is_deeply( \@leaks, [], 'no other file holds either secret' );

    my $plain = tempdir( CLEANUP => 1 );
    my $none  = recipe($plain);
    $none->generate_files( $plain, $none->validated( $none->takes(%GLOBALS), %BASE ) );
    my $bare = do "$plain/clod.conf";
    is_deeply( [ map { exists $bare->{$_} ? 1 : 0 } qw{secrets github_oauth session_max_age} ], [ 0, 0, 0 ], 'without them, clod.conf has none of the keys' ) or diag $@;

    my %refused = (
        'github_oauth without session_secret' => { github_oauth => $login{github_oauth} },
        'a client id with no client secret'   => { %login, github_oauth => { client_id     => 'x' } },
        'a client secret with no client id'   => { %login, github_oauth => { client_secret => 'x' } },
        'an empty session secret'             => { session_secret          => q{} },
        'a session shorter than a minute'     => { %login, session_max_age => 59 },
    );
    foreach my $why ( sort keys %refused ) {
        my $fresh = recipe();
        ok( exception { $fresh->validated( $fresh->takes(%GLOBALS), %BASE, %{ $refused{$why} } ) }, "the recipe refuses $why" );
    }
    my $only = recipe();
    is( exception { $only->validated( $only->takes(%GLOBALS), %BASE, session_secret => 'x' ) }, undef, 'and takes a session secret with no OAuth App' );
};

# The prompt is free text, so it holds whatever could end a perl string or
# interpolate into one.  The HTML is there because Xslate escapes for HTML.
subtest 'the spoke runs get their own tools, prompt and tool spokes' => sub {
    my $dir    = tempdir( CLEANUP => 1 );
    my $r      = recipe($dir);
    my $smiley = chr 0x263a;
    my $prompt = qq{Say "hi" and 'bye'.\nCost: \$5 \@list %h \\' C:\\path\\\n<b>&amp;</b> $smiley\n};
    my @tools  = ( 'Bash(bin/provision:*)', 'Bash(make test >/dev/null & $HOME @x)' );
    $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %BASE, extra_tools => \@tools, spoke_prompt => $prompt, tool_spokes => ['test-org/tool'] ) );
    my $conf = do "$dir/clod.conf";
    ok( ref $conf eq 'HASH', 'clod.conf still evaluates to a hash' ) or diag( $@, File::Slurper::read_text("$dir/clod.conf") );
    is_deeply( $conf->{claude}, { extra_tools => \@tools }, 'with the extra tools in the claude section, where App::Clod reads them' );
    is( $conf->{spoke_prompt}, $prompt, 'and the prompt, character for character' );
    is_deeply( $conf->{tool_spokes}, ['test-org/tool'], 'and the tool spokes' );

    my $plain = tempdir( CLEANUP => 1 );
    my $none  = recipe($plain);
    $none->generate_files( $plain, $none->validated( $none->takes(%GLOBALS), %BASE ) );
    my $bare = do "$plain/clod.conf";
    is_deeply( [ $bare->{claude}{extra_tools}, $bare->{tool_spokes}, exists $bare->{spoke_prompt} ], [ [], [], !!0 ], 'without them, no extra tools, no tool spokes and no prompt' ) or diag $@;
};

subtest 'an extra tool is one permission rule, on one line' => sub {
    foreach my $bad ( "Bash(x)\n", q{Bash(it's)}, 'Bash("x")', "Bash(a\nb)", 'Bash(a\\b)', 'Bash()', 'Bash(x) y', '1Bash' ) {
        my $r = recipe();
        ok( exception { $r->validated( $r->takes(%GLOBALS), %BASE, extra_tools => [$bad] ) }, 'the recipe refuses ' . ( $bad =~ s/\n/\\n/gr ) );
    }
    my $r = recipe();
    is( exception { $r->validated( $r->takes(%GLOBALS), %BASE, extra_tools => [ 'WebFetch', 'mcp__srv__tool', 'Bash(git push:*)' ] ) }, undef, 'and takes a tool, or a tool and its argument' );
};

subtest 'an organization can stand in for the list of spokes' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    my %org = %BASE;
    delete $org{spokes};
    $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %org, spoke_orgs => ['test-org'] ) );
    my $conf = do "$dir/clod.conf";
    is_deeply( [ @{$conf}{qw{spokes spoke_orgs}} ], [ [], ['test-org'] ], 'clod.conf names the organization and no spokes' ) or diag $@;
    my $fresh = recipe();
    ok( exception { $fresh->validated( $fresh->takes(%GLOBALS), %org ) }, 'and with neither, the recipe refuses' );
};

# App::Clod dies on create_repos without spoke_orgs, so the recipe refuses it
# first, and clod.conf is read by perl as App::Clod reads it.
subtest 'create_repos and follow_up_max reach clod.conf' => sub {
    my %org = ( %BASE, spoke_orgs => ['test-org'] );
    delete $org{spokes};

    my %conf;
    foreach my $case ( [ off => {} ], [ on => { create_repos => 1, follow_up_max => 0 } ], [ word => { create_repos => 'true', follow_up_max => 5 } ] ) {
        my ( $name, $opts ) = @$case;
        my $dir = tempdir( CLEANUP => 1 );
        my $r   = recipe($dir);
        $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %org, %$opts ) );
        $conf{$name} = do "$dir/clod.conf" or diag( $@, File::Slurper::read_text("$dir/clod.conf") );
    }
    is_deeply( [ $conf{off}{create_repos}, exists $conf{off}{follow_up_max} ], [ 0, !!0 ], 'unset, the bot makes no repository, and App::Clod keeps its own follow-up limit' );
    is_deeply( [ @{ $conf{on} }{qw{create_repos follow_up_max}} ],             [ 1, 0 ],   'set, the bot makes them, and a limit of 0 turns follow-ups off' );
    is_deeply( [ @{ $conf{word} }{qw{create_repos follow_up_max}} ],           [ 1, 5 ],   'and true in YAML is the same switch' );

    foreach my $refused ( [ { create_repos => 1 }, 'create_repos without spoke_orgs' ], [ { follow_up_max => -1 }, 'a negative follow_up_max' ] ) {
        my $r = recipe();
        ok( exception { $r->validated( $r->takes(%GLOBALS), %BASE, %{ $refused->[0] } ) }, "the recipe refuses $refused->[1]" );
    }
    my $r = recipe();
    is( exception { $r->validated( $r->takes(%GLOBALS), %BASE, create_repos => 0 ) }, undef, 'and takes create_repos off without spoke_orgs' );
};

subtest 'the daemon listens on the socket that nginx proxies to' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %BASE ) );
    my $unit   = File::Slurper::read_text("$dir/clod.service");
    my $listen = qr{daemon[ ]-l[ ]http\+unix://};
    my $path   = qr{%%2Fbogus%%2Fbot\.test\.test%%2Frun%%2Fclod\.sock};
    like( $unit, qr{$listen$path$}m, 'the path is URL-encoded, with each % doubled for systemd' );
};

subtest 'telemetry goes where the configuration says, with the details it asks for' => sub {
    my $conf_of = sub (%telemetry) {
        my $dir = tempdir( CLEANUP => 1 );
        my $r   = recipe($dir);
        $r->generate_files( $dir, $r->validated( $r->takes(%GLOBALS), %BASE, ipmap => { 'logs.test.test' => '192.0.2.9' }, %telemetry ) );
        my $conf = do "$dir/clod.conf";
        my $why  = $@ || File::Slurper::read_text("$dir/clod.conf");
        ok( ref $conf eq 'HASH', 'the configuration evaluates to a hash' ) or diag $why;
        return ( $conf, -s "$dir/clod_telemetry_ufw.conf" ? File::Slurper::read_text("$dir/clod_telemetry_ufw.conf") : q{} );
    };

    my ($quiet) = $conf_of->();
    is_deeply( $quiet->{otel} // {}, {}, 'with no host, the runs send nothing' );
    ok( !exists $quiet->{grafana_url}, 'and the dashboard links to no grafana' );

    my ( $conf, $profile ) = $conf_of->( telemetry => { host => 'logs.test.test' } );
    is_deeply(
        $conf->{otel},
        { OTEL_METRICS_EXPORTER => 'otlp', OTEL_LOGS_EXPORTER => 'otlp', OTEL_EXPORTER_OTLP_PROTOCOL => 'grpc', OTEL_EXPORTER_OTLP_ENDPOINT => 'http://192.0.2.9:4317' },
        'a host that the pool knows gets the metrics and events at its address, on the OTLP port, without details'
    );
    like( $profile, qr{^ports=4317/tcp$}m, 'and the guest may connect out to that port' );
    is( $conf->{grafana_url}, 'https://logs.test.test/d/claude-runs', 'and the dashboard links to the dashboard of the runs, at the name of the host, which its certificate holds' );

    ($conf) = $conf_of->( telemetry => { host => 'otel.vendor.test', port => 4417, tool_details => 1, user_prompts => 1 } );
    is( $conf->{otel}{OTEL_EXPORTER_OTLP_ENDPOINT}, 'http://otel.vendor.test:4417', 'a host that the pool does not know is used as written, on the port given' );
    is_deeply( [ @{ $conf->{otel} }{qw{OTEL_LOG_TOOL_DETAILS OTEL_LOG_USER_PROMPTS}} ], [ 1, 1 ], 'and each detail that the configuration turns on is turned on' );

    like( exception { recipe()->telemetry_target( %GLOBALS, telemetry => { host => 'http://logs.test.test' } ) }, qr/is\ a\ URL/,    'a URL is refused, because the port has its own setting' );
    like( exception { recipe()->telemetry_target( %GLOBALS, telemetry => { host => 'bot.test.test' } ) },         qr/names\ itself/, 'and so is the bot itself' );
};

subtest 'the database and the evidence come back where clod.conf says they are' => sub {
    my %restores = recipe()->restores(%GLOBALS);
    is_deeply( [ sort keys %restores ], [ '/bogus/bot.test.test/clod-state/evidence', '/bogus/bot.test.test/clod-state/minion.db' ], 'one restore to the database, and one to the evidence' );
    my ($salvaged) = values %{ { recipe()->remote_files( '/bogus', 'bot.test.test' ) } };
    is( $restores{'/bogus/bot.test.test/clod-state/minion.db'}{from}, "/bogus/bot.test.test/${salvaged}minion.db", 'from the salvage' );
    is( $restores{'/bogus/bot.test.test/clod-state/evidence'}{from},  "/bogus/bot.test.test/${salvaged}evidence",  'both of them' );
};

# What cvtsudoers makes of a rendered sudoers file, rather than what the file
# looks like.  /usr/bin by name, because it is not on the PATH of every user.
my $cvtsudoers = File::Which::which('cvtsudoers') // File::Which::which('/usr/bin/cvtsudoers');

# A file that grants nothing comes out as nothing at all.
sub grants {
    my ($file) = @_;
    IPC::Run3::run3( [ $cvtsudoers, '-f', 'json', $file ], \undef, \my $out, \my $err );
    return { error => $err || "cvtsudoers exited $?" } if $?;
    return {}                                          if $out eq q{};
    return eval { Cpanel::JSON::XS::decode_json($out) } // { error => "not JSON: $out" };
}

subtest 'the local lib that the bot upgrades its modules in' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    my %got = $r->validated( $r->takes( %GLOBALS, user => 'svc' ), %BASE );
    $r->generate_files( $dir, %got );
    my $lib = '/bogus/bot.test.test/perl5';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

    my $conf = do "$dir/clod.conf";
    is( $conf->{local_lib}, $lib, 'App::Clod keeps its modules in the local lib' ) or diag $@;
    is_deeply( $conf->{restart_units}, [qw{clod-bot.test.test.service clod-worker-bot.test.test.service}], 'and restarts both units after an update' );
    foreach my $unit (qw{clod.service clod-worker.service}) {
        my $text = File::Slurper::read_text("$dir/$unit");
        like( $text, qr{^Environment=PERL5LIB=\Q$lib\E/lib/perl5$}m,              "$unit loads the modules of the local lib first" );
        like( $text, qr{^Environment=PATH=\Q$lib\E/bin:/opt/perl5/current/bin:}m, 'and finds its programs first' );
    }

    # The script, run with a runuser that prints what it was asked to run.
    my $bin = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$bin/runuser", qq{#!/bin/sh\nprintf '%s\\n' "\$@"\n} );
    chmod 0755, "$bin/runuser" or die "chmod: $!";
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    IPC::Run3::run3( [ '/bin/sh', "$dir/clod-run.sh", qw{deps install} ], \undef, \my $said, \my $err );
    is( $? >> 8, 0, 'the script runs' ) or diag $err;
    my @argv = split m/\n/, $said;
    is_deeply( [ @argv[ 0 .. 2 ] ], [qw{-u svc --}], 'as the service user, who owns the local lib' );
    ok( ( grep { $_ eq "PERL5LIB=$lib/lib/perl5" } @argv ), 'with the local lib first' );
    is_deeply( [ @argv[ -3 .. -1 ] ], [ '/bogus/bot.test.test/App-Clod/script/clod', qw{deps install} ], 'and runs the clod command of its arguments' );

    my $fragment = $r->render(%got);
    my $owner    = qr{-o[ ]'svc'[ ]-g[ ]'bogus'};
    like( $fragment, qr{^install[ ]-d[ ]$owner[ ]-m[ ]0750[ ]'\Q$lib\E'$}m, 'the fragment makes the local lib for the service user' );
    is( $conf->{agent_lib}, '/bogus/bot.test.test/agent-perl5', 'App::Clod keeps the tools of the agent in the agent lib' );
    my $agent_lib = qr{[ ]-m[ ]2750[ ]'/bogus/bot\.test\.test/agent-perl5'$}m;
    like( $fragment, qr{^install[ ]-d[ ]-o[ ]'svc'[ ]-g[ ]'bogus'$agent_lib}m, 'which, with no agent, takes the group of the admin' );
    my $with       = recipe( tempdir( CLEANUP => 1 ) );
    my %agent      = $with->validated( $with->takes( %GLOBALS, user => 'svc' ), %BASE, agent_user => 'test-agent' );
    my $with_agent = $with->render(%agent);
    unlike( $with_agent, qr{-g[ ]'test-agent'}, 'and with one, the fragment names no group of the agent, because the claude target makes the account later' );
    like( $with_agent, qr{^install[ ]-d[ ]-o[ ]'svc'[ ]-g[ ]'bogus'$agent_lib}m, 'but makes the agent lib with the group of the admin' );
    my $agent_dir = tempdir( CLEANUP => 1 );
    $with->generate_files( $agent_dir, %agent );
    like(
        File::Slurper::read_text("$agent_dir/clod-share.sh"),
        qr{^install[ ]-d[ ]-o[ ]'svc'[ ]-g[ ]'test-agent'$agent_lib}m,
        'and the postrun gives it to the group of the agent, which may then read it'
    );
    my $share   = index( $with_agent, "queue_postrun_task '/bogus/bot.test.test/clod-share.sh'" );
    my $deps    = index( $with_agent, "queue_postrun_task '/bogus/bot.test.test/clod-run.sh' deps install" );
    my $restart = index( $with_agent, 'queue_postrun_task systemctl restart' );
    my $restore = index( $with_agent, "queue_postrun_task '/bogus/bot.test.test/clod-run.sh' minion job -e packages_restore" );
    ok( $share >= 0 && $share < $deps, 'before it fills the agent lib' );
    ok( $deps < $restart,              'which it does before the units start' );
    ok( $restart < $restore,           'and once they run, it queues the install of the system packages that the guest lacks' );
};

subtest 'claude runs as the agent account' => sub {
    my %required = recipe()->required_recipes();
    is_deeply( { $required{claude}->( %GLOBALS, agent_user => 'test-agent' ) }, { restricted_user => 'test-agent' }, 'the claude recipe makes the account' );
    is_deeply( { $required{claude}->(%GLOBALS) },                               {},                                  'and makes none for a domain that names none' );

    my $dir    = tempdir( CLEANUP => 1 );
    my $r      = recipe($dir);
    my %got    = $r->validated( $r->takes( %GLOBALS, user => 'svc' ), %BASE, agent_user => 'test-agent' );
    my $claude = Provisioner::Cookbook->load( 'claude', distro => 'ubuntu' );
    is( $got{agent_home}, $claude->restricted_home( %GLOBALS, restricted_user => 'test-agent' ), 'in the home that the claude recipe gives it' );
    $r->generate_files( $dir, %got );
    my $conf = do "$dir/clod.conf";
    is( $conf->{claude}{run_as}, 'test-agent', 'and App::Clod runs claude as it' ) or diag $@;

    my $unit = File::Slurper::read_text("$dir/clod-worker.service");
    like( $unit, qr/^UMask=0007$/m, 'with a umask that leaves the files of a worktree to the group' );
    my $share = File::Slurper::read_text("$dir/clod-share.sh");
    like( $share, qr/^usermod[ ]-a[ ]-G[ ]'test-agent'[ ]'svc'$/m, 'and the worker in the group of the agent' );
    my $said   = $r->render(%got);
    my $queued = index( $said, "/bogus/bin/queue_postrun_task '/bogus/bot.test.test/clod-share.sh'" );
    ok( $queued >= 0 && $queued < index( $said, 'queue_postrun_task systemctl restart' ), 'in the postrun, after the claude recipe has made the account, and before the restart' );

  SKIP: {
        skip 'no cvtsudoers here', 2 unless $cvtsudoers;
        my $grants = grants("$dir/clod.sudoers");
        is_deeply(
            $grants->{User_Specs},
            [
                {
                    User_List  => [ { username   => 'svc' } ],
                    Host_List  => [ { hostname   => 'ALL' } ],
                    Cmnd_Specs => [ { runasusers => [ { username => 'test-agent' } ], Options => [ { authenticate => Cpanel::JSON::XS::false() }, { setenv => Cpanel::JSON::XS::true() } ], Commands => [ { command => 'ALL' } ] } ],
                }
            ],
            'sudo lets the worker run anything as the agent, with no password, and with the environment that it names'
        ) or diag explain $grants;
        is_deeply( $grants->{Defaults}, [ { Binding => [ { username => 'test-agent' } ], Options => [ { umask => '0007' } ] } ], 'with the umask 0007' ) or diag explain $grants;
    }

    # sudo logs each variable that it passes, with its value, so the token
    # goes to the agent as a file, and claude reads it through clod-claude.sh.
    is( $conf->{claude}{bin}, '/bogus/bot.test.test/clod-claude.sh', 'and through the wrapper that brings the token of the agent' );
    unlike( File::Slurper::read_text("$dir/clod.env"), qr/CLAUDE_CODE_OAUTH_TOKEN/, 'so the worker has no Claude token' );
    is( File::Slurper::read_text("$dir/clod-agent.token"), 'sk-x', 'the token file holds the token alone' );
    my $handed = "install -o 'test-agent' -g 'test-agent' -m 0400 '/bogus/bot.test.test/clod-agent.token' '$got{agent_home}/.claude-token'";
    ok( ( grep { $_ eq $handed } split m/\n/, $share ), 'and the postrun gives it to the agent alone' ) or diag $share;

    # The wrapper, with a home of its own and a claude that says what it got.
    my $home = tempdir( CLEANUP => 1 );
    my $bin  = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$bin/claude", qq{#!/bin/sh\nprintf '%s|%s\\n' "\$CLAUDE_CODE_OAUTH_TOKEN" "\$*"\n} );
    chmod 0755, "$bin/claude";
    my $wrapper = File::Slurper::read_text("$dir/clod-claude.sh") =~ s/\Q$got{agent_home}\E/$home/gr;
    File::Slurper::Temp::write_text( "$home/wrapper", $wrapper );
    my $run = sub {
        local $ENV{PATH} = "$bin:/usr/bin:/bin";
        delete local $ENV{CLAUDE_CODE_OAUTH_TOKEN};
        IPC::Run3::run3( [ 'sh', "$home/wrapper", qw{-p --verbose} ], \undef, \my $out, \my $err );
        return ( $? >> 8, $out );
    };
    my ( $failed, undef ) = $run->();
    isnt( $failed, 0, 'without the token file, the wrapper runs no claude' );
    File::Slurper::Temp::write_text( "$home/.claude-token", 'sk-agent' );
    my ( $status, $out ) = $run->();
    is_deeply( [ $status, $out ], [ 0, "sk-agent|-p --verbose\n" ], 'with it, claude gets the token of the agent, and every argument' );

    # clod-podman.sh, on copies of the files of subordinate ids, with fakes
    # that say what they were asked.  THE REPLICA in Provisioner::Recipe::clod.
    my $etc    = tempdir( CLEANUP => 1 );
    my $fakes  = tempdir( CLEANUP => 1 );
    my $asked  = "$fakes/asked";
    my $podman = File::Slurper::read_text("$dir/clod-podman.sh") =~ s{/etc/sub}{$etc/sub}gr =~ s/\Q$got{agent_home}\E/$etc/gr;
    File::Slurper::Temp::write_text( "$etc/podman.sh", $podman );
    for my $fake (qw{usermod loginctl systemctl runuser}) {
        File::Slurper::Temp::write_text( "$fakes/$fake", qq{#!/bin/sh\necho $fake "\$*" >> '$asked'\n} );
        chmod 0755, "$fakes/$fake" or die "chmod: $!";
    }
    File::Slurper::Temp::write_text( "$fakes/id", "#!/bin/sh\necho 4321\n" );
    chmod 0755, "$fakes/id" or die "chmod: $!";
    File::Slurper::Temp::write_text( "$etc/subuid", "one:100000:65536\ntwo:300000:65536\n" );
    File::Slurper::Temp::write_text( "$etc/subgid", "one:100000:400000\n" );
    my $podman_run = sub {
        unlink $asked;
        local $ENV{PATH} = "$fakes:/usr/bin:/bin";
        IPC::Run3::run3( [ 'sh', "$etc/podman.sh" ], \undef, \my $out, \my $err );
        return ( $? >> 8, ( -e $asked ? File::Slurper::read_text($asked) : q{} ) . $out . $err );
    };
    my ( $podman_exit, $podman_asked ) = $podman_run->();
    is( $podman_exit, 0, 'clod-podman.sh runs' ) or diag $podman_asked;
    is_deeply(
        [ split m/\n/, $podman_asked ],
        [
            'usermod --add-subuids 500000-565535 test-agent',
            'usermod --add-subgids 500000-565535 test-agent',
            'loginctl enable-linger test-agent',
            'systemctl start user@4321.service',
            "runuser -u test-agent -- env HOME=$etc PATH=/opt/perl5/current/bin:/usr/bin:/bin /opt/perl5/current/bin/perl -I/bogus/bot.test.test/App-Clod/lib /bogus/bot.test.test/App-Clod/script/clod-replica build",
        ],
        'it gives the agent the ids after every range of either file, lingering, and then builds the replica as the agent'
    );
    File::Slurper::Temp::write_text( "$etc/subuid", "test-agent:100000:65536\n" );
    File::Slurper::Temp::write_text( "$etc/subgid", "test-agent:100000:65536\n" );
    ( undef, $podman_asked ) = $podman_run->();
    unlike( $podman_asked, qr/^usermod/m, 'and gives no more ids to an agent that has its own' );
    my $podman_queued = index( $said, "/bogus/bin/queue_postrun_task '/bogus/bot.test.test/clod-podman.sh'" );
    ok( $podman_queued > index( $said, 'packages_restore' ), 'the postrun runs it last, because the bot runs without the image' );

    my $plain = tempdir( CLEANUP => 1 );
    my $none  = recipe($plain);
    my %bare  = $none->validated( $none->takes( %GLOBALS, user => 'svc' ), %BASE );
    $none->generate_files( $plain, %bare );
    ok( !exists +( do "$plain/clod.conf" )->{claude}{run_as}, 'a domain that names no agent runs claude as the worker' );
    unlike( $none->render(%bare), qr/clod-podman[.]sh/, 'and builds no replica' );
    like( File::Slurper::read_text("$plain/clod.env"), qr/^CLAUDE_CODE_OAUTH_TOKEN=sk-x$/m, 'with the Claude token in the environment of the worker' );
  SKIP: {
        skip 'no cvtsudoers here', 1 unless $cvtsudoers;
        my $grants = grants("$plain/clod.sudoers");
        is_deeply( [ @{$grants}{qw{User_Specs Defaults error}} ], [ undef, undef, undef ], 'and its sudoers file, which sudo reads, grants nothing' ) or diag explain $grants;
    }

    my $dotted = recipe();
    like( exception { $dotted->validated( $dotted->takes( %GLOBALS, user => 'svc.dotted' ), %BASE ) }, qr/sudoers\.d/, 'a service user that would name a sudoers file that sudo skips is refused' );
};

# clod-share.sh runs on a workspace that the bot has used, as the account that
# runs the test and its primary group, which install and chgrp take without
# root.  App::Clod takes the group write from the configuration of each bare
# clone and the control files of the reference, because the worker runs git
# there.  THE AGENT ACCOUNT in Provisioner::Recipe::clod.
subtest 'the share leaves what App::Clod sealed sealed' => sub {
    my $user  = getpwuid $<;
    my $group = getgrgid( ( split m/\s/, $( )[0] );
    my $guest = tempdir( CLEANUP => 1 );
    my $dir   = tempdir( CLEANUP => 1 );
    my $r     = recipe($dir);
    my %got   = $r->validated( $r->takes( %GLOBALS, install_dir => $guest, user => $user ), %BASE, agent_user => $group );
    $r->generate_files( $dir, %got );

    my $home = "$guest/bot.test.test";
    my $ws   = "$home/workspace";
    my %mode = (
        "$ws"                          => '2770',
        "$ws/mirrors/test-org/one.git" => '2750',
        "$ws/ref/test-org/one"         => '2750',
        "$ws/work/1/test-org/one"      => '0750',
    );
    File::Path::make_path( keys %mode, $got{agent_home} );
    my %file = (
        "$ws/mirrors/test-org/one.git/config" => '0640',
        "$ws/ref/test-org/one/.git"           => '0640',
        "$ws/work/1/test-org/one/file"        => '0640',
        "$guest/outside"                      => '0600',
    );
    for my $key ( keys %file, "$home/clod-agent.token" ) { File::Slurper::Temp::write_text( $key, "bogus\n" ); }
    chmod oct( $mode{$_} ), $_ or die "chmod $_: $!" for keys %mode;
    chmod oct( $file{$_} ), $_ or die "chmod $_: $!" for keys %file;
    symlink "$guest/outside", "$ws/outside" or die "symlink: $!";

    # usermod with no effect, because the account that runs the test is no
    # account of a guest.
    my $bin = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$bin/usermod", "#!/bin/sh\n" );
    chmod oct('0755'), "$bin/usermod" or die "chmod: $!";
    local $ENV{PATH} = "$bin:$ENV{PATH}";
    my $said = q{};
    IPC::Run3::run3( [ 'sh', "$dir/clod-share.sh" ], \undef, \$said, \$said );
    is( $? >> 8, 0, 'the share script runs' ) or diag $said;

    my $mode_of = sub ($path) { return sprintf '%04o', ( ( lstat $path )[2] // 0 ) & oct('7777') };
    is( $mode_of->($ws),                            '3770', 'the workspace is the group\'s, setgid, and sticky, as App::Clod seals it, so that the agent renames nothing of the worker in it' );
    is( $mode_of->("$ws/work/1/test-org/one/file"), '0660', 'a file of a work tree is the group\'s to write, so that the agent commits there' );
    is( $mode_of->("$ws/work/1/test-org/one"),      '2770', 'and so is its directory, setgid' );
    foreach my $sealed ( 'mirrors/test-org/one.git/config', 'ref/test-org/one/.git' ) {
        is( $mode_of->("$ws/$sealed"), $file{"$ws/$sealed"}, "the share leaves $sealed as App::Clod sealed it, so that the agent cannot change what git runs as the worker" );
    }
    foreach my $sealed ( 'mirrors/test-org/one.git', 'ref/test-org/one' ) {
        is( $mode_of->("$ws/$sealed"), $mode{"$ws/$sealed"}, "and $sealed, where the agent could make a configuration of its own" );
    }
    is( $mode_of->("$guest/outside"), '0600', 'and a file outside the workspace that a link in it names' );
};

# THE SYSTEM PACKAGES in Provisioner::Recipe::clod.  The installer runs here,
# with a fake packager in place of its command, which says what it was given.
subtest 'the installer of the system packages installs plain names, and refuses anything else' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    my %got = $r->validated( $r->takes( %GLOBALS, user => 'svc' ), %BASE );
    $r->generate_files( $dir, %got );
    my $installer = '/usr/local/sbin/clod-install-packages';

    my $conf = do "$dir/clod.conf";
    is_deeply( $conf->{system_packages}, { packager => 'deb', installer => $installer }, 'clod.conf names the packager of the distribution, and the installer' ) or diag $@;

    my %required = $r->required_recipes();
    my %sudo     = $required{servicesudo}->(%GLOBALS);
    is( $sudo{commands}[-1], $installer, 'the service user may run it as root with any arguments' );
    my @lines = split m/\n/, $r->render(%got);
    is_deeply( [ grep { $_ eq "install -o root -g root -m 0755 clod-install-packages '$installer'" } @lines ], ["install -o root -g root -m 0755 clod-install-packages '$installer'"], 'and the fragment installs it for root, mode 0755' );

    my $bin = tempdir( CLEANUP => 1 );
    my $log = "$bin/argv";
    File::Slurper::Temp::write_text( "$bin/packager", qq{#!/bin/sh\nprintf '%s\\n' "\$@" > '$log'\necho the packager said this\nexit \${FAKE_EXIT:-0}\n} );
    chmod 0755, "$bin/packager" or die "chmod: $!";

    my $deb = Provisioner::Packager->named('deb');
    my $run = sub {
        my (@names) = @_;
        unlink $log;
        my $shim = q{my $f = shift; do $f or die $@ || $!; @main::INSTALL = (shift); exit main(@ARGV)};
        IPC::Run3::run3( [ $^X, '-e', $shim, "$dir/clod-install-packages", "$bin/packager", @names ], \undef, \my $out, \my $err );
        return ( $? >> 8, $out, $err, -e $log ? [ split m/\n/, File::Slurper::read_text($log) ] : undef );
    };

    my $shown = q{do $ARGV[0] or die $@ || $!; print join("\n", $main::NAME, @main::INSTALL, '--', @main::UPDATE), "\n"};
    IPC::Run3::run3( [ $^X, '-e', $shown, "$dir/clod-install-packages" ], \undef, \my $rendered, \my $broken );
    is_deeply( [ split m/\n/, $rendered ], [ $deb->package_name, $deb->install_command, '--', $deb->update_command('{sources}') ], 'the installer holds the name rule and the commands of the packager' ) or diag $broken;

    my ( $status, $out, $err, $argv ) = $run->(qw{ffmpeg libmagic-dev g++});
    is( $status, 0, 'a plain name is installed' ) or diag $err;
    is_deeply( $argv, [qw{ffmpeg libmagic-dev g++}], 'with every name, in order, after the command' );
    is( $out, "the packager said this\n", 'and it prints what the packager printed' );

    {
        local $ENV{FAKE_EXIT} = 100;
        ( $status, undef, undef, $argv ) = $run->('ffmpeg');
        is( $status, 100, 'and exits with the status of the packager' );
    }

    foreach my $bad ( qw{ffmpeg- -y --purge foo=1.2 foo/sid foo:i386 ./foo.deb F Foo}, 'two names', "ffmpeg\n", q{} ) {
        ( $status, $out, $err, $argv ) = $run->( 'git', $bad );
        is_deeply( [ $status, $argv ], [ 2, undef ], 'a call with ' . ( $bad =~ s/\n/\\n/r ) . ' in it is refused whole, and runs no packager' );
        like( $err, qr/not[ ]a[ ]plain[ ]deb[ ]package[ ]name.*installed[ ]nothing/, 'and says why on stderr' ) or diag $err;
    }
    ( $status, undef, $err, $argv ) = $run->();
    is_deeply( [ $status, $argv ], [ 2, undef ], 'a call that names no package is refused' );
    like( $err, qr/name[ ]the[ ]deb[ ]packages/, 'and says so' );

    # The apt-get of the guest is the link that scripts/serial_apt is under, so the real command, not the fake.
    my $scripts = tempdir( CLEANUP => 1 );
    my $through = tempdir( CLEANUP => 1 );
    my $other   = recipe($through);
    my %serial  = $other->validated( $other->takes( %GLOBALS, script_dir => $scripts, user => 'svc' ), %BASE );
    $other->generate_files( $through, %serial );
    mkdir "$scripts/serial-apt" or die "mkdir: $!";
    File::Slurper::Temp::write_text( "$scripts/serial-apt/apt-get", qq{#!/bin/sh\nprintf '%s\\n' "\$DEBIAN_FRONTEND" "\$@" > '$log'\n} );
    chmod 0755, "$scripts/serial-apt/apt-get" or die "chmod: $!";
    unlink $log;
    IPC::Run3::run3( [ $^X, '-e', q{my $f = shift; do $f or die $@ || $!; exit main(@ARGV)}, "$through/clod-install-packages", 'ffmpeg' ], \undef, \my $serial_out, \my $serial_err );
    my @apt = -e $log ? split( m/\n/, File::Slurper::read_text($log) ) : ();
    is_deeply( [ @apt[ 0, 1, -1 ] ], [qw{noninteractive install ffmpeg}], 'the install runs the apt-get of serial_apt, so that it waits for any other apt of the guest' ) or diag $serial_err;

    my $generic = 'Provisioner::Recipe::clod'->new( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => $dir, distro => 'ubuntu' );
    like( exception { $generic->validated( $generic->takes(%GLOBALS), %BASE ) }, qr/does[ ]not[ ]say[ ]which[ ]packager/, 'a distribution with no subclass of the recipe says that it has no packager' );
};

# The sources of the installer, with a fake packager for the install and the
# update, keys that gpg makes here, and a fetch that answers from them.
subtest 'the installer adds a source whose key has its fingerprint, and refuses every other' => sub {
    my $gpg = File::Which::which('gpg');
    plan skip_all => 'no gpg here, which the installer reads the keys with' unless $gpg;

    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe($dir);
    $r->generate_files( $dir, $r->validated( $r->takes( %GLOBALS, user => 'svc' ), %BASE ) );

    # Two keys, and a file that holds both.
    my $home = tempdir( CLEANUP => 1 );
    my %fpr;
    foreach my $who (qw{good other}) {
        IPC::Run3::run3( [ $gpg, '--homedir', $home, qw{--batch --passphrase}, q{}, '--quick-gen-key', "$who <$who\@test.test>", qw{ed25519 sign never} ], \undef, \my $o, \my $e );
        is( $?, 0, "gpg makes the key $who" ) or diag $e;
        IPC::Run3::run3( [ $gpg, '--homedir', $home, qw{--batch --armor --export},          "$who\@test.test" ], \undef, "$home/$who.asc", \$e );
        IPC::Run3::run3( [ $gpg, '--homedir', $home, qw{--batch --with-colons --show-keys}, "$home/$who.asc" ],  \undef, \my $colons,      \$e );
        ( $fpr{$who} ) = $colons =~ m/^fpr:+([[:xdigit:]]{40}):/m;
    }
    File::Slurper::Temp::write_text( "$home/both.asc", File::Slurper::read_text("$home/good.asc") . File::Slurper::read_text("$home/other.asc") );

    my $bin = tempdir( CLEANUP => 1 );
    foreach my $step (qw{install update}) {
        File::Slurper::Temp::write_text( "$bin/$step", qq{#!/bin/sh\nprintf '%s\\n' "\$@" > '$bin/$step.argv'\nexit \${FAKE_\U$step\E_EXIT:-0}\n} );
        chmod 0755, "$bin/$step" or die "chmod: $!";
    }

    my %keys = map { ( "https://keys.test.test/$_.asc" => "$home/$_.asc" ) } qw{good other both};
    my $apt  = tempdir( CLEANUP => 1 );
    my $run  = sub {
        my ( $sources, @names ) = @_;
        unlink glob "$bin/*.argv";
        my $file = "$bin/sources.jsonl";
        File::Slurper::Temp::write_text( $file, join q{}, map { local ($_) = $_; ref $_ ? Cpanel::JSON::XS->new->canonical->encode($_) . "\n" : $_ } @$sources );
        my $shim = q{
            my ( $f, $conf ) = splice @ARGV, 0, 2;
            do $f or die $@ || $!;
            my $c = JSON::PP::decode_json($conf);
            $main::APT     = $c->{apt};
            @main::GPG     = ( $c->{gpg} );
            @main::INSTALL = ( $c->{install} );
            @main::UPDATE  = ( $c->{update}, '{sources}' );
            $main::FETCH = sub {
                my $path = $c->{keys}{ $_[0] } // return { success => 0, status => 404 };
                return { success => 1, status => 200, content => do { local ( @ARGV, $/ ) = $path; <> } };
            };
            exit main(@ARGV);
        };
        my $conf = Cpanel::JSON::XS::encode_json( { apt => $apt, gpg => $gpg, install => "$bin/install", update => "$bin/update", keys => \%keys } );
        IPC::Run3::run3( [ $^X, '-e', $shim, "$dir/clod-install-packages", $conf, '--sources-file', $file, @names ], \undef, \my $out, \my $err );
        my %ran = map { ( $_ => -e "$bin/$_.argv" ? [ split m/\n/, File::Slurper::read_text("$bin/$_.argv") ] : undef ) } qw{install update};
        return ( $? >> 8, $err, \%ran );
    };
    my $written = sub {
        my %files;
        File::Find::find( { no_chdir => 1, wanted => sub { $files{ '/etc/apt' . substr( $_, length $apt ) } = File::Slurper::read_binary($_) unless -d } }, $apt );
        return %files;
    };

    my %source = (
        name        => 'vendor',
        uri         => 'https://archive.test.test/apt',
        suites      => ['noble'],
        components  => ['main'],
        key         => 'https://keys.test.test/good.asc',
        fingerprint => lc $fpr{good},
        pin         => { priority => 600, packages => 'vendor-*' },
    );

    # Every way that a source can be wrong, refused before anything is written.
    my @bad = (
        [ 'a key with another fingerprint',      { %source, fingerprint => $fpr{other} },                                qr/is[ ]$fpr{good},[ ]not[ ]$fpr{other}/ ],
        [ 'a file of two keys',                  { %source, key         => 'https://keys.test.test/both.asc' },          qr/is[ ]\S+[ ]and[ ]\S+,[ ]not/ ],
        [ 'a key that does not fetch',           { %source, key         => 'https://keys.test.test/none.asc' },          qr/answered[ ]404/ ],
        [ 'a name that is a path',               { %source, name        => '../vendor' },                                qr/its[ ]name[ ]is[ ]not[ ]one/ ],
        [ 'a uri that is not http',              { %source, uri         => 'file:///bogus' },                            qr/its[ ]uri[ ]is[ ]not[ ]one/ ],
        [ 'a uri that ends a line of apt',       { %source, uri         => "https://archive.test.test/\nTrusted: yes" }, qr/its[ ]uri[ ]is[ ]not[ ]one/ ],
        [ 'a suite with a space',                { %source, suites      => ['noble main'] },                             qr/its[ ]suites[ ]is[ ]not[ ]one/ ],
        [ 'no suite',                            { %source, suites      => [] },                                         qr/its[ ]suites[ ]is[ ]not[ ]one/ ],
        [ 'a pin that is not a number',          { %source, pin         => { priority => 'high' } },                     qr/its[ ]pin[ ]is[ ]not[ ]one/ ],
        [ 'a field that a source does not have', { %source, trusted     => 'yes' },                                      qr/it[ ]has[ ]trusted/ ],
        [ 'no fingerprint',                      { map { $_ eq 'fingerprint' ? () : ( $_ => $source{$_} ) } keys %source }, qr/it[ ]has[ ]no[ ]fingerprint/ ],
        [ 'a line that is not JSON',             "not json\n",                                                              qr/line[ ]1[ ]\N*[ ]it[ ]is[ ]not[ ]JSON/ ],
    );
    foreach my $case (@bad) {
        my ( $what,   $bad, $why ) = @$case;
        my ( $status, $err, $ran ) = $run->( [$bad], 'vendor-tool' );
        is_deeply( [ $status, $ran, { $written->() } ], [ 2, { install => undef, update => undef }, {} ], "$what is refused, and nothing is written or run" );
        like( $err, $why, 'and it says why' ) or diag $err;
    }
    my ( $status, $err, $ran ) = $run->( [ \%source, \%source ], 'vendor-tool' );
    is( $status, 2, 'two sources of one name are refused' );

    ( $status, $err, $ran ) = $run->( [ \%source ], 'vendor-tool' );
    is( $status, 0, 'a source whose key has its fingerprint is added' ) or diag $err;
    my $deb  = Test::MockModule->new('Provisioner::Packager::Deb');
    my $good = File::Slurper::read_text("$home/good.asc");
    $deb->redefine( fetch => sub { return { success => 1, status => 200, content => $good } } );
    my %plain = %source;
    delete $plain{fingerprint};
    my %first_boot = map { local ($_) = $_; ( $_->{path} => ( ( $_->{encoding} // q{} ) eq 'b64' ? MIME::Base64::decode_base64( $_->{content} ) : $_->{content} ) ) } Provisioner::Packager::Deb->files( \%plain );
    is_deeply( { $written->() }, \%first_boot, 'with the files that first boot writes for it, the key trimmed alike' );
    is( sprintf( '%04o', ( stat "$apt/sources.list.d/vendor.sources" )[2] & oct 7777 ), '0644', 'which every account may read' );
    is_deeply( $ran->{update},  ["$apt/sources.list.d/vendor.sources"], 'then it updates that source, which {sources} in the command stands for' ) or diag explain $ran;
    is_deeply( $ran->{install}, ['vendor-tool'],                        'and installs' );

    ( $status, $err, $ran ) = $run->( [ \%source ], 'vendor-tool' );
    is( $status, 0, 'a source that is there already, the same, is no reason to refuse' ) or diag $err;

    File::Slurper::Temp::write_text( "$apt/sources.list.d/vendor.sources", "Types: deb\nURIs: https://bogus.test.test\n" );
    ( $status, $err, $ran ) = $run->( [ \%source ], 'vendor-tool' );
    is_deeply( [ $status, $ran->{install} ], [ 2, undef ], 'but a file of that name with other content is not replaced' );
    like( $err, qr/is[ ]there[ ]already/, 'and it says so' );
    unlink "$apt/sources.list.d/vendor.sources";

    local $ENV{FAKE_UPDATE_EXIT} = 100;
    ( $status, $err, $ran ) = $run->( [ \%source ], 'vendor-tool' );
    is_deeply( [ $status, $ran->{install} ], [ 100, undef ], 'an update that fails installs nothing, with the status of the update' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

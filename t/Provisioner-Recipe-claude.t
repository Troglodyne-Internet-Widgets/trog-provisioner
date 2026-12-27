#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-claude.t - what the claude recipe installs, and in what order

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Basename();
use File::Find();
use File::Path();
use File::Which();
use IPC::Run3();
use Cpanel::JSON::XS();
use Test::MockModule;
use File::Slurper();
use File::Slurper::Temp();

use FindBin::libs;

use Provisioner::Cookbook();

my %PROV = (
    template_dirs   => Provisioner::Cookbook->template_dirs('ubuntu'),
    output_dir      => tempdir( CLEANUP => 1 ),
    distro          => 'ubuntu',
    target_packager => 'deb',
);

my %G = (
    domain      => 'agent.test.test',
    install_dir => '/opt/domains',
    script_dir  => '/root/bin',
    admin_user  => 'someadmin',
    user        => 'agent',
    modules     => [],
);

sub recipe { return Provisioner::Cookbook->load( 'claude', distro => 'ubuntu' )->new(%PROV) }
sub github { return Provisioner::Cookbook->load( 'github', distro => 'ubuntu' )->new(%PROV) }

# The agent runs as the service user, whose HOME the directory of the domain
# is.  The admin owns .claude only where the domain names no service user.
subtest 'the service user owns .claude' => sub {
    my $said    = recipe()->render(%G);
    my $dir     = qr{/opt/domains/agent\.test\.test/\.claude\n};
    my $install = qr{install[ ]-m[ ]0755[ ]};
    like( $said, qr{$install-o[ ]agent[ ]-g[ ]someadmin[ ]-d[ ]$dir}, 'it makes the directory for the service user' );
    unlike( $said, qr/someadmin:someadmin|-o[ ]someadmin/, 'and gives the admin nothing' );

    my %no_user = %G;
    delete $no_user{user};
    like( recipe()->render(%no_user), qr{-o[ ]someadmin[ ]-g[ ]someadmin[ ]-d}, 'the admin owns it on a domain that names no service user' );
};

# Make runs as root, so npm and rtk leave root-owned state in the home of the
# agent.  This runs the line that hands it over, against a fake home.
subtest 'what npm and rtk leave in the home goes to the service user' => sub {
    my $home   = tempdir( CLEANUP => 1 );
    my ($line) = grep { m/\Afor[ ]p[ ]in[ ]/ } map { ( split m/&&[ ]/, $_, 2 )[-1] } split m/\n/, recipe()->render(%G);
    ok( $line, 'the fragment hands over the home' ) or return;
    File::Path::make_path( "$home/.claude", "$home/.config/rtk", "$home/.local/share/rtk" );
    open( my $state, '>', "$home/.claude.json" ) or die "Cannot write the fake .claude.json: $!";
    close($state)                                or die "Cannot close the fake .claude.json: $!";

    # A chown that records its arguments, so this runs as any user.
    my $bin = tempdir( CLEANUP => 1 );
    open( my $fake, '>', "$bin/chown" ) or die "Cannot write the fake chown: $!";
    print {$fake} qq{#!/bin/sh\necho "\$*" >> '$bin/log'\n};
    close($fake)                or die "Cannot close the fake chown: $!";
    chmod( 0755, "$bin/chown" ) or die "Cannot chmod the fake chown: $!";

    $line =~ s/\$\$/\$/g;
    my ( $status, $out ) = run_sh("cd '$home' && PATH='$bin':\$PATH; $line");
    is( $status, 0, 'it succeeds where there is no .npm' ) or diag $out;
    my @log = split m/\n/, do { local ( @ARGV, $/ ) = "$bin/log"; <> }
      // '';
    is_deeply( \@log, [ map { "-R agent:someadmin $_" } qw{.claude .claude.json .config .local} ], 'and gives the service user everything else' );
};

subtest 'the rtk release it installs' => sub {
    my %got = recipe()->validated(%G);
    like( $got{rtk_version}, qr/\Av\d+\.\d+\.\d+\z/, 'a tag by default' );

    my $said = recipe()->render( %G, rtk_version => 'v1.2.3' );
    like( $said, qr{releases/download/v1\.2\.3/rtk_1\.2\.3-1_}, 'the .deb of the tag it was given' );

    # dpkg names a version without the v, and the package adds its own -1.  A
    # mismatch here reinstalls on every provision rather than never.
    like( $said, qr/dpkg-query[^\n]*rtk/, 'the check asks dpkg what is installed' );
    like( $said, qr/=[ ]"1\.2\.3-1"/,     'against the version dpkg reports, which carries the package revision' );
};

# rtk edits the settings file rather than writing its own.  Installed before
# the recipe puts that file in place, its hook is overwritten by the next line
# and nothing says so.
subtest 'rtk is registered after the settings are installed' => sub {
    my $said = recipe()->render(%G);

    my ($settings) = $said =~ m/(.*claude\.settings\.json.*)/;
    ok( $settings, 'the settings file is installed' );

    my $mv_at   = index( $said, 'claude.settings.json' );
    my $init_at = index( $said, 'rtk init' );
    ok( $init_at > $mv_at, 'and rtk is registered afterwards' );

    like( $said, qr/rtk[ ]init[ ]-g[ ]--auto-patch/,                  'without questions, which a makefile has nobody to answer' );
    like( $said, qr/HOME='[^']*\/agent\.test\.test'[^\n]*rtk[ ]init/, 'into the home the agent runs out of' );
};

# Every provision replaces the settings file.  Run before the mv, the auto mode
# configuration goes into the file the mv then overwrites, and nothing says so.
subtest 'the auto mode configuration goes into the installed settings' => sub {
    my $said = recipe()->render(%G);

    my $run = q{/root/bin/claude_settings auto-mode '/opt/domains/agent.test.test/claude.auto-mode.json' '/opt/domains/agent.test.test/.claude/settings.json'};
    ok( index( $said, $run ) >= 0,                                                               'from the data directory of the domain, into its settings' ) or diag $said;
    ok( index( $said, 'claude_settings auto-mode' ) > index( $said, 'mv claude.settings.json' ), 'after the settings file is in place' );
};

# rtk init writes the CLAUDE.md that imports the instructions, and the chown
# gives the agent what root wrote.  Out of that order, the import is lost or
# root owns the file.
subtest 'the instructions of the operator go into each home, after rtk and before the chown' => sub {
    my $said = recipe()->render( %G, restricted_user => 'test-agent' );

    my $domain     = q{/root/bin/claude_settings instructions '/opt/domains/agent.test.test/claude.CLAUDE.md' '/opt/domains/agent.test.test/.claude/CLAUDE.md'};
    my $restricted = q{/root/bin/claude_settings instructions '/opt/domains/agent.test.test/claude.CLAUDE.md' '/opt/domains/agent.test.test/agents/test-agent/.claude/CLAUDE.md'};
    my %at         = (
        domain     => index( $said, $domain ),
        restricted => index( $said, $restricted ),
        init       => index( $said, q{HOME='/opt/domains/agent.test.test' rtk init} ),
        chown      => index( $said, q{chown -R 'agent:someadmin'} ),
        rinit      => index( $said, q{HOME='/opt/domains/agent.test.test/agents/test-agent' rtk init} ),
        rchown     => index( $said, q{chown -R 'test-agent:test-agent'} ),
    );
    ok( $at{domain} >= 0, 'from the data directory of the domain, into the CLAUDE.md of its home' )                             or diag $said;
    ok( $at{restricted} >= 0, 'and into the CLAUDE.md of the restricted agent' )                                                or diag $said;
    ok( $at{init} < $at{domain} && $at{domain} < $at{chown}, 'after rtk init in the home of the domain, and before its chown' ) or diag explain \%at;
    ok( $at{rinit} < $at{restricted} && $at{restricted} < $at{rchown}, 'and the same in the home of the restricted agent' )     or diag explain \%at;
};

subtest 'the rule about worktrees goes into each home, whatever the operator gives' => sub {
    my %files = recipe()->template_files();
    is( $files{'claude.WORKTREES.md.tt'}, 'claude.WORKTREES.md', 'the recipe renders it into the configuration directory' );

    my $said       = recipe()->render( %G, restricted_user => 'test-agent' );
    my $domain     = q{/root/bin/claude_settings instructions claude.WORKTREES.md '/opt/domains/agent.test.test/.claude/CLAUDE.md' WORKTREES.md};
    my $restricted = q{/root/bin/claude_settings instructions claude.WORKTREES.md '/opt/domains/agent.test.test/agents/test-agent/.claude/CLAUDE.md' WORKTREES.md};
    my %at         = (
        domain     => index( $said, $domain ),
        restricted => index( $said, $restricted ),
        init       => index( $said, q{HOME='/opt/domains/agent.test.test' rtk init} ),
        chown      => index( $said, q{chown -R 'agent:someadmin'} ),
        rinit      => index( $said, q{HOME='/opt/domains/agent.test.test/agents/test-agent' rtk init} ),
        rchown     => index( $said, q{chown -R 'test-agent:test-agent'} ),
    );
    ok( $at{domain} >= 0, 'as WORKTREES.md, into the CLAUDE.md of the home of the domain' )           or diag $said;
    ok( $at{restricted} >= 0, 'and of the restricted agent' )                                         or diag $said;
    ok( $at{init} < $at{domain} && $at{domain} < $at{chown}, 'after rtk init, and before the chown' ) or diag explain \%at;
    ok( $at{rinit} < $at{restricted} && $at{restricted} < $at{rchown}, 'in both homes' )              or diag explain \%at;
};

subtest 'where it fetches from, and what the cache keeps' => sub {
    my @hosts = recipe()->fetch_hosts();
    ok( ( grep { $_ eq 'github.com' } @hosts ), 'the release comes from GitHub' );

    my @classes = recipe()->cache_classes();
    ok( ( grep { ( $_->{class} // q{} ) eq 'immutable' } @classes ), 'and a release asset is immutable to the cache' );
};

# The rendered settings, as JSON, for a guest running these modules.
sub settings_for {
    my (@modules) = @_;
    return settings_with( modules => [@modules] );
}

# The rendered settings, as JSON, for a guest running this recipe with these
# options, and only this recipe unless they name modules.
sub settings_with {
    my (%opts) = @_;

    my $dir = tempdir( CLEANUP => 1 );
    recipe()->generate_files( $dir, %G, modules => ['claude'], %opts );

    my $text = do { local ( @ARGV, $/ ) = "$dir/claude.settings.json"; <> }
      // q{};

    # Assigned rather than returned straight out of the eval: the profile wants
    # an eval whose value somebody looks at, and both callers here do.
    my $conf = eval { Cpanel::JSON::XS::decode_json($text) };
    return ( $text, $conf );
}

# A plugin whose marketplace this same file never declares loads nothing, and
# says nothing about it -- so the only place the mistake shows is here.  Asked
# of several guests rather than one, because the two ways in are different: the
# name is wrong on every guest, while the gating is only wrong on a guest
# missing one of the modules a marketplace is conditional on.
my %CASES = (
    'a guest with perl and perllsp' => [qw{perl perllsp claude}],
    'a guest with perl alone'       => [qw{perl claude}],
    'a guest with neither'          => [qw{claude}],
    'a guest with perllsp alone'    => [qw{perllsp claude}],
);

foreach my $what ( sort keys %CASES ) {
    subtest "every plugin enabled for $what comes from a marketplace it declares" => sub {
        my ( $text, $conf ) = settings_for( @{ $CASES{$what} } );

        ok( $conf, 'the settings render as valid JSON' ) or diag $text;
        return unless $conf;

        my %declared = map { $_ => 1 } keys %{ $conf->{extraKnownMarketplaces} // {} };
        my @orphans  = grep {
            my $at     = index( $_, '@' );
            my $market = $at >= 0 ? substr( $_, $at + 1 ) : q{};
            !$market || !$declared{$market}
        } keys %{ $conf->{enabledPlugins} // {} };

        is_deeply( \@orphans, [], 'no enabled plugin names a marketplace that is not there' )
          or diag 'declared: ' . join( ', ', sort keys %declared );
    };
}

# The plugins no gate covers, so a guest that runs this recipe and nothing else
# still gets them.  Each is named as its marketplace publishes it.
subtest 'the plugins every guest gets, whatever else it runs' => sub {
    my ( undef, $conf ) = settings_for(qw{claude});

    ok( $conf, 'the settings render as valid JSON' ) or return;
    foreach my $plugin (qw{perl-slop@troglodyne-marketplace simple-english@simple-english}) {
        ok( $conf->{enabledPlugins}{$plugin}, "$plugin is enabled" )
          or diag 'enabled: ' . join( ', ', sort keys %{ $conf->{enabledPlugins} // {} } );
    }
    is( $conf->{extraKnownMarketplaces}{'simple-english'}{source}{repo}, 'AminBlg/SimpleEnglish', 'and simple-english comes from where it is published' );
};

# Gated on the perl recipe by its name, and perllsp is a different name.
subtest 'the perl plugin is enabled only where the perl recipe runs' => sub {
    my ( undef, $with )    = settings_for(qw{perl claude});
    my ( undef, $without ) = settings_for(qw{perllsp claude});

    ok( $with->{enabledPlugins}{'perl-development@perigrin-marketplace'},     'a guest with perl gets it' );
    ok( !$without->{enabledPlugins}{'perl-development@perigrin-marketplace'}, 'a guest with perllsp and no perl does not' );
    ok( !$without->{extraKnownMarketplaces}{'perigrin-marketplace'},          'nor its marketplace' );
};

# The exit code of a command line, as the guest runs it, and what it said.
sub run_sh {
    my ($command) = @_;
    IPC::Run3::run3( [ '/bin/sh', '-c', $command ], \undef, \my $out, \my $err );
    return ( $? >> 8, $err );
}

# The lines of the fragment that install plugins, run with a claude that records
# its HOME and arguments, so this runs anywhere and fetches nothing.
sub plugin_installs {
    my (%opts) = @_;
    my @lines  = grep { m/[ ]claude[ ]plugin[ ]install[ ]/ } split m/\n/, recipe()->render( %G, %opts );

    my $bin = tempdir( CLEANUP => 1 );
    open( my $fake, '>', "$bin/claude" ) or die "Cannot write the fake claude: $!";
    print {$fake} qq{#!/bin/sh\necho "\$HOME \$*" >> '$bin/log'\n};
    close($fake)                 or die "Cannot close the fake claude: $!";
    chmod( 0755, "$bin/claude" ) or die "Cannot chmod the fake claude: $!";

    my ( $status, $err ) = run_sh( join "\n", "PATH='$bin':\$PATH", map { "$_ || exit 1" } @lines );
    is( $status, 0, 'the install lines succeed' ) or diag $err;
    return split m/\n/, do { local ( @ARGV, $/ ) = "$bin/log"; <> }
      // q{};
}

# The settings only enable a plugin, and a claude -p run installs nothing.  So
# each enabled plugin must be installed, in each home, from the marketplace that
# the settings name for it.
subtest 'each enabled plugin is installed in each home' => sub {
    foreach my $what ( sort keys %CASES ) {
        my ( undef, $conf ) = settings_for( @{ $CASES{$what} } );
        my %repo   = map { $_ => $conf->{extraKnownMarketplaces}{$_}{source}{repo} } keys %{ $conf->{extraKnownMarketplaces} };
        my @wanted = map {
            my ( $name, $market ) = split m/\@/, $_, 2;
            "/opt/domains/agent.test.test plugin install $name --marketplace $repo{$market}"
        } sort keys %{ $conf->{enabledPlugins} };

        my @got = plugin_installs( modules => [ @{ $CASES{$what} } ] );
        is_deeply( [ sort @got ], \@wanted, "on $what, into the home of the agent, from the marketplace of each" );
    }

    my $home = '/opt/domains/agent.test.test/agents/test-agent';                                                       ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my @got  = grep { m/\A\Q$home\E[ ]/ } plugin_installs( modules => ['claude'], restricted_user => 'test-agent' );
    is_deeply(
        [ sort map { ( split m/[ ]/ )[3] } @got ],
        [qw{perl-slop simple-english}],
        'and into the home of the restricted agent'
    );

    my $said = recipe()->render( %G, restricted_user => 'test-agent' );
    my $at   = index( $said, "HOME='/opt/domains/agent.test.test' claude plugin install" );
    ok( $at > index( $said, "HOME='/opt/domains/agent.test.test' rtk init" ), 'after rtk has edited the settings' );
    ok( $at < index( $said, 'for p in .claude ' ),                            'and before the home goes to the service user' );
    ok( index( $said, "HOME='$home' claude plugin install" ) < index( $said, "chown -R 'test-agent:test-agent'" ), 'and to the restricted agent' );
};

# The command runs here, on a fake home, because what it lets through is the
# whole point of it.  A transcript that comes down is a secret in every backup.
subtest 'only the memories are staged for the salvage' => sub {
    my $install_dir = tempdir( CLEANUP => 1 );
    my $home        = "$install_dir/agent.test.test";
    my $project     = "$home/.claude/projects/-bogus-project";

    my %files = (
        "$project/memory/MEMORY.md"                                        => 'kept',
        "$project/memory/some-fact.md"                                     => 'kept',
        "$project/0123abcd-0000-0000-0000-000000000000.jsonl"              => 'transcript',
        "$project/0123abcd-0000-0000-0000-000000000000/tool-results/x.txt" => 'tool output',
        "$project/0123abcd-0000-0000-0000-000000000000/subagents/y.jsonl"  => 'transcript',
        "$home/.claude/projects/-other/memory/MEMORY.md"                   => 'kept',
    );
    foreach my $path ( sort keys %files ) {
        File::Path::make_path( File::Basename::dirname($path) );
        open( my $fh, '>', $path ) or die "Cannot write $path: $!";
        print {$fh} $files{$path};
        close($fh) or die "Cannot close $path: $!";
    }

    my @commands = recipe()->remote_prepare( $install_dir, 'agent.test.test' );
    is( scalar @commands, 3, 'one command for the memories, one for .claude.json, and one for the login' );
    my ( $rc, $err ) = run_sh( $commands[0] );
    is( $rc, 0, 'which succeeds' ) or diag "$commands[0]\n$err";

    my $staged = "$home/.claude-memory-salvage";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my @got;
    File::Find::find( { no_chdir => 1, wanted => sub { push @got, $File::Find::name =~ s{\A\Q$staged\E/}{}r unless -d } }, $staged );
    is_deeply(
        [ sort @got ],
        [qw{projects/-bogus-project/memory/MEMORY.md projects/-bogus-project/memory/some-fact.md projects/-other/memory/MEMORY.md}],
        'the memory of every project, and no transcript or tool output'
    );

    unlink "$project/memory/some-fact.md" or die "Cannot unlink: $!";
    run_sh( $commands[0] );
    ok( !-e "$staged/projects/-bogus-project/memory/some-fact.md", 'a memory that was deleted is not salvaged again' );

    File::Path::remove_tree("$home/.claude/projects");
    is( ( run_sh( $commands[0] ) )[0], 0, 'a guest whose projects are gone is not a failure' );
    ok( !-e "$staged/projects", 'and the copy staged before goes with them' );

    my %remote = recipe()->remote_files( $install_dir, 'agent.test.test' );
    is( $remote{"$home/.claude-memory-salvage/"}, 'claude/memory/', 'the staged copy is what comes down' );
    is( $remote{"$home/.claude-state-salvage/"},  'claude/state/',  'and the staged .claude.json' );
    is_deeply( [ grep { !m{/\z} } sort keys %remote ], [], 'every path that comes down is a directory, as remote_files requires' );

    my $empty = tempdir( CLEANUP => 1 );
    File::Path::make_path("$empty/agent.test.test/.claude");
    my ($none) = recipe()->remote_prepare( $empty, 'agent.test.test' );
    is( ( run_sh($none) )[0], 0, 'a guest with no projects is not a failure' );
    ok( !-e "$empty/agent.test.test/.claude-memory-salvage/projects", 'and stages nothing' );

    File::Path::remove_tree("$home/.claude");
    File::Path::make_path("$staged/projects/-bogus-project/memory");
    my ( $rc_bare, $err_bare ) = run_sh( $commands[0] );
    is( $rc_bare, 0, 'a guest with no .claude at all is not a failure, as when its build stopped before this recipe' ) or diag "$commands[0]\n$err_bare";
    ok( -d $staged && !-e "$staged/projects", 'and the copy staged before goes, while the staging directory stays for the salvage' );
};

subtest '.claude.json is staged in a directory of its own for the salvage' => sub {
    my $install_dir = tempdir( CLEANUP => 1 );
    my $home        = "$install_dir/agent.test.test";
    File::Path::make_path($home);
    my $staged = "$home/.claude-state-salvage/.claude.json";

    my ( undef, $command ) = recipe()->remote_prepare( $install_dir, 'agent.test.test' );

    is( ( run_sh($command) )[0], 0, 'a guest with no .claude.json is not a failure' );
    ok( !-e $staged, 'and stages nothing' );

    open( my $fh, '>', "$home/.claude.json" ) or die "Cannot write $home/.claude.json: $!";
    print {$fh} qq{{"hasCompletedOnboarding":true}\n};
    close($fh) or die "Cannot close $home/.claude.json: $!";

    my ( $rc, $err ) = run_sh($command);
    is( $rc, 0, 'which succeeds' )                                  or diag "$command\n$err";
    ok( -s $staged && !-d $staged, 'the file is staged as a file' ) or return;
    open( my $in, '<', $staged )                                    or die "Cannot read $staged: $!";
    my $copy = do { local $/; <$in> };
    close($in) or die "Cannot close $staged: $!";
    is( $copy, qq{{"hasCompletedOnboarding":true}\n}, 'with what the guest has' );

    unlink "$home/.claude.json" or die "Cannot unlink: $!";
    is( ( run_sh($command) )[0], 0, 'a .claude.json that is gone is not a failure' );
    ok( !-e $staged, 'and the copy staged before goes with it' );
};

subtest 'the login is staged beside .claude.json for the salvage' => sub {
    my $install_dir = tempdir( CLEANUP => 1 );
    my $home        = "$install_dir/agent.test.test";
    File::Path::make_path($home);
    my $staged = "$home/.claude-state-salvage/.credentials.json";

    my ( undef, undef, $command ) = recipe()->remote_prepare( $install_dir, 'agent.test.test' );

    my ( $rc_bare, $err_bare ) = run_sh($command);
    is( $rc_bare, 0, 'a guest with no .claude at all is not a failure' ) or diag "$command\n$err_bare";
    ok( !-e $staged, 'and stages nothing' );

    File::Path::make_path("$home/.claude");
    is( ( run_sh($command) )[0], 0, 'a guest that never logged in is not a failure' );
    ok( !-e $staged, 'and stages nothing' );

    open( my $fh, '>', "$home/.claude/.credentials.json" ) or die "Cannot write $home/.claude/.credentials.json: $!";
    print {$fh} qq{{"claudeAiOauth":{}}\n};
    close($fh) or die "Cannot close $home/.claude/.credentials.json: $!";
    chmod 0600, "$home/.claude/.credentials.json" or die "Cannot chmod: $!";

    my ( $rc, $err ) = run_sh($command);
    is( $rc, 0, 'which succeeds' )                                  or diag "$command\n$err";
    ok( -s $staged && !-d $staged, 'the file is staged as a file' ) or return;
    is( ( stat $staged )[2] & oct(7777), oct(600), 'and keeps its mode, so the staged login is no more readable than the login' );

    unlink "$home/.claude/.credentials.json" or die "Cannot unlink: $!";
    is( ( run_sh($command) )[0], 0, 'a login that is gone is not a failure' );
    ok( !-e $staged, 'and the copy staged before goes with it' );

    open( $fh, '>', $staged ) or die "Cannot write $staged: $!";
    close($fh)                or die "Cannot close $staged: $!";
    File::Path::remove_tree("$home/.claude");
    is( ( run_sh($command) )[0], 0, 'a guest whose .claude is gone is not a failure' );
    ok( !-e $staged, 'and the copy staged before goes with it' );
};

subtest 'the memories go back where the agent reads them' => sub {
    my %restores = recipe()->restores(%G);
    is_deeply(
        \%restores,
        {
            '/opt/domains/agent.test.test/.claude/projects'          => { from => '/opt/domains/agent.test.test/claude/memory/projects',         owner => 'agent:someadmin' },
            '/opt/domains/agent.test.test/.claude.json'              => { from => '/opt/domains/agent.test.test/claude/state/.claude.json',      owner => 'agent:someadmin', mode => '0600' },
            '/opt/domains/agent.test.test/.claude/.credentials.json' => { from => '/opt/domains/agent.test.test/claude/state/.credentials.json', owner => 'agent:someadmin', mode => '0600' },
        },
        'into .claude/projects of the domain, and .claude.json and the login for the service user alone, all owned by the service user'
    );
    my %no_user = %G;
    delete $no_user{user};
    my %fallback = recipe()->restores(%no_user);
    is_deeply( [ map { $fallback{$_}{owner} } sort keys %fallback ], [ ('someadmin:someadmin') x 3 ], 'with no service user, all three belong to the admin' );
};

my %BOT = ( github_user => 'bot', github_token => 'ghp_x', git_email => 'bot@test.test' );

subtest 'a bot that the agent acts as' => sub {
    my %required = recipe()->required_recipes( %G, %BOT );
    ok( ref $required{github} eq 'CODE', 'it requires github' ) or return;

    my %asked = $required{github}->( %G, %BOT );
    ok( !exists $asked{account}, 'for the account that github defaults to, and not for the admin' );
    is( $asked{github_user}, 'bot',                                     'logged in as the bot' );
    is( $asked{config_dir},  '/opt/domains/agent.test.test/.claude/gh', 'in a directory of its own, beside the login of the account' );

    is( { github()->validated( %G, %asked ) }->{account}, 'agent', 'which is the service user' );
    my %no_user = %G;
    delete $no_user{user};
    is( { github()->validated( %no_user, $required{github}->( %no_user, %BOT ) ) }->{account}, 'someadmin', 'or the admin, on a domain that names none' );

    my %plain = recipe()->required_recipes(%G);
    ok( !exists $plain{github}, 'and a domain with no bot does not require github' );
};

subtest 'half a bot is refused' => sub {
    foreach my $field ( sort keys %BOT ) {
        my %some = %BOT;
        delete $some{$field};
        like( exception { recipe()->validated( %G, %some ) }, qr/go[ ]together/, "without $field" );
    }
};

# Each value goes into JSON and into a quoted string of the guest test.
subtest 'a value that would need quoting is refused' => sub {
    like( exception { recipe()->validated( %G, %BOT, github_user => 'a bot' ) },          qr/github_user/, 'a login with a blank' );
    like( exception { recipe()->validated( %G, %BOT, git_email   => q{o'k@test.test} ) }, qr/git_email/,   'an address with a quote' );
    like( exception { recipe()->validated( %G, %BOT, pr_assignee => 'a"b' ) },            qr/pr_assignee/, 'a reviewer with a double quote' );
};

# The environment that the settings give each command of the agent, as git
# reads it.  Run here, because what git makes of the variables is the point.
sub git_says {
    my ( $env, @args ) = @_;
    local @ENV{ keys %$env } = values %$env;
    local $ENV{HOME} = tempdir( CLEANUP => 1 );
    IPC::Run3::run3( [ 'git', @args ], \undef, \my $out, \my $err );
    chomp $out;
    return $out;
}

subtest 'the settings make each command of the agent the bot' => sub {
    my ( $text, $conf ) = settings_with( %BOT, pr_assignee => 'reviewer' );
    ok( $conf, 'the settings render as valid JSON' ) or diag $text;
    my $env = $conf->{env} // {};

    is( $env->{GH_CONFIG_DIR}, '/opt/domains/agent.test.test/.claude/gh', 'gh reads the login of the bot' );
    like( git_says( $env, qw{var GIT_AUTHOR_IDENT} ),    qr/\Abot[ ]<bot\@test\.test>[ ]/, 'git commits as the bot' );
    like( git_says( $env, qw{var GIT_COMMITTER_IDENT} ), qr/\Abot[ ]<bot\@test\.test>[ ]/, 'and as its committer' );
    is( git_says( $env, qw{config --get url.https://github.com/.insteadOf} ), 'git@github.com:', 'and pushes over https, which the token of the bot authenticates' );
    is( $env->{PERL_SLOP_ASSIGNEE},                                           'reviewer',        'and assigns each pull request to the reviewer' );

    my ( $alone, $bot ) = settings_with(%BOT);
    ok( $bot,                                    'a bot with no reviewer renders as valid JSON' ) or diag $alone;
    ok( !exists $bot->{env}{PERL_SLOP_ASSIGNEE}, 'and names none' );

    my ( $only, $reviewer ) = settings_with( pr_assignee => 'reviewer' );
    ok( $reviewer, 'a reviewer with no bot renders as valid JSON' ) or diag $only;
    is_deeply( [ sort keys %{ $reviewer->{env} // {} } ], [qw{CLAUDE_CODE_DISABLE_MOUSE PERL_SLOP_ASSIGNEE}], 'and names only the reviewer' );

    my ( undef, $plain ) = settings_with();
    is_deeply( $plain->{env}, { CLAUDE_CODE_DISABLE_MOUSE => '1' }, 'a domain with neither gets no environment of a bot' );
};

# The env block always renders, and each entry after the first brings its own
# comma, so each combination of what goes in it is a JSON of its own.
subtest 'every guest leaves the mouse to the terminal' => sub {
    my %with = (
        'neither a bot nor a reviewer' => {},
        'a bot'                        => {%BOT},
        'a reviewer'                   => { pr_assignee       => 'reviewer' },
        'a bot and a reviewer'         => { %BOT, pr_assignee => 'reviewer' },
    );
    foreach my $what ( sort keys %with ) {
        foreach my $file (qw{claude.settings.json claude.restricted.settings.json}) {
            my $dir = tempdir( CLEANUP => 1 );
            recipe()->generate_files( $dir, %G, modules => ['claude'], %{ $with{$what} }, restricted_user => 'test-agent' );
            my $text = do { local ( @ARGV, $/ ) = "$dir/$file"; <> }
              // q{};
            my $conf = eval { Cpanel::JSON::XS::decode_json($text) };
            ok( $conf, "$file with $what renders as valid JSON" ) or diag $text;
            is( $conf->{env}{CLAUDE_CODE_DISABLE_MOUSE}, '1', 'and disables the mouse' );
        }
    }
};

subtest 'the interface that the settings choose' => sub {
    foreach my $case ( [ {}, 'default', 'by default, the one that keeps the scrollback of the terminal' ], [ { tui => 'fullscreen' }, 'fullscreen', 'and fullscreen when the domain asks for it' ] ) {
        my ( $asked, $want, $name ) = @$case;
        foreach my $file (qw{claude.settings.json claude.restricted.settings.json}) {
            my $dir = tempdir( CLEANUP => 1 );
            recipe()->generate_files( $dir, %G, %$asked, modules => ['claude'], restricted_user => 'test-agent' );
            my $text = do { local ( @ARGV, $/ ) = "$dir/$file"; <> }
              // q{};
            my $conf = eval { Cpanel::JSON::XS::decode_json($text) };
            is( $conf && $conf->{tui}, $want, "$file: $name" ) or diag $text;
        }
    }
    like( exception { recipe()->validated( %G, tui => 'classic' ) }, qr/tui/, 'an interface that Claude Code does not have is refused' );
};

subtest 'a restricted agent' => sub {
    my %got = recipe()->validated( %G, restricted_user => 'test-agent' );
    is( $got{restricted_home}, '/opt/domains/agent.test.test/agents/test-agent', 'gets a home of its own in the directory of the domain' );
    foreach my $taken (qw{agent someadmin}) {
        like( exception { recipe()->validated( %G, restricted_user => $taken ) }, qr/account[ ]of[ ]its[ ]own/, "and is refused when it is $taken, who already runs things" );
    }
    like( exception { recipe()->validated( %G, restricted_user => 'Bad Name' ) }, qr/restricted_user/, 'or when it is no account name' );

    my $dir = tempdir( CLEANUP => 1 );
    recipe()->generate_files( $dir, %G, modules => ['claude'], %BOT, pr_assignee => 'reviewer', restricted_user => 'test-agent' );
    my %conf;
    foreach my $file (qw{claude.settings.json claude.restricted.settings.json}) {
        my $text = do { local ( @ARGV, $/ ) = "$dir/$file"; <> }
          // q{};
        $conf{$file} = eval { Cpanel::JSON::XS::decode_json($text) };
    }
    my $restricted = $conf{'claude.restricted.settings.json'};
    ok( $restricted, 'its settings render as valid JSON' ) or return;
    is_deeply( $restricted->{enabledPlugins}, $conf{'claude.settings.json'}{enabledPlugins}, 'with the plugins of the agent of the domain' );
    is_deeply( $restricted->{env},            { CLAUDE_CODE_DISABLE_MOUSE => '1' },          'but none of the environment that makes that agent the bot' );

    my $said    = recipe()->render( %G, restricted_user => 'test-agent' );
    my $home    = '/opt/domains/agent.test.test/agents/test-agent';          ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $useradd = qr{useradd[ ]--system[ ]--user-group};
    my $nologin = qr{-s[ ]/usr/sbin/nologin};
    like( $said, qr{$useradd[ ]$nologin[ ]-d[ ]'\Q$home\E'[ ]'test-agent'}, 'the account is made, with that home, and cannot log in' );
    my $mv_at   = index( $said, "mv claude.restricted.settings.json '$home/.claude/settings.json'" );
    my $init_at = index( $said, "HOME='$home' rtk init" );
    ok( $mv_at >= 0 && $init_at > $mv_at,                                      'rtk goes into its settings after they are in place' );
    ok( index( $said, "chown -R 'test-agent:test-agent' '$home'" ) > $init_at, 'and the account owns its home after rtk has written there' );
    unlike( recipe()->render(%G), qr/useradd|agents/, 'a domain that names no restricted agent makes no account' );
    ok( !$restricted->{hooks} && !$restricted->{statusLine}, 'and its settings have no tmux hooks and no status line, because nobody watches it' );
};

# The fragment lines that put the hook, the status line and the tmux
# configuration in place, run in $dir with every system path under it.  So
# what tmux reads is what the guest gets.
sub install_tmux_parts {
    my ($dir) = @_;
    recipe()->generate_files( $dir, %G, modules => ['claude'] );

    my @lines = grep { m{/usr/local/bin|/etc/tmux} } split m/\n/, recipe()->render(%G);
    foreach my $line (@lines) {
        $line =~ s{/etc/tmux[.]conf[.]d}{$dir/conf.d}g;
        $line =~ s{/etc/tmux[.]conf}{$dir/tmux.conf}g;
        $line =~ s{/usr/local/bin}{$dir/bin}g;
    }
    File::Path::make_path("$dir/bin");
    my ( $status, $err ) = run_sh( join "\n", "cd '$dir'", map { "$_ || exit 1" } @lines, @lines );
    return ( $status, $err );
}

# A tmux server of its own, which reads $conf and nothing else.
sub tmux_server {
    my ($dir) = @_;
    my @tmux = ( 'tmux', '-S', "$dir/tmux.sock", '-f', "$dir/tmux.conf" );
    return sub {
        local $ENV{TMUX};
        delete $ENV{TMUX};
        IPC::Run3::run3( [ @tmux, @_ ], \undef, \my $out, \my $err );
        chomp $out;
        return $out;
    };
}

subtest 'each event of a session shows in its tmux window' => sub {
    plan skip_all => 'no tmux here' unless File::Which::which('tmux');

    my $dir = tempdir( CLEANUP => 1 );
    my ( $status, $err ) = install_tmux_parts($dir);
    is( $status, 0, 'the fragment installs the hook and the tmux configuration, twice' ) or diag $err;
    my @sources = grep { index( $_, 'source-file' ) >= 0 } split m/\n/, do { local ( @ARGV, $/ ) = "$dir/tmux.conf"; <> }
      // q{};
    is( scalar @sources, 1, 'and /etc/tmux.conf sources the directory once' ) or diag "@sources";

    my $tmux = tmux_server($dir);
    $tmux->(qw{new-session -d -s test -x 120 -y 10 sleep 300});
    my $window = sub { my ($format) = @_; return $tmux->( qw{display -p -t test:0}, $format ) };
    my $sock   = $tmux->( qw{display -p}, '#{socket_path}' );
    my $pane   = $window->(q{#{pane_id}});
    ok( length $tmux->(qw{show -gv @claude_badge}), 'tmux reads the badge through /etc/tmux.conf' );

    my $conf = Cpanel::JSON::XS::decode_json(
        do { local ( @ARGV, $/ ) = "$dir/claude.settings.json"; <> }
    );
    my $send = sub {
        my ( $event, $matcher ) = @_;
        my ($entry) = grep { ( $_->{matcher} // q{} ) eq ( $matcher // q{} ) } @{ $conf->{hooks}{$event} // [] };
        my $command = $entry ? $entry->{hooks}[0]{command} : "false no hook for $event";
        $command =~ s{/usr/local/bin}{$dir/bin}g;
        my ( $hook_status, $hook_err ) = run_sh("TMUX='$sock,0,0' TMUX_PANE='$pane' $command");
        is( $hook_status, 0, "the hook of $event succeeds" ) or diag $hook_err;
        return $tmux->(qw{show -wqv -t test:0 @claude_state});
    };

    is( $send->('SessionStart'),     'idle',    'a session starts idle' );
    is( $send->('UserPromptSubmit'), 'working', 'a prompt makes it work' );
    like( $window->(q{#{E:window-status-format}}), qr/colour196[]][ ]\x{e2}\x{97}\x{8f}[ ]/, 'which the window shows as a red dot' );
    is( $send->( 'PostToolUse', q{*} ),             'working', 'a tool that finishes leaves a working session working' );
    is( $send->( 'PreToolUse', 'AskUserQuestion' ), 'blocked', 'a question blocks it' );
    is( $window->(q{#{window_bell_flag}}),          '1',       'and rings the bell' );
    is( $send->( 'PostToolUse', q{*} ),             'working', 'the answer unblocks it' );
    is( $send->('PermissionRequest'),               'blocked', 'a request for permission blocks it' );
    is( $send->('Stop'),                            'done',    'the end of a turn that nobody watches is done' );
    like( $window->(q{#{E:window-status-format}}), qr/colour226[]][ ]\x{e2}\x{9c}\x{93}[ ]/, 'which the window shows as a yellow check' );
    is( $send->('SessionEnd'), q{}, 'the end of the session clears it' );
    $tmux->('kill-server');
};

# The status line, as Claude Code runs it: JSON on standard input, outside any
# git checkout.
sub status_line {
    my ( $input, %opts ) = @_;
    my $dir = tempdir( CLEANUP => 1 );
    recipe()->generate_files( $dir, %G, modules => ['claude'], %opts );
    IPC::Run3::run3( [ 'sh', '-c', "cd '$dir' && TMPDIR='$dir' bash ./claude-statusline" ], \$input, \my $out, \my $err );
    my $status = $? >> 8;
    $out =~ s/\e\[[[:digit:];]*m//g;
    return ( $status, $err, split m/\n/, $out );
}

subtest 'the status line' => sub {
    my $session = Cpanel::JSON::XS::encode_json(
        {
            model          => { display_name    => 'Model Test' },
            effort         => { level           => 'high' },
            context_window => { used_percentage => 50,  current_usage     => { input_tokens => 1000, cache_read_input_tokens => 2000 } },
            cost           => { total_cost_usd  => 1.5, total_duration_ms => 61_000 },
        }
    );
    my %clocks = ( statusline_clocks => [ { zone => 'UTC', label => 'Zulu' } ] );

    my ( $status, $err, @lines ) = status_line( $session, %clocks, compact_warn_at => 3000 );
    is( $status, 0, 'runs' )                                                                                                                or diag $err;
    like( $lines[0], qr/\AModel[ ]Test[ ]\[high\][ ].*[ ]Zulu[ ]\d\d:\d\d\z/, 'names the model and its effort, and the time in each zone' ) or diag $lines[0];
    my $warning = qr/>>[ ]compact[ ]soon[ ]-[ ]you're[ ]at[ ]3k[ ]tokens[ ]<</;
    my $metrics = qr/\S+[ ]50%[ ]\$1[.]50[ ]1m1s/;
    like( $lines[1], qr/\A$warning[ ]$metrics/, 'warns to compact at the limit, then shows the context, the cost and the duration' )
      or diag $lines[1];

    ( $status, $err, @lines ) = status_line( $session, compact_warn_at => 3001 );
    like( $lines[1], qr/\A\S+[ ]50%/, 'and gives no warning under it' ) or diag $lines[1];

    ( $status, $err, @lines ) = status_line('{}');
    is( $status, 0, 'runs on a session that says nothing' ) or diag $err;
    is( scalar @lines, 2, 'and still prints two lines' ) or diag join "\n", @lines;

    like( exception { recipe()->validated( %G, statusline_clocks => [ { zone => q{UTC'}, label => 'x' } ] ) }, qr/zone/, 'a zone that would need quoting is refused' );
    like( exception { recipe()->validated( %G, statusline_clocks => [ { zone => "UTC\n", label => 'x' } ] ) }, qr/zone/, 'and so is one with a newline at its end' );
    like( exception { recipe()->validated( %G, compact_warn_at   => -1 ) }, qr/compact_warn_at/, 'and so is a limit under 0' );
};

Test::NoWarnings::had_no_warnings();

# The check asks pgrep for the count, so a fake pgrep, first on the PATH,
# answers with FAKE_COUNT, and fails unless it is asked for processes named
# claude.
subtest 'a running session holds the reboot' => sub {
    my %files = recipe()->template_files();
    is( $files{'claude.reboot-check.tt'}, 'claude-reboot-check', 'the recipe renders the check into the configuration directory' );
    my $install = "install -D -o root -g root -m 0755 claude-reboot-check /etc/provisioner/reboot-checks.d/claude-agent.test.test\n";
    ok( index( recipe()->render(%G), $install ) >= 0, 'and the fragment installs it for root, named for the domain' );

    my $dir = tempdir( CLEANUP => 1 );
    File::Path::make_path("$dir/bin");
    my $write = sub {
        my ( $file, $text ) = @_;
        open( my $fh, '>', $file ) or die "$file: $!";
        print {$fh} $text;
        close $fh or die "$file: $!";
        chmod 0755, $file or die "$file: $!";
    };
    $write->( "$dir/bin/pgrep", qq{#!/bin/sh\n[ "\$*" = '-cx claude' ] || exit 2\necho "\$FAKE_COUNT"\n[ "\$FAKE_COUNT" -gt 0 ]\n} );
    $write->( "$dir/check",     recipe()->render_file( 'files/claude.reboot-check.tt', %G ) );

    my $ask = sub {
        my ($count) = @_;
        local $ENV{PATH}       = "$dir/bin:$ENV{PATH}";
        local $ENV{FAKE_COUNT} = $count;
        IPC::Run3::run3( ["$dir/check"], \undef, \my $out, \my $err );
        my $status = $? >> 8;
        is( $err, q{}, 'it writes nothing to stderr' );
        chomp $out;
        return [ $status, $out ];
    };
    is_deeply( $ask->(0), [ 0, q{} ],                          'with no session, it says yes' );
    is_deeply( $ask->(2), [ 1, 'claude sessions running: 2' ], 'with two, it holds the reboot and says how many' );
};

# Three guests: one that serves the index at a path of its own, one at the
# default path, and one that runs only the mirror.
my %MIRRORS = (
    'cpan.test.test'  => { perldocmcp => { path => '/perldoc' } },
    'plain.test.test' => { perldocmcp => undef },
    'other.test.test' => { cpanmirror => {} },
);

subtest 'the URL of the MCP server comes from the guest that perldoc_host names' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration => sub { return \%MIRRORS } );

    my %opts = recipe()->enrich( %G, perldoc_host => 'cpan.test.test' );
    is( $opts{perldoc_url}, 'https://cpan.test.test/perldoc', 'it serves at the path of perldocmcp on that guest' );
    %opts = recipe()->enrich( %G, perldoc_host => 'plain.test.test' );
    is( $opts{perldoc_url}, 'https://plain.test.test/mcp', 'or at the default path, where that guest names none' );
    ok( !exists { recipe()->enrich(%G) }->{perldoc_url}, 'a domain that names no host gets no URL' );

    like( exception { recipe()->enrich( %G, perldoc_host => 'other.test.test' ) },   qr/that[ ]runs[ ]perldocmcp/,               'a guest that runs no perldocmcp is refused' );
    like( exception { recipe()->enrich( %G, perldoc_host => 'nowhere.test.test' ) }, qr/no[ ]domain[ ]of[ ]this[ ]installation/, 'and so is a host outside the installation' );
};

# The lines of the fragment that set the MCP server, run with a claude that
# keeps one server per home in a file and, as the real one does, exits 1 on an
# add of a name that is there and on a remove of one that is not.  Returns the
# arguments of the last add in each home that has a server.
sub mcp_servers {
    my ( $bin, %opts ) = @_;
    my @lines = grep { m/[ ]claude[ ]mcp[ ]/ } split m/\n/, recipe()->render( %G, %opts );

    if ( !-e "$bin/claude" ) {
        File::Slurper::Temp::write_text( "$bin/claude", <<"EOF" );
#!/bin/sh
state='$bin/'\$(printf '%s' "\$HOME" | tr / _)
case "\$1 \$2" in
    'mcp remove') test -e "\$state" || exit 1; rm "\$state" ;;
    'mcp add')    test -e "\$state" && exit 1; echo "\$*" > "\$state" ;;
    *)            exit 2 ;;
esac
EOF
        chmod( 0755, "$bin/claude" ) or die "Cannot chmod the fake claude: $!";
    }

    my ( $status, $err ) = run_sh( join "\n", "PATH='$bin':\$PATH", map { "$_ || exit 1" } @lines );
    is( $status, 0, 'the lines of the MCP server succeed' ) or diag $err;

    my %servers;
    foreach my $state ( glob "$bin/_*" ) {
        my $home = File::Basename::basename($state) =~ tr{_}{/}r;
        chomp( $servers{$home} = File::Slurper::read_text($state) );
    }
    return \%servers;
}

subtest 'each home gets the MCP server, also on a second build, and loses it when the domain names none' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration => sub { return \%MIRRORS } );

    my $home       = '/opt/domains/agent.test.test';
    my $restricted = "$home/agents/test-agent";
    my %wanted     = map { $_ => 'mcp add --scope user --transport http perldoc https://cpan.test.test/perldoc' } $home, $restricted;

    my $bin  = tempdir( CLEANUP => 1 );
    my %opts = ( perldoc_host => 'cpan.test.test', restricted_user => 'test-agent' );
    is_deeply( mcp_servers( $bin, %opts ),                           \%wanted, 'the first build adds it to the home of the agent and of the restricted agent' );
    is_deeply( mcp_servers( $bin, %opts ),                           \%wanted, 'a second build adds it again, where a bare add would fail' );
    is_deeply( mcp_servers( $bin, restricted_user => 'test-agent' ), {},       'a build that names no host removes it' );

    my $said = recipe()->render( %G, %opts );
    ok( index( $said, "HOME='$home' claude mcp add" ) < index( $said, 'for p in .claude ' ),                      'before the home goes to the service user' );
    ok( index( $said, "HOME='$restricted' claude mcp add" ) < index( $said, "chown -R 'test-agent:test-agent'" ), 'and to the restricted agent' );
};

done_testing();

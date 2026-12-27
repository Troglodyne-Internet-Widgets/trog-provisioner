package Provisioner::Recipe::claude;

#ABSTRACT: Install claude-code globally, with rtk in front of its Bash tool.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};
use Provisioner::Cookbook();
use Trog::Patterns();

=head1 Provisioner::Recipe::claude

=head2 CONFIGURATION

    somedomain:
        claude:

    # Or with a version of rtk to pin:
    somedomain:
        claude:
            rtk_version: "v0.49.0"

    # Or with the time in two zones on the status line:
    somedomain:
        claude:
            statusline_clocks:
                - { zone: "America/Chicago", label: "Chicago" }
                - { zone: "UTC",             label: "UTC" }

    # Or with the perldoc index that the CPAN mirror serves:
    somedomain:
        claude:
            perldoc_host: "cpan.test.test"

    # Or with a GitHub bot that the agent acts as, and the reviewer of its
    # pull requests:
    somedomain:
        claude:
            github_user:  "yourname-bot"
            github_token: "secret:github/yourname-bot/password"
            git_email:    "bot@example.test"
            pr_assignee:  "yourname"

=head2 DESCRIPTION

Install claude-code globally with C<npm>, if the guest has no C<claude> command.

The recipe also installs F<.claude/settings.json> in the directory of the
domain under C<install_dir>.  The settings enable the perl-slop and
C<simple-english> plugins on every guest.  They enable more plugins when the
domain runs the C<perl> or C<perllsp> recipe.  Each enabled plugin comes with
the marketplace that publishes it.  C<plugins> is the list.

The recipe also installs each plugin, in each home that it makes.  The settings
alone are not enough: a session clones the marketplaces that they declare, but
only an interactive one offers to install the plugins, and a C<claude -p> run
has nobody to accept.  C<claude plugin install> adds the marketplace of the
plugin and installs it, and needs no login.  Run again, it says that the plugin
is already installed, and exits 0.

The recipe salvages F<.claude.json> and the login from that directory on the
old guest, and the memories that the agent saved, but not its transcripts.  See
C<remote_prepare>.

SLOP in the ice machine.

The directory of the domain is the C<HOME> of the agent, so these are the
settings of the user, which apply wherever a session starts.  The settings of a
project are the wrong place for the two sections below: a repository must not
be able to declare itself trusted, and Claude Code did not read C<autoMode>
from them when this was tested.

=head2 AUTO MODE

Auto mode lets a classifier approve or refuse each action of the agent.  Its
configuration says where the trust boundary is: which organizations,
repositories and hosts belong to the operator.  That is data about the
operator, not about the recipe, so the recipe ships none.

To give a domain one, put the value of C<autoMode> in
F<claude.auto-mode.json> in the data directory of the domain.  From a settings
file that already has one:

    jq .autoMode ~/.claude/settings.json > $data_dir/claude.auto-mode.json

C<claude_settings auto-mode> puts it in place of C<autoMode> in the settings on
the guest, and every other key stays.  A domain with no such file gets the
defaults of Claude Code.

=head2 THE INTERFACE

C<tui> goes into the settings as the C<tui> of Claude Code.  C<default>
writes the conversation into the scrollback of the terminal, so the copy mode
of tmux can scroll back through it.  C<fullscreen> draws on the alternate
screen, as an editor does, and tmux sees none of it.  The build installs the
settings file again each time, so a change made with C</tui> on the guest
lasts until the next build.

=head2 TMUX

Each session of the agent tells the tmux window that it runs in what it is
doing.  The settings send these events to F</usr/local/bin/claude-tmux-state>,
which sets the window option C<@claude_state>:

=over 4

=item * C<SessionStart> sends C<idle>, and C<UserPromptSubmit> sends C<working>.

=item * C<PermissionRequest>, and a C<PreToolUse> of C<AskUserQuestion>, send
C<blocked>.  The next C<PostToolUse> of any tool sends C<resume>, which turns
C<blocked> back into C<working> and leaves every other state alone.

=item * C<Stop> sends C<done>, or C<idle> if the window is the one that an
attached client is looking at.

=item * C<SessionEnd> sends C<clear>, which removes the option.

=back

C<blocked> and C<done> also ring the bell in the pane.  Outside tmux the hook
does nothing.

F</etc/tmux.conf.d/claude.conf> draws the state after the name of the window:
a red dot while working, a white C<!> on red while blocked, and a yellow check
when done and not yet seen.  To look at a finished window marks it seen.  It
also flags a window that rings the bell, and binds prefix C<O> to a list of
every window with its state and the time that the state began.  Its
C<window-status-format> also draws the badge of a build, which
L<Provisioner::Recipe::trogrunner/TMUX> defines.
F</etc/tmux.conf> sources every file in F</etc/tmux.conf.d>.  tmux reads
F<~/.tmux.conf> after it, so the dotfiles that
L<Provisioner::Recipe::adminconfig> copies keep their bindings, and a setting
in them wins over this file.  The recipe installs tmux.  The badges need tmux
3.2 or later.

The hook calls the tmux server of the pane through C<$TMUX>.  So it reaches
only a server of the account that runs claude, which is the ordinary case of a
pane where you run claude yourself.

=head2 THE STATUS LINE

F</usr/local/bin/claude-statusline> prints two lines under the prompt.  The
first names the model, the effort when it is not medium, the directory, the
branch with its staged and changed files, the worktree, the session or the
agent, and the date with the time in each zone of C<statusline_clocks>.  The
second shows how full the context is, the five hour and the seven day limits
with the time to their reset, the cost, the duration and the share of input
read from the cache.  When the context reaches C<compact_warn_at>, it starts
with a warning to compact.  It asks git at most once in five seconds for each
session.

The restricted agent gets neither the hooks nor the status line.  Nobody
watches it in tmux.

=head2 THE CHECKOUTS OF ADMINCODE

On a guest that also runs L<Provisioner::Recipe::admincode>, each repository
that it clones becomes an entry of C<permissions.additionalDirectories>, which
is what C</add-dir> saves.  So the agent can read and write any of them,
wherever its session starts.  The admincode fragment queues C<claude_settings
add-repos> as a postrun task, because it knows the C<basedir>, and this target
can run after its own.

That entry does not load the skills of a checkout.  The C<claude> function that
admincode gives the admin does.  L<Provisioner::Recipe::admincode> says how.

=head2 A BOT FOR THE AGENT

GitHub tells nobody of what they did themselves.  So a pull request that the
agent opens with the login of the operator never reaches the inbox of the
operator.  With C<github_user>, C<github_token> and C<git_email>, the agent acts
as a bot of its own:

=over 4

=item * L<Provisioner::Recipe::github> writes the login of the bot into
F<.claude/gh> in the directory of the domain, for the service C<user>, who runs
the agent.  The login that the account has in F<~/.config/gh> stays its own.

=item * The settings give each command of the agent an C<env>.  C<GH_CONFIG_DIR>
names that directory, the four C<GIT_AUTHOR_*> and C<GIT_COMMITTER_*> variables
name the bot, and C<GIT_CONFIG_*> makes git reach C<git@github.com:> over https.
So a push goes with the token of the bot through the credential helper of gh,
and not with the ssh key of the admin.

=item * C<pr_assignee> becomes C<PERL_SLOP_ASSIGNEE>, which the perl-slop plugin
holds each C<gh pr create> of the agent to.  A pull request from the bot that is
assigned to the operator reaches the inbox of the operator.

=back

A domain that runs L<Provisioner::Recipe::koan> logs its own bot in through
C<github>, so it names none here.

=head2 PERLDOC

With C<perldoc_host>, each home of an agent gets the MCP server of
L<Provisioner::Recipe::perldocmcp> on that guest, as the server C<perldoc> of
the scope C<user>.  So every session on the guest can search the POD of every
distribution on the CPAN mirror, from one index that every guest shares.  The
URL is C<https://>, the name of that guest, and the C<path> of its
C<perldocmcp>.  That guest needs a certificate that Claude Code trusts.

C<perldoc_host> must name a domain of this installation that runs
C<perldocmcp>, or C<enrich> dies.  A guest that builds before that guest is up
still builds: the agent asks the server only when a session starts.

The fragment removes the server C<perldoc> from each home before it adds it,
because C<claude mcp add> fails on a name that is already there.  So a change
of the host reaches the guest on the next build, and a domain that no longer
names one loses the server.  The recipe does not install the C<perldoc> plugin,
which would give each session a second server of that name.

=head2 A RESTRICTED AGENT

A program that runs claude unattended, such as L<Provisioner::Recipe::clod>,
can run it as an account of its own, so that the agent cannot read what the
program holds: a process can read F</proc/$pid/environ> of every process of
its own account.  With C<restricted_user>, the recipe makes that account, and
a second home for it, C<restricted_home>: F<agents/E<lt>nameE<gt>> in the
directory of the domain.

The account is a system account with C<nologin> and a group of the same name.
The data recipe makes the directory of the domain C<0750>, so an ACL lets the
account pass through it, and it cannot list it.  Each path under it is then
open to the account only as far as its own mode allows.
Its home gets the same plugins and the same rtk hook, but none of the C<env> of
L</A BOT FOR THE AGENT> and no auto mode.  Its agent does what the program that
runs it allows, and it must not act as the bot.  Its git configuration sets
C<safe.directory> to C<*>, because it works in checkouts that the program owns,
and git refuses to work in a repository that another account owns.  The recipe
salvages nothing of that home.

The recipe grants the account nothing.  The program that runs claude as it
needs a sudo rule for that, which the recipe of the program writes.

=head2 INSTRUCTIONS OF THE OPERATOR

The global F<CLAUDE.md> of a home holds instructions that apply to every
session, in every project.  Like the auto mode configuration, they are data
about the operator, so the recipe ships none.

To give a domain some, write them in markdown to F<claude.CLAUDE.md> in the
data directory of the domain.  C<claude_settings instructions> copies that file
to F<.claude/OPERATOR.md> in the home of the agent, and in the home of the
restricted agent if there is one.  It adds C<@OPERATOR.md> to the
F<CLAUDE.md> beside it, which imports the file.  C<rtk init> writes that
F<CLAUDE.md> with an import of its own, so the command runs after it, and the
F<CLAUDE.md> keeps both.  A domain with no such file gets no F<OPERATOR.md>.

If you delete the file later, a guest that already has F<OPERATOR.md> keeps it
until the guest is built again.

=head2 WORKTREES

Every home of an agent also gets F<.claude/WORKTREES.md>, which its
F<CLAUDE.md> imports as it imports F<OPERATOR.md>.  The recipe ships this file,
because it follows from the guest and not from the operator.  Every session on
a guest gets the same checkouts, so two sessions in one checkout edit and commit
over each other.  The file tells an agent to do all of its work in a git
worktree of its own, to leave the main checkout alone, and to remove the
worktree after its branch merges.  A run of App::Clod already starts in a
worktree, and the file tells the agent to work there.

=head2 REBOOTS

The recipe installs a reboot check that holds a reboot while any process
named C<claude> runs on the guest, whoever runs it.  A reboot ends a session in
the middle of its work.  The check counts a session that waits at its prompt
too, so a session that nobody closes holds every reboot until somebody closes
it.  F<reboot_if_needed> logs the hold once an hour, with the count.  See
Reboot checks in L<Provisioner::Recipe>.

=head2 RTK

L<rtk|https://github.com/rtk-ai/rtk> filters the output of a shell command
before the agent reads it, which is most of what an agent spends its context
on.  It goes in as the C<.deb> that its release publishes, so the binary is one
file in F</usr/bin> that every account on the guest can run, and C<dpkg> knows
which version is there.

C<rtk init -g --auto-patch> registers it: a C<PreToolUse> hook on the Bash tool
that rewrites a command to C<rtk E<lt>commandE<gt>>.  The C<--auto-patch> is
what makes it answer its own questions -- the interactive form asks two, and a
makefile has nobody to answer them.

It runs B<after> the settings file is installed, because it edits that file:
it adds its hook to the JSON that is already there and leaves the enabled
plugins alone.  Run again it says the hook is already present and changes
nothing, so a second provision costs nothing.  Installing it the other way
round would work once and then be overwritten by the next build.

=head1 METHODS

=head2 $recipe->args()

The schema of the options, none of which is required: C<rtk_version>; the bot
in C<github_user>, C<github_token>, which is secret, C<git_email> and
C<pr_assignee>; C<tui>, C<default> or C<fullscreen>; the status line in
C<statusline_clocks>, a list of objects of C<zone> and C<label>, and
C<compact_warn_at>; C<restricted_user>; and C<perldoc_host>.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

# A zone of the tz database, and the name that the status line shows for it.
# Each goes into a quoted word of the status line script, which splits the two
# at the =, so neither has a quote, a space or an =.
my $TIME_ZONE   = qr/\A [[:alnum:]_+\/-]+ \z/;
my $CLOCK_LABEL = qr/\A [[:alnum:]_.-]+ \z/;

sub args {
    return (
        type       => 'object',
        properties => {
            rtk_version => {
                type        => 'string',
                default     => 'v0.49.0',
                description => 'The rtk release to install, as its tag.  The .deb of that release is what goes on the guest.',
            },

            # Each of these goes into the JSON of the settings and into a quoted
            # string of the guest test, so each is held to characters that need
            # no quoting in either.
            github_user  => { type => 'string', pattern    => "$Trog::Patterns::GITHUB_LOGIN", description => 'The GitHub account of a bot that the agent acts as.  See A BOT FOR THE AGENT.' },
            github_token => { type => 'string', 'x-secret' => 1,                               description => 'A personal access token for that account.' },
            git_email    => { type => 'string', pattern    => "$Trog::Patterns::COMMIT_EMAIL", description => 'The address that the commits of the bot carry.  GitHub links a commit to the account that has this address.' },
            pr_assignee  => { type => 'string', pattern    => "$Trog::Patterns::GITHUB_LOGIN", description => 'The login that each pull request of the agent is assigned to, as PERL_SLOP_ASSIGNEE.' },

            tui => {
                type        => 'string',
                enum        => [qw{default fullscreen}],
                default     => 'default',
                description => 'The interface of Claude Code on the guest.  default keeps the scrollback of the terminal, which the copy mode of tmux needs.  fullscreen draws on the alternate screen, so tmux sees none of the conversation.',
            },

            statusline_clocks => {
                type        => 'array',
                default     => [],
                description => 'The time zones whose time the status line shows, in this order.  See THE STATUS LINE.',
                items       => {
                    type       => 'object',
                    required   => [qw{zone label}],
                    properties => {
                        zone  => { type => 'string', pattern => "$TIME_ZONE",   description => 'A zone of the tz database, such as America/Chicago or UTC.' },
                        label => { type => 'string', pattern => "$CLOCK_LABEL", description => 'The name that the status line shows before the time.' },
                    },
                },
            },
            compact_warn_at => {
                type        => 'integer',
                minimum     => 0,
                default     => 700_000,
                description => 'The status line warns to compact when the context reaches this many tokens.  0 never warns.',
            },

            perldoc_host => {
                type        => 'string',
                format      => 'hostname',
                'x-weak'    => 1,
                description => 'A guest that runs perldocmcp, whose MCP server each home of an agent gets as perldoc.  See PERLDOC.',
            },

            restricted_user => {
                type        => 'string',
                pattern     => "$Trog::Patterns::ACCOUNT_NAME",
                description => 'An account to make, with a home and settings of its own, that a program runs claude as.  See A RESTRICTED AGENT.',
            },
        },
    );
}

=head2 $recipe->required_recipes(%opts)

C<github>, for the login of the bot, when the domain names one.  It names no
C<account>, so the login goes to the account that C<github> defaults to: the
service C<user>, or the admin on a domain that names none.

Returns the pair C<github> and a code reference that takes the options of this
recipe and returns those of C<github>, or nothing when C<github_user> is not
set.

    my %required = $recipe->required_recipes( github_user => 'test-bot' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    return if !$opts{github_user};

    return (
        github => sub {
            my (%given) = @_;
            return (
                github_user  => $given{github_user},
                github_token => $given{github_token},
                config_dir   => $self->bot_config_dir(%given),
            );
        },
    );
}

=head2 $recipe->bot_config_dir(%opts)

Where the login of the bot goes: F<.claude/gh> in the directory of the domain.
C<%opts> gives C<install_dir> and C<domain>.

Returns the path, as a string.

    my $dir = $recipe->bot_config_dir( install_dir => '/opt', domain => 'test.test' );

=cut

sub bot_config_dir {
    my ( $self, %opts ) = @_;
    return "$opts{install_dir}/$opts{domain}/.claude/gh";
}

=head2 $recipe->restricted_home(%opts)

The home of C<restricted_user>: F<agents/E<lt>restricted_userE<gt>> in the
directory of the domain.  C<%opts> gives C<install_dir>, C<domain> and
C<restricted_user>.

Returns the path, as a string.

    my $home = $recipe->restricted_home( install_dir => '/opt', domain => 'test.test', restricted_user => 'agent' );

=cut

sub restricted_home {
    my ( $self, %opts ) = @_;
    return "$opts{install_dir}/$opts{domain}/agents/$opts{restricted_user}";
}

=head2 $recipe->plugins(%opts)

The plugins that a guest with the recipes in C<modules> gets.  Each is a hash:
C<name>, the plugin; C<marketplace>, the name of the marketplace that publishes
it; and C<repo>, the GitHub repository of that marketplace.  Every guest gets
perl-slop and C<simple-english>.  A guest with C<perllsp> also gets
C<perlnavigator>, and a guest with C<perl> gets C<perl-development>.

Returns the plugins, as a list of hash references.

    my @plugins = $recipe->plugins( modules => [qw{claude perl}] );

=cut

sub plugins {
    my ( $self, %opts ) = @_;
    my %runs = map { $_ => 1 } @{ $opts{modules} // [] };

    return (
        ( $runs{perllsp} ? { name => 'perlnavigator',    marketplace => 'claude-code-perlnavigator', repo => 'yuji-hatakeyama/claude-code-perlnavigator' } : () ),
        ( $runs{perl}    ? { name => 'perl-development', marketplace => 'perigrin-marketplace',      repo => 'perigrin/claude-plugins-marketplace' }       : () ),
        { name => 'perl-slop',      marketplace => 'troglodyne-marketplace', repo => 'Troglodyne-Internet-Widgets/claude-plugins-marketplace' },
        { name => 'simple-english', marketplace => 'simple-english',         repo => 'AminBlg/SimpleEnglish' },
    );
}

=head2 $recipe->enrich(%opts)

Adds C<gh_config_dir>, the directory of C<bot_config_dir>, when the domain
names a bot.  Dies when it names only some of C<github_user>, C<github_token>
and C<git_email>.

Adds C<plugins>, the list that the method C<plugins> returns, which the settings and the
fragment both read, so that a plugin that is enabled is also installed.

Adds C<restricted_home> when the domain names a C<restricted_user>.  Dies when
that is the service C<user> or the admin, because the point of the account is
that it is neither.

Adds C<perldoc_url>, the URL of the MCP server, when the domain names a
C<perldoc_host>.  Dies when that is not a domain of this installation that runs
C<perldocmcp>, because nothing else says that it serves an index, or at which
path.

Returns C<%opts>, with C<plugins> added as an array reference, and
C<gh_config_dir>, C<restricted_home> and C<perldoc_url> added as strings where
they apply.

    my %opts = $recipe->enrich( install_dir => '/opt', domain => 'test.test', modules => ['claude'] );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    my $given = grep { defined $opts{$_} } qw{github_user github_token git_email};
    die "claude: github_user, github_token and git_email go together.  Without one of them the bot cannot log in, or its commits name nobody.\n"
      if $given && $given != 3;

    $opts{gh_config_dir} = $self->bot_config_dir(%opts) if $given;
    $opts{plugins}       = [ $self->plugins(%opts) ];

    if ( defined $opts{restricted_user} ) {
        my %taken = map { $_ => 1 } grep { defined } @opts{qw{user admin_user}};
        die "claude: restricted_user $opts{restricted_user} is an account that already runs things here.  It must be an account of its own.\n"
          if $taken{ $opts{restricted_user} };
        $opts{restricted_home} = $self->restricted_home(%opts);
    }

    if ( defined $opts{perldoc_host} ) {
        my $host = $opts{perldoc_host};
        my $mcp  = Provisioner::Cookbook->configures($host) ? Provisioner::Cookbook->domain_config($host) : {};
        die "claude: perldoc_host $host is no domain of this installation that runs perldocmcp, so nothing says that it serves an index.\n"
          unless exists $mcp->{perldocmcp};

        my %default = Provisioner::Cookbook->defaults('perldocmcp');
        $opts{perldoc_url} = "https://$host" . ( ( $mcp->{perldocmcp} // {} )->{path} // $default{path} );
    }
    return %opts;
}

=head2 $recipe->fetch_hosts()

Where the rtk release comes from.  The npm registry is not here: the C<perl>
and C<nvm> recipes name it, and this one installs through whatever npm is
configured with.

Returns the host names, as a list of strings.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    return qw{github.com};
}

=head2 $recipe->cache_classes()

The classes for a GitHub release, so that a cache keeps the C<.deb> rather than
fetching it once per guest.

Returns the classes, as C<github_release_classes()> of L<Provisioner::Recipe> returns
them.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    my ($self) = @_;
    return $self->github_release_classes();
}

=head2 $recipe->template_files()

The settings, the settings of the restricted agent, the two scripts of tmux
and of the status line, the configuration of tmux, the rule about worktrees,
the same on every guest, and the reboot check.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'claude.settings.json.tt'            => 'claude.settings.json',
        'claude.restricted.settings.json.tt' => 'claude.restricted.settings.json',
        'claude.tmux-state.sh.tt'            => 'claude-tmux-state',
        'claude.statusline.sh.tt'            => 'claude-statusline',
        'claude.tmux.conf.tt'                => 'claude.tmux.conf',
        'claude.WORKTREES.md.tt'             => 'claude.WORKTREES.md',
        'claude.reboot-check.tt'             => 'claude-reboot-check',
    );
}

=head2 $recipe->remote_prepare($install_dir, $domain)

Copies the F<memory/> directory of each project under F<.claude/projects> into
F<.claude-memory-salvage>, beside it in the directory of the domain, and
nothing else, so that C<remote_files> fetches the memories and not the rest of
that directory.  The rest is the transcript of every session and the output of
its tools: hundreds of megabytes, and whatever passed through a session, secrets
included.  It names what to keep, because a salvage can only exclude, and an
exclude list lets through whatever Claude Code starts to keep there next.

It also copies F<.claude.json> and F<.claude/.credentials.json> into
F<.claude-state-salvage>, because C<remote_files> salvages directories, not
files.  F<.claude.json> names the account, but the tokens of the login are in
F<.credentials.json>.  Without them, a rebuilt guest knows who logged in and
asks for the login again.

The commands are rsync and not an installed script, so that it also runs on a
guest built before this recipe salvaged memories.  Every guest has rsync,
because the salvage itself runs it there.  On a guest with no
F<.claude/projects>, or no F<.claude> at all, it stages nothing and succeeds,
and the same goes for a guest with no F<.claude.json> or no
F<.credentials.json>.  A staged copy of any of them that is gone from the
guest goes from the staging directory too.

=over 4

=item install_dir - Str - the directory that holds the directory of each domain

=item domain - Str - the domain

=back

Returns the three shell commands, as a list of strings.

    my @commands = $recipe->remote_prepare( '/opt', 'test.test' );

=cut

sub remote_prepare {
    my ( $self, $install_dir, $domain ) = @_;
    my $home = "$install_dir/$domain";

    # No slash after projects, because --delete-missing-args covers only a
    # source that names a file or directory, not the contents of one.  The
    # include of /projects itself, because rsync takes a missing source for a
    # file, and the exclude of everything else would keep its copy.  The test
    # of .claude, because rsync fails when the parent of a source is missing,
    # as on a guest whose build stopped before this recipe ran.
    my $staged = "$home/.claude-memory-salvage";
    my $state  = "$home/.claude-state-salvage";
    return (
        "if [ -d '$home/.claude' ]; then rsync -a --delete --delete-missing-args --prune-empty-dirs --include='/projects' --include='*/' --include='/projects/*/memory/***' --exclude='*' '$home/.claude/projects' '$staged/'; else mkdir -p '$staged' && rm -rf '$staged/projects'; fi",
        "rsync -a --delete-missing-args '$home/.claude.json' '$state/'",
        "if [ -d '$home/.claude' ]; then rsync -a --delete-missing-args '$home/.claude/.credentials.json' '$state/'; else rm -f '$state/.credentials.json'; fi",
    );
}

=head2 $recipe->remote_files($install_dir, $domain)

The two staging directories that C<remote_prepare> fills, salvaged to
F<claude/memory/> and F<claude/state/>.

=over 4

=item install_dir - Str - the directory that holds the directory of each domain

=item domain - Str - the domain

=back

Returns a list of pairs, from each path on the guest to where its salvage goes.

    my %path_map = $recipe->remote_files( '/opt', 'test.test' );

=cut

sub remote_files {
    my ( $self, $install_dir, $domain ) = @_;
    return (
        "$install_dir/$domain/.claude-memory-salvage/" => 'claude/memory/',
        "$install_dir/$domain/.claude-state-salvage/"  => 'claude/state/',
    );
}

=head2 $recipe->restores(%opts)

The salvaged memories go back to F<.claude/projects>, F<.claude.json> to the
directory of the domain, and F<.credentials.json> to F<.claude>.  The two files
get mode 0600, because they hold the account state and the login of whoever
runs Claude Code there.  All three belong to the service C<user>, whose
C<HOME> the directory of the domain is, and to the group of the admin.  On a
domain that names no service user, they belong to the admin.  On a guest that
already has any of them, C<restore_state> keeps it.

Returns a list of pairs, from each path on the guest to a hash reference of
C<from>, C<owner> and, for the two files, C<mode>.

    my %restores = $recipe->restores( install_dir => '/opt', domain => 'test.test', admin_user => 'admin' );

=cut

sub restores {
    my ( $self, %opts ) = @_;
    my ( $install_dir, $domain, $admin_user ) = @opts{qw{install_dir domain admin_user}};

    # user falls back to admin_user as validate does, because required_recipes
    # asks for this before validation.
    my $user = $opts{user} // $admin_user;

    return (
        "$install_dir/$domain/.claude/projects"          => { from => "$install_dir/$domain/claude/memory/projects",         owner => "$user:$admin_user" },
        "$install_dir/$domain/.claude.json"              => { from => "$install_dir/$domain/claude/state/.claude.json",      owner => "$user:$admin_user", mode => '0600' },
        "$install_dir/$domain/.claude/.credentials.json" => { from => "$install_dir/$domain/claude/state/.credentials.json", owner => "$user:$admin_user", mode => '0600' },
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest: F<claude.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{claude.tt};
}

1;

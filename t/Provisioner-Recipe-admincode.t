#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-admincode.t - which guests smoke the Perl repositories they check out

=cut

use Test::More;
use Test::NoWarnings;
use File::Temp qw{tempdir};
use File::Path();
use File::Slurper::Temp();
use IPC::Run3();

use FindBin;
use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();
use Provisioner::Packager();

my %COMMON = (
    domain      => 'code.test.test',
    install_dir => '/opt/domains',
    admin_user  => 'someadmin',
    script_dir  => '/root/bin',
    basedir     => 'src',
    repos_from  => [ { api_url => 'https://bogus.test.test/api', token => 'bogus', repos_for => ['bogus'] } ],
);

# A fresh recipe per case: validated() memoises onto the object, so a second
# render through the same one answers with the first one's options.
sub fresh {
    return Provisioner::Cookbook->load( 'admincode', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
}

# The smoke runs cpan_install, which installs into the perl that the perl recipe
# builds.  perllsp does not require that recipe, so a guest can have it alone.
subtest 'the checkouts are smoked only on a guest that builds a perl' => sub {
    my $alone = fresh()->render( %COMMON, modules => [qw{admincode perllsp}] );
    unlike( $alone, qr/smoke_perl_modules/, 'a guest with perllsp and no perl queues no smoke' );

    my $built = fresh()->render( %COMMON, modules => [qw{admincode perl perllsp}] );
    like( $built, qr/smoke_perl_modules/, 'a guest with the perl recipe does' );

    # The words that the smoke gets, out of the quotes of queue_postrun_task.
    my @queued  = map { [ split ' ' ] } $built =~ m{^/root/bin/queue_postrun_task[ ]"([^"]+)"$}mg;
    my ($smoke) = grep { $_->[0] =~ m{/smoke_perl_modules[.]pl\z} } @queued;
    my $flag    = '--install-command=';
    my @install = map { substr( $_, length $flag ) } grep { index( $_, $flag ) == 0 } @$smoke;
    is_deeply( \@install, [ Provisioner::Packager->named('deb')->install_command ], 'it installs system packages with the install command of the packager of the guest, word by word' );
    is_deeply(
        [ @$smoke[ 1 .. 2 ] ],
        [qw{--conformance-command=/opt/perl5/current/bin/perl --conformance-command=/opt/perl5/current/bin/conformance}],
        'asks conformance under the perl that it went into'
    );
    is_deeply( $queued[-2], [qw{/root/bin/cpan_install --notest install Dist::Conformance}], 'which goes into the perl just before the smoke' );
};

# A clone can run podman as the admin, as App-Clod builds its replica.
subtest 'the admin may run rootless podman, before the smoke runs the tests of a clone' => sub {
    my $queued = '/root/bin/queue_postrun_task /root/bin/rootless_podman someadmin';
    my $alone  = fresh()->render( %COMMON, modules => [qw{admincode}] );
    ok( index( $alone, $queued ) >= 0, 'every guest lets the admin run it, after the targets' ) or diag $alone;

    my $built = fresh()->render( %COMMON, modules => [qw{admincode perl}] );
    my $at    = index( $built, $queued );
    ok( $at >= 0 && $at < index( $built, 'smoke_perl_modules' ), 'and the postrun does it before the smoke' ) or diag $built;
};

# The git recipe scans these for their ssh host keys, and a host that serves
# no ssh gives it nothing, so its guest test fails.
subtest 'the host keys it asks git for are those of the host that serves ssh' => sub {
    my %git       = fresh()->required_recipes();
    my $hosts_for = sub {
        my (@urls) = @_;
        my %given  = ( admin_user => 'someadmin', repos_from => [ map { { api_url => $_ } } @urls ] );
        my %asked  = $git{git}->(%given);
        return $asked{accounts}{someadmin}{hosts};
    };

    is_deeply( $hosts_for->('https://api.github.com/'),                                   ['github.com'],                    'GitHub serves ssh from github.com, not from its API host' );
    is_deeply( $hosts_for->('https://git.test.test/api/v1'),                              ['git.test.test'],                 'a forge that serves both from one host is asked about that host' );
    is_deeply( $hosts_for->('https://ghe.test.test/api/v3'),                              ['ghe.test.test'],                 'and so is GitHub Enterprise' );
    is_deeply( $hosts_for->( 'https://api.github.com/', 'https://git.test.test/api/v1' ), [ 'github.com', 'git.test.test' ], 'each api_url for itself' );
};

# The settings file is the claude recipe's, and its target can run after this
# one, so the clones are added once every target is done.
subtest 'the checkouts are working directories of the agent only on a guest that runs claude' => sub {
    my $alone = fresh()->render( %COMMON, modules => [qw{admincode}] );
    unlike( $alone, qr/claude_settings/, 'a guest without claude leaves its settings alone' );

    my $with   = fresh()->render( %COMMON, modules => [qw{admincode claude}] );
    my $queued = 'queue_postrun_task /root/bin/claude_settings add-repos /opt/domains/code.test.test/src /opt/domains/code.test.test/.claude/settings.json';
    ok( index( $with, $queued ) >= 0, 'a guest with it adds the basedir clones to the settings of the agent, after every target' ) or diag $with;
};

# Claude Code loads the skills of a checkout only for --add-dir, so this runs
# the function that the recipe writes, with a claude that prints what it got.
subtest 'claude gets --add-dir for every clone that has skills, on a guest that runs claude' => sub {
    my $root = tempdir( CLEANUP => 1 );
    foreach my $dir (qw{one/.git one/.claude/skills .github/.git .github/.claude/skills noskills/.git notarepo/.claude/skills}) {
        File::Path::make_path("$root/code.test.test/src/$dir");
    }
    File::Path::make_path( "$root/other.test.test/src/two/.git", "$root/other.test.test/src/two/.claude/skills" );

    # Real clones, because the function asks git whether a clone is a fork.
    foreach my $mark ( [qw{forked true}], [qw{own false}] ) {
        my ( $name, $value ) = @$mark;
        my $clone = "$root/code.test.test/src/$name";
        foreach my $git ( [ qw{git init -q}, $clone ], [ qw{git -C}, $clone, qw{config admincode.fork}, $value ] ) {
            IPC::Run3::run3( $git, \undef, \my $out, \my $err );
            die "@$git: $err" if $?;
        }
        File::Path::make_path("$clone/.claude/skills");
    }

    my $bin = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$bin/claude", qq{#!/bin/sh\nprintf '%s\\n' "\$@"\n} );
    chmod 0755, "$bin/claude";

    my @sources;
    foreach my $domain (qw{code.test.test other.test.test}) {
        my $dir     = tempdir( CLEANUP => 1 );
        my @written = fresh()->generate_files( $dir, %COMMON, domain => $domain, install_dir => $root, modules => [qw{admincode claude}] );
        is_deeply( \@written, ['admincode.claude.bash'], "the recipe writes the function for $domain" );
        push( @sources, "$dir/admincode.claude.bash" );
    }

    my $run = sub {
        my (@files) = @_;
        my $script = join( q{}, map { ". '$_'\n" } @files ) . "PATH='$bin':\$PATH claude --resume\n";
        IPC::Run3::run3( [ 'bash', '-c', $script ], \undef, \my $out, \my $err );
        is( $err, q{}, 'and bash says nothing about it' );
        return [ split /\n/, $out ];
    };

    my @one = map { ( '--add-dir', "$root/code.test.test/src/$_" ) } qw{one .github own};
    is_deeply( [ sort @{ $run->( @sources[ 0, 0 ] ) } ], [ sort @one, q{--resume} ], q{each clone of the basedir with skills, dotted ones too, once each however often .bashrc runs, and the arguments of the caller, but no clone without skills, no skills outside a clone, and no clone that git marks as a fork} ) or diag explain $run->( @sources[ 0, 0 ] );
    is_deeply( [ sort @{ $run->(@sources) } ], [ sort @one, '--add-dir', "$root/other.test.test/src/two", '--resume' ], 'and the clones of a second domain on the machine as well as the first' );

    my $alone = tempdir( CLEANUP => 1 );
    is_deeply( [ fresh()->generate_files( $alone, %COMMON, modules => [qw{admincode}] ) ], [], 'a guest without claude gets no function' );
    unlike( fresh()->render( %COMMON, modules => [qw{admincode}] ), qr/bashrc/, 'and its .bashrc is left alone' );
};

# The fragment hands the file that the subtest above runs to bashrc_d, which
# t/bashrc_d.t tests.
subtest 'the admin gets the function in ~/.bashrc.d' => sub {
    my $with = fresh()->render( %COMMON, modules => [qw{admincode claude}] );
    ok( index( $with, "/root/bin/bashrc_d someadmin 50-admincode-code.test.test admincode.claude.bash\n" ) >= 0, 'one file per domain, named for it' ) or diag $with;
};

subtest 'the extra packages install at first boot, with the rest' => sub {
    my @deps = fresh()->deps( extra_pkgs => [qw{tig tmux}] );
    ok( ( grep { $_ eq 'tig' } @deps ) && ( grep { $_ eq 'tmux' } @deps ), 'the extra_pkgs of the operator are deps' );
    ok( ( grep { $_ eq 'git' } fresh()->deps() ),                          'and with none, what the clone needs still is' );
};

# make runs the lines of the token, with a sudo that keeps what repos_for would
# have got and exits as told.
subtest 'the token reaches repos_for on stdin, and is gone afterwards whether repos_for succeeds or fails' => sub {
    my $root = tempdir( CLEANUP => 1 );
    File::Path::make_path("$root/code.test.test/src");

    my $bin = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$bin/sudo", qq{#!/bin/sh\nprintf '%s\\n' "\$@" > '$root/argv'\ncat > '$root/stdin'\nexit "\$FAKE_STATUS"\n} );
    chmod 0755, "$bin/sudo";

    my %repo     = ( api_url => 'https://bogus.test.test/api', token => 'tok-bogus', repos_for => [qw{alice some-org}] );
    my $fragment = fresh()->render( %COMMON, install_dir => $root, repos_from => [ \%repo ], modules => [qw{admincode}] );
    my @lines    = grep { index( $_, '.repos_for.token' ) >= 0 } split /\n/, $fragment;
    File::Slurper::Temp::write_text( "$root/Makefile", "all:\n" . join( q{}, map { "\t$_\n" } @lines ) );

    my $token = "$root/code.test.test/.repos_for.token";
    foreach my $status ( 0, 3 ) {
        unlink "$root/argv", "$root/stdin";
        local $ENV{PATH}        = "$bin:$ENV{PATH}";
        local $ENV{FAKE_STATUS} = $status;
        my $said;
        IPC::Run3::run3( [ qw{make -s -C}, $root ], \undef, \$said, \$said );
        my $made = $?;

        is( !!$made, !!$status, "repos_for exiting $status: make " . ( $status ? 'fails' : 'succeeds' ) ) or diag $said;
        ok( !-e $token, "repos_for exiting $status: the token file is gone" )                             or diag $fragment;

        open( my $fh, '<', "$root/stdin" ) or BAIL_OUT("sudo was never run: $!");
        my $got = do { local $/; <$fh> };
        close($fh) or die "Cannot close what sudo read: $!";
        is( $got, 'tok-bogus', "repos_for exiting $status: repos_for got the token on stdin" );
    }

    open( my $fh, '<', "$root/argv" ) or BAIL_OUT("sudo kept no arguments: $!");
    chomp( my @argv = <$fh> );
    close($fh)                                                                                                                           or die "Cannot close the arguments of sudo: $!";
    is_deeply( [ @argv[ -3 .. -1 ] ], [qw{https://bogus.test.test/api alice some-org}], 'one run of repos_for asks about every entity' ) or diag explain \@argv;
};

subtest 'the gh login of the admin is salvaged from the home of the admin' => sub {
    my $class = Provisioner::Cookbook->load('admincode');

    is_deeply( { $class->remote_files( '/opt/domains', 'code.test.test', admin_user => 'someadmin' ) }, { '/opt/domains/code.test.test/.config/gh/' => 'admincode/gh/' }, 'from the directory of the domain, when the admin runs it' );
    is_deeply( { $class->remote_files( '/opt/domains', 'code.test.test', admin_user => 'someadmin', user => 'svc' ) }, { '/home/someadmin/.config/gh/' => 'admincode/gh/' }, 'and from /home of the admin when a service user runs it' );
    is_deeply(
        { $class->remote_files( '/opt/old', 'code.test.test', admin_user => 'someadmin', install_dir => '/opt/domains', admin_home => '/opt/old/code.test.test' ) },
        { '/opt/old/code.test.test/.config/gh/' => 'admincode/gh/' },
        'and from the admin_home that bin/new_config gives, which is under the directory it salvages from'
    );
    is_deeply( [ $class->remote_files( '/opt/domains', 'code.test.test' ) ], [], 'with no admin, it salvages nothing, and does not die' );
};

subtest 'the gh login goes back to the home of the admin, private, with the modes that gh gives it' => sub {
    my $class    = Provisioner::Cookbook->load('admincode');
    my %restores = $class->restores( install_dir => '/opt/domains', domain => 'code.test.test', admin_user => 'someadmin', user => 'svc' );
    is_deeply(
        \%restores,
        { '/home/someadmin/.config/gh' => { from => '/opt/domains/code.test.test/admincode/gh', owner => 'someadmin:someadmin', mode => 'u=rwX,go=', private => 1 } },
        'from where the salvage lands in the directory of the domain'
    );

    my $home = tempdir( CLEANUP => 1 );
    my $from = "$home/admincode/gh";
    my $to   = "$home/.config/gh";
    File::Path::make_path($from);
    File::Slurper::Temp::write_text( "$from/hosts.yml", "github.com: bogus\n" );

    IPC::Run3::run3( [ "$FindBin::Bin/../scripts/restore_state", '--private', $from, $to, '', $restores{'/home/someadmin/.config/gh'}{mode} ], \undef, \my $out, \my $err );
    is( $? >> 8,                                 0,        'restore_state takes the directory' ) or diag $err;
    is( ( stat $to )[2] & oct(7777),             oct(700), 'the directory is 0700' );
    is( ( stat "$to/hosts.yml" )[2] & oct(7777), oct(600), 'and the token in it 0600' );
    ok( !-e $from, 'and the salvage of the token is gone from the directory of the domain' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

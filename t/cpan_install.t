#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

# The script is loaded when the test runs rather than when it compiles, so perl
# sees each of its package variables named once here and calls that a typo.
no warnings qw{once};

=head1 NAME

t/cpan_install.t - scripts/cpan_install: each verb a recipe can declare, into
the perl the perl recipe built

=cut

use Test::More;
use Capture::Tiny    qw{capture};
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use File::Path       qw{make_path};
use Test::MockFile   qw{nostrict};

use Cwd ();
use FindBin;
use FindBin::libs;
use Provisioner::Vars();

my $script = "$FindBin::Bin/../scripts/cpan_install";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

# A perl to install into, found the way the script finds one: the newest under
# the root the perl recipe builds into, which is only a bin and the tools in it.
my $PERL_ROOT = tempdir( CLEANUP => 1 );
my $PERL      = "$PERL_ROOT/perl5.44.0";
make_path("$PERL/bin");
for my $tool (qw{cpanm cpm dzil}) {
    open( my $fh, '>', "$PERL/bin/$tool" ) or die $!;
    close($fh)                             or die "Could not close $PERL/bin/$tool: $!";
    chmod( 0755, "$PERL/bin/$tool" );
}
my $CPANM = "$PERL/bin/cpanm";

# The dzil step tells a checkout that builds with Dist::Zilla by its dist.ini,
# and asks dzil as the account that owns it.  root, because it is the one
# account that every host has.  The perl above is real files, so the mock is
# not strict.
my $dist_ini    = Test::MockFile->file( '/bogus/checkout/dist.ini', q{}, { uid => 0 } );
my $no_dist_ini = Test::MockFile->file('/bogus/old-checkout/dist.ini');
my @AS_OWNER    = ( qw{runuser -u root -- env}, 'HOME=' . ( getpwnam 'root' )[7] );

# cpm, run by that perl, resolving from the index of the mirror alone, working
# in the directory of the run, and without the specs.  --test is added when the
# suites run.
my $CPM_HOME = '/bogus/cpm-home';
my @CPM      = ( "$PERL/bin/perl", "$PERL/bin/cpm", qw{install --global --final-install all --no-color --progress plain --show-build-log-on-failure --resolver}, '02packages,https://www.cpan.org', qw{--no-default-resolvers --home}, $CPM_HOME );

# The same, with the release from that index and its tarball from BackPAN.
my @CPM_BACKPAN = map { $_ eq '02packages,https://www.cpan.org' ? '02packages,https://www.cpan.org/modules/02packages.details.txt.gz,https://backpan.perl.org' : $_ } @CPM;

# One run of cpan_install, with every command it would have run written down
# rather than run.  %capture says what a captured command prints and
# %capture_exit what it exits with, both by its first two words after any
# change of account.
sub install {
    my (%case) = @_;

    local $Trog::Script::CpanInstall::PERL_ROOT = $case{perl_root} // $PERL_ROOT;

    my ( @ran, @path );

    # no_auto: it was loaded from its path above, so there is no module file to load.
    my $cpan_install = Test::MockModule->new( 'Trog::Script::CpanInstall', no_auto => 1 );
    $cpan_install->redefine( cpm_home => sub { return $CPM_HOME } );
    $cpan_install->redefine( run_in   => sub { my ( $dir, @cmd ) = @_; push @ran, [ $dir, @cmd ]; push @path, $ENV{PATH}; return $case{fails} && "@cmd" =~ $case{fails} ? 1 : 0 } );
    $cpan_install->redefine(
        capture_in => sub {
            my ( $dir, @cmd ) = @_;
            push @ran, [ $dir, @cmd ];
            my @words = $cmd[0] eq 'runuser' ? @cmd[ scalar(@AS_OWNER) .. $#cmd ] : @cmd;
            return ( $case{capture_exit}{"@words[0,1]"} // 0, @{ $case{capture}{"@words[0,1]"} // [] } );
        }
    );

    my ( $rc, $died );
    my ( $out, $err ) = capture {
        $rc   = eval { Trog::Script::CpanInstall::main( @{ $case{args} } ) };
        $died = $@;
    };
    $err .= $died if $died;
    return { rc => $rc, ran => \@ran, out => $out, err => $err, path => \@path };
}

subtest 'install: into the newest perl the recipe built' => sub {
    my $r = install( args => [ qw{--notest install Moo Sys::Virt@10.0.0}, 'Moo~>= 2.004' ] );

    is( $r->{rc}, 0, 'it succeeds' );
    is_deeply(
        $r->{ran},
        [ [ undef, $CPANM, qw{--notest Sys::Virt@10.0.0} ], [ undef, @CPM, 'Moo', 'Moo~>= 2.004' ] ],
        'the pin with that perl cpanm first, then the rest with its cpm, each spec handed on as one word'
    );
};

# A distribution that runs perl from PATH while it builds gets the perl that it
# goes into.  FindBin::libs v5.1.5 runs its install tests that way.
subtest 'every install has that perl first on PATH' => sub {
    local $ENV{PATH} = '/bogus/system/bin';
    my $r = install( args => [qw{install Moo Sys::Virt@10.0.0}] );
    is_deeply( $r->{path}, [ ("$PERL/bin:/bogus/system/bin") x 2 ], 'for cpanm and for cpm' );
    is( $ENV{PATH}, '/bogus/system/bin', 'and the PATH of the caller is as it was afterwards' );
};

subtest 'the test suites run unless told not to' => sub {
    my $r = install( args => [ qw{install Moo}, 'Sys::Virt@10.0.0' ] );
    is_deeply( $r->{ran}, [ [ undef, $CPANM, 'Sys::Virt@10.0.0' ], [ undef, @CPM, '--test', 'Moo' ] ], 'cpanm has no --notest, and cpm is asked for the tests it skips by default' );
};

subtest 'installdeps and dzil' => sub {
    my $r = install( args => [qw{--notest installdeps /bogus/app}] );
    is_deeply( $r->{ran}, [ [ '/bogus/app', @CPM, '--top-level-phase', 'configure,build,test,runtime' ] ], 'installdeps is what the distribution says it needs, read by cpm in its directory, without what only an author needs' );

    $r = install(
        args    => [qw{dzil /bogus/checkout}],
        capture => { "$PERL/bin/dzil authordeps" => [ "Dist::Zilla::Plugin::Git\n", "\n" ], "$PERL/bin/dzil listdeps" => ["Moo\n"] },
    );
    is_deeply(
        $r->{ran},
        [ [ '/bogus/checkout', @AS_OWNER, "$PERL/bin/dzil", qw{authordeps --missing} ], [ undef, @CPM, '--test', 'Dist::Zilla::Plugin::Git' ], [ '/bogus/checkout', @AS_OWNER, "$PERL/bin/dzil", qw{listdeps --missing} ], [ undef, @CPM, '--test', 'Moo' ], ],
        'the plugins dist.ini names, then what they say the distribution needs, asked in the checkout as its owner, and installed as root'
    );

    $r = install( args => [qw{dzil /bogus/checkout}] );
    is( scalar( grep { $_->[1] ne 'runuser' } @{ $r->{ran} } ), 0, 'and nothing missing is nothing to install' );

    # What a plugin prints while dzil builds, as TidyAll and Test2 do.
    $r = install(
        args    => [qw{dzil /bogus/checkout}],
        capture => { "$PERL/bin/dzil listdeps" => [ "[tidied]  lib/Bogus.pm\n", "# Seeded srand with seed '20261120' from local date.\n", "Moo\n" ] },
    );
    is_deeply( [ grep { $_->[1] ne 'runuser' } @{ $r->{ran} } ], [ [ undef, @CPM, '--test', 'Moo' ] ], 'a line that names no module is not installed' );
    ok( index( $r->{err}, q{'[tidied]  lib/Bogus.pm', which names no module} ) >= 0, 'and the log says which line it left out' ) or diag $r->{err};

    $r = install( args => [qw{--notest dzil /bogus/old-checkout}] );
    is_deeply( $r->{ran}, [ [ '/bogus/old-checkout', @CPM, '--top-level-phase', 'configure,build,test,runtime' ] ], 'a checkout with no dist.ini, from before its distribution used dzil, is read as installdeps reads it' );
    like( $r->{err}, qr{/bogus/old-checkout[ ]has[ ]no[ ]dist[.]ini}, 'and the log says why dzil was not asked' );
};

subtest 'dzil: an owner with no account, and a dzil that fails says so' => sub {

    # A uid that no account has, as a checkout copied from another host can be.
    my $orphan = Test::MockFile->file( '/bogus/orphan/dist.ini', q{}, { uid => 4_000_000_000 } );
    my $r      = install( args => [qw{dzil /bogus/orphan}] );
    ok( index( $r->{err}, 'no account has uid 4000000000, which owns /bogus/orphan/dist.ini' ) >= 0, 'a dist.ini that no account owns stops the step, naming the uid and the file' ) or diag $r->{err};
    is_deeply( $r->{ran}, [], 'before dzil runs as anyone, root included' );

    $r = install(
        args         => [qw{dzil /bogus/checkout}],
        capture      => { "$PERL/bin/dzil authordeps" => ["Dist::Zilla::Plugin::Git\n"] },
        capture_exit => { "$PERL/bin/dzil listdeps"   => 128 },
    );
    is( $r->{rc}, 128, 'listdeps failing fails the step, with its exit code' );
    like( $r->{err}, qr{dzil[ ]listdeps[ ]--missing[ ]exited[ ]128[ ]in[ ]/bogus/checkout}, 'naming which dzil and where' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)

    $r = install(
        args         => [qw{dzil /bogus/checkout}],
        capture      => { "$PERL/bin/dzil authordeps" => ["Dist::Zilla::Plugin::Git\n"], "$PERL/bin/dzil listdeps" => ["Moo\n"] },
        capture_exit => { "$PERL/bin/dzil authordeps" => 2 },
    );
    is( $r->{rc}, 2, 'authordeps failing fails it too' );
    is_deeply( [ map { $_->[-2] } @{ $r->{ran} } ], ['authordeps'], 'before installing what it printed, or asking listdeps' );
};

subtest 'pin: the version pkg-config reports, asked when it runs' => sub {
    my $r = install( args => [qw{pin libvirt Sys::Virt}], capture => { 'pkg-config --modversion' => ["10.0.0\n"] } );
    is_deeply( $r->{ran}[-1], [ undef, $CPANM, 'Sys::Virt@10.0.0' ], 'the module at that version' );

    $r = install( args => [qw{pin libvirt Sys::Virt}] );
    is( $r->{rc}, 1, 'pkg-config knowing nothing is a failure' );
    like( $r->{err}, qr/pkg-config[ ]knows[ ]no[ ]libvirt/, 'saying so, rather than installing the newest' );

    $r = install( args => [qw{pin libvirt Sys::Virt}], capture => { 'pkg-config --modversion' => ["10.0.0\n"] }, capture_exit => { 'pkg-config --modversion' => 1 } );
    is( $r->{rc},                                            1, 'and so is pkg-config failing, whatever it printed' );
    is( scalar( grep { $_->[1] eq $CPANM } @{ $r->{ran} } ), 0, 'with nothing pinned' );
};

subtest 'test: the prove of that perl, in the checkout' => sub {
    my $r = install( args => [qw{test /bogus/checkout}] );
    is( $r->{rc}, 0, 'it succeeds' );
    is_deeply( $r->{ran}, [ [ '/bogus/checkout', "$PERL/bin/prove", qw{-lvm t} ] ], 'with lib/ on the path, so a checkout that is not built still finds itself' );

    $r = install( args => [qw{test /bogus/checkout}], fails => qr{/prove\b} );
    is( $r->{rc}, 1, 'and a suite that fails is the exit code' );

    # root, because it is the one account that every host has.
    $r = install( args => [qw{--as root test /bogus/checkout}] );
    is_deeply( $r->{ran}, [ [ '/bogus/checkout', qw{runuser -u root -- env}, 'HOME=' . ( getpwnam 'root' )[7], "$PERL/bin/prove", qw{-lvm t} ] ], 'and as the account that --as names, with its home' );

    $r = install( args => [qw{--as bogus-no-such-account test /bogus/checkout}] );
    like( $r->{err}, qr/no[ ]account[ ]is[ ]named[ ]bogus-no-such-account/, 'which must exist' );
    is_deeply( $r->{ran}, [], 'or nothing runs' );

    $r = install( args => [qw{--as root installdeps /bogus/app}] );
    is( $r->{rc}, 2, 'and --as is for the tests alone, because an install goes into the perl that root owns' );
};

subtest 'exit_code: what a child exit status says, the way a shell says it' => sub {
    is( Trog::Script::CpanInstall::exit_code(0),                                 0,   'success' );
    is( Trog::Script::CpanInstall::exit_code($Provisioner::Vars::STATUS_EXIT_2), 2,   'the code it exited with' );
    is( Trog::Script::CpanInstall::exit_code(-1),                                127, 'a command that never ran' );
    is( Trog::Script::CpanInstall::exit_code(9),                                 137, 'a command killed by a signal, rather than a success' );
};

subtest 'which installer: cpm for what the mirror index names, cpanm for what it cannot' => sub {
    my $r = install( args => [qw{--notest install Moo}] );
    is_deeply( $r->{ran}, [ [ undef, @CPM, 'Moo' ] ], 'a module by name is whatever the mirror index names, through cpm' );

    $r = install( args => [ qw{--notest install}, 'Moo~>= 2.004' ] );
    is_deeply( $r->{ran}, [ [ undef, @CPM, 'Moo~>= 2.004' ] ], 'and so is one the newest release satisfies' );

    foreach my $spec ( 'Sys::Virt@10.0.0', 'Moo~== 2.004', 'Moo~!= 2.004', 'Moo~< 3', 'Moo~>= 2, <= 3' ) {
        $r = install( args => [ qw{--notest install}, $spec ] );
        is_deeply( $r->{ran}, [ [ undef, $CPANM, '--notest', $spec ] ], "but $spec can want a release the index does not list, so cpanm resolves it" );
    }

    $r = install( args => [qw{--notest pin libvirt Sys::Virt}], capture => { 'pkg-config --modversion' => ["10.0.0\n"] } );
    is_deeply( $r->{ran}[-1], [ undef, $CPANM, qw{--notest Sys::Virt@10.0.0} ], 'as a pin always does' );
};

subtest 'a failed install is the exit code' => sub {
    my $r = install( args => [qw{--notest install Dist::Zilla}], fails => qr/cpm|cpanm/ );
    is( $r->{rc}, 1, 'what cpanm said, after cpm failed as well' );

    $r = install( args => [ qw{--notest install Moo}, 'Sys::Virt@10.0.0' ], fails => qr/cpanm/ );
    is( $r->{rc}, 1, 'and what cpanm said' );
    is_deeply( [ map { $_->[1] } @{ $r->{ran} } ], [$CPANM], 'before cpm installs anything that could build against the wrong version' );
};

subtest 'where cpm fails, cpm tries the tarballs of BackPAN, which has what the index names before the mirror does' => sub {
    my $r = install( args => [qw{--notest install YAML::Tiny}], fails => qr{02packages,https://www[.]cpan[.]org[ ]} );
    is( $r->{rc}, 0, 'cpm from BackPAN succeeding is success' );
    is_deeply( $r->{ran}, [ [ undef, @CPM, 'YAML::Tiny' ], [ undef, @CPM_BACKPAN, 'YAML::Tiny' ] ], 'with the same specs and the same index, and no cpanm' );

    $r = install( args => [qw{--notest installdeps /bogus/app}], fails => qr{02packages,https://www[.]cpan[.]org[ ]} );
    is_deeply( $r->{ran}[-1], [ '/bogus/app', @CPM_BACKPAN, '--top-level-phase', 'configure,build,test,runtime' ], 'and installdeps asks it in the same directory' );
};

subtest 'where cpm fails, cpanm tries the same, and installs each distribution as it goes' => sub {
    my $r = install( args => [qw{--notest install Dist::Zilla}], fails => qr{/cpm[ ]} );
    is( $r->{rc}, 0, 'cpanm succeeding is success' );
    is_deeply( $r->{ran}, [ [ undef, @CPM, 'Dist::Zilla' ], [ undef, @CPM_BACKPAN, 'Dist::Zilla' ], [ undef, $CPANM, qw{--notest --mirror-only Dist::Zilla} ] ], 'with the same specs, from the mirror index, after cpm from BackPAN' );

    $r = install( args => [qw{--notest installdeps /bogus/app}], fails => qr{/cpm[ ]} );
    is_deeply(
        $r->{ran}[-1],
        [ '/bogus/app', $CPANM, qw{--notest --mirror-only --installdeps .} ],
        'and installdeps asks cpanm in the same directory'
    );

    $r = install( args => [qw{--notest install Dist::Zilla}] );
    is( scalar @{ $r->{ran} }, 1, 'and cpm succeeding needs no cpanm' );
};

subtest 'cpm is installed with cpanm, the first time it is needed' => sub {
    unlink "$PERL/bin/cpm" or die "could not remove the fake cpm: $!";

    my $r = install( args => [qw{--notest install Moo}] );
    is_deeply( $r->{ran}, [ [ undef, $CPANM, qw{--notest --mirror-only App::cpm} ], [ undef, @CPM, 'Moo' ] ], 'cpanm installs App::cpm, and then cpm installs the rest' );

    $r = install( args => [qw{--notest install Moo}], fails => qr/App::cpm/ );
    is( $r->{rc},              1, 'and if cpm does not install, nothing else is tried' );
    is( scalar @{ $r->{ran} }, 1, 'with no cpm run after it' );

    open( my $fh, '>', "$PERL/bin/cpm" ) or die $!;
    close($fh)                           or die "Could not close $PERL/bin/cpm: $!";
    chmod( 0755, "$PERL/bin/cpm" );
};

subtest 'the perl that was built is the one installed into' => sub {
    make_path("$PERL_ROOT/perl5.40.0/bin");

    # With no link, the newest, which is the answer on a guest with one perl.
    my $r = install( args => [qw{--notest install Moo}] );
    is( $r->{ran}[0][1], "$PERL/bin/perl", 'not whichever was built first' );

    # With one, what it points at, whichever of them that is.  A guest rebuilt
    # with another version has both, and only the configuration knows which one
    # the modules belong in.
    symlink 'perl5.40.0', "$PERL_ROOT/current" or die "could not link: $!";
    my $older = install( args => [qw{--notest install Moo}] );
    is( $older->{ran}[0][1],            "$PERL_ROOT/current/bin/cpanm", 'the cpanm of the perl that /opt/perl5/current names, which installs its cpm' );
    is( $older->{ran}[-1][1],           "$PERL_ROOT/current/bin/perl",  'and then that perl runs it' );
    is( readlink("$PERL_ROOT/current"), 'perl5.40.0',                   'which here is the older of the two, and not the newest' );
    unlink "$PERL_ROOT/current";

    rmdir "$PERL_ROOT/perl5.40.0/bin";
    rmdir "$PERL_ROOT/perl5.40.0";
};

subtest 'run_in and capture_in: the command is told the directory it runs in' => sub {
    my $dir = Cwd::realpath( tempdir( CLEANUP => 1 ) );

    # Perl and not sh, because sh sets PWD again when it names another directory.
    my @show = ( $^X, '-e', 'print "$ENV{PWD}\n"' );
    local $ENV{PWD} = '/bogus/stale';

    my ( $rc, @said ) = Trog::Script::CpanInstall::capture_in( $dir, @show );
    is_deeply( [ $rc, @said ], [ 0, "$dir\n" ], 'capture_in sets PWD to the directory that it enters' );

    my $out = capture { Trog::Script::CpanInstall::run_in( $dir, @show ) };
    like( $out, qr/^\Q$dir\E$/m, 'and so does run_in' );
    is( $ENV{PWD}, '/bogus/stale', 'and neither changes the PWD of the script itself' );
};

subtest 'it has to be told what to do, and have a perl to do it in' => sub {
    is( install( args => [] )->{rc},                 2, 'no verb is a usage error' );
    is( install( args => [qw{frobnicate x}] )->{rc}, 2, 'and so is one it does not know' );

    my $r = install( args => [qw{install Moo}], perl_root => tempdir( CLEANUP => 1 ) );
    like( $r->{err}, qr/nothing[ ]is[ ]built[ ]under/, 'and no built perl is said plainly, naming where it looked' );
};

subtest 'cpm_home: a directory for the run, gone after it' => sub {
    my $path;
    {
        my $home = Trog::Script::CpanInstall::cpm_home();
        $path = "$home";
        ok( -d $path, 'cpm gets a directory to work in' );
        unlike( $path, qr{/[.]perl-cpm\z}, 'which is not the one in the home of root, where cpm leaves every build' );
        make_path("$path/work/Bogus-Dist-0.01");
    }
    ok( !-e $path, 'and it is removed with everything in it when the run is over' );
};

done_testing();

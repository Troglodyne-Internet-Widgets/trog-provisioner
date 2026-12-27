#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Provisioner-RecipeRole-StagedSalvage.t - a recipe that composes
Provisioner::RecipeRole::StagedSalvage declares its databases once in kept,
and gets the salvage, the fetch, the hide and the restore of each

=head1 DESCRIPTION

The salvage, the fetch and the data target run here for real, on directories
that stand in for the old guest, this machine and the new guest.

=cut

use Test::More;
use Test::NoWarnings;
use Test::MockModule qw{strict};
use Test::Fatal      qw{exception};
use File::Temp       qw{tempdir};
use File::Path       qw{make_path};
use File::Slurper();
use File::Slurper::Temp();
use Capture::Tiny qw{capture};
use Test::Deep    qw{cmp_bag};
use IPC::Run3();
use DBI();

use FindBin;
use FindBin::libs;
use Provisioner::Cookbook();
use Provisioner::Recipe();
use Trog::Machine();

my $DOMAIN = 'keep.test.test';

# The account of the test stands in for the owner of each database, and for
# root, because only root can give a file away.
my $ME = join( q{:}, scalar getpwuid $<, scalar getgrgid( ( split q{ }, $( )[0] ) );

# A recipe that keeps an app database inside a tree that it fetches whole, and
# a directory of its own.  %KEPT is ours, so that a subtest can move the paths
# into its temporary directory.
{

    package Provisioner::Recipe::Test::keptdemo;
    use parent -norequire, 'Provisioner::Recipe';
    use Role::Tiny::With;

    our %KEPT;
    our $STAGE = '/bogus/stage';
    our $TREE  = '/bogus/tree';

    sub kept           { return %KEPT }
    sub kept_stage     { return $STAGE }
    sub remote_prepare { return ('true') }
    sub remote_files   { return ( "$TREE/" => 'tree/' ) }
    sub restores       { my ( $self, %opts ) = @_; return ( '/bogus/own' => { from => "$opts{install_dir}/$opts{domain}/own" } ) }

    with 'Provisioner::RecipeRole::StagedSalvage';
}

# A recipe whose fragment restores what it keeps, after the data target.
{

    package Provisioner::Recipe::Test::keptlate;
    use parent -norequire, 'Provisioner::Recipe::Test::keptdemo';

    sub kept_restored_by_fragment { return 1 }
}

{

    package Provisioner::Recipe::Test::keepsnothing;
    use parent -norequire, 'Provisioner::Recipe';
    use Role::Tiny::With;

    sub kept { return () }

    with 'Provisioner::RecipeRole::StagedSalvage';
}

{

    package Provisioner::Recipe::Test::withoutrole;
    use parent -norequire, 'Provisioner::Recipe';
}

my $CLASS   = 'Provisioner::Recipe::Test::keptdemo';
my $NOTHING = 'Provisioner::Recipe::Test::keepsnothing';
my $LATE    = 'Provisioner::Recipe::Test::keptlate';
my $PLAIN   = 'Provisioner::Recipe::Test::withoutrole';

# $run is what the fake does in place of runuser, such as writing down how it
# was called.
sub fake_runuser {
    my ( $dir, $run ) = @_;
    my $bin = "$dir/bin";
    make_path($bin);
    $run //= 'while [ "$1" != -- ]; do shift; done; shift; exec "$@"';
    File::Slurper::Temp::write_text( "$bin/runuser", "#!/bin/sh\n$run\n" );
    chmod 0755, "$bin/runuser" or die "chmod $bin/runuser: $!";
    return "$bin:$ENV{PATH}";
}

# A database in WAL mode with its last rows still in the log, as when a service
# holds it open.
sub live_db {
    my ( $path, @labels ) = @_;
    make_path( $path =~ s{/[^/]+\z}{}r );
    my $dbh = DBI->connect( "dbi:SQLite:dbname=$path", q{}, q{}, { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    $dbh->do('PRAGMA journal_mode = WAL');
    $dbh->do('PRAGMA wal_autocheckpoint = 0');
    $dbh->do('CREATE TABLE IF NOT EXISTS rows (label TEXT NOT NULL)');
    foreach my $label (@labels) {
        $dbh->do( 'INSERT INTO rows (label) VALUES (?)', undef, $label );
    }
    return $dbh;
}

# The rows of a database, or what is wrong, so that an assertion fails and says
# why.
sub rows_in {
    my ($path) = @_;
    return { error => "there is no $path" } unless -e $path;
    my $dbh = DBI->connect( "dbi:SQLite:dbname=$path", q{}, q{}, { RaiseError => 1, PrintError => 0, AutoCommit => 1 } );
    my $rows;
    my $error = do {
        local $@;
        eval { $rows = $dbh->selectcol_arrayref('SELECT label FROM rows ORDER BY label'); 1 } ? undef : $@;
    };
    $dbh->disconnect;
    return defined $error ? { error => $error } : { rows => $rows };
}

sub mode_of {
    my ($path) = @_;
    return sprintf( '%04o', ( stat $path )[2] & oct 7777 );
}

# remote_prepare, as bin/new_config runs it on the old guest: through sh, as
# root, which here is the account of the test.
sub stage {
    my ($path) = @_;
    my $command = join( ' && ', $CLASS->remote_prepare( '/bogus', $DOMAIN ) );
    local $ENV{PATH} = $path;
    IPC::Run3::run3( [ '/bin/sh', '-c', $command ], \undef, \my $out, \my $err );
    return { rc => $? >> 8, said => ( $out // q{} ) . ( $err // q{} ) };
}

# The fetch of each path of remote_files into the data directory, with get_dir
# of Trog::Machine on this machine, as salvage_path in bin/new_config asks for
# it, and the rsync of the data target onto the new guest.
sub fetch_and_send {
    my ( $data, $guest_dir ) = @_;
    my $machine = Trog::Machine->new();
    my $mock    = Test::MockModule->new('Trog::Machine');
    $mock->redefine( is_local => sub { 1 } );

    my %remote = $CLASS->remote_files( '/bogus', $DOMAIN );
    my %hide   = $CLASS->kept_hide( '/bogus', $DOMAIN );
    foreach my $from ( sort keys %remote ) {
        my ( undef, undef, $ok ) = capture {
            $machine->get_dir( $from =~ s{/\z}{}r, "$data/$remote{$from}", deleted_to => "$data.aside/$remote{$from}", ( $hide{$from} ? ( hide => $hide{$from} ) : () ) );
        };
        die "get_dir $from failed" unless $ok;
    }
    make_path($guest_dir);
    IPC::Run3::run3( [ 'rsync', '-a', "$data/", "$guest_dir/" ], \undef, \my $out, \my $err );
    die "rsync $data: $err" if $?;
    return;
}

# The restores of the data target, as templates/ubuntu/data.tt renders them,
# run with the scripts of this checkout.
sub restore {
    my ($install_dir) = @_;
    my %restores      = $CLASS->restores( install_dir => $install_dir, domain => $DOMAIN );
    my $data          = Provisioner::Cookbook->load( 'data', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
    my $fragment = $data->render_file(
        'ubuntu/data.tt',
        domain        => $DOMAIN,
        install_dir   => $install_dir,
        script_dir    => "$FindBin::Bin/../scripts",
        user          => 'bogus',
        admin_user    => 'bogus',
        transfer_port => 22,
        transfer_user => 'bogus',
        transfer_ip   => '192.0.2.1',
        restores      => \%restores,
    );
    my @lines = grep { m{/restore_state[ ]} } split m/\n/, $fragment;
    IPC::Run3::run3( [ qw{/bin/bash -e -c}, join( "\n", @lines ) ], \undef, \my $out, \my $err );
    return { rc => $? >> 8, said => ( $out // q{} ) . ( $err // q{} ) };
}

# The database in the tree, and a directory of settings, under $root.
sub kept_under {
    my ($root) = @_;
    return (
        'app.db'   => { path => "$root/tree/data/app.db", sqlite => 1, owner => $ME, mode => '0600', private => 1 },
        'settings' => { path => "$root/settings", owner => $ME },
    );
}

subtest 'a recipe without the role' => sub {
    ok( !$PLAIN->DOES('Provisioner::RecipeRole::StagedSalvage'), 'does not do the role, which is what bin/new_config asks before it hides' );
    is_deeply( [ $PLAIN->remote_prepare( '/bogus', $DOMAIN ) ],                    [], 'prepares nothing' );
    is_deeply( { $PLAIN->remote_files( '/bogus', $DOMAIN ) },                      {}, 'fetches nothing' );
    is_deeply( { $PLAIN->restores( install_dir => '/bogus', domain => $DOMAIN ) }, {}, 'and restores nothing' );
};

subtest 'kept' => sub {
    ok( $NOTHING->DOES('Provisioner::RecipeRole::StagedSalvage'), 'a recipe that composes the role does it' );
    is_deeply( { $NOTHING->kept( install_dir => '/bogus', domain => $DOMAIN ) },     {}, 'a recipe keeps nothing unless it says so' );
    is_deeply( [ $NOTHING->remote_prepare( '/bogus', $DOMAIN ) ],                    [], 'and then it prepares nothing' );
    is_deeply( { $NOTHING->remote_files( '/bogus', $DOMAIN ) },                      {}, 'fetches nothing' );
    is_deeply( { $NOTHING->restores( install_dir => '/bogus', domain => $DOMAIN ) }, {}, 'restores nothing' );
    is_deeply( { $NOTHING->kept_hide( '/bogus', $DOMAIN ) },                         {}, 'and hides nothing' );
};

subtest 'kept_stage and kept_salvage' => sub {
    is( $NOTHING->kept_stage,   '/var/spool/salvage/keepsnothing', 'the stage is named for the recipe, where only root writes' );
    is( $NOTHING->kept_salvage, 'keepsnothing-salvage',            'and so is the salvage in the data directory' );
};

subtest 'kept_files and kept_restores' => sub {
    local %Provisioner::Recipe::Test::keptdemo::KEPT = kept_under('/bogus');
    is_deeply( { $CLASS->kept_files( '/bogus', $DOMAIN ) }, { '/bogus/stage/' => 'keptdemo-salvage/' }, 'the stage comes down into the salvage of the recipe' );
    is_deeply(
        { $CLASS->remote_files( '/bogus', $DOMAIN ) },
        { '/bogus/tree/' => 'tree/', '/bogus/stage/' => 'keptdemo-salvage/' },
        'remote_files fetches what the recipe names, and the stage, which the role adds'
    );
    my @prepare = $CLASS->remote_prepare( '/bogus', $DOMAIN );
    cmp_bag( \@prepare, [ 'true', $CLASS->kept_prepare( '/bogus', $DOMAIN ) ], 'remote_prepare runs what the recipe names, and the copies into the stage' );
    is_deeply(
        { $CLASS->restores( install_dir => '/opt', domain => $DOMAIN ) },
        {
            '/bogus/own'              => { from => "/opt/$DOMAIN/own" },
            '/bogus/tree/data/app.db' => { from => "/opt/$DOMAIN/keptdemo-salvage/app.db",   owner => $ME, mode => '0600', private => 1 },
            '/bogus/settings'         => { from => "/opt/$DOMAIN/keptdemo-salvage/settings", owner => $ME },
        },
        'each path goes back from its copy, with what the recipe says of it, beside what the recipe restores'
    );
    is_deeply(
        { $LATE->restores( install_dir => '/opt', domain => $DOMAIN ) },
        { '/bogus/own' => { from => "/opt/$DOMAIN/own" } },
        'a recipe whose fragment restores what it keeps gets only its own restores'
    );
    my %late = $LATE->kept_restores( install_dir => '/opt', domain => $DOMAIN );
    is_deeply( [ sort keys %late ], [qw{/bogus/settings /bogus/tree/data/app.db}], 'and kept_restores still answers, for the fragment' );
};

subtest 'kept_hide' => sub {
    local %Provisioner::Recipe::Test::keptdemo::KEPT = kept_under('/bogus');
    is_deeply(
        { $CLASS->kept_hide( '/bogus', $DOMAIN ) },
        { '/bogus/tree/' => [qw{/data/app.db /data/app.db-wal /data/app.db-shm /data/app.db-journal}] },
        'a database in a tree that comes down whole is hidden from it, with its log'
    );

    local $Provisioner::Recipe::Test::keptdemo::KEPT{'app.db'}{path} = '/bogus/tree/data/app[1].db';
    like( exception { $CLASS->kept_hide( '/bogus', $DOMAIN ) }, qr/wildcard/, 'a path that rsync would take as a pattern is refused' );
};

subtest 'kept_prepare' => sub {
    local %Provisioner::Recipe::Test::keptdemo::KEPT = ( 'a/b' => { path => '/bogus/a' } );
    like( exception { $CLASS->kept_prepare( '/bogus', $DOMAIN ) }, qr/slash/, 'a name with a slash is refused' );
    local %Provisioner::Recipe::Test::keptdemo::KEPT = ( 'app.db' => { path => q{/bogus/it's.db} } );
    like( exception { $CLASS->kept_prepare( '/bogus', $DOMAIN ) }, qr/single[ ]quote/, 'and a path with a single quote' );

    # sqlite3 runs as the owner of the database, whom the salvage reads off the
    # file, because the configuration that names the owner is not there.
    my $tmp = tempdir( CLEANUP => 1 );
    local $Provisioner::Recipe::Test::keptdemo::STAGE = "$tmp/stage";
    local %Provisioner::Recipe::Test::keptdemo::KEPT  = kept_under($tmp);
    live_db( "$tmp/tree/data/app.db", 'first' )->disconnect;
    my $staged = stage( fake_runuser( $tmp, qq{echo "\$1 \$2" > '$tmp/asked'; while [ "\$1" != -- ]; do shift; done; shift; exec "\$@"} ) );
    is( $staged->{rc},                          0,                                     'the salvage runs' ) or diag $staged->{said};
    is( File::Slurper::read_text("$tmp/asked"), '-u ' . ( split m/:/, $ME )[0] . "\n", 'and sqlite3 runs as the user that owns the database' );
};

subtest 'a rebuilt guest gets a database that a tree held, whole, and the old copy of the tree does not come back' => sub {
    my $tmp  = tempdir( CLEANUP => 1 );
    my $path = fake_runuser($tmp);

    local $Provisioner::Recipe::Test::keptdemo::STAGE = "$tmp/old/stage";
    local $Provisioner::Recipe::Test::keptdemo::TREE  = "$tmp/old/tree";
    local %Provisioner::Recipe::Test::keptdemo::KEPT  = kept_under("$tmp/old");

    # The data directory holds the tree of an earlier salvage, with a copy of
    # the database that rsync took, from before this recipe kept it.
    make_path("$tmp/data/tree/data");
    live_db( "$tmp/data/tree/data/app.db", 'stale' )->disconnect;

    # The tree holds more than the database, and the database has rows still
    # in its log.
    make_path("$tmp/old/tree/data");
    File::Slurper::Temp::write_text( "$tmp/old/tree/repo.txt", "a repository\n" );
    make_path("$tmp/old/settings");
    File::Slurper::Temp::write_text( "$tmp/old/settings/site.conf", "colour = blue\n" );
    my $live = live_db( "$tmp/old/tree/data/app.db", 'first', 'second' );

    my $staged = stage($path);
    is( $staged->{rc}, 0, 'the salvage copies the database while it is open' ) or diag $staged->{said};
    $live->disconnect;

    fetch_and_send( "$tmp/data", "$tmp/new/opt/$DOMAIN" );
    ok( !-e "$tmp/data/tree/data/app.db",      'the fetch of the tree takes no live database' );
    ok( !-e "$tmp/data/tree/data/app.db-wal",  'and no log of one' );
    ok( -e "$tmp/data.aside/tree/data/app.db", 'and the old copy of the data directory is set aside, not lost' );
    is( mode_of("$tmp/data/keptdemo-salvage/app.db"), '0600', 'the copy of the stage is for root only in the data directory' );

    local $Provisioner::Recipe::Test::keptdemo::TREE = "$tmp/new/opt/$DOMAIN/tree";
    my %shape = kept_under('/bogus');
    local %Provisioner::Recipe::Test::keptdemo::KEPT = (
        'app.db'   => { %{ $shape{'app.db'} }, path => "$tmp/new/opt/$DOMAIN/tree/data/app.db" },
        'settings' => { %{ $shape{settings} }, path => "$tmp/new/settings" },
    );
    my $restored = restore("$tmp/new/opt");
    is( $restored->{rc}, 0, 'the data target restores them' ) or diag $restored->{said};

    my $db = "$tmp/new/opt/$DOMAIN/tree/data/app.db";
    is_deeply( rows_in($db), { rows => [qw{first second}] }, 'the new guest has every row, also those that were still in the log' );
    is( mode_of($db),                                                   '0600',            'with the mode that the recipe names' );
    is( File::Slurper::read_text("$tmp/new/opt/$DOMAIN/tree/repo.txt"), "a repository\n",  'the rest of the tree came too' );
    is( File::Slurper::read_text("$tmp/new/settings/site.conf"),        "colour = blue\n", 'and the directory that the recipe keeps' );
    ok( !-e "$tmp/new/opt/$DOMAIN/keptdemo-salvage/app.db", 'and no copy stays in the domain directory' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

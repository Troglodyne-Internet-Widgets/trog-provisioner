#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

# The scripts are loaded when the test runs rather than when it compiles, so
# perl sees each of their package variables named once here and calls that a
# typo.
no warnings qw{once};

=head1 NAME

t/distrowatch_reaper.t - scripts/distrowatch_reaper: how it groups the
releases of DistroWatch, which torrents it removes, and that it touches only
what the feed added

=cut

use Test::More;
use Capture::Tiny    qw{capture};
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use Cpanel::JSON::XS();
use Digest::SHA();
use Time::HiRes();

use FindBin;
use FindBin::libs;

# The reaper reads the state of deluged-rss through its functions, so load
# that first, from the checkout, as the guest has it installed beside the reaper.
my $rss = "$FindBin::Bin/../scripts/deluged_rss";
require_ok($rss) or BAIL_OUT("$rss does not load; there is nothing to test");
my $script = "$FindBin::Bin/../scripts/distrowatch_reaper";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

my $DAY = 86_400;

# Names in the shapes of the DistroWatch feed and of the torrents it names:
# the name, its group, its line, - for none, and its version.
my $RELEASES = <<'RELEASES';
AlmaLinux-9.9-x86_64                                     AlmaLinux-*-x86_64                                     9      9.9
AlmaLinux-9.8-x86_64                                     AlmaLinux-*-x86_64                                     9      9.8
AlmaLinux-10.3-x86_64                                    AlmaLinux-*-x86_64                                     10     10.3
AlmaLinux-10.3-x86_64.torrent                            AlmaLinux-*-x86_64                                     10     10.3
raspios-2026-11-30-raspios-trixie-arm64.img.xz           raspios-*-raspios-trixie-arm64.img.xz                  -      2026.11.30
raspios-2026-10-01-raspios-bookworm-arm64.img.xz         raspios-*-raspios-bookworm-arm64.img.xz                -      2026.10.1
proxmox-ve_9.3-1.iso                                     proxmox-ve_*.iso                                       9      9.3.1
proxmox-ve_8.4-1.iso                                     proxmox-ve_*.iso                                       8      8.4.1
cachyos-desktop-linux-261122                             cachyos-desktop-linux-*                                -      261122
Rocky-10.3-20261112.0-x86_64-dvd1                        Rocky-*-x86_64-dvd1                                    10     10.3.20261112.0
Fedora-Workstation-Live-x86_64-45                        Fedora-Workstation-Live-x86_64-*                       -      45
Fedora-Workstation-Live-x86_64-44                        Fedora-Workstation-Live-x86_64-*                       -      44
Fedora-Server-dvd-x86_64-45                              Fedora-Server-dvd-x86_64-*                             -      45
opensuse-Leap-16.1-offline-installer-x86_64.install.iso  opensuse-Leap-*-offline-installer-x86_64.install.iso   16     16.1
opensuse-Leap-15.6-offline-installer-x86_64.install.iso  opensuse-Leap-*-offline-installer-x86_64.install.iso   15     15.6
GhostBSD-26.2-R15.1p6-XFCE.iso                           GhostBSD-*-R15.1p6-XFCE.iso                            -      26.2
GhostBSD-26.2-R15.1p6.iso                                GhostBSD-*-R15.1p6.iso                                 -      26.2
kali-linux-2026.3-installer-amd64.iso                    kali-linux-*-installer-amd64.iso                       -      2026.3
kubuntu-24.04.4-desktop-amd64.iso                        kubuntu-*-desktop-amd64.iso                            24.04  24.4.4
kubuntu-26.04.1-desktop-amd64.iso                        kubuntu-*-desktop-amd64.iso                            26.04  26.4.1
kubuntu-25.10-desktop-amd64.iso                          kubuntu-*-desktop-amd64.iso                            -      25.10
xubuntu-26.10-desktop-amd64.iso                          xubuntu-*-desktop-amd64.iso                            -      26.10
armbian-26.11.2-resolute_edge_gnome-iso                  armbian-*-resolute_edge_gnome-iso                      -      26.11.2
NetBSD-11.1-amd64.iso                                    NetBSD-*-amd64.iso                                     11     11.1
ipfire-2.29-core205-x86_64.iso                           ipfire-*-core205-x86_64.iso                            2      2.29
lite-8.2-64bit.iso                                       lite-*-64bit.iso                                       8      8.2
Kicksecure-LXQt-18.2.4.2.Intel_AMD64.iso                 Kicksecure-LXQt-*.Intel_AMD64.iso                      18     18.2.4.2
kdelinux-202610210254                                    kdelinux-*                                             -      202610210254
TUXEDO-OS-202610191505.iso                               TUXEDO-OS-*.iso                                        -      202610191505
backbox-10-desktop-amd64.iso                             backbox-*-desktop-amd64.iso                            -      10
deepin-desktop-community-25.3.0-amd64.iso                deepin-desktop-community-*-amd64.iso                   -      25.3.0
distro-x86-64-1.0                                        distro-x86-64-*                                        1      1.0
RELEASES

# Names that the reaper must leave alone, each with the reason.
my %UNSURE = (
    'Fedora-Workstation-Live-x86_64-44_Beta-1.2' => 'two runs of numbers apart',
    'distro-2.0-i686-64'                         => 'a number after the version that is not part of it',
    'distro--1.0'                                => 'two separators in a row',
    '2026-11-30-image.img'                       => 'nothing before the version',
    'some-livecd.iso'                            => 'no version at all',
    q{}                                          => 'no name',
);

subtest 'release groups a name by what is around its version' => sub {
    foreach my $row ( split( m/\n/, $RELEASES ) ) {
        my ( $name, $group, $line, $version ) = split( q{ }, $row );
        $line = q{} if $line eq q{-};
        my $got = Trog::DistrowatchReaper::release($name);
        is_deeply( $got, { group => $group, line => $line, version => [ split( m/[.]/, $version ) ] }, "'$name' is $group, line '$line'" ) or diag explain $got;
    }
    foreach my $name ( sort keys %UNSURE ) {
        is( Trog::DistrowatchReaper::release($name), undef, "'$name' has no group, so it is never removed: $UNSURE{$name}" );
    }
};

subtest 'newer compares versions as numbers, part by part' => sub {
    my $newer = \&Trog::DistrowatchReaper::newer;
    ok( $newer->( [ 10, 3 ],   [ 10, 2 ] ), '10.3 is newer than 10.2' );
    ok( $newer->( [ 9, 10 ],   [ 9, 9 ] ),  '9.10 is newer than 9.9, as numbers and not as text' );
    ok( $newer->( [ 9, 3, 1 ], [ 9, 3 ] ),  '9.3-1 is newer than 9.3' );
    ok( !$newer->( [ 9, 3 ],   [ 9, 3 ] ),  'a version is not newer than itself' );
    ok( !$newer->( [44],       [45] ),      'nor an older one than a newer one' );
};

# One torrent of the session that the feed added, as candidates gives it.
sub torrent {
    my ( $name, $age, $complete ) = @_;
    return { id => Digest::SHA::sha1_hex($name), name => $name, at => 1_000 * $DAY - $age * $DAY, complete => $complete // 1 };
}

sub removed {
    my (@torrents) = @_;
    return [ sort map { "$_->{name} < $_->{newer}" } Trog::DistrowatchReaper::removals( \@torrents, 1_000 * $DAY, 30 ) ];
}

subtest 'removals keeps the newest of each group, and removes the older once the newer has had its grace' => sub {
    is_deeply( removed( torrent( 'AlmaLinux-9.8-x86_64', 90 ), torrent( 'AlmaLinux-9.9-x86_64', 31 ) ),    ['AlmaLinux-9.8-x86_64 < AlmaLinux-9.9-x86_64'], 'an older release goes once the newer has been in the session for 30 days' );
    is_deeply( removed( torrent( 'AlmaLinux-9.8-x86_64', 90 ), torrent( 'AlmaLinux-9.9-x86_64', 29 ) ),    [],                                              'and not before' );
    is_deeply( removed( torrent( 'AlmaLinux-9.8-x86_64', 90 ), torrent( 'AlmaLinux-9.9-x86_64', 30 ) ),    ['AlmaLinux-9.8-x86_64 < AlmaLinux-9.9-x86_64'], 'and on the thirtieth day exactly' );
    is_deeply( removed( torrent( 'AlmaLinux-9.8-x86_64', 90 ), torrent( 'AlmaLinux-9.9-x86_64', 60, 0 ) ), [],                                              'nor while the newer has not finished downloading' );
    is_deeply( removed( torrent( 'AlmaLinux-9.9-x86_64', 90 ), torrent( 'AlmaLinux-10.3-x86_64', 60 ) ),   [],                                              'and a major line keeps its own newest' );
    is_deeply( removed( torrent( 'kubuntu-24.04.4-desktop-amd64.iso', 400 ), torrent( 'kubuntu-25.10-desktop-amd64.iso', 300 ), torrent( 'kubuntu-26.04.1-desktop-amd64.iso', 100 ) ), [], 'and so does each LTS line, apart from the interim releases' );
    is_deeply(
        removed( torrent( 'kubuntu-24.04.3-desktop-amd64.iso', 400 ), torrent( 'kubuntu-24.04.4-desktop-amd64.iso', 300 ), torrent( 'kubuntu-25.10-desktop-amd64.iso', 300 ), torrent( 'kubuntu-26.10-desktop-amd64.iso', 100 ) ),
        [ 'kubuntu-24.04.3-desktop-amd64.iso < kubuntu-24.04.4-desktop-amd64.iso', 'kubuntu-25.10-desktop-amd64.iso < kubuntu-26.10-desktop-amd64.iso' ],
        'but a point release replaces the one before it in its line, and an interim release the interim one before'
    );
    is_deeply(
        removed( torrent( 'Fedora-Workstation-Live-x86_64-43', 400 ), torrent( 'Fedora-Workstation-Live-x86_64-44', 200 ), torrent( 'Fedora-Workstation-Live-x86_64-45', 10 ) ),
        ['Fedora-Workstation-Live-x86_64-43 < Fedora-Workstation-Live-x86_64-44'],
        'a middle release that has had its grace removes the oldest, while the newest has not yet removed the middle'
    );
    is_deeply( removed( torrent( 'Fedora-Workstation-Live-x86_64-44',          400 ), torrent( 'Fedora-Server-dvd-x86_64-45',       100 ) ), [], 'two editions are two groups' );
    is_deeply( removed( torrent( 'GhostBSD-26.2-R15.1p6.iso',                  400 ), torrent( 'GhostBSD-26.2-R15.1p6-XFCE.iso',    100 ) ), [], 'and so are two desktops of one release' );
    is_deeply( removed( torrent( 'Fedora-Workstation-Live-x86_64-44_Beta-1.2', 400 ), torrent( 'Fedora-Workstation-Live-x86_64-45', 100 ) ), [], 'a name that it cannot read is never removed' );
    is_deeply( removed( torrent( 'proxmox-ve_9.3-1.iso',                       400 ), torrent( 'proxmox-ve_9.3-1.iso',              100 ) ), [], 'nor is one of two of the same version' );
    is_deeply( removed( { %{ torrent( 'NetBSD-11.0-amd64.iso', 400 ) } }, { %{ torrent( 'NetBSD-11.1-amd64.iso', 100 ) }, at => undef } ), [], 'nor one whose newer release has no time in the session' );
    is_deeply( removed(), [], 'and an empty session removes nothing' );
};

# What deluge-console info -v prints, for three torrents.
my $INFO = <<'INFO';
Name: AlmaLinux-9.8-x86_64
ID: 1111111111111111111111111111111111111111
State: Seeding Up Speed: 0.0 KiB/s
Seeds: 0 (12) Peers: 0 (3) Availability: 0.00 Seed Rank: 1.2
Size: 11.1 GiB Downloaded: 11.1 GiB Uploaded: 2.0 GiB Share Ratio: 0.18
ETA: - Seeding: 90d 1h Active: 91d 2h
Last Transfer: 1h Complete Seen: 2026-11-30
Tracker: test.test
Tracker status: Announce OK
Download Folder: /bogus/torrents

Name: AlmaLinux-9.9-x86_64
ID: 2222222222222222222222222222222222222222
State: Downloading Down Speed: 1.0 MiB/s Up Speed: 0.0 KiB/s
Tracker status: Announce OK
Progress: 51.00% [#####~~~~~]
Download Folder: /bogus/torrents

Name: by-hand-1.0.iso
ID: 3333333333333333333333333333333333333333
State: Paused
Download Folder: /bogus/torrents
INFO

subtest 'session reads the torrents out of deluge-console info' => sub {
    is_deeply(
        [ Trog::DistrowatchReaper::session($INFO) ],
        [
            { id => '1' x 40, name => 'AlmaLinux-9.8-x86_64', complete => 1 },
            { id => '2' x 40, name => 'AlmaLinux-9.9-x86_64', complete => 0 },
            { id => '3' x 40, name => 'by-hand-1.0.iso',      complete => 1 },
        ],
        'each torrent with its id, its name, and whether it finished downloading'
    );
    is_deeply( [ Trog::DistrowatchReaper::session( "Name: x-1.0\nID: " . ( 'A' x 40 ) . "\nState: Queued\n" ) ], [ { id => 'a' x 40, name => 'x-1.0', complete => 1 } ], 'an id in lower case, as the state of the feeds keeps it' );
    is_deeply( [ Trog::DistrowatchReaper::session("Name: no-id-1.0\nState: Seeding\n") ],                        [],                                                     'and a torrent with no id is left out' );
    is_deeply( [ Trog::DistrowatchReaper::session(q{}) ],                                                        [],                                                     'and an empty session has no torrents' );
};

subtest 'candidates are the torrents of the session that the feed added' => sub {
    my @session = Trog::DistrowatchReaper::session($INFO);
    my %state   = (
        seen => {
            k1 => { title => 'AlmaLinux-9.8-x86_64.torrent', at => 100, feed => 'distrowatch', hash => '1' x 40 },
            k2 => { title => 'AlmaLinux-9.9-x86_64.torrent', at => 200, feed => 'distrowatch', hash => '2' x 40 },
            k3 => { title => 'by-hand-1.0.iso.torrent',      at => 300 },
            k4 => { title => 'gone-1.0.torrent',             at => 400, feed => 'distrowatch', hash => '4' x 40 },
            k5 => { title => 'other-1.0.torrent',            at => 500, feed => 'isos',        hash => '3' x 40 },
        }
    );
    is_deeply(
        [ Trog::DistrowatchReaper::candidates( \@session, \%state, 'distrowatch' ) ],
        [ { id => '1' x 40, name => 'AlmaLinux-9.8-x86_64', complete => 1, at => 100 }, { id => '2' x 40, name => 'AlmaLinux-9.9-x86_64', complete => 0, at => 200 } ],
        'with the time that the feed added each, and not a torrent added by hand, one that another feed added, or one that is no longer in the session'
    );
};

# A fake daemon, recording what it was asked.
my ( @console, $session );
my $reaper = Test::MockModule->new( 'Trog::DelugedRss', no_auto => 1 );
$reaper->redefine(
    console => sub {
        my (@args) = @_;
        push( @console, [@args] );
        return ( $session, 1 ) if $args[0] eq 'info';
        return ( q{},      1 );
    }
);

# A state file and a session in which AlmaLinux 9.8 is due to go, 9.9 has
# had its grace, and a torrent added by hand is older than both.
sub fixture {
    my ($dir) = @_;
    my $now = int( Time::HiRes::time() );
    $session = <<"INFO";
Name: AlmaLinux-9.8-x86_64
ID: ${\( '1' x 40 )}
State: Seeding

Name: AlmaLinux-9.9-x86_64
ID: ${\( '2' x 40 )}
State: Seeding

Name: AlmaLinux-9.7-x86_64
ID: ${\( '3' x 40 )}
State: Seeding
INFO
    my %state = (
        seen => {
            k1 => { title => 'AlmaLinux-9.8-x86_64.torrent', at => $now - 90 * $DAY, feed => 'distrowatch', hash => '1' x 40 },
            k2 => { title => 'AlmaLinux-9.9-x86_64.torrent', at => $now - 40 * $DAY, feed => 'distrowatch', hash => '2' x 40 },
        }
    );
    my $file = "$dir/state.json";
    open( my $fh, '>', $file ) or die "Cannot write $file: $!";
    print {$fh} Cpanel::JSON::XS->new->encode( \%state );
    close $fh or die "Cannot write $file: $!";
    return $file;
}

subtest 'main removes what is due, with its data, and names each' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $Trog::DelugedRss::STATE = fixture($dir);
    @console = ();

    my ( $out, $err, $rc ) = capture { Trog::DistrowatchReaper::main(qw{--feed distrowatch}) };
    is( $rc,  0,                                                                                                  'a run that removed everything it meant to exits 0' ) or diag $err;
    is( $out, "removed AlmaLinux-9.8-x86_64, because AlmaLinux-9.9-x86_64 has been in the session for 40 days\n", 'and names the torrent that it removed' );
    is_deeply( $console[-1], [ qw{rm --remove_data -c}, '1' x 40 ], 'which goes with its data, by its id' );
    is( scalar( grep { $_->[0] eq 'rm' } @console ), 1, 'and the release that was added by hand stays, though it is older' );

    ( $out, $err, $rc ) = capture { Trog::DistrowatchReaper::main(qw{--feed distrowatch --grace-days 41}) };
    is( $out, q{}, 'a longer grace removes nothing yet' ) or diag $err;
};

subtest 'a dry run says what it would remove and removes nothing' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $Trog::DelugedRss::STATE = fixture($dir);
    @console = ();

    my ( $out, $err, $rc ) = capture { Trog::DistrowatchReaper::main(qw{--feed distrowatch --dryrun}) };
    is( $rc,  0,                                                                                                       'a dry run exits 0' ) or diag $err;
    is( $out, "would remove AlmaLinux-9.8-x86_64, because AlmaLinux-9.9-x86_64 has been in the session for 40 days\n", 'and names what it would remove' );
    is_deeply( [ map { $_->[0] } @console ], ['info'], 'and only asks the daemon what it has' );
};

subtest 'a failure is reported, and the run exits 1' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $Trog::DelugedRss::STATE = fixture($dir);
    $reaper->redefine( console => sub { my (@args) = @_; return $args[0] eq 'info' ? ( $session, 1 ) : ( "Error removing torrent bogus : no such torrent\n", 1 ) } );

    my ( $out, $err, $rc ) = capture { Trog::DistrowatchReaper::main(qw{--feed distrowatch}) };
    is( $rc,  1,                                                                                         'a removal that failed exits 1' );
    is( $err, "could not remove AlmaLinux-9.8-x86_64: Error removing torrent bogus : no such torrent\n", 'and says which torrent and why' );

    $reaper->redefine( console => sub { return ( "Failed to connect to 127.0.0.1:58846 with reason: Connection refused\n", 0 ) } );
    ( $out, $err, $rc ) = capture { Trog::DistrowatchReaper::main(qw{--feed distrowatch}) };
    is( $rc,  1,                                                                                                    'a daemon that does not answer is a failure' );
    is( $err, "could not list the session: Failed to connect to 127.0.0.1:58846 with reason: Connection refused\n", 'that says why' );

    like( exception_of( sub { Trog::DistrowatchReaper::main() } ), qr/--feed/, 'and a run with no feed refuses to guess which torrents are candidates' );
};

sub exception_of {
    my ($code) = @_;
    return eval {
        capture { $code->() };
        1;
    } ? q{} : $@;
}

done_testing();

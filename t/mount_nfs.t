#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/mount_nfs.t - scripts/mount_nfs: the export is in fstab and mounted when it
exits 0, and the build stops when it is not

=cut

use Test::More;
use Test::NoWarnings;
use File::Temp qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use IPC::Run3();

use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/mount_nfs";

# The tools of systemd and e2fsprogs, first on the PATH.  Each logs its command
# line.  mountpoint says the export is mounted once a fake start has mounted
# it, or when FAKE_MOUNTED is set.  A start exits FAKE_START, and mounts the
# export when it exits 0, unless FAKE_NOMOUNT is set.
my %FAKE = (
    'systemd-escape' => <<'SH',
#!/bin/sh
echo "bogus-nfs.${2#--suffix=}"
SH
    mountpoint => <<'SH',
#!/bin/sh
echo "mountpoint $*" >> "$FAKE_DIR/log"
[ -e "$FAKE_DIR/mounted" ]
SH
    chattr => <<'SH',
#!/bin/sh
echo "chattr $*" >> "$FAKE_DIR/log"
SH
    systemctl => <<'SH',
#!/bin/sh
echo "systemctl $*" >> "$FAKE_DIR/log"
case "$1" in
start)
    [ "${FAKE_START:-0}" = 0 ] && [ -z "${FAKE_NOMOUNT:-}" ] && touch "$FAKE_DIR/mounted"
    exit "${FAKE_START:-0}" ;;
status) echo "bogus status of $*" ;;
esac
SH
);

my $FSTAB = <<'FSTAB';
# a comment that names /bogus/elsewhere
LABEL=bogus-root / ext4 defaults 0 1
FSTAB

# One run in a directory of its own.  Returns what it exited with, its stderr,
# the commands that the fakes logged, other than mountpoint, the directory, and
# the fstab that it left.
sub mount_nfs {
    my ( $server, %env ) = @_;

    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/bin" or die "Cannot make $dir/bin: $!";
    foreach my $tool ( keys %FAKE ) {
        File::Slurper::Temp::write_text( "$dir/bin/$tool", $FAKE{$tool} );
        chmod 0755, "$dir/bin/$tool" or die "Cannot make the fake $tool executable: $!";
    }
    my $fstab = delete $env{FSTAB_TEXT} // $FSTAB;
    File::Slurper::Temp::write_text( "$dir/fstab", $fstab =~ s{MNT}{$dir/mnt}gr );
    if ( delete $env{FAKE_MOUNTED} ) {
        File::Slurper::Temp::write_text( "$dir/mounted", q{} );
    }
    if ( my $file = delete $env{FAKE_LEFTOVER} ) {
        mkdir "$dir/mnt" or die "Cannot make $dir/mnt: $!";
        File::Slurper::Temp::write_text( "$dir/mnt/$file", q{} );
    }

    local %ENV = (
        %ENV,
        PATH     => "$dir/bin:$ENV{PATH}",
        FAKE_DIR => $dir,
        FSTAB    => "$dir/fstab",
        %env,
    );
    IPC::Run3::run3( [ $script, $server, '/bogus/export', "$dir/mnt", 'vers=4.1,hard' ], \undef, \my $out, \my $err );
    my $rc  = $? >> 8;
    my $log = -e "$dir/log" ? File::Slurper::read_text("$dir/log") : q{};
    return ( $rc, $err, [ grep { !m/\Amountpoint\ / } split m/\n/, $log ], $dir, File::Slurper::read_text("$dir/fstab") );
}

subtest 'an export that mounts' => sub {
    my ( $rc, $err, $ran, $dir, $fstab ) = mount_nfs('nfs.test.test');
    is( $rc, 0, 'it exits 0' ) or diag $err;
    is_deeply( $ran, [ "chattr +i $dir/mnt", 'systemctl daemon-reload', 'systemctl start bogus-nfs.mount' ], 'it makes the empty mountpoint immutable before it mounts the export' );
    ok( -d "$dir/mnt", 'it makes the mountpoint' );
    is( $fstab, "$FSTAB" . "nfs.test.test:/bogus/export $dir/mnt nfs vers=4.1,hard,_netdev 0 0\n", 'and adds one fstab line after the others, with _netdev so that it mounts after the network' );
};

subtest 'an IPv6 server' => sub {
    my ( $rc, $err, undef, $dir, $fstab ) = mount_nfs('2001:db8::5');
    is( $rc, 0, 'it exits 0' ) or diag $err;
    my $line = "[2001:db8::5]:/bogus/export $dir/mnt nfs vers=4.1,hard,_netdev 0 0";
    ok( ( grep { $_ eq $line } split m/\n/, $fstab ), 'and puts the address in brackets, because a colon also ends the server' );
};

subtest 'an export that is mounted already, from an earlier provision' => sub {
    my $line = 'nfs.test.test:/bogus/export MNT nfs vers=4.1,hard,_netdev 0 0';
    my ( $rc, $err, $ran, $dir, $fstab ) = mount_nfs( 'nfs.test.test', FAKE_MOUNTED => 1, FSTAB_TEXT => "$FSTAB$line\n" );
    is( $rc,        0,                                    'it exits 0' ) or diag $err;
    is( $ran->[0],  'systemctl daemon-reload',            'and leaves the mountpoint alone, because what chattr sees there is the export' );
    is( $ran->[-1], 'systemctl start bogus-nfs.mount',    'and starts the unit, which is active already' );
    is( $fstab,     "$FSTAB$line\n" =~ s{MNT}{$dir/mnt}r, 'and does not add the line twice' );
};

subtest 'a mountpoint whose options changed' => sub {
    my $old = "old.test.test:/bogus/old MNT nfs vers=3,_netdev 0 0\n";
    my ( $rc, $err, undef, $dir, $fstab ) = mount_nfs( 'nfs.test.test', FSTAB_TEXT => "$FSTAB$old" );
    is( $rc,    0,                                                                                 'it exits 0' ) or diag $err;
    is( $fstab, "$FSTAB" . "nfs.test.test:/bogus/export $dir/mnt nfs vers=4.1,hard,_netdev 0 0\n", 'and replaces the line of the mountpoint, and keeps the comments and the other lines' );
};

subtest 'an export that does not mount' => sub {
    my ( $rc, $err, $ran, $dir ) = mount_nfs( 'nfs.test.test', FAKE_START => 1 );
    is( $rc, 1, 'a unit that fails to start exits 1' );
    my $what = qr{could\ not\ mount\ nfs\.test\.test:/bogus/export};
    like( $err, qr{$what\ at\ \S+/mnt},        'and says what it could not mount where' );
    like( $err, qr{bogus\ status\ of\ status}, 'with the status of the unit' );
    is( $ran->[0], "chattr +i $dir/mnt", 'the mountpoint it leaves is immutable' );

    ($rc) = mount_nfs( 'nfs.test.test', FAKE_NOMOUNT => 1 );
    is( $rc, 1, 'so does a unit that starts, with nothing mounted at the mountpoint' );
};

subtest 'a mountpoint that holds files on the root disk' => sub {
    my ( $rc, $err, $ran, undef, $fstab ) = mount_nfs( 'nfs.test.test', FAKE_LEFTOVER => 'bogus-file' );
    is( $rc, 1, 'it exits 1' );
    like( $err, qr{holds\ files\ on\ the\ root\ disk}, 'and says that the export would hide them' );
    is_deeply( $ran, [], 'and mounts nothing over them' );
    is( $fstab, $FSTAB, 'and leaves fstab alone' );
};

Test::NoWarnings::had_no_warnings();
done_testing();

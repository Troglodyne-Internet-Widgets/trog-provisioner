#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/rootless_podman.t - scripts/rootless_podman: the subordinate ids and the lingering that it gives an account

=cut

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use File::Temp       qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use IPC::Run3();

use FindBin;

my $script = "$FindBin::Bin/../scripts/rootless_podman";

# Fakes of the commands that change the system, which say what they were asked.
my $fakes = tempdir( CLEANUP => 1 );
my $asked = "$fakes/asked";
for my $fake (qw{usermod loginctl systemctl}) {
    File::Slurper::Temp::write_text( "$fakes/$fake", qq{#!/bin/sh\necho $fake "\$*" >> '$asked'\n} );
    chmod 0755, "$fakes/$fake" or die "chmod: $!";
}

# id knows one account, test-podman, with uid 4321.
File::Slurper::Temp::write_text( "$fakes/id", qq{#!/bin/sh\n[ "\$2" = test-podman ] || { echo "id: \$2: no such user" >&2; exit 1; }\necho 4321\n} );
chmod 0755, "$fakes/id" or die "chmod: $!";

my $etc = tempdir( CLEANUP => 1 );

# Runs the script on the subuid and subgid given, and returns its exit and
# what it asked, then what it printed.
sub run_on {
    my ( $subuid, $subgid, @args ) = @_;
    File::Slurper::Temp::write_text( "$etc/subuid", $subuid );
    File::Slurper::Temp::write_text( "$etc/subgid", $subgid );
    unlink $asked;
    local $ENV{PATH}                   = "$fakes:/usr/bin:/bin";
    local $ENV{ROOTLESS_PODMAN_SUBUID} = "$etc/subuid";
    local $ENV{ROOTLESS_PODMAN_SUBGID} = "$etc/subgid";
    IPC::Run3::run3( [ 'bash', $script, @args ], \undef, \my $out, \my $err );
    return ( $? >> 8, [ split m/\n/, ( -e $asked ? File::Slurper::read_text($asked) : q{} ) ], $out . $err );
}

subtest 'an account with no range gets the ids after every range of either file' => sub {
    my ( $exit, $asked_for, $said ) = run_on( "one:100000:65536\ntwo:300000:65536\n", "one:100000:400000\n", 'test-podman' );
    is( $exit, 0, 'it runs' ) or diag $said;
    is_deeply(
        $asked_for,
        [
            'usermod --add-subuids 500000-565535 test-podman',
            'usermod --add-subgids 500000-565535 test-podman',
            'loginctl enable-linger test-podman',
            'systemctl start user@4321.service',
        ],
        'the subgid range of one ends highest, at 500000, so both ranges start there; then it lingers, and starts the instance'
    );
};

subtest 'empty files start at the SUB_UID_MIN of login.defs' => sub {
    my ( $exit, $asked_for, $said ) = run_on( q{}, q{}, 'test-podman' );
    is( $exit,           0,                                                 'it runs' ) or diag $said;
    is( $asked_for->[0], 'usermod --add-subuids 100000-165535 test-podman', 'the first range is 100000 to 165535' );
};

subtest 'an account that has a range keeps it' => sub {
    my ( $exit, $asked_for, $said ) = run_on( "test-podman:100000:65536\n", "test-podman:100000:65536\n", 'test-podman' );
    is( $exit, 0, 'it runs' ) or diag $said;
    is_deeply( $asked_for, [ 'loginctl enable-linger test-podman', 'systemctl start user@4321.service' ], 'and only lingers' );
};

subtest 'an account with a range in one file gets one in the other' => sub {
    my ( $exit, $asked_for, $said ) = run_on( "test-podman:100000:65536\n", q{}, 'test-podman' );
    is( $exit,           0,                                                 'it runs' ) or diag $said;
    is( $asked_for->[0], 'usermod --add-subgids 165536-231071 test-podman', 'the subgid range starts after its subuid range' );
};

subtest 'it refuses an account that does not exist, and changes nothing' => sub {
    my ( $exit, $asked_for, $said ) = run_on( q{}, q{}, 'test-nobody' );
    isnt( $exit, 0, 'it fails' );
    is_deeply( $asked_for, [], 'and asks nothing of usermod, loginctl or systemctl' );
    like( $said, qr/no[ ]such[ ]user/, 'and says why' );
};

subtest 'it refuses to run with no account' => sub {
    my ( $exit, $asked_for, $said ) = run_on( q{}, q{} );
    isnt( $exit, 0, 'it fails' );
    is_deeply( $asked_for, [], 'and changes nothing' );
    like( $said, qr/usage:[ ]rootless_podman/, 'and prints its usage' );
};

had_no_warnings();
done_testing();

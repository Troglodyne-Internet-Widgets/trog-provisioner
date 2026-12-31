#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/user_service.t - scripts/user_service: the lingering, the user manager and the user unit that it gives an account

=cut

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use File::Temp       qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use IPC::Run3();

use FindBin;

my $script = "$FindBin::Bin/../scripts/user_service";

# Fakes of the commands that change the system, which say what they were asked.
my $fakes = tempdir( CLEANUP => 1 );
my $asked = "$fakes/asked";
for my $fake (qw{loginctl systemctl}) {
    File::Slurper::Temp::write_text( "$fakes/$fake", qq{#!/bin/sh\necho $fake "\$*" >> '$asked'\n} );
    chmod 0755, "$fakes/$fake" or die "chmod: $!";
}

# id knows one account, test-critic, with uid 4321.
File::Slurper::Temp::write_text( "$fakes/id", qq{#!/bin/sh\n[ "\$2" = test-critic ] || { echo "id: \$2: no such user" >&2; exit 1; }\necho 4321\n} );
chmod 0755, "$fakes/id" or die "chmod: $!";

# Runs the script, and returns its exit, what it asked, and what it printed.
sub run_with {
    my (@args) = @_;
    unlink $asked;
    local $ENV{PATH} = "$fakes:/usr/bin:/bin";
    IPC::Run3::run3( [ 'bash', $script, @args ], \undef, \my $out, \my $err );
    return ( $? >> 8, [ split m/\n/, ( -e $asked ? File::Slurper::read_text($asked) : q{} ) ], $out . $err );
}

subtest 'an account lingers, gets its user manager, and runs the unit' => sub {
    my ( $exit, $asked_for, $said ) = run_with(qw{test-critic some.service});
    is( $exit, 0, 'it runs' ) or diag $said;
    is_deeply(
        $asked_for,
        [
            'loginctl enable-linger test-critic',
            'systemctl start user@4321.service',
            'systemctl --user --machine=test-critic@.host daemon-reload',
            'systemctl --user --machine=test-critic@.host enable some.service',
            'systemctl --user --machine=test-critic@.host restart some.service',
        ],
        'in this order: the user manager must run before systemctl can ask it, and must read the unit file before it enables it'
    );
};

subtest 'it refuses an account that does not exist, and changes nothing' => sub {
    my ( $exit, $asked_for, $said ) = run_with(qw{test-nobody some.service});
    isnt( $exit, 0, 'it fails' );
    is_deeply( $asked_for, [], 'and asks nothing of loginctl or systemctl' );
    like( $said, qr/no[ ]such[ ]user/, 'and says why' );
};

subtest 'it refuses to run without an account and a unit' => sub {
    foreach my $args ( [], ['test-critic'] ) {
        my ( $exit, $asked_for, $said ) = run_with(@$args);
        isnt( $exit, 0, "it fails with @{[ scalar @$args ]} arguments" );
        is_deeply( $asked_for, [], 'and changes nothing' );
        like( $said, qr/usage:[ ]user_service/, 'and prints its usage' );
    }
};

had_no_warnings();
done_testing();

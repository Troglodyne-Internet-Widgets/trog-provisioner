#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/setup-ufw-egress.t - scripts/setup-ufw-egress: one rule out to each address of
each host, on its port only

=cut

use Test::More;
use Test::NoWarnings;
use File::Temp qw{tempdir};
use File::Slurper::Temp();
use File::Slurper();
use IPC::Run3();

use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/setup-ufw-egress";

# A ufw of our own, first on the PATH, which records each command line it is
# given, and fails when FAKE_UFW_FAILS is set.
my $dir = tempdir( CLEANUP => 1 );
File::Slurper::Temp::write_text( "$dir/ufw", <<"UFW" );
#!/bin/sh
echo "\$*" >> "$dir/calls"
[ -z "\${FAKE_UFW_FAILS:-}" ]
UFW
chmod( 0755, "$dir/ufw" ) or die "Cannot make the fake ufw executable: $!";

# What it exited with, its stderr, and the commands that ufw was given.
sub egress {
    my ( $env, @args ) = @_;

    unlink("$dir/calls");
    local $ENV{PATH} = "$dir:$ENV{PATH}";
    local %ENV = ( %ENV, %$env );
    IPC::Run3::run3( [ $script, @args ], \undef, \my $out, \my $err );
    my $calls = -e "$dir/calls" ? File::Slurper::read_text("$dir/calls") : q{};
    return ( $? >> 8, $err, [ split( m/\n/, $calls ) ] );
}

subtest 'addresses' => sub {
    my ( $rc, $err, $calls ) = egress( {}, qw{192.0.2.5=2049 2001:db8::5=2049 192.0.2.6=111/udp} );
    is( $rc, 0, 'it exits 0' ) or diag $err;
    is_deeply(
        $calls,
        [ 'allow out proto tcp to 192.0.2.5 port 2049', 'allow out proto tcp to 2001:db8::5 port 2049', 'allow out proto udp to 192.0.2.6 port 111' ],
        'each address gets one rule out on its port, tcp unless the port says udp'
    );
};

subtest 'a name' => sub {
    my ( $rc, $err, $calls ) = egress( {}, 'localhost=2049' );
    is( $rc, 0, 'it exits 0' ) or diag $err;
    ok( scalar @$calls, 'it is looked up, and allowed by address' );
    my %loopback = map { ( "allow out proto tcp to $_ port 2049" => 1 ) } qw{127.0.0.1 ::1};
    is_deeply( [ grep { !$loopback{$_} } @$calls ], [], 'only at the addresses of the name' ) or diag explain $calls;
};

subtest 'a name with no address' => sub {
    my ( $rc, $err, $calls ) = egress( {}, '192.0.2.5=2049', 'nothing.invalid=2049' );
    isnt( $rc, 0, 'it fails' );
    like( $err, qr{nothing\.invalid[ ]has[ ]no[ ]address}, 'and names the host' );
    is_deeply( $calls, [], 'and allows nothing, not even the host that it found' );
};

subtest 'an argument that is not HOST=PORT' => sub {
    my ( $rc, $err, $calls ) = egress( {}, '192.0.2.5=nfs' );
    isnt( $rc, 0, 'it fails' );
    like( $err, qr{is[ ]not[ ]HOST=PORT}, 'and says what it takes' );
    is_deeply( $calls, [], 'and allows nothing' );
};

subtest 'a rule that ufw refuses' => sub {
    my ( $rc, $err ) = egress( { FAKE_UFW_FAILS => 1 }, '192.0.2.5=2049' );
    isnt( $rc, 0, 'fails the build' );
    my $rule = 'ufw allow out proto tcp to 192.0.2.5 port 2049 failed';
    ok( index( $err, $rule ) >= 0, 'and names the rule' ) or diag $err;
};

subtest '--dry-run' => sub {
    my ( $rc, $err, $calls ) = egress( {}, '--dry-run', '192.0.2.5=2049' );
    is( $rc, 0, 'it exits 0' ) or diag $err;
    is_deeply( $calls, ['--dry-run allow out proto tcp to 192.0.2.5 port 2049'], 'and every rule is a dry run' );
};

Test::NoWarnings::had_no_warnings();
done_testing();

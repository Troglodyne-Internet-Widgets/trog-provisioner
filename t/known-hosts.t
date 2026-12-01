#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/known-hosts.t - bin/known_hosts pins the host key of each built guest, from
the store

=cut

use Test::More;
use Capture::Tiny qw{capture};
use File::Temp    qw{tempdir};
use IPC::Run3();

use FindBin;
use FindBin::libs;

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use File::Slurper();
use File::Slurper::Temp();

use Provisioner::Cookbook();
use Provisioner::Utils();
use Trog::Credentials();
use Trog::Secrets();

my $script = "$FindBin::Bin/../bin/known_hosts";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

my ( $BUILT, $UNBUILT ) = qw{built.test.test unbuilt.test.test};

File::Slurper::Temp::write_text( "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml", "---\n_base:\n  _global:\n    install_dir: /bogus/domains\n$BUILT:\n  ntp:\n$UNBUILT:\n  ntp:\n" );
Provisioner::Cookbook->forget();
Trog::Credentials->remember( 'keepass', 'pw' );

my $private = Provisioner::Utils::new_ssh_private_key( 'Ed25519', 256, "root\@$BUILT" );
my $public  = Provisioner::Utils::ssh_pubkey_from_private( \$private );

my $store = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
my $ref   = Provisioner::Cookbook->load('sshd')->host_key_ref($BUILT);
Trog::Secrets->create( $store, 'pw', $ref => $private );

my $shared = "$ENV{TROG_PROVISIONER_CONFIG}/known_hosts";

subtest '--print writes no file' => sub {
    my ( $out, $err, $rc ) = capture { Trog::Bin::KnownHosts::main( '--print', '--secrets', $store ) };
    is( $rc,  0,                  'it succeeds' );
    is( $out, "$BUILT $public\n", 'and prints the line of the built guest' );
    like( $err, qr/No[ ]host[ ]key[ ]in[ ]the[ ]store[ ]for[ ]\Q$UNBUILT\E/, 'naming the guest that has no key' );
    ok( !-e $shared, 'and the shared file is not there' );
};

subtest 'it fills the shared file, and merges into another' => sub {
    my $mine = tempdir( CLEANUP => 1 ) . '/known_hosts';
    File::Slurper::Temp::write_text( $mine, "$BUILT ssh-rsa AAAAstale\nfar.test.test ssh-ed25519 AAAAfar\n" );

    my ( $out, undef, $rc ) = capture { Trog::Bin::KnownHosts::main( '--secrets', $store, '--merge', $mine ) };
    is( $rc,  0,                                                                  'it succeeds' );
    is( $out, "Pinned 1 host key(s) in $shared\nPinned 1 host key(s) in $mine\n", 'and says where it pinned' );

    is( File::Slurper::read_text($shared), "$BUILT $public\n",                                    'the shared file has the pin' );
    is( File::Slurper::read_text($mine),   "far.test.test ssh-ed25519 AAAAfar\n$BUILT $public\n", 'and the merge replaced the stale key, and kept the other host' );
};

# pod2usage exits, so these run in a process of their own.
subtest 'usage errors' => sub {
    my sub run (@args) {
        my $said = q{};
        IPC::Run3::run3( [ $^X, $script, @args ], \undef, \$said, \$said );
        return ( $? >> 8, $said );
    }

    my ( $rc, $said ) = run( '--secrets', $store, qw{--print --merge /bogus/kh} );
    is( $rc, 2, '--print with --merge is refused' ) or diag $said;
    like( $said, qr/does[ ]not[ ]go[ ]with[ ]--merge/, 'saying why' );

    ( $rc, $said ) = run( '--secrets', $store, $BUILT );
    is( $rc, 2, 'and so is an argument' ) or diag $said;
};

done_testing();

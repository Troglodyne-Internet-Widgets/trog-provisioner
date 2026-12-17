#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/relay_files.t - scripts/relay_files: the lock and the ban keys that the relay
clients share

=cut

use Test::More;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};
use File::Temp();
use File::Slurper();
use File::Slurper::Temp();
use MIME::Base64();
use Fcntl();
use POSIX();
use Time::HiRes();

use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/relay_files";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

# The lock of $dir, held as another client holds it, until it is closed.
sub held_lock {
    my ($dir) = @_;
    open( my $held, '>>', "$dir/.lock" ) or die "Cannot open the lock: $!";
    flock( $held, Fcntl::LOCK_EX() )     or die "Cannot take the lock: $!";    ## no critic (PreferredModules) -- relay_files locks with the builtin, which the system perl of a relay has, so the test holds the same lock
    return $held;
}

subtest 'a registration waits for another one, but not forever' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    local $Trog::RelayFiles::LOCK_WAIT = 0.5;

    my $held  = held_lock($dir);
    my $start = Time::HiRes::time();
    my $err   = exception { Trog::RelayFiles::lock_dir( $dir, 'some_client' ) };
    my $took  = Time::HiRes::time() - $start;
    like( $err, qr/held[ ]\S+\/[.]lock[ ]for[ ]all[ ]of[ ]the[ ]0[.]5[ ]seconds/, 'a lock that another one holds for too long is an error that names the file' );
    like( $err, qr/-C[ ]some_client[ ]shows/,                                     'and the client to look for' );
    cmp_ok( $took, '>=', 0.5, 'after the whole of the wait' );

    # A child that lets go partway through the wait.
    local $Trog::RelayFiles::LOCK_WAIT = 5;
    my $pid = fork() // die "Cannot fork: $!";
    if ( !$pid ) {
        Time::HiRes::sleep(0.5);
        POSIX::_exit( close($held) ? 0 : 1 );
    }
    close $held or die "Cannot close the lock: $!";
    ok( Trog::RelayFiles::lock_dir( $dir, 'some_client' ), 'and the lock that the other one gives back is taken' );
    waitpid( $pid, 0 );
};

subtest 'a ban key runs relay_ban for its domain and set, from its guest alone' => sub {
    my $dir       = File::Temp::tempdir( CLEANUP => 1 );
    my $files     = Test::MockModule->new( 'Trog::RelayFiles', no_auto => 1 );
    my $keygen_ok = 1;
    $files->redefine(
        run => sub {
            my (@command) = @_;
            return ( 'ssh-keygen said no', 0 ) unless $keygen_ok;
            my ($file) = map { $command[ $_ + 1 ] } grep { $command[$_] eq '-f' } 0 .. $#command;
            File::Slurper::Temp::write_text( $file,       "PRIVATE KEY\n" );
            File::Slurper::Temp::write_text( "$file.pub", "ssh-ed25519 AAAAbogus bans of web.test.test\n" );
            return ( q{}, 1 );
        }
    );

    my @for = qw{web.test.test 192.0.2.10 somerelay-bans};
    my $key = Trog::RelayFiles::issue_ban_key( $dir, @for );
    is( MIME::Base64::decode_base64($key), "PRIVATE KEY\n", 'the private half comes back in base64' );
    unlike( $key, qr/\n/, 'on one line' );
    my $authorized = File::Slurper::read_text("$dir/authorized_keys.root");
    my $ban        = qr/relay_ban[ ]somerelay-bans[ ]web[.]test[.]test/;
    my $command    = qr/command="\S+\/$ban"/;
    my $from       = qr/from="192[.]0[.]2[.]10"/;
    like( $authorized, qr/\Arestrict,$from,$command[ ]ssh-ed25519[ ]AAAAbogus[ ]/, 'and root takes the public half for relay_ban alone' );

    File::Slurper::Temp::write_text( "$dir/bare.test.test.ban.pub", "ssh-ed25519 AAAAbare bans of bare.test.test\n" );
    Trog::RelayFiles::write_authorized_keys($dir);
    is( scalar( () = File::Slurper::read_text("$dir/authorized_keys.root") =~ m/^/mg ), 1, 'a bare key is not authorized, because it would log in as root with no restriction' );

    $keygen_ok = 0;
    my $failed = qr/Could[ ]not[ ]make[ ]the[ ]key[ ]of[ ]web[.]test[.]test:/;
    like( exception { Trog::RelayFiles::issue_ban_key( $dir, @for ) }, qr/$failed[ ]ssh-keygen[ ]said[ ]no/, 'a failed ssh-keygen dies' );
    like( File::Slurper::read_text("$dir/authorized_keys.root"),       qr/AAAAbogus/,                        'and keeps the key that the domain had' );

    Trog::RelayFiles::revoke_ban_key( $dir, 'web.test.test' );
    ok( !-e "$dir/web.test.test.ban.pub", 'a revocation removes the key' );
    is( File::Slurper::read_text("$dir/authorized_keys.root"),                   q{},   'and root no longer takes it' );
    is( exception { Trog::RelayFiles::revoke_ban_key( $dir, 'web.test.test' ) }, undef, 'and a key that is gone already is no error' );
};

subtest 'dns_name: a name of the DNS in lower case, with no empty label and no hyphen as the first or last character of a label' => sub {
    foreach my $good (qw{web.test.test a-b.test x1.y2.test}) {
        is( Trog::RelayFiles::dns_name($good), 1, "$good is a name" );
    }
    foreach my $bad ( qw{-a.test a-.test a..test a.-.test a.test. A.test test a_b.test}, "a.test\n", q{}, undef ) {
        is( Trog::RelayFiles::dns_name($bad), 0, ( $bad // 'undef' ) =~ s/\n/\\n/gr . ' is not' );
    }
};

subtest 'upstream: an IPv4 address and a port of 1 to 65535' => sub {
    foreach my $good (qw{192.0.2.10:8443 0.0.0.0:1 255.255.255.255:65535}) {
        is( Trog::RelayFiles::upstream($good), 1, "$good is an upstream" );
    }
    foreach my $bad ( qw{999.0.2.1:80 192.0.2.1:99999 192.0.2.1:65536 192.0.2.1:0 192.0.2.1 192.0.2.1: 192.0.2:80 web.test:80 192.0.2.1:80:80 192.0.2.1:8a 192.0.2.1:80.5 192.0.2.1:-80 192.0.2.1:Inf 192.0.2.1:NaN}, "192.0.2.1:80\n", '192.0.2.1: 80', undef ) {
        is( Trog::RelayFiles::upstream($bad), 0, ( $bad // 'undef' ) =~ s/\n/\\n/gr . ' is not' );
    }
};

subtest 'port_pair: two ports of 1 to 65535, each spelled as its number' => sub {
    my %good = (
        '8448=8449' => [ 8448, 8449 ],
        '1=65535'   => [ 1,    65535 ],
    );
    foreach my $pair ( sort keys %good ) {
        is_deeply( [ Trog::RelayFiles::port_pair($pair) ], $good{$pair}, "$pair is the ports @{ $good{$pair} }" );
    }

    # A port names a file and goes into a file of nginx, so it has one spelling.
    foreach my $bad ( qw{8448 8448= =8449 8448=8449=8450 0=8449 8448=0 -1=8449 +8448=8449 65536=8449 8448=65536 8448.5=8449 Inf=8449 NaN=8449 8448=NaN abc=8449 8448=8449a 0x20=8449 08448=8449 1e4=8449}, "8448=8449\n", ' 8448=8449', '8448 =8449', q{}, undef ) {
        is_deeply( [ Trog::RelayFiles::port_pair($bad) ], [], ( $bad // 'undef' ) =~ s/\n/\\n/gr . ' is not' );
    }
};

done_testing;

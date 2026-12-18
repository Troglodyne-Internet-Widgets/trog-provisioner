#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Trog-KnownHosts.t - the host keys of the guests, from the store to a
known_hosts file that ssh accepts

=cut

use Test::More;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use IPC::Run3();
use MIME::Base64 qw{encode_base64};
use Digest::SHA();

use FindBin::libs;

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use File::Slurper();
use File::Slurper::Temp();

use Provisioner::Cookbook();
use Provisioner::Utils();
use Trog::Secrets();

use_ok('Trog::KnownHosts') or BAIL_OUT('Trog::KnownHosts does not load; there is nothing to test');

my ( $HOST, $TENANT, $ALONE, $UNBUILT ) = qw{host.test.test blog.test.test alone.test.test unbuilt.test.test};

File::Slurper::Temp::write_text(
    "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml",
    "---\n_base:\n  _global:\n    install_dir: /bogus/domains\n_shared:\n  $HOST:\n    - $TENANT\n$HOST:\n  ntp:\n$TENANT:\n  ntp:\n$ALONE:\n  ntp:\n$UNBUILT:\n  ntp:\n"
);
Provisioner::Cookbook->forget();

my %key = map { $_ => Provisioner::Utils::new_ssh_private_key( 'Ed25519', 256, "root\@$_" ) } $HOST, $ALONE;

# What ssh-keygen says is the public half, so the test does not trust the code
# that it tests to derive it.
my sub keygen_public ($private) {
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/k", "$private\n" );
    chmod oct('0600'), "$dir/k";
    my $out = q{};
    IPC::Run3::run3( [ qw{ssh-keygen -y -f}, "$dir/k" ], \undef, \$out, \undef );    ## no critic (PreferredBinaries) -- the oracle must not be the code under test
    my ( $type, $b64 ) = split( q{ }, $out );
    return "$type $b64";
}

subtest 'machines() puts a tenant on the line of its host' => sub {
    my %names = Trog::KnownHosts->machines();
    is_deeply(
        \%names,
        { $HOST => [ $HOST, $TENANT ], $ALONE => [$ALONE], $UNBUILT => [$UNBUILT] },
        'one line for each machine, the machine first'
    ) or diag explain \%names;
};

subtest 'entry() derives the public half that ssh-keygen derives' => sub {
    my $entry = Trog::KnownHosts->entry( $key{$HOST}, $HOST, $TENANT );
    is( $entry->{public}, keygen_public( $key{$HOST} ), 'the same key' );
    is_deeply( $entry->{names}, [ $HOST, $TENANT ], 'for the names that it was given' );

    like( exception { Trog::KnownHosts->entry( 'not a key', $HOST ) }, qr/Could[ ]not[ ]derive/, 'a value that is not a key dies' );
    unlike( exception { Trog::KnownHosts->entry( 'not a key', $HOST ) }, qr/not[ ]a[ ]key/, 'without quoting the value' );
    like( exception { Trog::KnownHosts->entry( $key{$HOST} ) }, qr/needs[ ]a[ ]name/, 'and a line with no name dies' );
};

subtest 'from_store() opens the store and skips a guest that was never built' => sub {
    my $store = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    my %value_by_ref;
    foreach my $machine ( $HOST, $ALONE ) {
        $value_by_ref{ Provisioner::Cookbook->load('sshd')->host_key_ref($machine) } = $key{$machine};
    }
    Trog::Secrets->create( $store, 'pw', %value_by_ref );

    my ( $entries, $missing ) = Trog::KnownHosts->from_store( $store, 'pw' );
    is_deeply( [ map { $_->{names} } @$entries ], [ [$ALONE], [ $HOST, $TENANT ] ], 'an entry for each built machine, sorted' );
    is( $entries->[1]{public}, keygen_public( $key{$HOST} ), 'with the key of that machine' );
    is_deeply( $missing, [$UNBUILT], 'and the machine with no key is named' );
};

subtest 'merge() replaces the old pins of its names, and keeps the rest' => sub {
    my $entry = Trog::KnownHosts->entry( $key{$HOST}, $HOST, $TENANT );

    my $salt   = 'saltsaltsaltsaltsalt';
    my $hashed = '|1|' . encode_base64( $salt, q{} ) . '|' . encode_base64( Digest::SHA::hmac_sha1( $TENANT,           $salt ), q{} );
    my $other  = '|1|' . encode_base64( $salt, q{} ) . '|' . encode_base64( Digest::SHA::hmac_sha1( 'other.test.test', $salt ), q{} );

    my $old = join(
        q{},
        "# a comment\n",
        "\n",
        "$HOST ssh-rsa AAAAold\n",
        "other.test.test,HOST.TEST.TEST ssh-ed25519 AAAAshared\n",
        "$hashed ssh-ed25519 AAAAhashed\n",
        "$other ssh-ed25519 AAAAotherhashed\n",
        "[$HOST]:2222 ssh-ed25519 AAAAport\n",
        "\@cert-authority *.test.test ssh-ed25519 AAAAca\n",
        "far.test.test ssh-ed25519 AAAAfar",
    );

    my $new  = Trog::KnownHosts->merge( $old, $entry );
    my $want = join(
        q{},
        "# a comment\n",
        "\n",
        "other.test.test ssh-ed25519 AAAAshared\n",
        "$other ssh-ed25519 AAAAotherhashed\n",
        "[$HOST]:2222 ssh-ed25519 AAAAport\n",
        "\@cert-authority *.test.test ssh-ed25519 AAAAca\n",
        "far.test.test ssh-ed25519 AAAAfar\n",
        "$HOST,$TENANT $entry->{public}\n",
    );
    is( $new, $want, 'the stale key, another type, a name in any case and a matching hash go; the rest stays' );

    is( Trog::KnownHosts->merge( $new, $entry ), $new,                               'a second merge changes nothing' );
    is( Trog::KnownHosts->merge( q{},  $entry ), "$HOST,$TENANT $entry->{public}\n", 'an empty file gets the line alone' );
};

subtest 'update() writes a file that ssh-keygen finds the key in' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = "$dir/known_hosts";

    my $entry = Trog::KnownHosts->entry( $key{$HOST}, $HOST, $TENANT );
    Trog::KnownHosts->update( $file, $entry );
    is( ( stat $file )[2] & oct('7777'), oct('0644'), 'a new file gets 0644' );

    foreach my $name ( $HOST, $TENANT ) {
        my $out = q{};
        IPC::Run3::run3( [ 'ssh-keygen', '-F', $name, '-f', $file ], \undef, \$out, \undef );    ## no critic (PreferredBinaries) -- what ssh itself makes of the file is the point
        is( $? >> 8, 0, "ssh-keygen finds $name" );
        like( $out, qr/\Q$entry->{public}\E/, 'with the key from the store' );
    }

    chmod oct('0600'), $file;
    Trog::KnownHosts->update( $file, Trog::KnownHosts->entry( $key{$ALONE}, $ALONE ) );
    is( ( stat $file )[2] & oct('7777'), oct('0600'), 'a file that is there keeps its mode' );
    like( File::Slurper::read_text($file), qr/\Q$HOST\E,\Q$TENANT\E/, 'and the lines of other machines' );
};

subtest 'pins() says whether a line holds a key for a name, plain or hashed' => sub {
    my $salt   = 'twenty bytes of salt';
    my $hashed = '|1|' . encode_base64( $salt, q{} ) . '|' . encode_base64( Digest::SHA::hmac_sha1( 'hashed.test.test', $salt ), q{} );
    my $text   = join q{},
      "# comment.test.test ssh-ed25519 AAAAcomment\n",
      "\@cert-authority marked.test.test ssh-ed25519 AAAAmarked\n",
      "host.test.test,$TENANT ssh-ed25519 AAAAhost\n",
      "$hashed ssh-ed25519 AAAAhashed\n";

    is( Trog::KnownHosts->pins( $text, $TENANT ),             1, 'a name among the names of a line' );
    is( Trog::KnownHosts->pins( $text, 'HOST.test.test' ),    1, 'in any case, as ssh compares them' );
    is( Trog::KnownHosts->pins( $text, 'hashed.test.test' ),  1, 'and a name that ssh hashed' );
    is( Trog::KnownHosts->pins( $text, 'other.test.test' ),   0, 'and not a name that no line holds' );
    is( Trog::KnownHosts->pins( $text, 'comment.test.test' ), 0, 'nor one in a comment' );
    is( Trog::KnownHosts->pins( $text, 'marked.test.test' ),  0, 'nor one on a line with a marker, which is no pin of the host' );
    is( Trog::KnownHosts->pins( q{},   $TENANT ),             0, 'and an empty file pins nothing' );
};

is( Trog::KnownHosts->path(), "$ENV{TROG_PROVISIONER_CONFIG}/known_hosts", 'path() is in the configuration directory' );

done_testing();

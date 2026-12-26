#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Packager-Deb.t - a vendor archive, from what a recipe names to the
files that apt reads

=cut

use Test::More;
use Test::Fatal;
use Test::MockModule qw{strict};
use Test::NoWarnings qw{had_no_warnings};
use MIME::Base64     qw{decode_base64};
use File::Slurper::Temp();
use File::Temp();
use File::Which();
use IPC::Run3();

use FindBin::libs;

use_ok('Provisioner::Packager::Deb');

my $ARMORED = "-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nmQINBGbogus\n-----END PGP PUBLIC KEY BLOCK-----\n";

# An old-format public key packet starts 0x99.
my $BINARY = pack( 'C*', 0x99, 0x01, 0x0d ) . 'bogus-binary-key';

# What the network answers, by URL.  A URL that is not here is a 404, a hash
# reference is the whole response, and every request is counted.
my ( %answer, %asked );
my $mock = Test::MockModule->new('Provisioner::Packager::Deb');
$mock->redefine(
    fetch => sub {
        my ($url) = @_;
        $asked{$url}++;
        return { success => 0, status => 404, reason => 'Not Found', content => q{} } unless exists $answer{$url};
        return $answer{$url} if ref $answer{$url};
        return { success => 1, status => 200, reason => 'OK', content => $answer{$url} };
    },
    trim_key => sub { "trimmed:$_[0]" },
);

sub source {
    my (%over) = @_;
    return {
        name       => 'vendor',
        uri        => 'https://apt.vendor.test/debian',
        suites     => ['stable'],
        components => ['main'],
        key        => 'https://apt.vendor.test/key.asc',
        %over,
    };
}

subtest 'merge: what a source must say' => sub {
    my @ok = Provisioner::Packager::Deb->merge( source() );
    is( scalar @ok, 1, 'a whole source passes' );

    like( exception { Provisioner::Packager::Deb->merge( source( name   => 'Vendor Archive' ) ) },        qr/Vendor[ ]Archive[ ]is[ ]not[ ]a[ ]valid[ ]apt[ ]source/, 'a name that is not a file name is refused, by name' );
    like( exception { Provisioner::Packager::Deb->merge( source( key    => undef ) ) },                   qr/not[ ]a[ ]valid/,                                        'a source with no key is refused' );
    like( exception { Provisioner::Packager::Deb->merge( source( uri    => 'ftp://apt.vendor.test' ) ) }, qr/uri/,                                                    'and one that apt cannot fetch over http' );
    like( exception { Provisioner::Packager::Deb->merge( source( suites => [] ) ) },                      qr/suites/,                                                 'and one with no suite' );
    like( exception { Provisioner::Packager::Deb->merge( source( pin    => { packages => 'x' } ) ) },     qr/priority/,                                               'and a pin with no priority' );
    like( exception { Provisioner::Packager::Deb->merge( source( signed => 1 ) ) },                       qr/signed/,                                                 'and a key it does not know' );
};

subtest 'merge: two recipes can name one archive' => sub {
    my @same = Provisioner::Packager::Deb->merge( source(), source() );
    is( scalar @same, 1, 'the same archive twice is one source' );

    like(
        exception { Provisioner::Packager::Deb->merge( source(), source( suites => ['testing'] ) ) },
        qr/Two[ ]recipes[ ]name[ ]the[ ]apt[ ]source[ ]vendor/,
        'and one name for two different archives is refused'
    );

    my ($pinned) = Provisioner::Packager::Deb->merge( source( pin => { priority => 600 } ) );
    is( $pinned->{pin}{packages}, q{*}, 'a pin with no packages pins every package' );
};

subtest 'files: an armored key, a source and a pin' => sub {
    %answer = (
        'https://apt.vendor.test/key.asc'                         => $ARMORED,
        'https://apt.vendor.test/debian/dists/stable/InRelease'   => q{},
        'https://apt.vendor.test/debian/dists/unstable/InRelease' => q{},
    );
    my @files = Provisioner::Packager::Deb->files(
        Provisioner::Packager::Deb->merge(
            source(
                uri           => 'https://apt.vendor.test/debian/',
                suites        => [qw{stable unstable}],
                components    => [qw{main contrib}],
                architectures => ['amd64'],
                pin           => { packages => 'vendor-*', priority => 600 },
            )
        )
    );
    my %file = map { $_->{path} => $_ } @files;

    is_deeply( [ sort keys %file ], [qw{/etc/apt/keyrings/vendor.gpg /etc/apt/preferences.d/vendor.pref /etc/apt/sources.list.d/vendor.sources}], 'a key, a source and a pin' );
    is( decode_base64( $file{'/etc/apt/keyrings/vendor.gpg'}{content} ), "trimmed:$ARMORED", 'the armored key as trim_key leaves it, in a .gpg' );
    is( $file{'/etc/apt/keyrings/vendor.gpg'}{encoding},                 'b64',              'in base64, because the user-data is text' );
    is( index( $file{'/etc/apt/keyrings/vendor.gpg'}{content}, "\n" ),   -1,                 'on one line, which the user-data indents once' );
    is( $file{'/etc/apt/sources.list.d/vendor.sources'}{content},        <<'SOURCES',        'the source in deb822, signed by that key' );
Types: deb
URIs: https://apt.vendor.test/debian/
Suites: stable unstable
Components: main contrib
Architectures: amd64
Signed-By: /etc/apt/keyrings/vendor.gpg
SOURCES
    is( $file{'/etc/apt/preferences.d/vendor.pref'}{content},              "Package: vendor-*\nPin: origin apt.vendor.test\nPin-Priority: 600\n", 'the pin names the host of the archive' );
    is( $asked{'https://apt.vendor.test/debian/dists/unstable/InRelease'}, 1,                                                                     'each suite was asked for, without the doubled slash' );
    is( scalar( grep { $_->{permissions} ne '0644' } @files ),             0,                                                                     'every file is 0644' );
};

subtest 'files: a binary key' => sub {
    %answer = (
        'https://apt.binary.test/key.gpg'                => $BINARY,
        'https://apt.binary.test/dists/stable/InRelease' => q{},
    );
    my @files = Provisioner::Packager::Deb->files( source( name => 'binary', uri => 'https://apt.binary.test', key => 'https://apt.binary.test/key.gpg' ) );
    my ($key) = grep { index( $_->{path}, 'keyrings' ) >= 0 } @files;

    is( $key->{path},                     '/etc/apt/keyrings/binary.gpg', 'a binary key goes in a .gpg too' );
    is( $key->{encoding},                 'b64',                          'base64, because the user-data is text' );
    is( decode_base64( $key->{content} ), "trimmed:$BINARY",              'and it decodes to the key as trim_key leaves it' );
    ok( !grep( { index( $_->{path}, 'preferences' ) >= 0 } @files ), 'no pin without one' );
};

subtest 'files: what stops the build' => sub {
    %answer = ( 'https://apt.portal.test/key' => "<html>Please log in</html>\n" );
    my $page = exception { Provisioner::Packager::Deb->files( source( name => 'portal', key => 'https://apt.portal.test/key' ) ) };
    $page //= q{};
    like( $page, qr/is[ ]not[ ]a[ ]PGP[ ]key/, 'a page in place of a key' );
    like( $page, qr{apt[.]portal[.]test/key},  'names where it came from' );

    %answer = ();
    my $gone = exception { Provisioner::Packager::Deb->files( source( name => 'gone', key => 'https://apt.gone.test/key' ) ) };
    $gone //= q{};
    like( $gone, qr/Could[ ]not[ ]fetch[ ]the[ ]signing[ ]key/, 'a key that is not there' );
    like( $gone, qr/apt[ ]source[ ]gone[ ]from[ ]\S+:[ ]404/,   'names the source and the answer' );

    %answer = ( 'https://apt.silent.test/key' => { success => 0, status => 599, reason => 'Internal Exception', content => "Could not connect to 'apt.silent.test:443': Connection timed out\n" } );
    my $silent = exception { Provisioner::Packager::Deb->files( source( name => 'silent', key => 'https://apt.silent.test/key' ) ) };
    $silent //= q{};
    like( $silent, qr/599[ ]Could[ ]not[ ]connect.*Connection[ ]timed[ ]out$/m, 'a key that never answered names why, not "Internal Exception"' );

    %answer = ( 'https://apt.nosuite.test/key' => $ARMORED );
    my $suite = exception { Provisioner::Packager::Deb->files( source( name => 'nosuite', uri => 'https://apt.nosuite.test', key => 'https://apt.nosuite.test/key', suites => ['noble'] ) ) };
    $suite //= q{};
    like( $suite, qr/The[ ]apt[ ]source[ ]nosuite[ ]has[ ]no[ ]suite[ ]noble/, 'an archive with no index for the suite' );
    like( $suite, qr{/dists/noble/InRelease[ ]answered[ ]404},                 'names what it asked for' );
    like( $suite, qr{/dists/noble/Release[.]gpg[ ]answered[ ]404},             'and the detached signature that it asked for next' );
};

subtest 'files: a suite signed by Release.gpg, with no InRelease' => sub {
    %answer = (
        'https://apt.detached.test/key'                     => $ARMORED,
        'https://apt.detached.test/dists/noble/Release.gpg' => q{},
    );
    my @files = Provisioner::Packager::Deb->files( source( name => 'detached', uri => 'https://apt.detached.test', key => 'https://apt.detached.test/key', suites => ['noble'] ) );
    ok( scalar( grep { $_->{path} eq '/etc/apt/sources.list.d/detached.sources' } @files ), 'is a suite that apt reads' );
    is( $asked{'https://apt.detached.test/dists/noble/InRelease'}, 1, 'after it asked for InRelease first' );
};

subtest 'files: a key is fetched once' => sub {
    %answer = (
        'https://apt.once.test/key'                    => $ARMORED,
        'https://apt.once.test/dists/stable/InRelease' => q{},
    );
    my $once = source( name => 'once', uri => 'https://apt.once.test', key => 'https://apt.once.test/key' );
    Provisioner::Packager::Deb->files($once);
    Provisioner::Packager::Deb->files($once);
    is( $asked{'https://apt.once.test/key'},                    1, 'for two domains that name it' );
    is( $asked{'https://apt.once.test/dists/stable/InRelease'}, 1, 'and so is each suite' );
};

# Keys that gpg makes here, and what gpg says their fingerprints are, so that
# key_fingerprints is held to gpg rather than to itself.
subtest 'files: a key that must have its fingerprint' => sub {
    my $gpg = File::Which::which('gpg');
    plan skip_all => 'no gpg here to make keys with' unless $gpg;
    my $home = File::Temp::tempdir( CLEANUP => 1 );
    my $run  = sub {
        my (@args) = @_;
        IPC::Run3::run3( [ $gpg, '--homedir', $home, '--batch', @args ], \undef, \my $out, \my $err );
        die "gpg @args: $err" if $?;
        return $out;
    };
    $run->( qw{--passphrase}, q{}, '--quick-gen-key', 'one <one@test.test>', qw{rsa2048 sign never} );
    $run->( qw{--passphrase}, q{}, '--quick-gen-key', 'two <two@test.test>', qw{ed25519 sign never} );
    my %fpr = map { local ($_) = $_; ( $_ => ( $run->( qw{--with-colons --list-keys}, "$_\@test.test" ) =~ m/^fpr:+([[:xdigit:]]{40}):/m )[0] ) } qw{one two};
    $run->( '--passphrase', q{}, '--quick-add-key', $fpr{one}, qw{rsa2048 encr never} );

    my $armored = $run->( qw{--armor --export}, 'one@test.test' );
    my $binary  = $run->( qw{--export},         'one@test.test' );
    my $both    = $run->(qw{--armor --export});
    is_deeply( [ Provisioner::Packager::Deb::key_fingerprints($armored) ],      [ $fpr{one} ],              'the fingerprint of an armored key, with a subkey, is what gpg says, once' );
    is_deeply( [ Provisioner::Packager::Deb::key_fingerprints($binary) ],       [ $fpr{one} ],              'and of the same key in binary' );
    is_deeply( [ sort( Provisioner::Packager::Deb::key_fingerprints($both) ) ], [ sort @fpr{qw{one two}} ], 'and a file of two keys has two' );
    like( exception { Provisioner::Packager::Deb::key_fingerprints('not a key') }, qr/gpg[ ]reads[ ]no[ ]OpenPGP[ ]key/, 'what is not a key is refused' );
    {
        no warnings 'once';
        local @Provisioner::Packager::Deb::GPG = ('/bogus/gpg');
        like( exception { Provisioner::Packager::Deb::key_fingerprints($armored) }, qr/needs[ ]gpg/,            'and without gpg, nothing is trusted' );
        like( Provisioner::Packager::Deb->gpg_error,                                qr/gpg[ ]does[ ]not[ ]run/, 'which gpg_error says' );

        # A gpg from before --show-keys, which says only its version.
        my $old = "$home/old-gpg";
        File::Slurper::Temp::write_text( $old, qq{#!/bin/sh\necho 'gpg (GnuPG) 2.2.4'\n} );
        chmod 0755, $old or die "chmod: $!";
        local @Provisioner::Packager::Deb::GPG = ($old);
        like( Provisioner::Packager::Deb->gpg_error, qr/GnuPG[ ]2[.]2[.]4.*2[.]2[.]8[ ]or[ ]later/, 'and so for a gpg too old to show a key without importing it' );
    }
    is( Provisioner::Packager::Deb->gpg_error, undef, 'the gpg here reads keys' );

    my %suite = ( 'https://apt.fpr.test/dists/stable/InRelease' => q{} );
    %answer = ( %suite, 'https://apt.fpr.test/one.asc' => $armored, 'https://apt.fpr.test/both.asc' => $both );
    my %fpr_source = ( name => 'fpr', uri => 'https://apt.fpr.test', key => 'https://apt.fpr.test/one.asc' );
    my ($keyring)  = Provisioner::Packager::Deb->files( source( %fpr_source, fingerprint => lc $fpr{one} ) );
    is( decode_base64( $keyring->{content} ), "trimmed:$armored", 'a key with the fingerprint of its source is written, whatever its case' );
    like( exception { Provisioner::Packager::Deb->files( source( %fpr_source, fingerprint => $fpr{two} ) ) }, qr/is[ ]$fpr{one},[ ]not[ ]$fpr{two}/, 'one with another stops the build' );
    like( exception { Provisioner::Packager::Deb->files( source( %fpr_source, key => 'https://apt.fpr.test/both.asc', fingerprint => $fpr{one} ) ) }, qr/[ ]and[ ]/, 'and so does a file that holds a second key beside it' );

    is( scalar Provisioner::Packager::Deb->merge( source( fingerprint => $fpr{one} ) ), 1, 'merge takes a source with a fingerprint' );
    like( exception { Provisioner::Packager::Deb->merge( source( fingerprint => 'ABCD' ) ) }, qr/fingerprint/, 'and refuses one that is not 40 hex digits' );
};

# Keys that gpg makes here, and what gpg says is left of them.
subtest 'trim_key: only what apt needs to check a signature' => sub {
    my $gpg = File::Which::which('gpg');
    plan skip_all => 'no gpg here to make keys with' unless $gpg;
    my $trim = $mock->original('trim_key');
    my $home = File::Temp::tempdir( CLEANUP => 1 );
    my $run  = sub {
        my ( $input, @args ) = @_;
        IPC::Run3::run3( [ $gpg, '--homedir', $home, '--batch', @args ], \$input, \my $out, \my $err );
        die "gpg @args: $err" if $?;
        return $out;
    };
    my $fpr_of = sub { ( $run->( q{}, qw{--with-colons --list-keys}, $_[0] ) =~ m/^fpr:+([[:xdigit:]]{40}):/m )[0] };

    # Subkeys as their usage, which is what gpg --show-keys says of what is left.
    my $shown = sub {
        my ($key) = @_;
        my @lines = map { [ split m/:/ ] } split m/\n/, $run->( $key, qw{--with-colons --show-keys} );
        return {
            primary => ( map { $_->[9] } grep { $_->[0] eq 'fpr' } @lines )[0],
            subkeys => [ sort map { $_->[11] } grep { $_->[0] eq 'sub' } @lines ],
        };
    };

    $run->( q{}, qw{--passphrase}, q{}, '--quick-gen-key', 'vendor <vendor@test.test>', qw{rsa2048 cert never} );
    my $vendor = $fpr_of->('vendor@test.test');
    my @usages = do { no warnings 'qw'; qw{encr sign,encr sign} };
    for my $usage (@usages) { $run->( q{}, '--passphrase', q{}, '--quick-add-key', $vendor, 'rsa2048', $usage, 'never' ); }
    my $armored = $run->( q{}, qw{--armor --export}, 'vendor@test.test' );
    is_deeply( $shown->($armored)->{subkeys}, [qw{e es s}], 'a key that can encrypt, sign and do both' );

    my $trimmed = $trim->($armored);
    is_deeply( $shown->($trimmed), { primary => $vendor, subkeys => [qw{es s}] }, 'keeps its primary key and the subkeys that sign, and drops the one that only encrypts' );
    unlike( $trimmed, qr/BEGIN[ ]PGP/, 'binary' );
    ok( length($trimmed) < length( $run->( q{}, qw{--export}, 'vendor@test.test' ) ), 'and smaller than the whole key in binary' );

    $run->( q{}, qw{--passphrase}, q{}, '--quick-gen-key', 'plain <plain@test.test>', qw{rsa2048 sign never} );
    my $plain = $fpr_of->('plain@test.test');
    $run->( q{}, '--passphrase', q{}, '--quick-add-key', $plain, qw{rsa2048 encr never} );
    is_deeply( $shown->( $trim->( $run->( q{}, qw{--export}, 'plain@test.test' ) ) ), { primary => $plain, subkeys => [] }, 'a primary key that signs itself keeps it, without its subkey that encrypts' );

    like( exception { $trim->('not a key') }, qr/gpg[ ]reads[ ]no[ ]OpenPGP[ ]key/, 'what is not a key is refused' );
};

subtest 'forbid: a pin that keeps packages out, for one domain' => sub {
    is_deeply( [ Provisioner::Packager::Deb->forbid('one.test') ], [], 'no packages, no file' );

    my ($pin) = Provisioner::Packager::Deb->forbid( 'one.test', qw{apache2 ntp} );
    is( $pin->{path},    '/etc/apt/preferences.d/one.test-conflicts.pref',             'named for the domain, so a second domain on the guest keeps it' );
    is( $pin->{content}, "Package: apache2 ntp\nPin: release a=*\nPin-Priority: -1\n", 'below zero, from every archive' );
};

# The last subtest, because it puts back the fetch that the others fake.
subtest 'check_suite: asks by GET, which every archive answers' => sub {
    my @sent;
    my $http = Test::MockModule->new('HTTP::Tiny');
    $http->redefine( request => sub { push @sent, "$_[1] $_[2]"; return { success => 1, status => 200, reason => 'OK' } } );
    $mock->unmock('fetch');

    is( Provisioner::Packager::Deb::check_suite(qw{https://apt.get.test noble get}), 1, 'a suite whose index answers' );
    is_deeply( \@sent, ['GET https://apt.get.test/dists/noble/InRelease'], 'is asked for once, by GET and not by HEAD, which some archives refuse' );
};

subtest 'fetch: asks again only when no answer came' => sub {
    no warnings 'once';    # use_ok loads the module after this compiles
    local $Provisioner::Packager::Deb::FETCH_PAUSE = 0;
    my @answers;
    my $sent = 0;
    my $http = Test::MockModule->new('HTTP::Tiny');
    $http->redefine( request => sub { $sent++; return shift @answers } );

    my $timeout = { success => 0, status => 599, reason => 'Internal Exception', content => "Timed out\n" };
    @answers = ( $timeout, { success => 1, status => 200, reason => 'OK' } );
    is( Provisioner::Packager::Deb::fetch('https://apt.flaky.test/key')->{status}, 200, 'a fetch that timed out once gets the answer of the second attempt' );
    is( $sent,                                                                     2,   'after two requests' );

    $sent    = 0;
    @answers = ( { success => 0, status => 404, reason => 'Not Found' }, { success => 1, status => 200, reason => 'OK' } );
    is( Provisioner::Packager::Deb::fetch('https://apt.gone.test/key')->{status}, 404, 'an answer of the server is final' );
    is( $sent,                                                                    1,   'so a 404 is asked once' );

    $sent    = 0;
    @answers = ( ($timeout) x $Provisioner::Packager::Deb::FETCH_ATTEMPTS, { success => 1, status => 200, reason => 'OK' } );
    is( Provisioner::Packager::Deb::fetch('https://apt.down.test/key')->{status}, 599,                                         'a host that never answers gives the last 599' );
    is( $sent,                                                                    $Provisioner::Packager::Deb::FETCH_ATTEMPTS, 'after FETCH_ATTEMPTS requests, and no more' );
};

had_no_warnings();
done_testing();

package Provisioner::Packager::Deb;

#ABSTRACT: Packages for the Debian family: apt archives, pins and debconf answers.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use feature 'state';

use parent qw{Provisioner::Packager};

use File::Temp();
use HTTP::Tiny();
use IPC::Run3();
use JSON::Validator();
use List::Util   qw{uniq};
use MIME::Base64 qw{encode_base64};
use Sub::Retry   qw{retry};
use URI();
use version();

use Dist::Conformance::Check::SystemPackages();

use Trog::Utils();

=head1 NAME

Provisioner::Packager::Deb - Packages for the Debian family: apt archives, pins
and debconf answers.

=head1 SYNOPSIS

=for test_synopsis
my ( $fqdn, @sources, @conflicts );

    my @files = Provisioner::Packager::Deb->first_boot_files( domain => $fqdn, sources => \@sources, conflicts => \@conflicts );

=head1 DESCRIPTION

The packager of L<Provisioner::Packager> for Ubuntu and Debian.  A source is an
apt archive, as below, and a recipe names it in
C<package_sources()> of L<Provisioner::Recipe>.  This module turns the sources into
three kinds of file: the signing key, a F<.sources> file in deb822 form, and a
pin.  It keeps a conflict out with a pin of its own.  The distro recipe writes
the files into the user-data of the guest, so cloud-init has the archives
before it installs the packages.

The keys are fetched here, on the machine that generates the configuration,
because cloud-init cannot fetch a key from a URL.

=head2 A source

A hash reference with these keys:

=over 4

=item C<name>

The base name of each file.  Lower case letters, digits, dots and dashes.

=item C<uri>

The archive, as C<http> or C<https>.

=item C<suites>, C<components>

Array references.  One suite at least.

=item C<key>

The URL of the signing key, armored or binary.

=item C<architectures>

Optional.  An array reference, for an archive that does not publish every
architecture.

=item C<fingerprint>

Optional.  The fingerprint of the signing key, as 40 hex digits in either
case.  With it, C<files> refuses a key that is not exactly one primary key with
that fingerprint, so a key that the URL serves later is not trusted on its
word.  A source that a repository declares, through
L<Dist::Conformance::Check::SystemPackages>, always has one.

=item C<pin>

Optional.  A hash reference with C<priority>, and C<packages>, which defaults
to C<*>.  It pins by the host of C<uri>.

=back

=cut

# The first line of an armored key, which apt reads from a .asc.
my $ARMORED = qr/\A\s*-----BEGIN[ ]PGP[ ]PUBLIC[ ]KEY[ ]BLOCK-----/;

# The name of an apt source, which names its file in sources.list.d.
my $SOURCE_NAME = qr/\A [[:lower:][:digit:]] [[:lower:][:digit:].-]* \z/;

# The start of an http or https URL with a host.
my $HTTP_URL = qr/\A https? :\/\/ [^\/]+/;

# One word of a deb822 field, with no white space in it.
my $WORD = qr/\A \S+ \z/;

# The name of a Debian architecture.
my $ARCHITECTURE = qr/\A [[:lower:][:digit:]]+ \z/;

# The fingerprint of an OpenPGP key, in hex.
my $FINGERPRINT = qr/\A [[:xdigit:]]{40} \z/;

my %SCHEMA = (
    type                 => 'object',
    required             => [qw{name uri suites components key}],
    additionalProperties => 0,
    properties           => {
        name          => { type => 'string', pattern  => "$SOURCE_NAME" },
        uri           => { type => 'string', pattern  => "$HTTP_URL" },
        key           => { type => 'string', pattern  => "$HTTP_URL" },
        suites        => { type => 'array',  minItems => 1, items => { type => 'string', pattern => "$WORD" } },
        components    => { type => 'array',  items    => { type => 'string', pattern => "$WORD" } },
        architectures => { type => 'array',  items    => { type => 'string', pattern => "$ARCHITECTURE" } },
        fingerprint   => { type => 'string', pattern  => "$FINGERPRINT" },
        pin           => {
            type                 => 'object',
            required             => ['priority'],
            additionalProperties => 0,
            properties           => {
                priority => { type => 'integer' },
                packages => { type => 'string', default => '*' },
            },
        },
    },
);

=head1 METHODS

=head2 $class->first_boot_files(%args)

The files of C<files> for the C<sources> in C<%args>, and the pin of C<forbid>
for its C<conflicts>, for C<domain>.  See L<Provisioner::Packager>.

=over 4

=item domain - Str - the domain, which names the file of the pin

=item sources - ArrayRef[HashRef] - optional: the sources, as L</A source> describes them

=item conflicts - ArrayRef[Str] - optional: the packages to keep off the guest

=back

Returns a list of HashRef, one file each.  Dies as C<merge> and C<files> do.

    my @files = Provisioner::Packager::Deb->first_boot_files( domain => 'web.test.test', sources => \@sources, conflicts => ['sendmail'] );

=cut

sub first_boot_files {
    my ( $class, %args ) = @_;
    return (
        $class->files( $class->merge( @{ $args{sources} // [] } ) ),
        $class->forbid( $args{domain}, sort( uniq( @{ $args{conflicts} // [] } ) ) ),
    );
}

=head2 $class->answers(@answers)

The answers once each, as lines that C<debconf-set-selections> reads.
cloud-init gives them to debconf before it installs anything.

=over 4

=item @answers - Str - each answer, as a line of C<debconf-set-selections>

=back

Returns a list of Str, the answers, each once, in the order that they first came.

    my @answers = Provisioner::Packager::Deb->answers( 'postfix postfix/main_mailer_type select No configuration', @more );

=cut

sub answers {
    my ( $class, @answers ) = @_;
    return uniq @answers;
}

=head2 $class->cloud_init_modules()

C<cc_apt_configure>, which sets the debconf answers.  The archives are files,
which C<cc_write_files> writes for every packager.

Takes no arguments.

Returns a list of Str, the one module.

    my @modules = Provisioner::Packager::Deb->cloud_init_modules;    # ( 'cc_apt_configure' )

=cut

sub cloud_init_modules {
    return qw{cc_apt_configure};
}

=head2 $class->package_name()

The rule of the Debian policy for the name of a package, as
L<Dist::Conformance::Check::SystemPackages> holds a declaration to it, so that
an installer refuses what a declaration may not name.  Among what it refuses
are C<foo->, which C<apt-get install> reads as a removal, C<-y>, C<foo=1.2>,
C<foo/sid>, C<foo:i386>, F<./foo.deb> and a name with a space.

Takes no arguments.

Returns Str, the pattern.

    my $pattern = Provisioner::Packager::Deb->package_name;

=cut

sub package_name {
    return $Dist::Conformance::Check::SystemPackages::PACKAGE_NAME{deb};
}

=head2 $class->install_command()

C<apt-get install> without recommends, through C<env> with
C<DEBIAN_FRONTEND=noninteractive>, so that sudo, which empties the environment,
cannot drop it.  C<env> finds C<apt-get> on the C<PATH>, so a caller can put
the link of F<scripts/serial_apt> first, as the installer of
L<Provisioner::Recipe::clod> does.  It keeps the configuration files that the operator changed,
and waits for the lock of the package database rather than failing on it, because
unattended-upgrades can hold it.  Unlike the C<packager_invocation> of
L<Provisioner::Recipe::ubuntu>, it does not remove the packages that nothing needs any more.

Takes no arguments.

Returns a list of Str, the words.

    my @argv = ( Provisioner::Packager::Deb->install_command, 'nginx' );

=cut

sub install_command {
    return (
        qw{/usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends},
        qw{-o Acquire::Retries=3 -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold},
    );
}

=head2 $class->update_command($file)

C<apt-get update> of the deb822 F<.sources> file C<$file> alone, which keeps
the lists of every other source as they are.  It finds C<apt-get> on the
C<PATH>, as C<install_command> does.

=over 4

=item file - Str - the path of the F<.sources> file

=back

Returns a list of Str, the words.

    my @argv = Provisioner::Packager::Deb->update_command('/etc/apt/sources.list.d/vendor.sources');

=cut

sub update_command {
    my ( $class, $file ) = @_;
    return (
        qw{/usr/bin/env DEBIAN_FRONTEND=noninteractive apt-get update},
        qw{-o Acquire::Retries=3 -o DPkg::Lock::Timeout=300},
        '-o', "Dir::Etc::sourcelist=$file", qw{-o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0},
    );
}

# A source as one string of its scalar leaves, so that two sources compare
# with eq whatever the order of their keys.
my sub canonical ($value) {
    return join( ',', map { "$_->[0]=" . ( ${ $_->[1] } // q{} ) } grep { !ref ${ $_->[1] } } Trog::Utils::slots_in( \$value ) );
}

=head2 $class->merge(@sources)

Returns C<@sources> validated, with one entry for each C<name>.  Two recipes can
name the same archive, and then they must describe it the same way.

Dies on a source that does not match L</A source>, and on two different sources
under one name.

=over 4

=item @sources - HashRef - each source, as L</A source> describes it

=back

Returns a list of HashRef, the sources, each with a C<pin> that has C<packages>
when it has a C<pin> at all.

    my @merged = Provisioner::Packager::Deb->merge(@sources);

=cut

sub merge {
    my ( $class, @sources ) = @_;

    my $validator = JSON::Validator->new->schema( \%SCHEMA );
    my ( %by_name, @order );
    foreach my $source (@sources) {
        my $label = ref $source eq 'HASH' && defined $source->{name} ? $source->{name} : 'an apt source';
        if ( my @errors = $validator->validate($source) ) {
            die "$label is not a valid apt source:\n" . join( q{}, map { "  $_\n" } @errors );
        }
        my %normal = ( %$source, ( $source->{pin} ? ( pin => { packages => q{*}, %{ $source->{pin} } } ) : () ) );
        my $name   = $normal{name};
        if ( my $had = $by_name{$name} ) {
            die "Two recipes name the apt source $name, and they describe it differently.\n" unless canonical($had) eq canonical( \%normal );
            next;
        }
        $by_name{$name} = \%normal;
        push @order, $name;
    }
    return map { $by_name{$_} } @order;
}

=head2 $class->files(@sources)

Fetches the key of each source, asks the archive for each suite, and returns
the files for them.  Each file is a hash reference with C<path>, C<content>,
C<permissions>, and C<encoding>, which is C<b64> for the key and absent
otherwise.

The key goes in the keyring as C<trim_key()> leaves it:
binary, in base64 on one line.  That is its smallest form in the user-data,
whose size a cloud such as Linode limits.  Armor wraps the same base64 in lines
with a header, and the user-data indents each line.

A key is fetched and trimmed once for each process, however many domains name it.

Dies when a key cannot be fetched or is not a PGP key, when a source has a
C<fingerprint> and its key is not one primary key with it, and when the archive
does not answer for a suite.  A guest that boots with either fails in its
package install, where the error names neither the archive nor the key.

=over 4

=item @sources - HashRef - each source, as C<merge> returns it

=back

Returns a list of HashRef, one file each.

    my @files = Provisioner::Packager::Deb->files( Provisioner::Packager::Deb->merge(@sources) );

=cut

sub files {
    my ( $class, @sources ) = @_;

    my @files;
    foreach my $source (@sources) {
        my $name = $source->{name};
        my $key  = key( $source->{key}, $name );
        if ( defined( my $want = $source->{fingerprint} ) ) {
            my @found = key_fingerprints($key);
            die "The signing key of the apt source $name at $source->{key} is " . ( @found ? join( ' and ', @found ) : 'no key that has a fingerprint' ) . ', not ' . uc($want) . ".\n"
              unless @found == 1 && $found[0] eq uc $want;
        }
        foreach my $suite ( @{ $source->{suites} } ) {
            check_suite( $source->{uri}, $suite, $name );
        }

        state %trimmed;
        my $keyring = "/etc/apt/keyrings/$name.gpg";
        push @files, {
            path        => $keyring,
            permissions => '0644',
            content     => encode_base64( $trimmed{ $source->{key} } //= trim_key($key), q{} ),
            encoding    => 'b64',
        };

        my @lines = (
            'Types: deb',
            "URIs: $source->{uri}",
            'Suites: ' . join( q{ }, @{ $source->{suites} } ),
            'Components: ' . join( q{ }, @{ $source->{components} } ),
            ( $source->{architectures} ? 'Architectures: ' . join( q{ }, @{ $source->{architectures} } ) : () ),
            "Signed-By: $keyring",
        );
        push @files, { path => "/etc/apt/sources.list.d/$name.sources", permissions => '0644', content => join( "\n", @lines ) . "\n" };

        if ( my $pin = $source->{pin} ) {
            my $host = URI->new( $source->{uri} )->host;
            push @files, {
                path        => "/etc/apt/preferences.d/$name.pref",
                permissions => '0644',
                content     => "Package: $pin->{packages}\nPin: origin $host\nPin-Priority: $pin->{priority}\n",
            };
        }
    }
    return @files;
}

=head2 $class->forbid($domain, @packages)

A pin that keeps apt from installing C<@packages> at all, from any archive, as
the one file in a list, or no file when C<@packages> is empty.  The file is
named for C<$domain>, because a domain added to a guest that is up writes its
own, and must not replace the pin of the domain that the guest was built for.

A pin does not remove a package that is installed.  It keeps a package that
another one merely recommends, or offers as one of several choices, from being
installed.  A package that depends on a forbidden one outright cannot install
either, and apt says so.

=over 4

=item domain - Str - the domain, which names the file

=item @packages - Str - the names of the packages

=back

Returns a list of HashRef: the one file, or nothing when C<@packages> is empty.

    my @files = Provisioner::Packager::Deb->forbid( 'web.test.test', 'sendmail' );

=cut

sub forbid {
    my ( $class, $domain, @packages ) = @_;
    return () unless @packages;
    return {
        path        => "/etc/apt/preferences.d/$domain-conflicts.pref",
        permissions => '0644',
        content     => "Package: @packages\nPin: release a=*\nPin-Priority: -1\n",
    };
}

=head2 key($url, $name)

The key at C<$url>, as bytes.  C<$name> is the source that wants it, for the
error.  Dies when the fetch fails, and when the answer is neither an armored
nor a binary PGP key.  A captive portal answers C<200> with a page of HTML.

A function, not a method.  The key of each URL is fetched once for each process.

=over 4

=item url - Str - the URL of the key

=item name - Str - the name of the source

=back

Returns Str, the key, as bytes.

    my $key = Provisioner::Packager::Deb::key( 'https://apt.test.test/key.asc', 'vendor' );

=cut

sub key {
    my ( $url, $name ) = @_;

    state %keys;
    return $keys{$url} //= do {
        my $res = fetch($url);
        die "Could not fetch the signing key of the apt source $name from $url: " . answer($res) . "\n"
          unless $res->{success};
        my $body    = $res->{content} // q{};
        my $armored = $body =~ $ARMORED;

        # Bit 7 is set on the first byte of every OpenPGP packet.
        my $binary = length $body && ( ord($body) & 0x80 );
        die "What $url returned is not a PGP key, so it cannot sign the apt source $name.\n"
          unless $armored || $binary;
        $body;
    };
}

=head2 key_fingerprints($key)

The fingerprint of each primary key in C<$key>, an armored or a binary key, in
upper case, as C<gpg --show-keys> reads it.  gpg reads every version and
algorithm of OpenPGP key, and it reads the key into a home directory of its
own, so no keyring changes.  The installer of L<Provisioner::Recipe::clod>
reads keys on the guest in the same way.  Dies when there is no gpg to run, and
when gpg reads no key in C<$key>.

A function, not a method.

=over 4

=item key - Str - the key, armored or binary

=back

Returns a list of Str, the fingerprints.

    my @fingerprints = Provisioner::Packager::Deb::key_fingerprints($key);

=cut

# The command, so that a test can run another one.
our @GPG = ('gpg');

# The first release of GnuPG with --show-keys.  --export-filter is older.
our $GPG_SHOW_KEYS = '2.2.8';

# What gpg prints when it reads $input with @args, in the home directory $home,
# so that no keyring of the user changes.  $doing names the job, and $refusal
# starts the error when gpg exits with a failure.
my sub gpg ( $home, $input, $doing, $refusal, @args ) {
    my ( $out, $err ) = ( q{}, q{} );
    eval { IPC::Run3::run3( [ @GPG, '--homedir', "$home", qw{--batch --no-tty --quiet}, @args ], \$input, \$out, \$err ); 1 }
      or die "$doing needs gpg, which did not run: $@";
    die "$refusal: " . ( ( split m/\n/, $err )[0] // 'it exited with ' . ( $? >> 8 ) ) . "\n" if $?;
    return $out;
}

sub key_fingerprints {
    my ($key) = @_;
    my $out = gpg( File::Temp->newdir, $key, 'Reading the fingerprint of a signing key', 'gpg reads no OpenPGP key in it', qw{--with-colons --show-keys} );

    # One pub line for each primary key, and one fpr line after it, and after each of its subkeys.
    my ( @fingerprints, $primary );
    foreach my $line ( split m/\n/, $out ) {
        my ( $type, @field ) = split m/:/, $line;
        next unless defined $type;
        if    ( $type eq 'pub' )             { $primary = 1 }
        elsif ( $type eq 'sub' )             { $primary = 0 }
        elsif ( $type eq 'fpr' && $primary ) { push @fingerprints, uc $field[8] }
    }
    return @fingerprints;
}

=head2 trim_key($key)

C<$key>, an armored or a binary key, as a binary key with only what apt needs
to check the signature of an archive.  Each primary key keeps its user IDs, its
newest self-signatures and each subkey that can sign.  A subkey that can only
encrypt goes, with the signatures of other people.  A vendor key often has an
RSA-4096 subkey to encrypt with, which is more than a kilobyte that apt never
reads.  A subkey that can both sign and encrypt stays.

gpg reads it in a home directory of its own, as
C<key_fingerprints()> does.
Dies when there is no gpg to run, and when gpg reads no key in C<$key>.

A function, not a method.

=over 4

=item key - Str - the key, as bytes

=back

Returns Str, the trimmed key, as bytes.

    my $trimmed = Provisioner::Packager::Deb::trim_key($key);

=cut

sub trim_key {
    my ($key) = @_;
    my $home  = File::Temp->newdir;
    my $doing = 'Trimming a signing key';
    gpg( $home, $key, $doing, 'gpg reads no OpenPGP key in it', qw{--import} );

    # = is a match of the whole usage, where =~ would also drop a subkey that signs.
    return gpg( $home, q{}, $doing, 'gpg could not export the key', qw{--export --export-options export-minimal --export-filter}, 'drop-subkey=usage = e' );
}

=head2 $class->gpg_error()

Why C<key_fingerprints> cannot run on this machine, or undef when it can: gpg
must run, and be GnuPG 2.2.8 or later, the first release with C<--show-keys>.
C<bin/preflight> asks it.

Takes no arguments.

Returns Str, why, or undef.

    if ( my $why = Provisioner::Packager::Deb->gpg_error ) { warn "$why\n" }

=cut

sub gpg_error {
    my ( $out, $err ) = ( q{}, q{} );
    eval { IPC::Run3::run3( [ @GPG, '--version' ], \undef, \$out, \$err ); 1 } or return "gpg does not run: $@";
    return 'gpg --version exited with ' . ( $? >> 8 ) . ': ' . ( ( split m/\n/, $err )[0] // q{} ) if $?;
    my ($version) = $out =~ m/\Agpg[ ][(]GnuPG[)][ ](\d+[.]\d+[.]\d+)/ or return 'gpg --version names no release of GnuPG: ' . ( ( split m/\n/, $out )[0] // q{} );
    return "gpg is GnuPG $version, and --show-keys needs $GPG_SHOW_KEYS or later" if version->parse($version) < version->parse($GPG_SHOW_KEYS);
    return;
}

=head2 check_suite($uri, $suite, $name)

Dies unless the archive at C<$uri> has a signed index for C<$suite>.  An archive
often lacks a suite for a new release of the distribution, and MariaDB has
none for a release older than the distribution.

A signed index is F<InRelease>, or F<Release> with its signature beside it in
F<Release.gpg>.  apt reads either, and some archives, such as that of
Atomicorp, publish only the second.

A function, not a method.  An index that answered once is not asked again in
the same process.

=over 4

=item uri - Str - the URI of the archive

=item suite - Str - the suite

=item name - Str - the name of the source, for the error

=back

Returns Int, 1.

    Provisioner::Packager::Deb::check_suite( 'https://apt.test.test/ubuntu', 'noble', 'vendor' );

=cut

sub check_suite {
    my ( $uri, $suite, $name ) = @_;

    state %seen;
    my $dists = ( $uri =~ s{/+\z}{}r ) . "/dists/$suite";
    return 1 if $seen{$dists};

    my @answers;
    foreach my $index ( "$dists/InRelease", "$dists/Release.gpg" ) {
        my $res = fetch($index);
        return $seen{$dists} = 1 if $res->{success};
        push @answers, "$index answered " . answer($res);
    }
    die "The apt source $name has no suite $suite: " . join( ', and ', @answers ) . ".\n";
}

=head2 fetch($url)

An L<HTTP::Tiny> response to a C<GET> of C<$url>.  It does not send
C<HEAD>, because some archives refuse it for a file that a C<GET> returns.
The one place this module reaches the network, so a test replaces it.

When no answer comes, which L<HTTP::Tiny> reports as status C<599>, it asks
again, C<$FETCH_ATTEMPTS> times in all, C<$FETCH_PAUSE> seconds apart.  An
answer from the server, such as C<404>, is final.  After the last attempt it
returns the last C<599>.

A function, not a method.

=over 4

=item url - Str - the URL

=back

Returns HashRef, the response.

    my $res = Provisioner::Packager::Deb::fetch('https://apt.test.test/ubuntu/dists/noble/InRelease');

=cut

our $FETCH_ATTEMPTS = 3;
our $FETCH_PAUSE    = 5;

sub fetch {
    my ($url) = @_;
    my $http = HTTP::Tiny->new( timeout => 30 );
    my $res;

    # Sub::Retry returns nothing when the last attempt still asks for a retry.
    return retry( $FETCH_ATTEMPTS, $FETCH_PAUSE, sub { $res = $http->get($url) }, sub { no autovivification; $_[0]{status} == 599 } ) // $res;
}

=head2 answer($res)

The status and the reason of the L<HTTP::Tiny> response C<$res>, for an error.
A C<599> carries no answer of the server, so its reason is the text of the
exception, which L<HTTP::Tiny> puts in C<content>, such as a timeout or a
refused connection.

A function, not a method.

=over 4

=item res - HashRef - a response of L<HTTP::Tiny>

=back

Returns Str.

    my $why = Provisioner::Packager::Deb::answer( { status => 404, reason => 'Not Found' } );

=cut

sub answer {
    my ($res) = @_;
    return "$res->{status} $res->{reason}" if $res->{status} != 599;
    my $exception = $res->{content} // q{};
    chomp $exception;
    return "599 $exception";
}

1;

package Provisioner::Utils;

#ABSTRACT: Assorted helpers shared across Provisioner modules.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use File::Find();
use File::Temp();
use List::Util();
use MIME::Base64 qw{encode_base64};

use Data::Validate::Email();
use URI();

# A static check cannot see these used.  The dispatch table below names the
# Crypt::PK classes as strings, and the rest are called by their full names.
## no critic (ProhibitUnusedImports)
use Crypt::KeyDerivation();
use Crypt::PK::Ed25519();
use Crypt::PRNG();
use Net::SSH::Perl::Key();
use File::Slurper();
use Trog::Utils();
use Crypt::PK::ECC();
use Crypt::PK::RSA();
use IO::Socket::SSL::Utils();
use Time::HiRes();
use Provisioner::Vars();
## use critic

=head1 NAME

Provisioner::Utils - Odds and ends the recipes and the generator both need.

=head2 DESCRIPTION

Helpers that the recipes and the modules around them share.

=cut

=head2 SUBROUTINES

=head3 files_in($dir)

The names of the plain files directly in C<$dir>, sorted, with no leading path.

It lists the top level only, and no directories.  Every caller reads a flat
directory, for example the recipes or the scripts packed into a domain.

Returns an empty list for a directory that does not exist or that it cannot
read.  Every caller treats that the same as an empty directory.

=over 4

=item dir - Str - the directory

=back

Returns a list of Str, the names.

    my @recipes = Provisioner::Utils::files_in('lib/Provisioner/Recipe');

=cut

sub files_in {
    my ($dir) = @_;
    return () unless defined $dir && -d $dir;

    my @found;
    File::Find::find(
        {
            no_chdir => 1,
            wanted   => sub {
                my $path = $File::Find::name;

                # Prune each directory below the top, because the caller asks
                # about the top level only.
                ## no critic (ValuesAndExpressions::ProhibitFiletest_d, ValuesAndExpressions::ProhibitFiletest_f)
                if ( -d $path ) {
                    $File::Find::prune = 1 unless $path eq $dir;
                    return;
                }
                return unless -f $path;

                ( my $name = $path ) =~ s{\A\Q$dir\E/}{};
                push( @found, $name );
            },
        },
        $dir
    );

    my @sorted = sort @found;
    return @sorted;
}

=head3 coerce_arrayref($value)

Returns C<$value> as an arrayref.

C<Config::Simple> returns a plain string for a key with one value, and an
arrayref for a key with values separated by commas.  A person writes the
configuration of a recipe by hand.  So the same field is a list in one domain
and a string in the next.

An absent value and an empty value both return an empty arrayref.
C<Config::Simple> returns undef for a missing key and the empty string for
C<key=>, but no caller needs that difference.

=over 4

=item value - Str|ArrayRef|Undef - one value, a list of them, or nothing

=back

Returns ArrayRef.

    my $hosts = Provisioner::Utils::coerce_arrayref( $opts{hosts} );

=cut

sub coerce_arrayref {
    my ($value) = @_;
    return [] unless length $value;    ## no critic (ValuesAndExpressions::ProhibitDefinedBeforeLength) -- "0" is an element like any other
    return $value if ref $value eq 'ARRAY';
    return [$value];
}

=head3 dirs_in($dir)

The names of the directories directly in C<$dir>, sorted, with no leading path.

The companion of C<files_in>, with the same rules: the top level only, and an
empty list for a directory that does not exist.  Both prune instead of walk,
because the question is what is I<in> a directory, not what is under it.

=over 4

=item dir - Str - the directory

=back

Returns a list of Str, the names.

    my @distros = Provisioner::Utils::dirs_in('templates');

=cut

sub dirs_in {
    my ($dir) = @_;
    return () unless defined $dir && -d $dir;

    my @found;
    File::Find::find(
        {
            no_chdir => 1,
            wanted   => sub {
                my $path = $File::Find::name;
                return unless -d $path;
                return if $path eq $dir;

                $File::Find::prune = 1;
                ( my $name = $path ) =~ s{\A\Q$dir\E/}{};
                push( @found, $name );
            },
        },
        $dir
    );

    my @sorted = sort @found;
    return @sorted;
}

=head3 lastuniq(@input)

Like C<List::Util::uniq>, but each value keeps the position of its last
occurrence, not its first.

Returns a list of Str, the values.

=over 4

=item @input - Str - the values

=back

    my @modules = Provisioner::Utils::lastuniq(qw{nginx ufw nginx});    # ( 'ufw', 'nginx' )

=cut

sub lastuniq {
    my @input = @_;
    my %hashed;
    @hashed{@input} = 0 .. @input;
    my @out;
    for my $idx ( sort { $a <=> $b } values(%hashed) ) {
        push( @out, $input[$idx] );
    }
    return @out;
}

=head3 qualify_address($value, $domain)

Adds C<$domain> to a local part to make an address.  An address stays exactly
as it is.

Two recipes use this.  The mistake it prevents shows only in a mail log.  If you
add the domain to an address, you get C<somebody@example.test@this.domain>.
Postfix and cron both accept that, and neither delivers it.

Returns Str.  Returns C<$value> unchanged if C<$value> or C<$domain> is
empty.

=over 4

=item value - Str - a local part or an address

=item domain - Str - the domain to add

=back

    my $to = Provisioner::Utils::qualify_address( 'root', 'web.test.test' );    # 'root@web.test.test'

=cut

sub qualify_address {
    my ( $value, $domain ) = @_;

    return $value unless $value;
    return $value if Data::Validate::Email::is_email($value);
    return $value unless $domain;
    return "$value\@$domain";
}

=head3 dovecot_password_hash($password)

The Argon2id hash of C<$password>, in the form that dovecot reads as its
C<ARGON2ID> scheme, with that scheme in front:

    {ARGON2ID}$argon2id$v=19$m=65536,t=3,p=1$SALT$HASH

The costs are the ones C<doveadm pw -s ARGON2ID> uses, and the salt is 16
random bytes, so each call gives a different hash of the same password.
C<doveadm pw -t> verifies it.

=over 4

=item password - Str - the password

=back

Returns Str, the hash.

    my $hash = Provisioner::Utils::dovecot_password_hash($password);

=cut

sub dovecot_password_hash {
    my ($password) = @_;
    my ( $time, $memory, $lanes ) = ( 3, 65536, 1 );

    my $salt = Crypt::PRNG::random_bytes(16);
    my $hash = Crypt::KeyDerivation::argon2_pbkdf( 'argon2id', $password, $salt, $time, $memory, $lanes, 32 );

    # The PHC string format: base64 with no padding.
    my ( $b64_salt, $b64_hash ) = map { local ($_) = $_; encode_base64( $_, q{} ) =~ s/=+\z//r } $salt, $hash;
    return "{ARGON2ID}\$argon2id\$v=19\$m=$memory,t=$time,p=$lanes\$$b64_salt\$$b64_hash";
}

=head3 host_of($url)

Returns the host that a URL names, or nothing if it names none.  The host of a
URL comes back in lower case.

An scp-style git address, for example C<git@github.com:o/r.git>, counts as a
URL, because gogs gives that form for a repository.

A recipe with a configured upstream passes its C<repo_url> or C<api_url> here.
The answer is the host it connects to, which it declares in C<fetch_hosts> so
that the fetch cache serves it.

=over 4

=item C<url> - Str - the URL, or an scp-style git address

=back

Returns Str, the host, or nothing.

    my $host = Provisioner::Utils::host_of('https://Git.Test.Test/app.git');    # 'git.test.test'

=cut

sub host_of {
    my ($url) = @_;

    return unless $url;

    # Match an scp address here, because URI cannot parse one.  With a scheme
    # added, the colon after the host reads as a port, and
    # ssh://git@github.com:o/r.git gives the host "github.com:o".  Without a
    # scheme, URI returns a URI::_generic, which has no host method.
    my ($scp_host) = $url =~ m{\A[^/\s]+\@([[:alnum:]][[:alnum:].-]*):};
    return $scp_host if defined $scp_host;

    my $host = eval { URI->new($url)->host };
    return $host ? lc $host : ();
}

=head3 fleet_address($name, %opts)

Says what C<$name> is for the guest that uses it.  C<$name> names another
machine of this installation, for example a package mirror, a log destination
or a fetch cache.  C<%opts> takes C<domain>, the guest that asks, and C<ipmap>,
the assignments of the ip pool.

Returns one of five pairs:

    none     the name is empty                          value ''
    url      it has a scheme, and is used as written    value the name
    self     it is the guest asking                     value ''
    address  the pool assigns it an address             value the address
    unknown  none of those                              value the name

The caller decides what C<unknown> means, and the callers differ for a reason.
Cloud-init runs before the guest has DNS, so a caller for cloud-init cannot use
a name and dies.  The makefile runs after the guest has resolvers, so a caller
there can use the name.

=over 4

=item name - Str - the name of the machine, a URL, or empty

=item domain - Str - optional: the guest that asks

=item ipmap - HashRef[Str] - optional: the address of each domain

=back

Returns a list of two Str, the kind and the value.

    my ( $kind, $value ) = Provisioner::Utils::fleet_address( 'mirror.test.test', domain => 'web.test.test', ipmap => \%ipmap );

=cut

sub fleet_address {
    my ( $name, %opts ) = @_;

    return ( none => q{} ) unless $name;

    # Look for a scheme, not for dots.  A host name has dots too, and only a
    # scheme says how to connect.
    return ( url => $name ) if $name =~ m{\A$URI::scheme_re://};

    return ( self => q{} ) if $name eq ( $opts{domain} // q{} );

    my $address = ( $opts{ipmap} // {} )->{$name};
    return ( address => $address ) if $address;

    return ( unknown => $name );
}

=head3 tld_of($domain)

Returns the last label of C<$domain>, or nothing if C<$domain> has no dot.

It is here so that every caller gets the same answer, and no caller loads
another to agree.  L<Provisioner::Recipe::letsencrypt> uses it to decide if a
public CA can issue for a name.  L<Provisioner::Recipe::acmeca> limits its
intermediate to it.

=over 4

=item domain - Str - the domain

=back

Returns Str, the last label, or nothing.

    my $tld = Provisioner::Utils::tld_of('web.test.test');    # 'test'

=cut

sub tld_of {
    my ($domain) = @_;

    return unless $domain;
    my ($tld) = $domain =~ m/[.]([^.]+)\z/;

    return $tld;
}

=head3 reserved_tlds()

Returns the top-level domains that RFC 2606 and RFC 6761 reserve.  No public
registrar holds a zone under one of them, and no public CA issues a certificate
for a name under one.

Takes no arguments.

Returns a list of Str, the TLDs.

    my @tlds = Provisioner::Utils::reserved_tlds();

=cut

our @RESERVED_TLDS = qw{test example invalid localhost};

sub reserved_tlds { return @RESERVED_TLDS }

=head3 reserved_tld($domain)

Returns the TLD of C<$domain> if C<reserved_tlds> has it, and nothing if not.

=over 4

=item domain - Str - the domain

=back

Returns Str, the TLD, or nothing.

    print "no public CA issues for it\n" if Provisioner::Utils::reserved_tld('web.test.test');

=cut

sub reserved_tld {
    my ($domain) = @_;

    my $tld = tld_of($domain) // return;
    return ( List::Util::any { $_ eq $tld } @RESERVED_TLDS ) ? $tld : ();
}

=head3 dns_name($name)

Returns C<$name> in lower case and without a trailing dot, which is how a
name compares to another.

=over 4

=item name - Str - the name, or undef for the empty string

=back

Returns Str, the name.

    my $name = Provisioner::Utils::dns_name('Web.Test.Test.');    # 'web.test.test'

=cut

sub dns_name {
    my ($name) = @_;
    return lc( $name // q{} ) =~ s/[.]+\z//r;
}

=head3 in_zone($name, $zone)

Whether the zone C<$zone> holds C<$name>: the name is the zone, or a name under
it.  The test is at a label boundary, so C<customer.test> holds
C<web.customer.test> and not C<web.xcustomer.test>.  Both compare as
C<dns_name> gives them, so case and a trailing dot do not matter.

=over 4

=item name - Str - the name

=item zone - Str - the zone

=back

Returns Bool.

    my $ours = Provisioner::Utils::in_zone( 'web.customer.test', 'customer.test' );    # true

=cut

sub in_zone {
    my ( $name, $zone ) = @_;
    my ( $n,    $z )    = ( dns_name($name), dns_name($zone) );
    return $n eq $z || $n =~ m/[.]\Q$z\E\z/;
}

=head3 write_authority($cert_path, $key_path, $name, $days)

Makes a certificate authority with an EC key on prime256v1, valid for C<$days>
days, with C<$name> as its common name.  Writes the key to C<$key_path>, 0600,
and then the certificate to C<$cert_path>, 0644.  The key comes first, because
a caller counts the pair as made only when both files exist.

=over 4

=item cert_path - Str - where the certificate goes

=item key_path - Str - where the key goes

=item name - Str - the common name

=item days - Int - how long it is valid

=back

Returns nothing.

    Provisioner::Utils::write_authority( 'ca.crt', 'ca.key', 'Test CA', 3650 );

=cut

sub write_authority {
    my ( $cert_path, $key_path, $name, $days ) = @_;

    my ( $cert, $key ) = IO::Socket::SSL::Utils::CERT_create(
        CA        => 1,
        subject   => { commonName => $name },
        not_after => int( Time::HiRes::time() ) + $days * $Provisioner::Vars::SECONDS_A_DAY,
        key       => IO::Socket::SSL::Utils::KEY_create_ec('prime256v1'),
    );
    Trog::Utils::write_binary_mode( $key_path,  IO::Socket::SSL::Utils::PEM_key2string($key),   oct('0600') );
    Trog::Utils::write_binary_mode( $cert_path, IO::Socket::SSL::Utils::PEM_cert2string($cert), oct('0644') );

    IO::Socket::SSL::Utils::CERT_free($cert);
    IO::Socket::SSL::Utils::KEY_free($key);
    return;
}

=head3 write_ssh_keypair($path, $type, $bits, $comment)

Makes an ssh keypair and writes both halves.  The private key goes to C<$path>
with mode 0600, and the public key to C<$path.pub> with mode 0644, in the
format that C<ssh-keygen> writes.  Each is written whole with that mode, so the
private key is never readable by more than its owner.

C<$type> is a L<Net::SSH::Perl::Key> type: C<RSA>, C<Ed25519> or C<ECDSA>.
Types with only one size ignore C<$bits>.  The key never has a passphrase,
because nobody is present to type one.

Returns the public half, without its trailing newline.

The private key is rewrapped at 64 columns, and Ed25519 needs that.
C<write_private()> of L<Net::SSH::Perl::Key::Ed25519> encodes the body with
C<Crypt::Misc::encode_b64>, which never wraps.  So it writes the whole payload
on one line.  The other key types of that distribution use CryptX for the PEM,
and those come out at 64 columns.

OpenSSH reads the unwrapped form, but CryptX refuses it with
C<pem_decode_openssh failed: Invalid input packet>.  Without the rewrap,
C<ssh_pubkey_from_private> below cannot read a key that this module wrote.  RFC
7468 sets the limit at 64, so the strict reader is correct.

This is reported upstream as L<briandfoy/net-ssh-perl#76|https://github.com/briandfoy/net-ssh-perl/issues/76>.
Remove the rewrap when a release has the fix.

=over 4

=item path - Str - where the private key goes

=item type - Str - C<RSA>, C<Ed25519> or C<ECDSA>

=item bits - Int - the size of the key, for a type with more than one

=item comment - Str - optional: the comment of the key

=back

Returns Str, the public half.

    my $public = Provisioner::Utils::write_ssh_keypair( 'id_ed25519', 'Ed25519', 256, 'admin@web.test.test' );

=cut

sub write_ssh_keypair {
    my ( $path, $type, $bits, $comment ) = @_;

    my $key = Net::SSH::Perl::Key->keygen( $type, $bits );
    $key->{comment} = $comment if defined $comment;

    # write_private opens the file it is given itself, so it gets a temporary
    # one, which File::Temp makes 0600.
    my $tmp = File::Temp->new();
    $key->write_private( $tmp->filename );
    my $pem = File::Slurper::read_binary( $tmp->filename );
    if ( my ( $head, $body, $tail ) = $pem =~ m{\A(-{5}BEGIN[^\n]*-{5})\n(.*)\n(-{5}END[^\n]*-{5})} ) {
        $body =~ s/\s//g;
        $pem = join( "\n", $head, ( $body =~ m/(\N{1,64})/g ), $tail ) . "\n";
    }
    Trog::Utils::write_binary_mode( $path, $pem, oct('0600') );

    my $public = $key->dump_public;
    Trog::Utils::write_binary_mode( "$path.pub", "$public\n", oct('0644') );

    return $public;
}

=head3 new_ssh_private_key($type, $bits, $comment)

Makes an ssh keypair with C<write_ssh_keypair> in a temporary directory, and
returns the private half as text.  The temporary files are gone when this
returns.  This is the value that a C<generate> of C<guest_secrets> in
L<Provisioner::Recipe> returns for a private key.

The text has no final newline.  F<bin/provision> adds one when it places the
file, and C<ssh-keygen> refuses a key that ends with a blank line.

=over 4

=item type - Str - as for C<write_ssh_keypair>

=item bits - Int - as for C<write_ssh_keypair>

=item comment - Str - optional: the comment of the key

=back

Returns Str, the private half.

    my $private = Provisioner::Utils::new_ssh_private_key( 'Ed25519', 256, 'host@web.test.test' );

=cut

sub new_ssh_private_key {
    my ( $type, $bits, $comment ) = @_;

    my $dir  = File::Temp->newdir();
    my $path = "$dir/key";
    write_ssh_keypair( $path, $type, $bits, $comment );

    chomp( my $private = File::Slurper::read_text($path) );
    return $private;
}

# Maps the curve names of libtomcrypt to the names that OpenSSH puts on the wire.
my %ECC_CURVES = (
    secp256r1 => 'nistp256',
    secp384r1 => 'nistp384',
    secp521r1 => 'nistp521',
);

# An OpenSSH public key blob is a run of fields, each with a length in front.  A
# 'string' is a 32-bit big-endian length, then that many bytes.  An 'mpint' is
# the same, but holds a big-endian integer of minimal length.  That integer gets
# a leading zero byte when its high bit is set, so it does not read as negative.
my sub sshstr ($string) { return pack( 'N/a*', $string ) }

my sub mpint ($hex) {
    $hex = "0$hex" if length($hex) % 2;
    my $bin = pack( 'H*', $hex );
    $bin =~ s{^\x00+}{};
    $bin = chr(0) . $bin if !$bin || ord( substr( $bin, 0, 1 ) ) & 0x80;
    return sshstr($bin);
}

# CryptX cannot detect the key type, so each importer is tried in turn.  Each
# encoder returns the type of the key and its blob.
my @IMPORTERS = (
    [
        'Crypt::PK::Ed25519',
        sub ($pk) {
            return ( 'ssh-ed25519', sshstr('ssh-ed25519') . sshstr( $pk->export_key_raw('public') ) );
        },
    ],
    [
        'Crypt::PK::ECC',
        sub ($pk) {
            my $curve = $pk->key2hash()->{curve_name} // '';
            my $nist  = $ECC_CURVES{ lc($curve) } or die "Unsupported ECDSA curve '$curve'";
            my $type  = "ecdsa-sha2-$nist";

            # export_key_raw() returns the uncompressed point, which is the form OpenSSH needs.
            return ( $type, sshstr($type) . sshstr($nist) . sshstr( $pk->export_key_raw('public') ) );
        },
    ],
    [
        'Crypt::PK::RSA',
        sub ($pk) {
            my $hash = $pk->key2hash();
            return ( 'ssh-rsa', sshstr('ssh-rsa') . mpint( $hash->{e} ) . mpint( $hash->{N} ) );
        },
    ],
);

=head3 ssh_pubkey_from_private($path)

Derives the OpenSSH public key for the private key at C<$path>.  The result is
the same as C<ssh-keygen -y -f $path>, without a shell command.  It supports
RSA, Ed25519 and ECDSA (nistp256/nistp384/nistp521) keys.  It reads the classic
PEM container and the newer OPENSSH container.

The key must not have a passphrase.  The provisioner runs with nobody present,
so an encrypted key is fatal, not a prompt.

Returns Str, of the form "$type $base64", with no comment and no trailing
newline.

Dies if no importer can read the key, and gives the error of each importer.
Also dies on an ECDSA curve that is not in that list.

=over 4

=item path - Str|ScalarRef - the path of the private key, or a reference to the
text of the key.  Use the reference for a key from the secret store, so that the
key does not go to a disk.  The error names the reference, not the key.

=back

    my $public = Provisioner::Utils::ssh_pubkey_from_private('id_ed25519');
    my $pinned = Provisioner::Utils::ssh_pubkey_from_private( \$private );

=cut

sub ssh_pubkey_from_private {
    my ($path) = @_;
    my @errors;
    foreach my $importer (@IMPORTERS) {
        my ( $class, $encoder ) = @$importer;
        my $pk = eval { $class->new($path) };
        if ( !$pk ) {
            push( @errors, "$class: $@" );
            next;
        }
        my ( $type, $blob ) = $encoder->($pk);
        return "$type " . encode_base64( $blob, '' );
    }
    die "Could not derive a public key from $path.  It must be an unencrypted RSA, Ed25519 or ECDSA (nistp256/384/521) private key.  Import errors: @errors";
}

1;

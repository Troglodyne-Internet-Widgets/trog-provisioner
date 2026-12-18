package Trog::KnownHosts;

#ABSTRACT: The host keys of the guests, as lines of a known_hosts file.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Digest::SHA();
use File::Slurper();
use List::Util   qw{uniq};
use MIME::Base64 qw{decode_base64};

use Provisioner::Cookbook();
use Provisioner::Utils();
use Trog::Config();
use Trog::Secrets();
use Trog::Utils();

=head1 NAME

Trog::KnownHosts - the host keys of the guests, as lines of a known_hosts file.

=head1 SYNOPSIS

    use Trog::KnownHosts();

    my ( $entries, $missing ) = Trog::KnownHosts->from_store( $store, $password );
    Trog::KnownHosts->update( Trog::KnownHosts->path(), $entries );

=head1 DESCRIPTION

Each guest keeps its private ed25519 host key in the secret store, at
C<host_key_ref()> of L<Provisioner::Recipe::sshd>.  The key stays the same when
the guest is rebuilt.  So the public half is a pin that a client can keep, and
the store is where it comes from.  It does not use C<ssh-keyscan>, which trusts whatever answers
first.

The public halves go into F<known_hosts> in the configuration directory, see
C<path>.  It holds no secret.  F<bin/new_config> updates the line of a guest
each time that it reads the host key of the guest.  F<bin/known_hosts> fills
the whole file from the store, and can merge the same lines into another
known_hosts file.

=head2 One line for each machine

A tenant runs on the guest of its host, so it has the key of its host.  So a
line names the machine first, then each domain that runs on it, separated by
commas, as ssh reads them:

    host.test.test,blog.test.test ssh-ed25519 AAAA...

=head2 What a merge replaces

A merge takes each name that it writes out of the lines that are there, and
then adds its own lines at the end.  So a stale key of a rebuilt guest goes,
and so does a key of another type for the same name, because sshd on the guest
offers only the ed25519 key.  A line that names other hosts too loses only the
names that the merge writes.  A hashed line, which ssh writes with
C<HashKnownHosts yes>, goes when its hash matches a name.  Comments, blank lines,
lines with a marker such as C<@cert-authority>, and lines for a name with a
port, such as C<[host.test.test]:2222>, stay as they are.

=head1 CLASS METHODS

=head2 path()

Returns the path of F<known_hosts> in the configuration directory of
L<Trog::Config>, a Str.  The file need not exist.

    my $file = Trog::KnownHosts->path();

=cut

sub path {
    return Trog::Config->path('known_hosts');
}

=head2 machines($conf)

=over 4

=item conf - HashRef - optional: the configuration, C<configuration()> of L<Provisioner::Cookbook> by default

=back

Returns a hash of each machine of the configuration to the names that its line
holds, an ArrayRef: the machine first, then each other domain that runs on it,
sorted.  A machine is C<machine_of()> of L<Provisioner::Cookbook> a domain.

    my %names = Trog::KnownHosts->machines();

=cut

sub machines {
    my ( $class, $conf ) = @_;
    $conf //= Provisioner::Cookbook->configuration();

    my %on;
    foreach my $domain ( Provisioner::Cookbook->domains($conf) ) {
        push @{ $on{ Provisioner::Cookbook->machine_of( $domain, $conf ) } }, $domain;
    }
    my %names;
    foreach my $machine ( keys %on ) {
        $names{$machine} = [ $machine, sort grep { $_ ne $machine } uniq @{ $on{$machine} } ];
    }
    return %names;
}

=head2 entry($private, @names)

=over 4

=item private - Str - a private host key, as the store holds it

=item @names - Str - the names of its line, the machine first

=back

Returns a HashRef with C<names>, an ArrayRef, and C<public>, the public half
of C<$private> as C<"$type $base64">.  This is what C<merge> and C<update> take
for each machine.

Dies when C<$private> is not a key, with the error of
C<ssh_pubkey_from_private()> of L<Provisioner::Utils>, which does not quote the
key.

    my $entry = Trog::KnownHosts->entry( $private, 'vm.test.test' );

=cut

sub entry {
    my ( $class, $private, @names ) = @_;
    die "A line needs a name\n" unless @names;
    return { names => [@names], public => Provisioner::Utils::ssh_pubkey_from_private( \$private ) };
}

=head2 from_store($store, $password, $conf)

=over 4

=item store - Str - the path of the secret store

=item password - Str - the password of the store

=item conf - HashRef - optional: as for C<machines>

=back

Opens the store once, and makes an entry for each machine of C<$conf> whose
host key is there.  A machine that was never built has no host key yet.

Returns two array references: the entries, sorted by machine, and the machines that
have no host key in the store, sorted.

Dies if the store cannot be opened, or if a host key in it is not a key.

    my ( $entries, $missing ) = Trog::KnownHosts->from_store( $store, $password );

=cut

sub from_store {
    my ( $class, $store, $password, $conf ) = @_;

    my %names = $class->machines($conf);
    my %ref;
    foreach my $machine ( keys %names ) {
        $ref{$machine} = Provisioner::Cookbook->load('sshd')->host_key_ref($machine);
    }
    my %held = Trog::Secrets->found( $store, $password, values %ref );

    my ( @entries, @missing );
    foreach my $machine ( sort keys %names ) {
        my $private = $held{ $ref{$machine} };
        if ( defined $private ) {
            push @entries, $class->entry( $private, @{ $names{$machine} } );
        }
        else {
            push @missing, $machine;
        }
    }
    return ( \@entries, \@missing );
}

=head2 line($entry)

=over 4

=item entry - HashRef - as C<entry> returns it

=back

Returns the line of C<$entry>, a Str that ends with a newline.

    print Trog::KnownHosts->line($entry);

=cut

sub line {
    my ( $class, $entry ) = @_;
    return join( q{,}, @{ $entry->{names} } ) . " $entry->{public}\n";
}

# The hosts of a line of known_hosts and the rest of it, or nothing for a
# comment, a blank line or a line with a marker.
my sub hosts_of ($line) {
    return $line =~ m{\A ([^\s\#\@]\S*) (\s.*)\z}s;
}

# Whether the hashed $hosts is one of the names in %$names, which are in lower
# case.  Undef when $hosts is not hashed.  ssh hashes a name with HMAC-SHA1,
# keyed with the salt: |1|salt|hash.
my sub hashed_match ( $hosts, $names ) {
    my ( $salt, $hash ) = $hosts =~ m{\A\|1\|([^|]+)\|([^|]+)\z} or return undef;
    my ( $key,  $want ) = ( decode_base64($salt), decode_base64($hash) );
    foreach my $name ( keys %$names ) {
        return 1 if Digest::SHA::hmac_sha1( $name, $key ) eq $want;
    }
    return 0;
}

=head2 merge($text, @entries)

=over 4

=item text - Str - the known_hosts file as it is, or an empty string

=item @entries - HashRef - as C<entry> returns them

=back

Returns the known_hosts file with C<@entries> in it, a Str.  See L</What a merge
replaces>.  Names compare without regard to case, as ssh compares them.

    my $text = Trog::KnownHosts->merge( $old, @entries );

=cut

sub merge {
    my ( $class, $text, @entries ) = @_;

    my %ours;
    foreach my $entry (@entries) {
        foreach my $name ( @{ $entry->{names} } ) { $ours{ lc($name) } = 1 }
    }

    my @kept;
    foreach my $line ( split( m{^}m, $text ) ) {
        my ( $hosts, $rest ) = hosts_of($line);
        if ( !defined $hosts ) {
            push @kept, $line;
            next;
        }

        if ( defined( my $matched = hashed_match( $hosts, \%ours ) ) ) {
            push @kept, $line unless $matched;
            next;
        }
        my @left = grep { !$ours{ lc($_) } } split( m{,}, $hosts );
        push @kept, join( q{,}, @left ) . $rest if @left;
    }

    my $out = join( q{}, @kept );
    $out .= "\n" if $out ne q{} && $out !~ m{\n\z};
    foreach my $entry (@entries) {
        $out .= $class->line($entry);
    }
    return $out;
}

=head2 pins($text, $name)

=over 4

=item text - Str - a known_hosts file, or an empty string

=item name - Str - the name of a machine

=back

Returns 1 when a line of C<$text> holds a key for C<$name>, plain or hashed,
and 0 when none does.  Names compare as in C<merge>.  A connection that checks
the host key against C<$text> under that name with C<HostKeyAlias> fails
without one, and this tells that apart from a key that does not match.

    my $pinned = Trog::KnownHosts->pins( $text, 'web.test.test' );

=cut

sub pins {
    my ( $class, $text, $name ) = @_;

    my %wanted = ( lc($name) => 1 );
    foreach my $line ( split( m{^}m, $text ) ) {
        my ($hosts) = hosts_of($line);
        next unless defined $hosts;
        my $matched = hashed_match( $hosts, \%wanted ) // ( List::Util::any { $wanted{ lc($_) } } split( m{,}, $hosts ) );
        return 1 if $matched;
    }
    return 0;
}

=head2 update($file, @entries)

=over 4

=item file - Str - the path of a known_hosts file, which need not exist

=item @entries - HashRef - as C<entry> returns them

=back

Merges C<@entries> into C<$file>, see C<merge>, and writes it in one rename.  A
file that is there keeps its mode, and a new one gets 0644, as ssh makes it.

Returns 1.  Dies if it cannot read or write the file.

    Trog::KnownHosts->update( Trog::KnownHosts->path(), $entry );

=cut

sub update {
    my ( $class, $file, @entries ) = @_;

    my ( $text, $mode ) = ( q{}, oct('0644') );
    if ( -e $file ) {
        $text = File::Slurper::read_binary($file);
        $mode = ( stat $file )[2] & oct('7777');
    }
    Trog::Utils::write_binary_mode( $file, $class->merge( $text, @entries ), $mode );
    return 1;
}

=head1 SEE ALSO

L<Provisioner::Recipe::sshd>
L<Trog::Secrets>

=cut

1;

package Provisioner::Recipe::unbound;

#ABSTRACT: A caching resolver on the guest, for a service that must ask DNS itself.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use List::Util();

use Provisioner::Cookbook();

=head1 NAME

Provisioner::Recipe::unbound - a caching, recursive resolver on 127.0.0.2.

=head1 CONFIGURATION

A recipe that needs it names C<requirement> in its C<required_recipes>, so a
domain does not have to.  It takes no options.

    somedomain:
        unbound:

=head1 DESCRIPTION

Some services on a guest ask DNS themselves, and not through the resolvers of
the installation.  SpamAssassin asks the blocklists, see
L<Provisioner::Recipe::mail>.  nginx looks up each upstream of a
L<Provisioner::Recipe::fetchcache> when it fetches.  This recipe gives them a
resolver on the guest, at C<$ADDRESS>, port 53.  It recurses from the root, so
it asks no shared resolver.

It does not change F</etc/resolv.conf> or the C<resolvers> of the
installation.  The rest of the guest still asks those.  Port 53 does not clash
with the stub of systemd-resolved, which listens on 127.0.0.53 and 127.0.0.54.
It recurses over port 53 to the authoritative servers, which the C<APT> profile
of the firewall opens on every guest.

=head2 Where pdns runs, its recursor answers instead

L<Provisioner::Recipe::pdns> runs a recursor on 127.0.0.1, port 53, which can
do the same job.  So where the machine of a domain runs pdns, C<requirement>
requires nothing, and C<address_for> gives the address of that recursor.  The
pdns recipe turns on its own stale answers, see
L<Provisioner::Recipe::pdns/An old answer rather than none>.

The two cannot be on one machine, and C<exclusive_on_machine_with> says so.
cloud-init starts each package at first boot, before its target runs, and each
package listens on 127.0.0.1:53 then.  The recursor does not start when unbound
holds that address.

=head2 An old answer rather than none

When the authoritative servers fail, it gives the answer that it had, for up to
three days after the answer expired.  This is C<serve-expired> of unbound, as
RFC 8767 describes.  It asks upstream first, and waits 1.8 seconds for the
answer before it gives the old one.  A name that it never answered still
fails.  The cache is in memory, so a restart empties it.

nginx needs this, because it does not use C<proxy_cache_use_stale> when the
lookup of an upstream fails.  It ends the request with a 502, although it has a
copy.

=cut

=head1 METHODS

=head2 $ADDRESS

The address that the resolver listens on, C<127.0.0.2>.  A recipe that
requires this one gives it to its templates, so that the address is written in
one place.

=cut

our $ADDRESS = '127.0.0.2';

=head2 $class->on_pdns(%opts)

Whether the machine of the domain runs pdns.  C<modules> names pdns, or the
configuration of C<domain>, or of the domain whose guest runs it, names pdns.
No recipe requires pdns, so a person names it, and it is in C<modules> from the
start of the walk of C<resolve_dependencies> in L<Provisioner::Cookbook>.

=over 4

=item opts - HASH - the options of the asking recipe, with C<domain> and
C<modules>, as C<required_recipes> and C<enrich> get them

=back

Returns a boolean.

    my $on = Provisioner::Recipe::unbound->on_pdns(%opts);

=cut

sub on_pdns {
    my ( $class, %opts ) = @_;
    return 1 if List::Util::any { $_ eq 'pdns' } @{ $opts{modules} // [] };
    return 0 unless defined $opts{domain};
    foreach my $domain ( List::Util::uniq( $opts{domain}, Provisioner::Cookbook->machine_of( $opts{domain} ) ) ) {
        return 1 if exists Provisioner::Cookbook->domain_config($domain)->{pdns};
    }
    return 0;
}

=head2 $class->requirement(%opts)

What a recipe that needs a resolver on the guest adds to its
C<required_recipes>: this recipe, or nothing where C<on_pdns>.  C<%opts> is as
for C<on_pdns>.

Returns a list of pairs, as C<required_recipes> of L<Provisioner::Recipe>
returns.

    return ( %mine, Provisioner::Recipe::unbound->requirement(%opts) );

=cut

sub requirement {
    my ( $class, %opts ) = @_;
    return if $class->on_pdns(%opts);
    return ( unbound => sub { return () } );
}

=head2 $class->address_for(%opts)

The address of the resolver on the guest: 127.0.0.1, the recursor of pdns,
where C<on_pdns>, and C<$ADDRESS> otherwise.  C<%opts> is as for C<on_pdns>.

Returns Str.

    my $resolver = Provisioner::Recipe::unbound->address_for(%opts);

=cut

sub address_for {
    my ( $class, %opts ) = @_;
    return $class->on_pdns(%opts) ? '127.0.0.1' : $ADDRESS;
}

=head2 $recipe->exclusive_on_machine_with()

C<pdns>.  See L</Where pdns runs, its recursor answers instead>.

Returns a list of Str, the names of the recipes.

    my @refused = $recipe->exclusive_on_machine_with;

=cut

sub exclusive_on_machine_with {
    return qw{pdns};
}

=head2 $recipe->listens()

Port 53 of C<$ADDRESS>, over UDP and TCP.

Returns the claims, as a list of strings.

    my @claims = $recipe->listens();

=cut

sub listens {
    return ( "$ADDRESS:53/udp", "$ADDRESS:53/tcp" );
}

=head2 $recipe->args()

No options.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    return ( type => 'object', properties => {} );
}

=head2 $recipe->enrich(%opts)

Adds C<address>, which is C<$ADDRESS>, and returns C<%opts>.

    my %opts = $recipe->enrich(%opts);

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    $opts{address} = $ADDRESS;
    return %opts;
}

=head2 $recipe->template_files()

The configuration, F<unbound.conf> from F<unbound.conf.tt>.

Returns a list of pairs, from the template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return ( 'unbound.conf.tt' => 'unbound.conf' );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest: F<unbound.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return ('unbound.tt');
}

1;

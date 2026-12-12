package Provisioner::Recipe::Ubuntu::tpsgi;

#ABSTRACT: What tpsgi needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::tpsgi};

use Provisioner::Recipe::ubuntu();    ## no critic (ProhibitUnusedImports) -- it is called by its quoted name

=head1 NAME

Provisioner::Recipe::Ubuntu::tpsgi - Ubuntu's C<deps> and archives for L<Provisioner::Recipe::tpsgi>.

=cut

# What master of tPSGI declares for the release of the domain, or the pinned one.
my sub declared ( $self, %opts ) {
    my $ubuntu = 'Provisioner::Recipe::ubuntu';
    return $self->package_deps_declared_for_repo( $ubuntu->declaration_host( release => $opts{distro_release} ), $Provisioner::Recipe::tpsgi::REPO, 'master' );
}

=head2 $recipe->deps(%opts)

C<git>, C<autoconf>, C<libtool> and C<libseccomp-dev>, which the build of the
checkout needs, and the packages that tPSGI declares for the release of Ubuntu
in C<distro_release>.  Dies as C<package_deps_declared_for_repo> of
L<Provisioner::Recipe> does.

=over 4

=item %opts - the configuration of the recipe for the domain, of which
C<distro_release> counts here

=back

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps( distro_release => 'noble' );

=cut

sub deps ( $self, %opts ) {
    return ( qw{git autotools-dev autoconf libseccomp-dev libtool libtool-bin}, @{ declared( $self, %opts )->{packages} } );
}

=head2 $recipe->package_sources(%opts)

The archives that tPSGI declares for the same release, each with the
fingerprint of its key.

=over 4

=item %opts - as for C<deps>

=back

Returns a list of HashRef, one per archive, as L<Provisioner::Packager::Deb/A
source> describes it.  Dies as C<deps> does.

    my @sources = $recipe->package_sources( distro_release => 'noble' );

=cut

sub package_sources ( $self, %opts ) {
    return @{ declared( $self, %opts )->{sources} };
}

1;

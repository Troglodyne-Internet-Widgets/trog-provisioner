package Provisioner::Recipe::Ubuntu::pyroscope;

#ABSTRACT: What pyroscope needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::pyroscope};

use Provisioner::Recipe::Ubuntu::grafana();

=head1 NAME

Provisioner::Recipe::Ubuntu::pyroscope - Ubuntu's C<deps> and archive for L<Provisioner::Recipe::pyroscope>.

=cut

=head2 $recipe->deps()

C<pyroscope>, from the archive of Grafana, and C<curl>, which the guest test
uses.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{pyroscope curl};
}

=head2 $recipe->package_sources()

The archive of Grafana, as L<Provisioner::Recipe::Ubuntu::grafana> names it.

Returns a list of HashRef, one per archive, as L<Provisioner::Packager::Deb/A
source> describes it.

    my @sources = $recipe->package_sources();

=cut

sub package_sources {
    return ( Provisioner::Recipe::Ubuntu::grafana::grafana_archive() );
}

1;

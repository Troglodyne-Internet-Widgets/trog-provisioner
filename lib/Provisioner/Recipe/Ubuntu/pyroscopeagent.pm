package Provisioner::Recipe::Ubuntu::pyroscopeagent;

#ABSTRACT: What pyroscopeagent needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::pyroscopeagent};

use Provisioner::Recipe::Ubuntu::grafana();

=head1 NAME

Provisioner::Recipe::Ubuntu::pyroscopeagent - Ubuntu's C<deps> and archive for L<Provisioner::Recipe::pyroscopeagent>.

=cut

=head2 $recipe->deps()

C<alloy>, from the archive of Grafana, and C<curl>, which the guest test uses.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{alloy curl};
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

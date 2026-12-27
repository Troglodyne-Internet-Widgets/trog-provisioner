package Provisioner::Recipe::Ubuntu::podman;

#ABSTRACT: What podman needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::podman};

=head1 NAME

Provisioner::Recipe::Ubuntu::podman - Ubuntu's C<deps> for L<Provisioner::Recipe::podman>.

=head2 $recipe->deps()

C<podman>, and C<uidmap>, which has the F<newuidmap> and F<newgidmap> that
rootless podman maps ids with.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{podman uidmap};
}

1;

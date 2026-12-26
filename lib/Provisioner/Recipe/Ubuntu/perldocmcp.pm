package Provisioner::Recipe::Ubuntu::perldocmcp;

#ABSTRACT: What perldocmcp needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::perldocmcp};

=head1 NAME

Provisioner::Recipe::Ubuntu::perldocmcp - Ubuntu's C<deps> for L<Provisioner::Recipe::perldocmcp>.

=cut

=head2 $recipe->deps()

C<git>, which fetches the checkout.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps { return qw{git} }

1;

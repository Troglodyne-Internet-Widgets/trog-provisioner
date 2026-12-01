package Provisioner::Recipe::Ubuntu::unbound;

#ABSTRACT: What unbound needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::unbound};

=head1 NAME

Provisioner::Recipe::Ubuntu::unbound - Ubuntu's C<deps> for L<Provisioner::Recipe::unbound>.

=cut

=head2 $recipe->deps()

C<unbound>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{unbound};
}

1;

package Provisioner::Recipe::Ubuntu::cpanmirror;

#ABSTRACT: What cpanmirror needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::cpanmirror};

=head1 NAME

Provisioner::Recipe::Ubuntu::cpanmirror - Ubuntu's C<deps> for L<Provisioner::Recipe::cpanmirror>.

=cut

=head2 $recipe->deps()

C<libcpan-mini-perl>, which provides C<minicpan>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps { return qw{libcpan-mini-perl} }

1;

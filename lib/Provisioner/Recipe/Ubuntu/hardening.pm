package Provisioner::Recipe::Ubuntu::hardening;

#ABSTRACT: What hardening keeps off a guest on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::hardening};

=head1 NAME

Provisioner::Recipe::Ubuntu::hardening - Ubuntu's C<dep_conflicts> for L<Provisioner::Recipe::hardening>.

=cut

=head2 $recipe->dep_conflicts()

C<fwupd>, the firmware daemon, which the packager keeps off the guest.  The
image ships it, so the global fragment removes it too.  See
L<Provisioner::Recipe::hardening/No fwupd>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->dep_conflicts();

=cut

sub dep_conflicts {
    return qw{fwupd};
}

1;

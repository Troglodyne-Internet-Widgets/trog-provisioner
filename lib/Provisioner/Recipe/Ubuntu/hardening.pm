package Provisioner::Recipe::Ubuntu::hardening;

#ABSTRACT: What hardening installs on a guest on Ubuntu, and what it keeps off.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::hardening};

=head1 NAME

Provisioner::Recipe::Ubuntu::hardening - Ubuntu's C<deps> and C<dep_conflicts>
for L<Provisioner::Recipe::hardening>.

=cut

=head2 $recipe->deps()

C<acct>, for process accounting, C<sysstat>, which collects the activity of
the system for C<sar>, and C<iotop>.  See
L<Provisioner::Recipe::hardening/Accounting>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{acct sysstat iotop};
}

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

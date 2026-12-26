package Provisioner::Recipe::Ubuntu::nvidia;

#ABSTRACT: What the NVIDIA driver needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe::nvidia};

=head1 NAME

Provisioner::Recipe::Ubuntu::nvidia - Ubuntu's C<deps> for L<Provisioner::Recipe::nvidia>.

=head2 $recipe->deps(%opts)

The open kernel modules of C<driver_branch>, prebuilt for the generic kernel,
the libraries and C<nvidia-smi> of that branch without DKMS, and the CUDA
toolkit when C<toolkit> is true.  See DESCRIPTION in
L<Provisioner::Recipe::nvidia>.

=over 4

=item driver_branch - Str - the branch, such as C<620-server>

=item toolkit - Bool - whether to install the CUDA toolkit too

=back

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps( driver_branch => '620-server', toolkit => 1 );

=cut

sub deps {
    my ( $self, %opts ) = @_;
    my %args   = $self->args;
    my $branch = $opts{driver_branch} // $args{properties}{driver_branch}{default};
    return (
        "linux-modules-nvidia-$branch-open-generic",
        "nvidia-headless-no-dkms-$branch-open",
        "nvidia-utils-$branch",
        ( $opts{toolkit} ? qw{nvidia-cuda-toolkit} : () ),
    );
}

1;

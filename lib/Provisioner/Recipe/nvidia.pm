package Provisioner::Recipe::nvidia;

#ABSTRACT: The NVIDIA driver, and the CUDA toolkit, on a guest that has a GPU of its own.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

# A branch of the driver as Ubuntu names its packages: 620, or 620-server.
my $BRANCH = qr/\A \d{3} (?: -server )? \z/;

=head1 Provisioner::Recipe::nvidia

=head2 CONFIGURATION

    somedomain:
        _global:
            hypervisor: gpuhost
            hostdev: "0000:01:00.0 0000:01:00.1"
        nvidia:
            driver_branch: 620-server
            toolkit: 1

=head2 DESCRIPTION

The driver of an NVIDIA GPU that the hypervisor gave the guest, with
C<hostdev> of L<Provisioner::Recipe::vm>, and C<nvidia-smi>.  With C<toolkit>,
also the CUDA toolkit, for a recipe that builds against CUDA on the guest, as
L<Provisioner::Recipe::llamacpp> does.

The guest gets the GPU whole.  So the driver of the guest is the driver of the
GPU, and the driver of the hypervisor does not matter to it.

=head2 Which driver

The open kernel modules, which NVIDIA supports on Turing and every later GPU,
prebuilt and signed by Ubuntu for its kernel.  So nothing is compiled on the
guest.  The packages are those of
the C<-no-dkms> variant, which leaves out DKMS and the compiler that it would
pull in.

The modules are for one kernel.  The first boot upgrades the packages and then
reboots when a package asks for it, so the guest runs the kernel that the
modules are for when its makefile runs.  The guest test asks that the module of
the running kernel is there and loaded.

C<driver_branch> chooses the branch.  A C<-server> branch is supported for
longer, and is the default.  The packages of the branch must be in the archive
of the release of the guest: C<apt-cache policy nvidia-utils-620-server> there
says whether they are.

=head2 Which toolkit

The C<nvidia-cuda-toolkit> of the archive of Ubuntu.  It is older than the
toolkit that NVIDIA publishes, and it is in the archive, so the guest needs no
archive of a vendor.  It brings the version of C<g++> that its C<nvcc> takes as
the compiler of the host, so a build needs nothing else from it.  A driver runs
programs built with an older toolkit than its own.

=head1 METHODS

=head2 args()

C<driver_branch> and C<toolkit>.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            driver_branch => {
                type        => 'string',
                pattern     => "$BRANCH",
                default     => '620-server',
                description => 'The branch of the NVIDIA driver, as the names of the packages of Ubuntu give it, such as 620-server.  It needs the open kernel modules of the branch in the archive of the release of the guest.',
            },
            toolkit => {
                type        => 'boolean',
                default     => 0,
                description => 'Also install the CUDA toolkit, for software that the guest builds against CUDA.',
            },
        },
    );
}

=head2 tests()

Returns a list of the test templates that run on the guest: F<nvidia.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{nvidia.tt};
}

1;

package Provisioner::Recipe::Ubuntu::mounts;

#ABSTRACT: What mounts needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::mounts};

=head1 NAME

Provisioner::Recipe::Ubuntu::mounts - Ubuntu's C<deps> for L<Provisioner::Recipe::mounts>.

=head2 $recipe->deps(%opts)

nfs-common, the NFS client, when C<nfs> names a mount, and nothing otherwise.
A disk needs no package, and the recipe of the application installs the FUSE
driver of a FUSE mount.

=over 4

=item nfs - ArrayRef[HashRef]|Undef - the NFS mounts

=back

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps( nfs => [ { server => 'nfs.test.test', export => '/srv', mountpoint => '/srv' } ] );

=cut

sub deps {
    my ( $self, %opts ) = @_;
    return @{ $opts{nfs} // [] } ? qw{nfs-common} : ();
}

1;

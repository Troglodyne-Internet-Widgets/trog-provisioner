package Provisioner::Recipe::Ubuntu::clod;

#ABSTRACT: What clod needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::clod};

use Provisioner::Recipe::ubuntu();    ## no critic (ProhibitUnusedImports) -- packager() is called on it by its quoted name

=head1 NAME

Provisioner::Recipe::Ubuntu::clod - Ubuntu's C<deps> and packager for L<Provisioner::Recipe::clod>.

=head2 $recipe->deps()

git, which the bot runs for its mirrors and work trees, and sqlite3, which
C<remote_prepare> backs the database up with.  For the installer of
L<Provisioner::Recipe::clod/THE SYSTEM PACKAGES>, which runs on the system
perl: C<gnupg>, which reads the fingerprint of the key of a source, and the TLS of
HTTP::Tiny, which fetches it.  C<strace> and C<gdb>, because the default tools
of App::Clod let a run that changes a spoke trace or debug a program that the
spoke integrates with.  C<podman> and C<uidmap>, for the rootless podman of
L<Provisioner::Recipe::clod/THE REPLICA>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{git sqlite3 gnupg libio-socket-ssl-perl libnet-ssleay-perl strace gdb podman uidmap};
}

=head2 $recipe->distro_packager()

The packager of L<Provisioner::Recipe::ubuntu>, whose packages the installer
of L<Provisioner::Recipe::clod/THE SYSTEM PACKAGES> installs.

Returns a Str, such as C<deb>.

    my $packager = $recipe->distro_packager();

=cut

sub distro_packager {
    return 'Provisioner::Recipe::ubuntu'->packager;
}

1;

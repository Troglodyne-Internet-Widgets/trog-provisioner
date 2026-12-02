package Provisioner::Recipe::Ubuntu::deluged;

#ABSTRACT: What deluged needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::deluged};

=head1 NAME

Provisioner::Recipe::Ubuntu::deluged - Ubuntu's C<deps> for L<Provisioner::Recipe::deluged>.

=cut

=head2 $recipe->deps()

C<deluged>, the daemon, C<deluge-web>, its web interface, and
C<deluge-console>, which F<deluged-console> runs.  Then the modules that
F<scripts/deluged_rss> uses on the system perl: C<libjson-perl> for its JSON,
C<libmojolicious-perl> for L<Mojo::DOM>, which reads a feed, and
C<libio-socket-ssl-perl>, without which L<HTTP::Tiny> cannot fetch over https.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{deluged deluge-web deluge-console libjson-perl libmojolicious-perl libio-socket-ssl-perl};
}

1;

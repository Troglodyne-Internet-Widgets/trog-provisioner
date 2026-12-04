package Provisioner::Recipe::Ubuntu::mailsender;

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::mailsender};

=head1 NAME

Provisioner::Recipe::Ubuntu::mailsender - Ubuntu's C<deps> for L<Provisioner::Recipe::mailsender>.

=head2 $recipe->deps()

C<postfix>, C<opendkim>, which signs the mail, and C<libsasl2-modules>, with
which postfix logs in to a mail relay.  C<libio-socket-ssl-perl> and
C<libauthen-sasl-perl> are for the guest test, which logs in to the relay with
L<Net::SMTP>, over TLS.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{postfix opendkim libsasl2-modules libio-socket-ssl-perl libauthen-sasl-perl};
}

=head2 $recipe->dep_conflicts()

C<sendmail>, because the mail of the guest goes through postfix.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->dep_conflicts();

=cut

sub dep_conflicts {
    return qw{sendmail};
}

1;

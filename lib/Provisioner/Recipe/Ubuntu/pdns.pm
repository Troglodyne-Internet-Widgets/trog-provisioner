package Provisioner::Recipe::Ubuntu::pdns;

#ABSTRACT: What pdns needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe::pdns};

use Provisioner::Recipe::ubuntu();    ## no critic (ProhibitUnusedImports) -- release() is called on it by its quoted name

=head1 NAME

Provisioner::Recipe::Ubuntu::pdns - Ubuntu's C<deps> and archive for L<Provisioner::Recipe::pdns>.

=cut

=head2 $recipe->deps()

The authoritative server with its tools and its sqlite3 backend, the recursor,
C<sqlite3>, and C<libnet-dns-perl>, C<libjson-perl>,
C<libdata-validate-domain-perl> and C<libdata-validate-ip-perl>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{pdns-server pdns-recursor pdns-tools pdns-backend-sqlite3 sqlite3 libnet-dns-perl libjson-perl libdata-validate-domain-perl libdata-validate-ip-perl};
}

=head2 $recipe->package_sources(%opts)

The release trains of the authoritative server and of the recursor that
C<repo_branch> and C<rec_branch> name, from C<repo.powerdns.com>, for
C<distro_release>, the release of the domain.  The two trains are two suites
of the one archive.  It pins C<pdns-*> above Ubuntu, as PowerDNS says to, so
the server, its backend and the recursor come from those trains.

=over 4

=item repo_branch - Str|Undef - the release train of the server, such as
C<auth-51>; the default of C<args> when undef

=item rec_branch - Str|Undef - the release train of the recursor, such as
C<rec-54>; the default of C<args> when undef

=item distro_release - Str|Undef - the release of the domain, such as
C<noble>; the pinned release when undef

=back

Returns a HashRef, the archive, as L<Provisioner::Packager::Deb/A source>
describes it.  Dies when L<Provisioner::Recipe::ubuntu> does not know
C<distro_release>.

    my $source = $recipe->package_sources( repo_branch => 'auth-51', rec_branch => 'rec-54', distro_release => 'noble' );

=cut

sub package_sources {
    my ( $self, %opts ) = @_;

    my %args    = $self->args;
    my $release = 'Provisioner::Recipe::ubuntu'->release_of( release => $opts{distro_release} );
    my @trains  = map { $opts{$_} // $args{properties}{$_}{default} } qw{repo_branch rec_branch};
    return {
        name       => 'powerdns',
        uri        => 'https://repo.powerdns.com/ubuntu',
        suites     => [ map { "$release-$_" } @trains ],
        components => ['main'],
        key        => 'https://repo.powerdns.com/FD380FBB-pub.asc',
        pin        => { packages => 'pdns-*', priority => 600 },
    };
}

1;

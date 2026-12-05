package Provisioner::Recipe::nginxdirindex;

#ABSTRACT: Serve browsable directory listings over nginx.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use Provisioner::Cookbook();
use Trog::Patterns();

=head1 Provisioner::Recipe::nginxdirindex

=head2 CONFIGURATION

    somedomain:
        nginxdirindex:
            ipv6: true
            root: /srv/share

=head2 DESCRIPTION

Set up an nginx vhost that serves directory listings (autoindex on) directly
from C<root>, which is C<install_dir/domain> by default.

Use it for public file distribution, download mirrors, or static media, where
you want directory browsing and no application behind a proxy.

The recipe does not change the owner of the directory.  It gives other users
read access to the directory and to everything in it, so nginx can serve it as
www-data.  Entries whose names start with a dot keep their mode, and nginx
cannot read them.  Only an entry that lacks that access gets a C<chmod>.

C<root> is an absolute path.  Set it to publish files that are not in the
domain directory, such as a share that another domain on the same machine
mounts.  A tenant in C<_shared> can list the share that its host mounts with
the C<nfs> list of L<Provisioner::Recipe::mounts>: the host builds first, so
the share is mounted when the tenant builds.  On a share that forces the mode
of every file, nothing lacks read access, and nothing gets a C<chmod>.  The
domain directory of the domain is still made by C<data>, and this recipe
leaves it alone.

It requires L<Provisioner::Recipe::nginx>, which does the global tuning of the
kernel and nginx (sysctl backlog, worker_connections,
server_names_hash_bucket_size).

It cannot be on one domain with L<Provisioner::Recipe::nginxproxy>.  Both write
the vhost of the domain, to the same file, so the one that ran last would
replace the other.  A recipe that requires nginxproxy, such as matrix, brings it
in too.

=cut

=head2 $recipe->subdomains()

C<www>, which the vhost of the domain answers for beside the domain itself.

Returns the name C<www>, as a list.

    my @names = $recipe->subdomains();

=cut

sub subdomains {
    return qw{www};
}

sub required_recipes {
    return (
        # The vhost of the domain: see "The names that each vhost answers for" in
        # Provisioner::Recipe::nginx.
        nginx => sub { my (%opts) = @_; return ( sites => [ $opts{domain}, __PACKAGE__->served_names(%opts) ] ) },
    );
}

sub args {
    return (
        properties => {
            ipv6 => { type => 'boolean', default => 1 },

            # No default here, because the default is the domain directory,
            # which a schema cannot name.  enrich fills it in.
            root => { type => 'string', pattern => "$Trog::Patterns::UNQUOTED_PATH", description => 'The absolute path of the directory that the vhost lists.  The domain directory by default.' },

            # Also in the nginx recipe, because a recipe renders with only its own
            # configuration.  Keep it equal to that one: somaxconn comes from it.
            backlog => { type => 'integer', default => 32768, minimum => 0 },
        },
    );
}

=head2 $recipe->enrich(%opts)

Returns C<%opts> with C<root> set to the domain directory, C<install_dir> and
C<domain> of C<%opts>, when it is not set.  C<backlog> becomes what
C<listen_backlog> of L<Provisioner::Recipe::nginx> gives, which is 0 for a
tenant.

    my %vars = $recipe->enrich( install_dir => '/opt/domains', domain => 'test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    $opts{root} //= "$opts{install_dir}/$opts{domain}";
    $opts{backlog} = Provisioner::Cookbook->load('nginx')->listen_backlog(%opts);
    return %opts;
}

=head2 template_files()

The vhost of the domain.  It ignores the loaded recipes that the caller
passes.

Returns a map from the template to the file that it renders, as a list of
pairs.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ($self) = @_;

    return (
        'nginxdirindex.domain.conf.tt' => 'nginxdirindex.domain.conf',
    );
}

sub exclusive_with { return qw{nginxproxy} }

sub tests {
    return qw{nginxdirindex.tt};
}

1;

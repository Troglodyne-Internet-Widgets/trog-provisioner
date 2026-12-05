package Provisioner::Recipe::sssd;

#ABSTRACT: Configure SSSD so LDAP users can authenticate on the host.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};
use Trog::Patterns();
use URI();

=head1 Provisioner::Recipe::sssd

=head2 CONFIGURATION

    somedomain:
        sssd:
            ldap_uri: ldaps://ldap.example.test
            base_dn: dc=example,dc=test

Or with a bind DN, so that searches authenticate:

    somedomain:
        sssd:
            ldap_uri: ldaps://ldap.example.test
            base_dn: dc=example,dc=test
            bind_dn: cn=readonly,dc=example,dc=test
            bind_password: readonlypass

Or with sudo without a password for the owners of a GitHub organization, whom
L<Provisioner::Recipe::ldap> puts in C<github-admins>:

    somedomain:
        sssd:
            ldap_uri: ldaps://ldap.example.test
            base_dn: dc=example,dc=test
            sudo_groups:
                - github-admins

=head2 DESCRIPTION

Installs and configures SSSD with the C<ldap> identity provider so that LDAP
users can authenticate on this host.

Configures NSS and PAM to use SSSD to look up users and groups and to
authenticate them.  C<pam_mkhomedir> makes the home directory of a user at the
first login.

Set C<ldap_uri> to the LDAPS URI of your LDAP server (from the C<ldap> recipe).

sshd asks SSSD for the C<sshPublicKey> of a user with
C<sss_ssh_authorizedkeys>, so a user of the directory logs in with the keys
that the directory holds.  The C<authorized_keys> of the user still works too.

Each group in C<sudo_groups> gets sudo without a password, from
F</etc/sudoers.d/sssd>.  A user of the directory who is in none of them gets no
sudo at all, because such a user has no password to give it.

=cut

sub args {
    return (
        type       => 'object',
        required   => [qw{ldap_uri base_dn}],
        properties => {
            ldap_uri      => { type => 'string', 'x-weak' => 1 },
            base_dn       => { type => 'string' },
            bind_dn       => { type => 'string' },
            bind_password => { type => 'string', 'x-secret' => 1 },

            sudo_groups => {
                type        => 'array',
                default     => [],
                items       => { type => 'string', pattern => "$Trog::Patterns::ACCOUNT_NAME" },
                description => 'Groups of the directory whose members get sudo without a password on this guest.',
            },
        },
    );
}

=head2 template_files()

The configuration of SSSD, the drop-in of sshd that asks SSSD for the keys of a
user, and the sudoers file for C<sudo_groups>.  It ignores the loaded recipes
that the caller passes.

Returns a map from each template to the file that it renders, as a list of
pairs.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ($self) = @_;
    return (
        'sssd.conf.tt'    => 'sssd.conf',
        'sssd.sshd.tt'    => 'sssd.sshd.conf',
        'sssd.sudoers.tt' => 'sssd.sudoers',
    );
}

sub tests {
    return qw{sssd.tt};
}

=head2 $recipe->required_recipes(%opts)

For each server in C<ldap_uri>, asks L<Provisioner::Recipe::ufw> to let the
guest connect out to it on the port of the URI.  That is 636 for C<ldaps> and
389 for C<ldap>, unless the URI names a port.  The guest denies outgoing
traffic by default, so without the rule SSSD stays offline and knows no user
of the directory.  A URI with no host, such as C<ldapi:///>, asks for nothing.

=over 4

=item ldap_uri - Str - one URI, or a list of them separated by commas, as sssd-ldap(5) takes it

=back

Returns a list of pairs, from C<ufw> to a CodeRef that returns its options.

    my %required = $recipe->required_recipes( ldap_uri => 'ldaps://ldap.test.test' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;

    my %egress;
    for my $listed ( split /[\s,]+/, $opts{ldap_uri} // '' ) {
        my $uri = URI->new($listed);
        next if !$uri->can('host') || ( $uri->host // '' ) eq '';
        $egress{ $uri->host }{ $uri->port } = 1;
    }
    return () unless %egress;

    return ( ufw => sub { return ( egress => \%egress ) } );
}

1;

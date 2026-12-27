package Provisioner::Recipe::podman;

#ABSTRACT: Install podman, and let the accounts that it names run it rootless.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use List::Util qw{uniq};

use Trog::Patterns();

=head1 Provisioner::Recipe::podman

=head2 CONFIGURATION

In recipes.yaml:

    somedomain:
        podman:
            # The accounts that may run rootless podman.
            accounts:
                - someadmin

A recipe that needs podman for an account requires this one, and names the
account in C<accounts>.  L<Provisioner::Recipe::admincode> names the admin, and
L<Provisioner::Recipe::clod> names its agent.  The lists of all of them, and
of the domain, join into one.

=head2 DESCRIPTION

Installs podman and C<uidmap>, which has the F<newuidmap> and F<newgidmap>
that rootless podman maps ids with.  Then each account in C<accounts> gets the two
things that only root can give it:

=over 4

=item * A range of subordinate ids in F</etc/subuid> and F</etc/subgid>, which
podman maps the accounts of a container to.  F<useradd> gives none to a system
account.  An account with no range gets the 65536 ids after every range of
either file, and at least 100000, so that no two accounts share an id.  An
account that has a range keeps it.

=item * Lingering, so that systemd keeps an instance of the account, and its
F</run/user>, while nobody is logged in as it.  Without it, podman fails at
once.

=back

F<scripts/rootless_podman> does both, in the postrun, because another recipe
can make the account after this target runs.  It runs with slot 0, before
every other task of the postrun, because a dependency runs after the recipes
that require it.  At its own slot, it runs after the tasks of those recipes,
which need it, such as the build of the replica of clod and the smoke of
admincode.

=head1 METHODS

=head2 args()

The schema of the options: C<accounts>, a list of account names.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            accounts => {
                type        => 'array',
                items       => { type => 'string', pattern => "$Trog::Patterns::ACCOUNT_NAME" },
                default     => [],
                description => 'The accounts that may run rootless podman.',
            },
        },
    );
}

=head2 $recipe->enrich(%opts)

Takes the duplicates out of C<accounts>, which joins the lists of every recipe
that requires this one, and sorts it.

Returns C<%opts>, with C<accounts> sorted and unique.

    my %opts = $recipe->enrich( accounts => [qw{one two one}] );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    $opts{accounts} = [ uniq sort @{ $opts{accounts} // [] } ];
    return %opts;
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest: F<podman.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{podman.tt};
}

1;

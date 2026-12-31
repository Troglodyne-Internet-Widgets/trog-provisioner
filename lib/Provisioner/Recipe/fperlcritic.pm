package Provisioner::Recipe::fperlcritic;

#ABSTRACT: Run fperlcritic-server for the accounts that it names, so that fperlcritic and editors check Perl through a warm Perl::Critic.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use List::Util qw{uniq};

use Trog::Patterns();

=head1 Provisioner::Recipe::fperlcritic

=head2 CONFIGURATION

    somedomain:
        fperlcritic:
            # The accounts that check Perl on this guest, each with its own server.
            accounts:
                - someadmin

A recipe that needs the server for an account can require this one, and name
the account in C<accounts>.  The lists of all of them, and of the domain, join
into one.

=head2 DESCRIPTION

L<App::fperlcritic> checks Perl as C<perlcritic> does.  A check in a new
process first loads Perl::Critic and every policy of its profile, which takes
longer than the check of a small file.  C<fperlcritic-server> loads them once,
and keeps them loaded.  C<fperlcritic> asks that server, and checks in its own
process when no server answers.

=head3 One server for each account

The server answers only a client of its own user, and C<fperlcritic> looks for
it at F<$XDG_RUNTIME_DIR/fperlcritic.sock> of the user who runs it.  So the
server is not a system service.  Each account in C<accounts> runs its own, as
the systemd user unit F<fperlcritic.service>.  The unit runs the start line
that L<fperlcritic-server> documents, with C<%t> for C<XDG_RUNTIME_DIR>.

C<start_server> of L<Server::Starter> is the main process of the unit, and it
opens the socket.  When a policy module on disk changes, the server sends
C<HUP> to its parent, which starts a new server on the same socket.  So the
unit runs nothing between C<start_server> and systemd, and
C<systemctl --user reload fperlcritic.service> sends the same C<HUP>.

The user manager of an account, and its F</run/user>, exist only while the
account is logged in, unless the account lingers.  F<scripts/user_service>
makes each account linger, starts its user manager, and enables and restarts
the unit.  It runs in the postrun, for two reasons.  The target of the C<perl>
recipe installs the server after this target runs, because a required recipe
runs after the recipes that require it.  Another recipe can also make the
account after this target runs.

An editor that runs in an ssh login gets C<XDG_RUNTIME_DIR> from
C<pam_systemd>.  A C<sudo -u> gets none, so C<fperlcritic> under it checks in
its own process, unless C<XDG_RUNTIME_DIR> or C<FPERLCRITIC_SOCKET> is set.

=head3 What it installs

The C<perl> recipe installs L<App::fperlcritic> into the perl that it builds.
That distribution needs L<Server::Starter> and L<Net::Server::SS::PreFork>, so
they come with it.  The unit finds all three under F</opt/perl5/current>, and
puts its F<bin> first on the C<PATH> of the server.

=head1 METHODS

=head2 $recipe->args()

C<bin/recipes fperlcritic> shows each argument, its default and its
description.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        required   => [qw{accounts}],
        properties => {
            accounts => {
                type        => 'array',
                minItems    => 1,
                items       => { type => 'string', pattern => "$Trog::Patterns::ACCOUNT_NAME" },
                description => 'The accounts that each get their own fperlcritic-server, as a systemd user unit, and that linger so that it runs without a login.  The server answers only its own account, so name each account that runs fperlcritic or an editor that uses it.',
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
    $opts{accounts} = [ uniq sort @{ $opts{accounts} } ];
    return %opts;
}

=head2 $recipe->required_recipes()

C<perl>, which installs L<App::fperlcritic>, at least the release that this
recipe was checked against.

Returns a list of pairs, from the name of each required recipe to a code
reference that returns the options of that recipe.

    my %required = $recipe->required_recipes();
    my %perl     = $required{perl}->();

=cut

sub required_recipes {
    return ( perl => sub { return ( cpan_deps => [ { install => ['App::fperlcritic~>= 0.006'] } ] ) } );
}

=head2 $recipe->template_files()

The user unit, F<fperlcritic.service>.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return ( 'fperlcritic.service' => 'fperlcritic.service' );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest: F<fperlcritic.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{fperlcritic.tt};
}

1;

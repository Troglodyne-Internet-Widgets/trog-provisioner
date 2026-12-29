package Provisioner::Recipe::tunneledservice;

#ABSTRACT: Reach a unix socket of another guest through ssh, as a socket on this guest.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use File::Basename();

use Provisioner::Cookbook();
use Provisioner::IPPool();
use Provisioner::Recipe::tunneledservicehost();
use Provisioner::Utils();
use Trog::Patterns();

=head1 Provisioner::Recipe::tunneledservice

=head2 CONFIGURATION

In recipes.yaml:

    web.test.test:
        _global:
            user: someservice
        tunneledservice:
            tunnels:
                appdb:
                    # a guest of this installation that runs tunneledservicehost
                    host: db.test.test
                    # one of the services that it offers
                    service: mysql
                    # optional: the group that may open the socket here
                    group: someservice

=head2 DESCRIPTION

Each tunnel is a unix socket on this guest that leads to a socket of another
guest, through ssh.  A program here opens

    /run/tunneledservice/TUNNEL.DOMAIN/SOCKET

as it would open the socket on the other guest, where C<SOCKET> is the last
part of the path of the socket there.  For the example above and MariaDB, that
is F</run/tunneledservice/appdb.web.test.test/mysqld.sock>, so DBI connects
with C<DBI:MariaDB:mariadb_socket=...> and the database account of the
program.  Use it where a tunnel of L<Provisioner::Recipe::openvpnclient> is more
than the job needs.

The C<host> must run L<Provisioner::Recipe::tunneledservicehost> and offer the
C<service>.  It issues the key of the tunnel and its own host key when this
guest builds, see C<grants>, and takes the key back when C<bin/destroy> takes
this guest away.  So the other guest must be up when this one builds.

=head2 The unit

C<tunneledservice@TUNNEL.DOMAIN.service> runs C<ssh -N> as the account
C<tunneledservice>, with the group C<group>, which is the C<user> of the domain
when the tunnel names none.  The directory of the socket is 0750, the socket
is 0660, and both belong to that account and that group.  So members of the
group can open it, and other accounts cannot.  systemd makes the directory
when the unit starts and removes it when the unit stops.

ssh reads no configuration but its command line.  It logs in with the key of
the tunnel alone, and it trusts the host key that the other guest issued and
no other.  It connects to the address of the other guest that the address
pool holds, and asks C<ufw> to let it out to that address on port 22.  When
ssh exits, systemd starts it again 10 seconds later, with no limit on the
number of starts, because the other guest can be down for any length of time.

A tunnel that leaves the configuration leaves the guest on the next build: its
unit stops, and its files go.

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            tunnels => {
                type                 => 'object',
                default              => {},
                propertyNames        => { pattern => "$Provisioner::Recipe::tunneledservicehost::NAME" },
                additionalProperties => {
                    type                 => 'object',
                    required             => [qw{host service}],
                    additionalProperties => 0,
                    properties           => {
                        host => {
                            type        => 'string',
                            'x-uses'    => ['address'],
                            description => 'The guest of this installation that offers the socket.  It must run tunneledservicehost.',
                        },
                        service => {
                            type        => 'string',
                            pattern     => "$Provisioner::Recipe::tunneledservicehost::NAME",
                            description => 'The name of the service in the services of tunneledservicehost on host.',
                        },
                        group => {
                            type        => 'string',
                            pattern     => "$Trog::Patterns::ACCOUNT_NAME",
                            description => 'The group that may open the socket on this guest.  The default is the user of the domain.',
                        },
                    },
                },
                description => 'The tunnels, each by a name that goes into the name of its unit and of its socket.',
            },
        },
    );
}

=head2 $recipe->grants($domain, %opts)

The key of each tunnel and the host key of its C<host>, which the
C<tunneledservicehost> recipe of the C<host> issues.  See C<issue_grant()> of
L<Provisioner::Recipe::tunneledservicehost>.

Returns one hash reference for each tunnel, with C<recipe>, C<guest>,
C<client>, C<tunnel> and C<service>, as a list.

    my @grants = $recipe->grants( 'web.test.test', tunnels => { appdb => { host => 'db.test.test', service => 'mysql' } } );

=cut

sub grants {
    my ( $self, $domain, %opts ) = @_;
    my $tunnels = $opts{tunnels} // {};
    return map {
        +{
            recipe  => 'tunneledservicehost',
            guest   => $tunnels->{$_}{host},
            client  => $domain,
            tunnel  => $_,
            service => $tunnels->{$_}{service},
        }
    } sort keys %$tunnels;
}

=head2 $recipe->grant_terms($grant, %opts)

The address that the client of C<$grant> connects from, which the key of the
tunnel accepts and no other.

Returns C<address>, as a list of one key and value pair.  Dies as
C<reachable_address()> of L<Provisioner::IPPool> does when the client has no
address.

    my %terms = $recipe->grant_terms( { client => 'web.test.test', guest => 'db.test.test' } );

=cut

sub grant_terms {
    my ( undef, $grant ) = @_;
    return ( address => Provisioner::IPPool::reachable_address( $grant->{client} ) );
}

=head2 $recipe->required_recipes(%opts)

C<ufw>, with an C<egress> to port 22 of each C<host>, at its address in the
address pool, or by its name when the pool has none.

Returns a list of pairs, from C<ufw> to a CodeRef that returns its options, or
an empty list when there is no tunnel.

    my %required = $recipe->required_recipes( tunnels => { appdb => { host => 'db.test.test', service => 'mysql' } } );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    my @hosts = map { $_->{host} } values %{ $opts{tunnels} // {} };
    return () unless @hosts;

    my %egress = map {
        ( eval { Provisioner::IPPool::reachable_address($_) } // $_ ) => { 22 => 1 }
    } @hosts;
    return ( ufw => sub { return ( egress => \%egress ) } );
}

=head2 $recipe->enrich(%opts)

Adds C<tunnel_list>: one hash reference for each tunnel, in the order of the
names, with C<name>, C<instance>, C<address>, C<account>, C<remote>, C<socket>
and C<group>.  C<instance> is the name of the tunnel and the domain, which
names the unit.  C<account> is the account of this domain on the C<host>, and
C<remote> is the path of the socket there.

Dies when C<host> is this guest, or has no address in C<ipmap>, and as
C<socket_of()> of L<Provisioner::Recipe::tunneledservicehost> does.  Dies
also when the C<user> of the domain, the default group, is not an account
name.

Returns a list of pairs, C<%opts> with C<tunnel_list>.

    my %vars = $recipe->enrich( %opts, domain => 'web.test.test', ipmap => { 'db.test.test' => '192.0.2.8' } );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    my $domain = $opts{domain};
    my $host   = Provisioner::Cookbook->load('tunneledservicehost');

    my @list;
    foreach my $name ( sort keys %{ $opts{tunnels} // {} } ) {
        my $tunnel = $opts{tunnels}{$name};
        my $remote = $host->socket_of( @{$tunnel}{qw{host service}} );

        my ( $kind, $address ) = Provisioner::Utils::fleet_address( $tunnel->{host}, domain => $domain, ipmap => $opts{ipmap} );
        die "tunneledservice: the tunnel $name of $domain leads to $domain itself.  Open $remote directly.\n" if $kind eq 'self';
        die "tunneledservice: the tunnel $name of $domain leads to $tunnel->{host}, which has no address in the address pool.\n"
          unless $kind eq 'address';

        my $group = $tunnel->{group} // $opts{user};
        die "tunneledservice: the tunnel $name of $domain gives its socket to the group $group, which is not an account name.  Name a group in its group.\n"
          unless $group =~ $Trog::Patterns::ACCOUNT_NAME;

        push(
            @list,
            {
                name     => $name,
                instance => "$name.$domain",
                address  => $address,
                account  => Provisioner::Recipe::tunneledservicehost::account_of($domain),
                remote   => $remote,
                socket   => File::Basename::basename($remote),
                group    => $group,
            }
        );
    }
    $opts{tunnel_list} = \@list;
    return %opts;
}

=head2 $recipe->template_files()

The template unit, the list of the tunnels of the domain, and the script that
puts them in place.

Returns a map from each template to the file that it renders, as a list.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'tunneledservice.unit.tt'    => 'tunneledservice@.service',
        'tunneledservice.tunnels.tt' => 'tunneledservice.tunnels',
        'tunneledservice.apply.tt'   => 'tunneledservice-apply',
    );
}

sub tests {
    return qw{tunneledservice.tt};
}

1;

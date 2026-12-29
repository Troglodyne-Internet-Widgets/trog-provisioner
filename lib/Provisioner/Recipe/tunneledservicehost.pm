package Provisioner::Recipe::tunneledservicehost;

#ABSTRACT: Offer unix sockets of this guest to other guests, through ssh, one account for each client.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use Digest::SHA();

use Provisioner::Cookbook();
use Trog::Patterns();

=head1 Provisioner::Recipe::tunneledservicehost

=head2 CONFIGURATION

In recipes.yaml:

    db.test.test:
        tunneledservicehost:
            services:
                mysql:
                    socket: /run/mysqld/mysqld.sock
                    # optional: a group that the account of each client joins,
                    # for a socket that only its group can open
                    group: mysql

=head2 DESCRIPTION

This guest offers each socket of C<services> to the guests that run
L<Provisioner::Recipe::tunneledservice> and name it.  A client reaches the
socket through ssh, as a socket of its own.  Use it where a tunnel of
L<Provisioner::Recipe::openvpnclient> is more than the job needs.

=head2 The account of a client

Each client domain gets an account of its own here, made when the client
builds, through C<issue_grant>.  The name is C<tsvc-> and the first eleven hex
digits of the SHA-256 of the domain of the client, which fits the 32
characters of an account name for any domain, and the comment of the account
is the domain.  The account is in the group C<tunneledservice>, it has no
shell, and its home is under F</var/lib/tunneledservicehost>.

Each build of the client makes a new key, and the account keeps one line of
F<authorized_keys> for each tunnel of the client.  The line has
C<restrict,port-forwarding> and a C<from> of the address of the client, so the
key opens forwards, and only from that address.

F</etc/ssh/sshd_config.d/30-tunneledservicehost.conf> holds the rest, for the
whole group: no remote forwarding, no agent, no X11, no terminal, and a
forced C<nologin>.  What is left is a local forward.  The drop-in does not
turn off C<AllowTcpForwarding>, because OpenSSH checks the forward of a socket
against the same permissions as a TCP forward.  So C<AllowTcpForwarding no>
and C<PermitOpen none> refuse the socket too, and C<permitopen> takes only a
host and a port.  An account can therefore forward to every TCP port that
this guest reaches, and to every socket that its groups can open.  The
service behind the socket must still ask the client who it is.  MariaDB does,
with its own accounts.

C<bin/destroy> of the client takes its line back, through C<revoke_grant>, and
the account goes with its last line.

=head2 A rebuild of this guest

F</var/lib/tunneledservicehost> is salvaged, see C<remote_files>, and the
build makes each account again from it, with the uid that the new guest gives
it.  The host key of this guest survives a rebuild too, because
L<Provisioner::Recipe::sshd> places it from the secret store.  So the clients
keep working, and need no build of their own.

=cut

# The name of a service, or of a tunnel of a client: a label, short enough to
# join a domain in the name of a systemd unit.
our $NAME = qr/\A [[:lower:]] [[:lower:][:digit:]-]{0,30} \z/;

sub args {
    return (
        type       => 'object',
        properties => {
            services => {
                type                 => 'object',
                default              => {},
                propertyNames        => { pattern => "$NAME" },
                additionalProperties => {
                    type                 => 'object',
                    required             => ['socket'],
                    additionalProperties => 0,
                    properties           => {
                        socket => {
                            type        => 'string',
                            pattern     => "$Trog::Patterns::SSHD_PATH",
                            description => 'The absolute path of the unix socket that the clients reach.',
                        },
                        group => {
                            type        => 'string',
                            pattern     => "$Trog::Patterns::ACCOUNT_NAME",
                            description => 'A group that the account of each client of this service joins, for a socket that only that group can open.  Without it, the account joins no group but tunneledservice.',
                        },
                    },
                },
                description => 'The sockets that this guest offers, by a name that a client of tunneledservice gives as its service.',
            },
        },
    );
}

=head2 account_of(client)

A function, not a method.  The account of the domain C<$client> on a guest
that runs this recipe.  See L</The account of a client>.

=over 4

=item client - Str - the domain of the client

=back

Returns Str, the name of the account.

    my $account = Provisioner::Recipe::tunneledservicehost::account_of('web.test.test');

=cut

sub account_of ($client) {
    return 'tsvc-' . substr( Digest::SHA::sha256_hex($client), 0, 11 );
}

=head2 $recipe->socket_of($host, $service)

The path of the socket that the guest of C<$host> offers as C<$service>, as
the configuration of that guest says.

=over 4

=item host - Str - the domain of the guest that offers the socket

=item service - Str - the name of the service

=back

Returns Str, the path.  Dies when C<$host> is not a domain of this
installation, when it does not run this recipe, or when it offers no such
service.

    my $socket = $recipe->socket_of( 'db.test.test', 'mysql' );

=cut

sub socket_of {
    my ( $self, $host, $service ) = @_;
    die "tunneledservice: $host is not a guest of this installation, and a tunnel reaches only those.\n"
      unless Provisioner::Cookbook->configures($host);

    my $config = Provisioner::Cookbook->domain_config($host)->{tunneledservicehost};
    die "tunneledservice: $host runs no tunneledservicehost, so it offers no socket.  Give it that recipe, with $service in its services.\n"
      unless defined $config;

    my $offered = ( $config->{services} // {} )->{$service};
    die "tunneledservice: $host offers no service $service.  It offers: " . ( join( ', ', sort keys %{ $config->{services} // {} } ) || 'nothing' ) . ".\n"
      unless defined $offered;
    return $offered->{socket};
}

=head2 $recipe->issue_grant($grant, %terms)

What this guest issues to the client of C<$grant>, for its tunnel, as
C<issue_grant> in L<Provisioner::Recipe> says.  Both files land in
F</etc/tunneledservice/TUNNEL.CLIENT/> on the client:

=over 4

=item * F<key.b64>, a new private key of the tunnel, in base64.  The command
makes the account of the client if it has none, puts the public half in its
F<authorized_keys>, and prints the private half.  This guest keeps no copy.

=item * F<host.b64>, the public host key of this guest, in base64, which the
client pins.

=back

=over 4

=item grant - HashRef - the grant, with C<guest>, C<client>, C<tunnel> and C<service>

=item address - Str - the address that the client connects from

=back

Returns the map from each path on the client to a hash reference with
C<issue>, C<owner> and C<mode>, as a list of pairs.

    my %files = $recipe->issue_grant( { recipe => 'tunneledservicehost', guest => 'db.test.test', client => 'web.test.test', tunnel => 'appdb', service => 'mysql' }, address => '192.0.2.7' );

=cut

sub issue_grant {
    my ( $self, $grant, %terms ) = @_;
    my $dir = "/etc/tunneledservice/$grant->{tunnel}.$grant->{client}";
    return (
        "$dir/key.b64" => {
            issue => {
                guest   => $grant->{guest},
                command => "/usr/local/sbin/tunneledservicehost grant $grant->{guest} $grant->{service} $grant->{client} $grant->{tunnel} $terms{address}",
            },
            owner => 'root:root',
            mode  => '0600',
        },
        "$dir/host.b64" => {
            issue => { guest => $grant->{guest}, command => 'base64 -w0 /etc/ssh/ssh_host_ed25519_key.pub' },
            owner => 'root:root',
            mode  => '0644',
        },
    );
}

=head2 $recipe->revoke_grant($grant)

The removal of the key of the tunnel of C<$grant> from the account of its
client, and of the account with its last key.

=over 4

=item grant - HashRef - the grant, with C<client> and C<tunnel>

=back

Returns C<command>, C<doing>, C<done> and C<stays>, as a list of key and value
pairs.

    my %revocation = $recipe->revoke_grant( { client => 'web.test.test', tunnel => 'appdb' } );

=cut

sub revoke_grant {
    my ( $self,   $grant )  = @_;
    my ( $client, $tunnel ) = @{$grant}{qw{client tunnel}};
    my $account = account_of($client);
    return (
        command => "/usr/local/sbin/tunneledservicehost revoke $client $tunnel",
        doing   => "take back the key of the tunnel $tunnel of $client",
        done    => "Took back the key of the tunnel $tunnel of $client",
        stays   => "the key of the tunnel $tunnel of $client stays in the authorized_keys of $account.  Run tunneledservicehost revoke $client $tunnel there",
    );
}

=head2 $recipe->remote_files()

The homes of the accounts of the clients.  See L</A rebuild of this guest>.

Returns the map from the directory on the guest to the directory of the copy,
as a list of one pair.

    my %path_map = $recipe->remote_files();

=cut

sub remote_files {
    return ( '/var/lib/tunneledservicehost/' => 'tunneledservicehost-salvage/' );
}

=head2 $recipe->template_files()

The drop-in of sshd, the services of the domain, and the script that issues,
revokes and restores the accounts.

Returns a map from each template to the file that it renders, as a list.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'tunneledservicehost.sshd.tt'     => 'tunneledservicehost_sshd.conf',
        'tunneledservicehost.services.tt' => 'tunneledservicehost.services',
        'tunneledservicehost.script.tt'   => 'tunneledservicehost',
    );
}

sub tests {
    return qw{tunneledservicehost.tt};
}

1;

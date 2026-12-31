package Provisioner::Recipe::pyroscope;

#ABSTRACT: Keep the CPU profiles of the fleet in Pyroscope, and draw them in grafana.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

# A duration as Pyroscope reads one in its limits: a number and a unit.
my $DURATION = qr/\A [1-9] [[:digit:]]* (?:ms|[smhdwy]) \z/;

=head1 NAME

Provisioner::Recipe::pyroscope - the profiles of the fleet, kept and drawn.

=head1 CONFIGURATION

    logs.example.test:
        grafana:
            admin_password: secret:grafana/logs.example.test/password
        pyroscope:
            retention: 14d

=head1 DESCRIPTION

Runs Grafana Pyroscope, in its single-binary mode, and gives
L<Provisioner::Recipe::grafana> a datasource for it.  Pyroscope keeps
profiles, which are stack traces with a count of how often each one was seen.
L<Provisioner::Recipe::pyroscopeagent> is the other end.  It samples every
process of a guest with eBPF, perl among them, and pushes the profiles here.

A program sends nothing itself.  So an application, such as one that
L<Provisioner::Recipe::tpsgi> runs, needs no change and no module to be
profiled.  The agent names each profile after the systemd unit of the process,
so in grafana the profiles of an application are under C<service_name>, the
name of its unit.

=head2 It listens on the network, and that is the point

The senders are other guests, so the HTTP port binds every address, and the ufw
profile of this recipe opens C<port>.  C<rate_limits> holds each sender to a
rate.  Pyroscope serves its query API and its UI on the same port as the push
API, and this recipe adds no TLS and no authentication.  So put it only on a
guest that the internet cannot reach on C<port>, as with
L<Provisioner::Recipe::grafanaotel>.  Grafana reads it over loopback.

The other ports of Pyroscope, 9095 for gRPC and 7946 for the gossip of its
ring, bind every address too, as Pyroscope binds them by default.  No ufw
profile names them, so the firewall lets nothing in on them.  Whether the
single-binary mode still works with them on loopback is not tested.

=head2 Profiles do not survive a rebuild

The data is under F</var/lib/pyroscope>, and this recipe neither salvages nor
restores it.  A profile is worth something while the code that it describes is
the code that runs.  A rebuild of the guest starts with no profiles, and the
agents fill it again within a minute.  C<retention> is how long Pyroscope keeps
a profile on a guest that is not rebuilt.

=cut

=head1 METHODS

=head2 $recipe->required_recipes(%opts)

Returns C<grafana>, which draws the profiles, with no options of its own: the
pair C<grafana> and a code reference that returns nothing.

    my %required = $recipe->required_recipes();

=cut

sub required_recipes {
    return ( grafana => sub { () } );
}

=head2 $recipe->rate_limits(%opts)

The HTTP port, at 256 new connections a second from one sender, the limit that
L<Provisioner::Recipe::grafanaotel> gives its own input.  An agent pushes once
for each C<collect_interval>, so a sender that comes near the limit is not an
agent.

Returns the pair of the port, 4040 when C<%opts> does not name one, and 256.

    my %limits = $recipe->rate_limits( port => 4040 );

=cut

sub rate_limits {
    my ( $self, %opts ) = @_;

    # Defaulted here as well as in args, because this runs before validation.
    return ( ( $opts{port} // 4040 ) => 256 );
}

=head2 $recipe->listens(%opts)

The gRPC port and the gossip port of the ring, on every address.
C<rate_limits> claims the HTTP port.  See L</It listens on the network, and
that is the point>.

Returns a list of Str, the claims.

    my @claims = $recipe->listens();

=cut

sub listens {
    return ( 9095, 7946, '7946/udp' );
}

=head2 $recipe->is_multi_tenant()

False.  The machine has one Pyroscope, with one configuration file.

Returns 0.

    my $shared = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

=head2 $recipe->args()

=over 4

=item * C<port>: the HTTP port of Pyroscope, on every address.  The agents push
to it, and grafana reads from it.

=item * C<retention>: how long Pyroscope keeps a profile.

=item * C<datasource_name>: the name of the datasource in grafana.

=back

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %args = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            port => {
                type        => 'integer',
                default     => 4040,
                minimum     => 1024,
                maximum     => 65535,
                description => 'HTTP port of Pyroscope, on every address: the push API of the agents, the query API of grafana, and the UI.  Must match the pyroscopeagent port of each sender.',
            },
            retention => {
                type        => 'string',
                default     => '31d',
                pattern     => "$DURATION",
                description => 'How long Pyroscope keeps a profile, as a number and a unit of ms, s, m, h, d, w or y.  The default of Pyroscope is 31d.',
            },
            datasource_name => {
                type        => 'string',
                default     => 'Pyroscope',
                minLength   => 1,
                description => 'What the provisioned datasource is called in grafana.',
            },
        },
    );
}

=head2 $recipe->template_files()

The configuration of Pyroscope, the grafana datasource, and the ufw profile.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'pyroscope.config.tt'     => 'pyroscope_config.yml',
        'pyroscope.datasource.tt' => 'pyroscope_datasource.yaml',

        # Rendered here, not by ufw, because ufw does not know the port.
        'pyroscope.ufw.conf.tt' => 'pyroscope_ufw.conf',
    );
}

=head2 $recipe->tests()

Returns a list of the test templates that run on the guest: F<pyroscope.tt>.

    my @tests = $recipe->tests();

=cut

sub tests { return ('pyroscope.tt') }

1;

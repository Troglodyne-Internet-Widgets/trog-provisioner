package Provisioner::Recipe::fail2ban;

#ABSTRACT: Set up fail2ban jails for the services on the guest.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use List::Util();
use Net::CIDR();
use Provisioner::Cookbook();
use Provisioner::IPPool();

=head1 Provisioner::Recipe::fail2ban

=head2 CONFIGURATION

In recipes.yaml:

    somedomain:
        fail2ban:

That is usually all.  The recipes of the domain say which jails they need.

=head2 DESCRIPTION

Sets up fail2ban with a jail for each service on the guest that takes logins or
requests from the internet, and bans through ufw.

Each recipe with such a service declares its jails in C<jails>, and so depends
on this recipe, as a recipe that listens depends on C<ufw>.  See C<jails> in
L<Provisioner::Recipe>.  This recipe writes the jails of the domain into one file
in F</etc/fail2ban/jail.d/>.  A jail can also be named here, under C<jails>, with
the same options.

Every jail bans through ufw, not the C<nftables> that Ubuntu sets as the default.
So a ban and the rate limits of C<ufw> are in one firewall.  fail2ban on Ubuntu
enables its C<sshd> jail by default, and that jail bans through ufw too.

=head2 Addresses that are never banned

No jail bans an address of ours.  The global fragment writes C<ignoreip> into
the C<DEFAULT> section of F</etc/fail2ban/jail.d/trog-provisioner.conf>, so
every jail inherits it, the C<sshd> jail among them.  A jail that names its own
C<ignoreip>, as the jails that ban through a relay do, keeps its own.  The
list is loopback, then the networks that C<enrich> finds in the configuration:

=over 4

=item * each address from which this machine reaches the guest, from
C<transfer_ips>, or C<transfer_ip> when that list is empty.  The provisioner
connects from there over ssh, many times in one build, and its own sessions
write lines that look like a scan;

=item * the address of the NAT bridge of the hypervisor, C<tld_ip>;

=item * every network of C<ip_pool>: the network of the guests of the
hypervisor, the pools of its other bridges, and each bin, such as the static
addresses of the clients of a VPN;

=item * the VPN subnet of each openvpn server that a bin of C<ip_pool> routes
through with C<via>, and of this domain when it runs openvpn itself.  A client
without an address of its own gets one from that subnet;

=item * and each network in C<ignoreip>, for an address that the configuration
cannot know.

=back

=head2 Repeat offenders

A ban that ends lets the address try again, and a scanner does.  So each jail
bans an address that it banned before for longer: C<bantime.increment> doubles
the ban each time, times C<escalation.factor>, up to C<escalation.maxtime>.
The first ban of every jail keeps the C<bantime> and C<maxretry> of that jail.
fail2ban finds the earlier bans in its database, and forgets a ban after
C<dbpurgeage>.  The package keeps one day, which would forget an address before
its second ban.  So F</etc/fail2ban/fail2ban.d/trog-provisioner.conf> sets it
to C<escalation.forget_after>.  A ban through a relay takes the same time,
because the action passes the time of the ban along.

=head2 The sshd jail

The C<sshd> jail runs in the C<aggressive> mode of the filter that fail2ban
ships.  That mode also counts a connection that ends before it logs in, such
as one that sends garbage in place of the protocol, and the other probes of
the C<ddos> and C<extra> modes.

A drop-in of the unit makes a start wait until the server answers on its
socket.  The unit of the package starts the server as a simple service, so
without it C<systemctl restart> returns while the server still reads its
jails.  The global fragment and the fragment of each domain each queue a
restart, and the postrun runs them one after the other.  The C<ExecStop> of a
restart is C<fail2ban-client stop>, which fails, and fails the unit, when the
server has no socket yet.

=head1 METHODS

=head2 args()

The schema of the options: C<jails>, a map from the name of each jail to its
settings, each a string or an integer.  It is empty by default, and the jails
of the other recipes of the domain fill it in.  C<ignoreip> and C<escalation>
are described under L</Addresses that are never banned> and L</Repeat
offenders>.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

# The defaults of escalation, which machine_wide reads too.
our %ESCALATION = (
    factor       => 1,
    maxtime      => 604_800,      # a week
    forget_after => 2_592_000,    # 30 days
);

sub args {
    return (
        type       => 'object',
        properties => {

            # Filled in from the jails of every recipe on the guest.  A jail
            # name is a section of an INI file, so it takes no brackets.
            jails => {
                type              => 'object',
                default           => {},
                patternProperties => {
                    '^[\w.-]+$' => {
                        type                 => 'object',
                        additionalProperties => { type => [qw{string integer}] },
                    },
                },
                additionalProperties => 0,
            },

            ignoreip => {
                type        => 'array',
                items       => { type => 'string' },
                default     => [],
                description => 'More addresses or CIDR blocks that no jail bans, beside those that the configuration names.  See "Addresses that are never banned".',
            },

            escalation => {
                type                 => 'object',
                default              => {},
                additionalProperties => 0,
                description          => 'How the ban of an address that a jail banned before grows.  See "Repeat offenders".',
                properties           => {
                    factor => {
                        type        => 'number',
                        minimum     => 0.01,
                        default     => $ESCALATION{factor},
                        description => 'bantime.factor: each ban is the bantime of the jail, doubled for each earlier ban, times this.',
                    },
                    maxtime => {
                        type        => 'integer',
                        minimum     => 1,
                        default     => $ESCALATION{maxtime},
                        description => 'bantime.maxtime, in seconds: the longest ban.  One week by default.',
                    },
                    forget_after => {
                        type        => 'integer',
                        minimum     => 86_400,
                        default     => $ESCALATION{forget_after},
                        description => 'dbpurgeage, in seconds: how long fail2ban remembers a ban, and so how long an address counts as a repeat offender.  30 days by default.',
                    },
                },
            },
        },
    );
}

=head2 $recipe->enrich(%opts)

Adds C<ignore_networks>, every address and network that no jail bans, as
L</Addresses that are never banned> lists them, with no repeats.

=over 4

=item opts - HASH - the validated options of the recipe, with the global
settings C<transfer_ips>, C<transfer_ip>, C<tld_ip> and C<ip_pool>

=back

Returns the options with C<ignore_networks> added, as a list of key and value
pairs.  Dies as C<bins()> of L<Provisioner::IPPool> does on an C<ip_pool> that
is not valid.

    my %vars = $recipe->enrich( domain => 'test.test', transfer_ip => '192.0.2.1' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    my @ours = @{ $opts{transfer_ips} // [] };
    push( @ours, $opts{transfer_ip} ) if !@ours && $opts{transfer_ip};
    push( @ours, $opts{tld_ip} )      if $opts{tld_ip};

    my $pool = $opts{ip_pool} // {};
    my %bins = Provisioner::IPPool::bins($pool);
    my @pool = map { Provisioner::IPPool::blocks($_) } ( @bins{ sort keys %bins }, map { $pool->{nics}{$_} } sort keys %{ $pool->{nics} // {} } );

    my @via     = sort { $a cmp $b } grep { defined } map { $_->{via} } values %bins;
    my @servers = List::Util::uniq( @via, $opts{domain} // () );

    # The VPN subnet of each openvpn server, from the configuration of its guest.
    my @vpn;
    foreach my $server (@servers) {
        my $config = Provisioner::Cookbook->domain_config($server);
        next unless exists $config->{openvpn};
        my %vpn = ( Provisioner::Cookbook->defaults('openvpn'), %{ $config->{openvpn} // {} } );
        push( @vpn, Net::CIDR::addrandmask2cidr( @vpn{qw(subnet netmask)} ) );
    }

    $opts{ignore_networks} = [ List::Util::uniq( '127.0.0.1/8', '::1', grep { $_ } @ours, @pool, @vpn, @{ $opts{ignoreip} } ) ];
    return %opts;
}

=head2 $recipe->machine_wide(%opts)

C<ignoreip> and C<escalation>, which the global fragment writes into the one
configuration of fail2ban on the machine.  See C<machine_wide> in
L<Provisioner::Recipe>.

Returns each setting as a string, as a list of pairs.

    my %settings = $recipe->machine_wide( ignoreip => ['198.51.100.0/24'] );

=cut

sub machine_wide {
    my ( $self, %opts ) = @_;
    my %escalation = ( %ESCALATION, %{ $opts{escalation} // {} } );
    return (
        ignoreip   => join( q{,}, sort @{ $opts{ignoreip} // [] } ),
        escalation => join( q{,}, map { "$_=$escalation{$_}" } sort keys %escalation ),
    );
}

=head2 template_files()

The file of jails, which takes no list of recipes, F<jail.cfg> from
F<fail2ban.jail.tt>.  Then what the global fragment installs: the drop-in of
the unit, F<fail2ban-ready.dropin.conf> from F<fail2ban.ready.dropin.tt>, the
defaults of every jail, F<fail2ban-defaults.conf> from
F<fail2ban.defaults.tt>, and the settings of the server,
F<fail2ban-server.conf> from F<fail2ban.server.tt>.

Returns a list of pairs, from the template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ($self) = @_;

    return (
        'fail2ban.jail.tt'         => 'jail.cfg',
        'fail2ban.ready.dropin.tt' => 'fail2ban-ready.dropin.conf',
        'fail2ban.defaults.tt'     => 'fail2ban-defaults.conf',
        'fail2ban.server.tt'       => 'fail2ban-server.conf',
    );
}

=head2 tests()

Returns a list of the test templates that run on the guest: F<fail2ban.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{fail2ban.tt};
}

1;

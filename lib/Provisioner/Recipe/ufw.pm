package Provisioner::Recipe::ufw;

#ABSTRACT: Set up firewall rules for the enabled recipes.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

use File::Path qw{rmtree};
use List::Util();

=head1 Provisioner::Recipe::ufw

=head2 CONFIGURATION

    somedomain:
        ufw:
            port_forwards:
                - from: 25
                  to: 2500

=head2 DESCRIPTION

Allows every application profile that ufw knows.  That includes the profiles
that this recipe renders for the enabled recipes, and the profiles of other
installed packages.  A profile is allowed in from anywhere, unless a recipe
names the networks that may reach it in a file of the same name in
F</etc/ufw/ingress.d>.  An empty file there allows the profile out only.  The
recipe that installs a profile writes its file, as L<Provisioner::Recipe::nginx>
does for the ports that believe a PROXY header, and as each recipe that only
connects out on a port does.  This recipe writes one for C<APT> and for
C<timesyncd>.  See F<scripts/setup-ufw-rules>.

Limits the rate of new connections to ssh and to each port that a recipe
listens on.  The networks in C<admin_networks> are exempt from these limits.

Allows the guest to connect out to C<transfer_ip> on C<transfer_port>, where
it fetches its files from this machine.  The default denies outgoing traffic,
and the OpenSSH profile allows only port 22, so a hypervisor that names another
port, such as one forwarded to this machine, needs the rule.

Allows the guest to connect out to each host in C<egress> on the ports named
for it, with a rule that names the host, so the port opens to that host only.  A recipe that connects to one
server asks for it in its C<required_recipes>, as
L<Provisioner::Recipe::mounts> does for an NFS server:

    ufw => sub { return ( egress => { 'nfs.test.test' => { 2049 => 1 } } ) }

An application profile cannot do this, because a profile names ports and no
address, and setup-ufw-rules allows each profile in as well as out.  A host
can be a name.  F<scripts/setup-ufw-egress> looks it up on the guest when the
target of this recipe runs, and allows the addresses that it has then.

The target of this recipe resets the firewall of the whole guest, and each
domain on a guest has the target.  So C<bin/new_config> also hands the
C<egress> and the C<rate_limits> of a host to each of its tenants, as it does
the C<listeners>, and the build of a tenant writes the rules of its host again.

Refuses a connection to each address in C<metadata_addresses> from every
account but root.  The metadata service of a cloud serves the user-data of the
guest, which holds its private host keys, to any process that asks.  cloud-init
runs as root, so it still reads the service.  A guest on libvirt has no
metadata service, and the rule costs it nothing.  See
F<scripts/setup-ufw-metadata>.

Forwards the ports in C<port_forwards>, if you give any.

Refuses a configuration in which two recipes bind one address on one port,
before any target runs.  It also refuses a second recipe on a port that one
recipe binds on every address.  Each recipe claims its ports in C<listeners>,
from its C<rate_limits> and its C<listens>.  See
C<listens()> of L<Provisioner::Recipe>.  C<bin/new_config> adds the claims of the
other domains on the same guest, so the check covers the guest and not only
the domain.  The error names the port, the addresses and the recipes that
claim them.  One recipe on 127.0.0.1 and another on an external address of
the guest can share a port, as the kernel lets them.

=head2 Rules that ufw cannot write

A ufw rule cannot match an ipset, so a recipe that needs one adds its rules
with C<iptables> itself.  This recipe installs F</etc/ufw/after.init>, which
ufw-init runs with C<start> after it loads the rules, and with C<stop> or
C<flush-all> when it unloads them.  It runs each script in
F</etc/ufw/after.init.d> with the same argument, through C<run-parts>.  So a
recipe installs one executable there, with a name that has no dot, and does
not touch F<after.init>.  C<ufw reset> restores the C<.rules> files and leaves
both alone, so the rules come back after the reset in the C<ufw> target.

ufw-init runs C<start> twice on a reload, so a script adds each rule once.  A
script that fails is reported and does not fail the firewall, because the
rules of ufw are loaded by then.  L<Provisioner::Recipe::sshfastlane> and
each relay of L<Provisioner::RelayRecipe> install one.

=cut

=head2 $recipe->enrich(%opts)

Adds to C<admin_networks> every address of ours that reaches the guest, and
returns C<%opts>.  It takes the addresses from C<transfer_ips>.  If that list
is empty, it takes C<transfer_ip>.  Each address is added once, before the
networks that the operator named.

The provisioner fetches the payload over ssh many times, and then administers
the guest over ssh.  These connections do not always come from the same
address of ours.  If only one address is exempt, the rate limits count the
other.

Returns C<%opts> with the new C<admin_networks>.

    my %enriched = $recipe->enrich( transfer_ip => '192.0.2.1', admin_networks => ['198.51.100.0/24'] );

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    my @nets = @{ $opts{admin_networks} // [] };
    my @ours = @{ $opts{transfer_ips}   // [] };
    push( @ours, $opts{transfer_ip} ) if !@ours && $opts{transfer_ip};

    my %named = map { $_ => 1 } @nets;
    unshift( @nets, grep { $_ && !$named{$_}++ } @ours );
    $opts{admin_networks} = \@nets;

    return %opts;
}

=head2 $recipe->resolve_conflict($path, $mine, $theirs)

If two recipes name different limits for one port in C<rate_limits>, returns
the higher limit.  Any other disagreement goes to
C<resolve_conflict()> of L<Provisioner::Recipe>, which dies.

=over 4

=item path - ArrayRef[Str] - the keys from the top of the configuration to the value

=item mine - Int - the value of this recipe

=item theirs - Int - the value of the other recipe

=back

Returns the higher limit, or what the parent returns.  Dies, in the parent,
on any disagreement that is not a rate limit.

    my $limit = $recipe->resolve_conflict( [ 'rate_limits', '22' ], 64, 128 );

A limit says where the traffic to a port stops being plausible.  The recipe
that expects the most legitimate traffic knows that best.  If the lower limit
wins, a quiet recipe throttles the users of a busy one.

=cut

sub resolve_conflict {
    my ( $self, $path, $mine, $theirs ) = @_;

    return $mine > $theirs ? $mine : $theirs
      if @$path == 2 && $path->[0] eq 'rate_limits';

    return $self->SUPER::resolve_conflict( $path, $mine, $theirs );
}

# A port, and /udp for one that is not tcp.
my $PORT_KEY = qr/\A [[:digit:]]+ (?: \/udp )? \z/;

# A host, with no = for setup-ufw-egress to split on, and no quote to end its argument.
my $EGRESS_HOST = qr/\A [^\s='"]+ \z/;

sub args {
    return (
        type       => 'object',
        properties => {

            # The number of new connections a second that one source can open
            # to a port before the firewall drops more.  These are the only
            # limits.  setup-ufw-ratelimits writes them, and says why ufw's own
            # `limit` is not used.
            #
            # Only ssh is here, because every guest has ssh.  The other ports
            # come from the recipes that listen on them, through
            # Provisioner::Recipe/rate_limits.  If an operator sets a higher
            # limit for a port here, the higher limit applies.
            #
            # The default is on the port, not on the map.  A default on the map
            # applies only when rate_limits is absent.  required_recipes gives
            # rate_limits over whole, so any recipe that listens supplies the
            # map.  A default on the port applies when that key is missing.
            rate_limits => {
                type       => 'object',
                default    => {},
                properties => {
                    22 => { type => 'integer', default => 64 },
                },
            },

            # Which recipe binds each address of each port, from
            # Provisioner::Recipe/listens.  Two recipes on one address is a
            # service that cannot start, and so is a second recipe on a port
            # that one binds on every address.  Every address is ::, and the
            # anyOf lets it stand only alone.  `dependencies` would say it more
            # plainly, but this validator is OpenAPI v3 and ignores it.
            listeners => {
                type                 => 'object',
                default              => {},
                description          => 'The recipe that binds each address of each port, where :: is every address.  Two recipes on one address are refused, and so is a second recipe on a port that one binds on every address.',
                propertyNames        => { pattern => "$PORT_KEY" },
                additionalProperties => {
                    type                 => 'object',
                    propertyNames        => { anyOf => [ { type => 'string', format => 'ipv4' }, { type => 'string', format => 'ipv6' } ] },
                    anyOf                => [ { maxProperties => 1 }, { not => { anyOf => [ { required => [q{::}] }, { required => ['0.0.0.0'] } ] } } ],
                    additionalProperties => { type => 'object', maxProperties => 1 },
                },
            },

            # The hosts that a recipe connects out to, each with the ports that
            # it connects to there, from the required_recipes of that recipe.
            # A map and not a list, so that two recipes that name one host and
            # port merge into one rule.  setup-ufw-egress writes them.
            egress => {
                type                 => 'object',
                default              => {},
                description          => 'The hosts that the guest may connect out to, by name or address, each with the ports that it may connect to there, such as 2049 or 1194/udp.  Each rule names its host, so it opens the port to that host only.',
                propertyNames        => { pattern => "$EGRESS_HOST" },
                additionalProperties => {
                    type                 => 'object',
                    propertyNames        => { pattern => "$PORT_KEY" },
                    additionalProperties => { type    => 'boolean' },
                },
            },

            # setup-ufw-metadata refuses each of these to every account but
            # root, and says why.  The default is on the list, because only an
            # operator supplies it, and an operator who names a list means the
            # whole list.
            metadata_addresses => {
                type        => 'array',
                description => 'The addresses of the metadata service of a cloud.  Only root may connect to them.',
                items       => { anyOf => [ { type => 'string', format => 'ipv4' }, { type => 'string', format => 'ipv6' } ] },
                default     => [ '169.254.169.254', 'fd00:a9fe:a9fe::1' ],
            },

            # Networks that are exempt from rate_limits.  enrich adds every
            # address of ours that reaches the guest.
            admin_networks => {
                type    => 'array',
                items   => { type => 'string' },
                default => [],
            },
            port_forwards => {
                type  => 'array',
                items => {
                    type       => 'object',
                    required   => [qw{from to}],
                    properties => {
                        from => { type => 'integer' },
                        to   => { type => 'integer' },
                    },
                },
            },
        },
    );
}

# Profiles only for services with fixed ports.  A recipe gives ufw its
# rate_limits and nothing else, so a profile here cannot know a configurable
# port.  A recipe with a configurable port renders its own profile.
my %template2rule = (
    'ufw.pdns.tt'            => 'ufw/pdns',
    'ufw.mail.tt'            => 'ufw/mail',
    'ufw.plexmediaserver.tt' => 'ufw/plexmediaserver',
    'ufw.garage.tt'          => 'ufw/garage',
);

=head2 $recipe->template_files(@recipes)

Removes the C<ufw> directory in C<output_dir> and makes a new, empty one.
Returns the application profiles to render, as a map from template to output
path.  The C<ufw.http.tt> profile is always in the map.  So is
F<ufw.admin_networks>, one network of C<admin_networks> on each line, which
F<scripts/root_access> reads as the hosts that may log in as root.  Each recipe in
C<@recipes> that has a profile for fixed ports adds its own.

=over 4

=item @recipes - Str - the names of the loaded recipes

=back

Without C<ntp> in C<@recipes>, the map also has C<ufw.timesyncd.tt>, which
opens 123/udp outbound for the C<systemd-timesyncd> of the image.  The default
denies outgoing traffic, so without it a guest cannot set its clock, and
nothing outside the kernel log says so.  C<ntp> ships its own profile for
chrony.

Returns the map from each template to its output path, as a list of pairs.

    my %files = $recipe->template_files(qw{nginx mail});

=cut

sub template_files {
    my ( $self, @recipes ) = @_;

    my $dir = "$self->{output_dir}/ufw";

    rmtree $dir;
    mkdir $dir;

    my %ret = ( 'ufw.http.tt' => 'ufw/http', 'ufw.after.init.tt' => 'ufw.after.init', 'ufw.admin_networks.tt' => 'ufw.admin_networks' );
    $ret{'ufw.timesyncd.tt'} = 'ufw/timesyncd' unless List::Util::any { $_ eq 'ntp' } @recipes;

    return %ret unless @recipes;

    foreach my $r (@recipes) {
        my $key = "ufw.$r.tt";
        $ret{$key} = $template2rule{$key} if exists $template2rule{$key};
    }

    return %ret;
}

sub tests {
    return qw{ufw.tt};
}

1;

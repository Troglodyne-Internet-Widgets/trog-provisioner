package Trog::HV::Cloud;

#ABSTRACT: what every backend that asks a service for its guests has in common.

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
use parent 'Trog::HV';

use Provisioner::Cookbook();
use Trog::Config();

=head1 NAME

Trog::HV::Cloud - what every backend that asks a service for its guests has in
common

=head1 SYNOPSIS

    package Trog::HV::Example;
    use parent 'Trog::HV::Cloud';

    # Then the backend's own: build, config_keys, describe, capacity, api,
    # server, guest_names, guest_ssh_ip, create_guest, rebuild_guest,
    # annihilate_domain, the snapshots, preflight_checks, preflight_notes and
    # check_reachable.

=head1 DESCRIPTION

A backend under this class builds its guests by asking an API, as
L<Trog::HV::OpenStack> asks Nova.  It is not a backend itself, and
L<Trog::HV/backend_for(%opts)> never chooses it.

L<Trog::HV> is the contract that every backend answers, and
L<Trog::HV::OpenStack> is a backend built on this one.

What a backend like that answers the same way whichever service it asks is
here: that there is no machine to reach, no host to prepare, no seed drive, no
address pool and no libvirt noun.  So is the way a guest gets provisioned: the
service creates it or rebuilds it with the seed as its cloud-init payload, and
then says where it is.

A subclass provides the calls to its service.  L</provision_guest($config,
$seed, %opts)> uses three of them:

=over 4

=item * C<create_guest(name =E<gt> $domain, image =E<gt> $image, size =E<gt>
$size, user_data =E<gt> $payload)>, which makes a new guest and returns once it
runs.  C<size> is what the guest named in this backend's C<size_key>.

=item * C<rebuild_guest($domain, image =E<gt> $image, user_data =E<gt> $payload)>,
which puts a new root disk under a guest that exists, keeps its addresses, and
returns once it runs again.

=item * C<guest_ssh_ip($config)>, the address at which we reach the guest.

=back

It also provides C<api>, the client of its service, kept for later calls, and
C<server($name)>, the guest called C<$name> as the service describes it, or
nothing.  This class declares those four calls, so a backend that leaves one
out gets an error that names it.

=for Pod::Coverage api server

=head2 create_guest(%args)

=over 4

=item args - HashRef - C<name>, C<image>, C<size> and C<user_data>, as above

=back

What a subclass provides.  Here it returns nothing, because it dies that the
backend does not implement it.

Returns nothing.

    $hv->create_guest( name => 'vm.example.test', image => $image, user_data => $payload );

=head2 rebuild_guest(@args)

=over 4

=item args - ARRAY - the name of the guest, then C<image>, C<size> and
C<user_data> as pairs, as above

=back

What a subclass provides.  Here it returns nothing, because it dies that the
backend does not implement it.

Returns nothing.

    $hv->rebuild_guest( 'vm.example.test', image => $image, user_data => $payload );

=head1 IDENTITY

=head2 is_local

Returns 1: true, but not because the service is this machine.

There is no hypervisor filesystem to reach.  So the directory for each domain is
on the machine that runs this tool, and every file operation that
L<Trog::Machine> offers runs locally.

    my $local = $hv->is_local;

=head2 builds_by_api

Returns 1, true.  The service creates the guest, so a backend here uses none of the
libvirt XML that this toolkit can generate.

    my $by_api = $hv->builds_by_api;

=head2 manages_addresses

Returns 1, true.  The service allocates the addresses, and the address pool has
no part in it.

    my $managed = $hv->manages_addresses;

=cut

sub is_local          { return 1 }
sub builds_by_api     { return 1 }
sub manages_addresses { return 1 }

=head2 cpu_overcommit

Returns 1, always.

On a libvirt host, the CPU count is physical, and we decide how many vCPUs per
core are acceptable.  What a service reports is already the number of vCPUs
that we may run.  So there is nothing to overcommit, and a larger ratio gives
headroom that the service refuses.

    my $ratio = $hv->cpu_overcommit;

=cut

sub cpu_overcommit { return 1 }

=head2 inspection_address($domain)

=over 4

=item domain - Str - the name of the guest

=back

Returns Str, the guest's own address, from the backend's C<guest_ssh_ip>: the
service gives the guest its address and there is no other way in.  Dies as the
backend's C<guest_ssh_ip> does.

    my $ip = $hv->inspection_address('vm.example.test');

=cut

sub inspection_address ( $self, $domain ) { return $self->guest_ssh_ip($domain) }

=head1 NOTHING TO DO

Each of these does nothing, for its own reason.

=head2 prepare_host

Does nothing.  There is no machine to prepare, because the service builds the
guest and its disk comes from an image.

Returns 1.

    $hv->prepare_host;

=head2 release_seed($domain)

=over 4

=item domain - Str - the name of the guest, which is ignored

=back

Does nothing.  There is no seed to release, because the payload is a field on
the guest, not a drive.

Returns 1.

    $hv->release_seed('vm.example.test');

=head2 guest_volumes($domain)

=over 4

=item domain - Str - the name of the guest, which is ignored

=back

There are no volumes left after a guest is gone, because the backend's
C<annihilate_domain> deletes what this tool made.

Returns an empty list.

    my @volumes = $hv->guest_volumes('vm.example.test');

=head2 prune_base_images

There is no base image in a pool to remove, because the service keeps its
images.

Returns an empty list.

    my @pruned = $hv->prune_base_images;

=cut

sub prepare_host      { return 1 }
sub release_seed      { return 1 }
sub guest_volumes     { return () }
sub prune_base_images { return () }

=head2 clear_guest($domain)

=over 4

=item domain - Str - the name of the guest, which is ignored

=back

Does nothing.

Returns 1.

The libvirt backend deletes the domain and its disks before it builds them
again.  A service rebuilds the guest that exists, so its addresses and attached
volumes stay.  If this cleared the guest first, those would be lost.

    $hv->clear_guest('vm.example.test');

=cut

sub clear_guest { return 1 }

=head1 SNAPSHOTS

=head2 rollback_possible($domain, %opts)

=over 4

=item domain - Str - the name of the guest

=item opts - HashRef - C<capacity>, which is ignored

=back

Returns 1 if a snapshot taken now survives the rebuild, and 0 if it does not.
A snapshot here is an image the service keeps apart from the guest, and a
rebuild leaves the image alone.  So this only asks whether there is a guest to
snapshot.  A guest that C<is_reservation> holds nothing to snapshot.

C<capacity> is accepted and ignored.  The libvirt backend uses it, because there
the snapshot lives in the disk.

    my $ok = $hv->rollback_possible('vm.example.test');

=cut

sub rollback_possible {
    my ( $self, $domain, undef ) = @_;

    return eval { $self->domain_exists($domain) && !$self->is_reservation($domain) } ? 1 : 0;
}

=head2 snapshot_current_name($domain)

=over 4

=item domain - Str - the name of the guest

=back

Returns Str, the name of the newest snapshot of this guest.

libvirt records which snapshot a domain is on.  A service has no such record,
so this is the first of the backend's C<snapshot_names>, which come newest
first, or undef when there is none.  Dies as the backend's C<snapshot_names>
does.

    my $name = $hv->snapshot_current_name('vm.example.test');

=cut

sub snapshot_current_name {
    my ( $self, $domain ) = @_;

    my ($newest) = $self->snapshot_names($domain);
    return $newest;
}

=head1 PROVISIONING

=head2 provision_guest($config, $seed, %opts)

=over 4

=item config - Config::Simple - the F<provision.conf> of the guest

=item seed - HashRef - the NoCloud files of the seed, by name

=item opts - HashRef - C<reuse>, true to provision onto a guest that exists
without a rebuild

=back

Gets the guest from the service.  If the guest exists,
this rebuilds it.  If not, this creates it.  A guest that C<reserve_guest> made
exists, so it is rebuilt from the image like any other.

C<$seed> holds the C<user-data> that C<bin/provision> already wrote, and the
C<image> in C<$config> is what C<image_for_distro> answered when
F<bin/new_config> wrote it.  There is no XML to render and no lease to wait
for.  The service takes the seed
directly, and the address comes back with the guest.  If C<reuse> is true and
the guest exists, this provisions onto it without a rebuild.

Returns Str, the address of the guest.

Dies as the backend's C<create_guest>, C<rebuild_guest> and C<guest_ssh_ip>
do.

    my $ip = $hv->provision_guest( $config, \%seed, reuse => 0 );

=cut

sub provision_guest {
    my ( $self, $config, $seed, %opts ) = @_;

    my $domain = $config->param('domain');
    my $image  = $config->param('image');

    # What the guest is here, by this backend's name for a size: the value of
    # its size_key, which bin/new_config wrote into provision.conf.
    my %size     = $self->size_key ? ( size => scalar $config->param( $self->size_key ) ) : ();
    my $existing = $self->domain_exists($domain);

    if ( $existing && $opts{reuse} ) {
        print "$domain is already on " . $self->describe . "; provisioning onto it\n";
    }
    elsif ($existing) {
        print 'Asking ' . $self->describe . " to rebuild $domain...\n";
        $self->rebuild_guest( $domain, image => $image, %size, user_data => $seed->{'user-data'} );
    }
    else {
        print 'Asking ' . $self->describe . " for $domain...\n";
        $self->create_guest( name => $domain, image => $image, %size, user_data => $seed->{'user-data'} );
    }

    my $ip = $self->guest_ssh_ip($config);
    print "$domain is at $ip\n";

    return $ip;
}

=head2 $hv->would_provision($config, %opts)

=over 4

=item config - Config::Simple - the F<provision.conf> of the guest

=item opts - HashRef - C<reuse>, as C<provision_guest> takes it

=back

Prints what C<provision_guest> does, without doing it.

Returns Str, the address of a guest that exists, or C<(not built)>.  Dies as
the backend's C<guest_ssh_ip> does.

    my $ip = $hv->would_provision( $config, reuse => 1 );

=cut

sub would_provision {
    my ( $self, $config, %opts ) = @_;

    my $domain   = $config->param('domain');
    my $existing = $self->domain_exists($domain);
    my $doing    = !$existing ? 'build' : $opts{reuse} ? 'reprovision' : 'rebuild';

    print "Would $doing $domain on " . $self->describe . "\n";

    return $existing ? $self->guest_ssh_ip($config) : '(not built)';
}

=head1 PREFLIGHT

=head2 $hv->check_transfer_ip()

Makes sure that a C<transfer_ip> is named, in the block of this hypervisor in
F<hypervisors.conf> or in the C<_global> of F<recipes.yaml>.
A service assigns the guest address only when it creates the guest, after the
seed is written.  So the address cannot be found the way libvirt finds it.  See
L<Trog::HV/PREFLIGHT>.

Returns HashRef, the answer of C<verdict>.

    my $result = $hv->check_transfer_ip();

=cut

sub check_transfer_ip {
    my ($self) = @_;

    my $rfile = Trog::Config->path('recipes.yaml');
    my $named = $self->configured_transfer_ip // eval { Provisioner::Cookbook->base_global()->{transfer_ip} };

    return $self->verdict( 1, "Guests fetch their payload from $named", q{} ) if $named;

    return $self->verdict( 0, 'No transfer_ip, and a cloud cannot be asked for one', <<"FIX" );
A guest scps its payload and rsyncs its data directory out of this machine, so
it needs an address here that it can get to.  On a hypervisor that address is
worked out by asking the routing table about the guest's network -- but
@{[ $self->describe ]} allocates a guest's address when it creates it, so there is
nothing to ask about until the guest exists, and the seed naming the address is
written before that.

Name it in the block of this hypervisor in hypervisors.conf:

    transfer_ip   = 192.0.2.10
    transfer_port = 2222

or, for every hypervisor, in the _global of _base in $rfile:

    transfer_ip: 192.0.2.10

It has to be an address of this machine that a guest on the cloud can reach,
and transfer_port the port that reaches this machine's sshd there, when a
gateway forwards another one to it.
FIX
}

=head1 WHAT THIS CANNOT DO

These are libvirt terms that have no match on a service that builds guests by
API.  Each one dies with its own name and the reason, from C<refusals>.  It
does not return undef, which a caller can carry somewhere else before it fails.

=over 4

=item * C<define_domain>, C<cloudinit_iso>, C<eject_cdrom>: the guest is not
built from libvirt XML, and takes cloud-init as C<user_data>.  So there is no
XML to define and no ISO to attach.

=item * C<pool_path>, C<pool_target>, C<base_image>, C<create_disk>: there is
no storage pool, and no disk image file on a filesystem.

=item * C<lease_ip>, C<release_dhcp_lease>, C<guest_mac>, C<nic_slots>,
C<nic_names>: the service assigns addresses and MACs.  There is no NAT lease
table to read, and no PCI slot to pin an interface to.  So there is no
interface name to derive from a slot.

=item * C<has_tpm>: a TPM is a property of what the service offers, not of a
host.

=item * C<pci_device>: a guest gets the devices of the plan that it is built
with, not a device of a host.

=item * C<hostdevs>: the same.

=back

=head2 $hv->refusals()

Returns each refused method paired with the reason it gives.  A backend
overrides the reasons that it can say more precisely, in the terms of its own
service, and keeps the rest:

    sub refusals ($self) { return ( $self->SUPER::refusals, create_disk => 'a disk is a Cinder volume' ) }

The reasons of this class:

    my %reasons = $hv->refusals();

=for Pod::Coverage define_domain cloudinit_iso eject_cdrom pool_path pool_target base_image create_disk lease_ip nat_address on_nat_network release_dhcp_lease guest_mac nic_slots nic_names has_tpm pci_device hostdevs

=cut

sub refusals {
    return (
        define_domain      => 'a guest here is not defined from libvirt XML -- use create_guest',
        cloudinit_iso      => 'the cloud takes cloud-init as user_data, so there is no ISO to build',
        eject_cdrom        => 'there is no cdrom',
        pool_path          => 'there is no storage pool',
        pool_target        => 'there is no storage pool',
        base_image         => 'a root disk comes from an image of the cloud, not a downloaded file',
        create_disk        => 'a disk is the cloud\'s to make, not a file in a pool',
        lease_ip           => 'the cloud assigns addresses; there is no lease table',
        nat_address        => 'the cloud assigns addresses; there is no NAT network to reach a guest on',
        on_nat_network     => 'the cloud assigns addresses; there is no NAT network to be on',
        release_dhcp_lease => 'the cloud assigns addresses; there is no lease to release',
        guest_mac          => 'the cloud assigns the MAC, so it cannot be derived from the name',
        nic_slots          => 'there is no PCI topology to pin an interface to',
        nic_names          => 'interface names come from the cloud and cloud-init, not from a PCI slot',
        has_tpm            => 'a TPM is a property of what the cloud offers, not of a host',
        pci_device         => 'a guest gets the devices of its plan, not a device of a host',
        hostdevs           => 'a guest gets the devices of its plan, not a device of a host',
    );
}

# The message names the call and what to use instead, which "method not found"
# does not.
my sub refuse ( $self, $method ) {
    my %because = $self->refusals;
    die ref($self) . " has no $method: $because{$method}\n";
}

sub define_domain      ( $self, @ ) { return refuse( $self, 'define_domain' ) }
sub cloudinit_iso      ( $self, @ ) { return refuse( $self, 'cloudinit_iso' ) }
sub eject_cdrom        ( $self, @ ) { return refuse( $self, 'eject_cdrom' ) }
sub pool_path          ( $self, @ ) { return refuse( $self, 'pool_path' ) }
sub pool_target        ( $self, @ ) { return refuse( $self, 'pool_target' ) }
sub base_image         ( $self, @ ) { return refuse( $self, 'base_image' ) }
sub create_disk        ( $self, @ ) { return refuse( $self, 'create_disk' ) }
sub lease_ip           ( $self, @ ) { return refuse( $self, 'lease_ip' ) }
sub nat_address        ( $self, @ ) { return refuse( $self, 'nat_address' ) }
sub on_nat_network     ( $self, @ ) { return refuse( $self, 'on_nat_network' ) }
sub release_dhcp_lease ( $self, @ ) { return refuse( $self, 'release_dhcp_lease' ) }
sub guest_mac          ( $self, @ ) { return refuse( $self, 'guest_mac' ) }
sub nic_slots          ( $self, @ ) { return refuse( $self, 'nic_slots' ) }
sub nic_names          ( $self, @ ) { return refuse( $self, 'nic_names' ) }
sub has_tpm            ( $self, @ ) { return refuse( $self, 'has_tpm' ) }
sub pci_device         ( $self, @ ) { return refuse( $self, 'pci_device' ) }
sub hostdevs           ( $self, @ ) { return refuse( $self, 'hostdevs' ) }

sub api           ( $self, @ ) { return $self->abstract('api') }
sub server        ( $self, @ ) { return $self->abstract('server') }
sub create_guest  ( $self, @ ) { return $self->abstract('create_guest') }
sub rebuild_guest ( $self, @ ) { return $self->abstract('rebuild_guest') }

=head2 domain_exists($name)

=over 4

=item name - Str - the name of the guest

=back

Returns 1 if the service has a guest called C<$name>, in any state, and 0 if
it has not.  Not only ours: an orphan sweep asks whether anything still uses a
name, and one that somebody else created does.  Dies as the backend's C<server>
does.

    my $exists = $hv->domain_exists('vm.example.test');

=cut

sub domain_exists ( $self, $name ) { return defined $self->server($name) ? 1 : 0 }

=head1 SEE ALSO

L<Trog::HV>
L<Trog::HV::OpenStack>

=cut

1;

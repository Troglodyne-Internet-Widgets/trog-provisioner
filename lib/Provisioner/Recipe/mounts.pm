package Provisioner::Recipe::mounts;

#ABSTRACT: Attach disks and fusemounts to the provisioned VM.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 Provisioner::Recipe::mounts

=head2 CONFIGURATION

    somedomain:
        mounts:
            disks:
                - type: "reiser2"
                  options: "noatime,noexec"
                  mountpoint: "/mountpoint_on_guest"
                  device: "device_dir_or_file_on_HV"
                  partition: 2
                  pool: default
            fuse:
                - type: "s3fs"
                  options: "ro"
                  mountpoint: "/mountpoint_in_installdir"
                  device: "my_bucket_name"
            nfs:
                - server: "nfs.test.test"
                  export: "/srv/export"
                  mountpoint: "/mountpoint_on_guest"
                  options: "vers=4.1,hard,noatime"

=head2 DESCRIPTION

Attach a disk to the provisioned VM, make a FUSE mount as the user of the
application, or mount an NFS export from a server.

Use it when you have storage hardware of different capabilities, or a mount that
needs secrets, such as an AWS bucket.  L<Provisioner::Recipe::backupdestination>
uses it to keep its backups on a separate disk.

For a chroot mount in the install_dir, use setup_chroot_mount in the script_dir
from the recipe of your application.

The recipe of your application must install the FUSE driver for each mount (s3fs
for the example above).

If a disk names a pool, give its device as a path relative to that pool.
Otherwise, give an absolute path to the file or device.  The path is on the
hypervisor, and the hypervisor says whether it is a directory or a block device,
not the machine that runs F<bin/new_config>.

A disk can name a partition number.  The default is 1.

A device that is a directory on the hypervisor is shared in over virtiofs, and
F<scripts/mount_virtiofs> mounts it on the guest.  The build fails when the
share does not mount.  The mount point under the share is an empty immutable
directory, so while the share is not mounted, a write to the mount point fails
and does not go to the root disk.  The share mounts before local-fs.target on
each boot, so before the services of the guest start.

In the build, the target of this recipe runs after the global targets and
before the target of every other recipe, so that each recipe writes to what is
mounted.  C<targets_in_order> in F<bin/new_config> says why it cannot run
earlier.

The salvage before a rebuild fetches nothing from under a share, a FUSE mount
or an NFS mount, because the files are not on the guest.  Back them up where
they live.  See C<remote_mountpoints()> of L<Provisioner::Recipe>.

=head3 NFS

Each item of C<nfs> mounts C<export> from C<server> at C<mountpoint>.
C<server> is a name or an address.  C<options> are the mount options of
L<nfs(5)>, and are C<vers=4.1,hard,noatime> when an item names none.  The guest
gets the NFS client from the packages of this recipe, only when C<nfs> names a
mount.

F<scripts/mount_nfs> writes a line for the mount in F</etc/fstab>, with
C<_netdev> added to the options, and mounts it.  The build fails when the
export does not mount.  As for a share, the mount point is an empty immutable
directory, so while the export is not mounted, a write to the mount point fails
and does not go to the root disk.

On each boot, systemd mounts the export after the network is up and before
remote-fs.target.  Most services are not ordered after remote-fs.target, so a
service of another recipe that reads or writes under the mount point must say
so in its unit:

    [Unit]
    RequiresMountsFor=/mountpoint_on_guest

That orders the service after the mount and starts it only when the mount
succeeded.  A failed mount does not stop the boot, but a service with that line
does not start.

The guest denies outgoing traffic by default.  This recipe asks
L<Provisioner::Recipe::ufw> to let the guest connect to each server on
2049/tcp, and to no other host on that port.  See C<egress> there.  That is
the one port of NFSv4.  An older version of NFS also needs the portmapper and
the mount daemon, on ports that this recipe does not open.

The server decides which clients may mount an export, by the address of the
client.  So the server must admit the address of the guest before the guest is
built, or the build fails.  The server also decides which account owns a file.
It maps the uid that the guest sends, for example root to nobody, or every
uid to one account, as some NAS appliances do.  On such an export, C<chown>
does not take effect, and every file seems to belong to the one account.  A
recipe that needs its files owned by its own account needs an export that
keeps the uids of the guest.

=cut

use parent qw{Provisioner::Recipe};

# A server has no brackets, which only the fstab line puts around an IPv6 address.
my $NFS_SERVER  = qr{\A [^\s/'"\[\]]+ \z};
my $NFS_PATH    = qr{\A / [^\s'"]* \z};
my $NFS_OPTIONS = qr{\A [^\s'"]+ \z};

sub args {
    return (
        type       => 'object',
        properties => {
            disks => {
                type  => 'array',
                items => {
                    type       => 'object',
                    properties => {
                        type       => { type => 'string' },
                        options    => { type => 'string' },
                        mountpoint => { type => 'string' },
                        device     => { type => 'string' },

                        # enrich overrides pool for a device that is a directory or a
                        # block device on the hypervisor, and partition for a directory.
                        partition => { type => 'integer', minimum => 1,         default     => 1 },
                        pool      => { type => 'string',  default => 'default', description => 'The storage pool on the hypervisor that device is a volume in.' },
                    },
                },
            },
            fuse => {
                type  => 'array',
                items => {
                    type       => 'object',
                    properties => {
                        type       => { type => 'string' },
                        options    => { type => 'string' },
                        mountpoint => { type => 'string' },
                        device     => { type => 'string' },
                    },
                },
            },

            # Each of these is a field of an fstab line, and an argument in
            # single quotes in the fragment, so none has a space or a quote.
            nfs => {
                type  => 'array',
                items => {
                    type       => 'object',
                    required   => [qw{server export mountpoint}],
                    properties => {
                        server     => { type => 'string', pattern => "$NFS_SERVER", description => 'The NFS server, by name or address.  It decides by the address of the guest whether the guest may mount the export.' },
                        export     => { type => 'string', pattern => "$NFS_PATH",   description => 'The path of the export on the server.' },
                        mountpoint => { type => 'string', pattern => "$NFS_PATH",   description => 'The absolute path on the guest where the export mounts.' },
                        options    => {
                            type        => 'string',
                            pattern     => "$NFS_OPTIONS",
                            default     => 'vers=4.1,hard,noatime',
                            description => 'The mount options of nfs(5).  _netdev is added to them.',
                        },
                    },
                },
            },
        },
    );
}

=head2 $recipe->required_recipes(%opts)

For each server in C<nfs>, asks L<Provisioner::Recipe::ufw> to let the guest
connect out to it on 2049/tcp, the port of NFSv4.  Asks nothing without C<nfs>.

=over 4

=item nfs - ArrayRef[HashRef]|Undef - the NFS mounts, each with C<server>

=back

Returns a list of pairs, from C<ufw> to a CodeRef that returns its options.

    my %required = $recipe->required_recipes( nfs => [ { server => 'nfs.test.test', export => '/srv', mountpoint => '/srv' } ] );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;

    my @servers = map { $_->{server} } @{ $opts{nfs} // [] };
    return () unless @servers;

    return (
        ufw => sub {
            return ( egress => { map { $_ => { 2049 => 1 } } @servers } );
        }
    );
}

sub enrich {
    my ( $self, %opts ) = @_;

    my $disks = $opts{disks};
    if ($disks) {
        foreach my $disk (@$disks) {
            $disk->{servicename} = $disk->{mountpoint};
            $disk->{servicename} =~ s|/|_|g;

            # The device is on the hypervisor, so the hypervisor answers.  A
            # relative device is a volume in its pool, and needs no question.
            next unless ( $disk->{device} // q{} ) =~ m{\A/};
            my $hv = $self->hv;
            $disk->{pool} = 'raw' if $hv->is_block_device( $disk->{device} );

            if ( $hv->is_dir( $disk->{device} ) ) {
                $disk->{pool}      = 'dir';
                $disk->{type}      = 'virtiofs';
                $disk->{partition} = 'NONE';

                # nofail, because a boot that succeeds matters more than this mount.
                $disk->{options} = 'defaults,nofail';
            }
        }
    }

    my $fuse = $opts{fuse};
    if ($fuse) {
        foreach my $disk (@$fuse) {
            $disk->{servicename} = $disk->{mountpoint};
            $disk->{servicename} =~ s|/|_|g;
            $disk->{pool} //= 'fuse';
        }
    }

    return %opts;
}

# A disk in a pool or a block device is attached to the guest, and is left out.
sub remote_mountpoints {
    my ( $self, %opts ) = @_;
    my %v = $self->validated(%opts);
    return map { $_->{mountpoint} } ( grep { $_->{pool} eq 'dir' } @{ $v{disks} // [] } ), @{ $v{fuse} // [] }, @{ $v{nfs} // [] };
}

=head2 $recipe->template_files(@recipes)

The units of the fuse mounts and the list of the other mounts.  It ignores
C<@recipes>, the loaded recipes.

Returns a map from each template to the file that it renders, as a list.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ( $self, undef ) = @_;

    return (
        'mounts.fuse.service.tt' => 'fusemounts.txt',
        'mounts.tt'              => 'mounts.txt',
    );
}

sub tests {
    return qw{mounts.tt};
}

1;

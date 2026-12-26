#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-mounts.t - what a disk takes, and what it gets by default

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};

use FindBin::libs;

use Trog::Local();
use Provisioner::Cookbook();

my $recipe = Provisioner::Cookbook->load( 'mounts', distro => 'ubuntu' )->new(
    template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
    output_dir    => '/nonexistent',
    distro        => 'ubuntu',
    hv            => Trog::Local->new(),
);

my %BASE = (
    domain      => 'mounts.test.test',
    install_dir => '/nonexistent',
    admin_user  => 'someadmin',
);

# The hypervisor, which has the directories and the block devices named here,
# and nothing else.  Each question it was asked goes into @ASKED.
my %ON_HV = (
    '/bogus/share'   => 'dir',
    '/bogus/dev/sdz' => 'block',
);
my @ASKED;
my $machine = Test::MockModule->new('Trog::Machine');
$machine->redefine( is_dir          => sub ( $, $path ) { push @ASKED, $path; ( $ON_HV{$path} // q{} ) eq 'dir'   ? 1 : 0 } );
$machine->redefine( is_block_device => sub ( $, $path ) { push @ASKED, $path; ( $ON_HV{$path} // q{} ) eq 'block' ? 1 : 0 } );

sub disk {
    my (%disk) = @_;
    my %opts = $recipe->validate( %BASE, disks => [ { mountpoint => '/bogus/mnt', type => 'ext4', options => 'noatime', %disk } ] );
    return $opts{disks}[0];
}

subtest 'a volume in a pool' => sub {
    @ASKED = ();
    my $default = disk( device => 'bogus-volume' );
    is( $default->{pool},      'default', 'is in the pool that libvirt calls default, by default' );
    is( $default->{partition}, 1,         'and mounts its first partition' );
    is_deeply( \@ASKED, [], 'and the hypervisor is not asked about a path relative to a pool' );

    my $given = disk( device => 'bogus-volume', pool => 'bogus_pool', partition => 2 );
    is( $given->{pool},      'bogus_pool', 'the pool given is kept' );
    is( $given->{partition}, 2,            'and so is the partition' );

    like( exception { disk( device => 'bogus-volume', partition => 'two' ) }, qr{/disks/0/partition}, 'a partition that is not a number is refused' );
    like( exception { disk( device => 'bogus-volume', partition => 0 ) },     qr{/disks/0/partition}, 'and so is partition 0' );
};

# mount(8) calls it "defaults".  "default" is not a mount option.
subtest 'a directory on the hypervisor' => sub {
    @ASKED = ();
    my $shared = disk( device => '/bogus/share' );
    is( $shared->{pool},      'dir',             'is shared as a directory, because the hypervisor has one there' );
    is( $shared->{type},      'virtiofs',        'over virtiofs' );
    is( $shared->{partition}, 'NONE',            'with no partition' );
    is( $shared->{options},   'defaults,nofail', 'and options mount accepts' );
    ok( ( grep { $_ eq '/bogus/share' } @ASKED ), 'the hypervisor was asked, not this machine' ) or diag explain \@ASKED;

    my $file = disk( device => '/bogus/disk.qcow2' );
    is( $file->{pool}, 'default', 'a path that the hypervisor has no directory or device at is not shared' );
    is( $file->{type}, 'ext4',    'and keeps its type' );
};

subtest 'a block device on the hypervisor' => sub {
    my $raw = disk( device => '/bogus/dev/sdz' );
    is( $raw->{pool},      'raw',  'is attached raw, because the hypervisor has a block device there' );
    is( $raw->{partition}, 1,      'and mounts its first partition' );
    is( $raw->{type},      'ext4', 'with the type given' );
};

subtest 'remote_mountpoints: a share and a FUSE mount, and not an attached disk' => sub {
    my %opts = (
        %BASE,
        disks => [
            { device => '/bogus/share',   mountpoint => '/bogus/mnt/share' },
            { device => '/bogus/dev/sdz', mountpoint => '/bogus/mnt/raw', type => 'ext4' },
            { device => 'bogus-volume',   mountpoint => '/bogus/mnt/vol', type => 'ext4' },
        ],
        fuse => [ { device => 'bogus-bucket', mountpoint => '/bogus/mnt/bucket', type => 'fuse.s3fs' } ],
    );
    my $fresh = Provisioner::Cookbook->load( 'mounts', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => '/nonexistent',
        distro        => 'ubuntu',
        hv            => Trog::Local->new(),
    );
    is_deeply( [ $fresh->remote_mountpoints(%opts) ], [qw{/bogus/mnt/share /bogus/mnt/bucket}], 'the share of the hypervisor and the bucket, whose files the guest does not hold' );
};

sub fresh {
    return Provisioner::Cookbook->load( 'mounts', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => '/nonexistent',
        distro        => 'ubuntu',
        hv            => Trog::Local->new(),
    );
}

my %NFS = ( server => 'nfs.test.test', export => '/bogus/export', mountpoint => '/bogus/mnt/nfs' );

subtest 'an NFS mount' => sub {
    my %opts = fresh()->validate( %BASE, nfs => [ {%NFS} ] );
    is( $opts{nfs}[0]{options}, 'vers=4.1,hard,noatime', 'is NFSv4.1, hard and noatime unless it says otherwise' );

    %opts = fresh()->validate( %BASE, nfs => [ +{ %NFS, options => 'vers=3,soft' } ] );
    is( $opts{nfs}[0]{options}, 'vers=3,soft', 'and keeps the options that it names' );

    foreach my $field (qw{server export mountpoint}) {
        my %without = %NFS;
        delete $without{$field};
        like( exception { fresh()->validate( %BASE, nfs => [ \%without ] ) }, qr{/nfs/0/$field}, "a mount with no $field is refused" );
    }
    like( exception { fresh()->validate( %BASE, nfs => [ +{ %NFS, mountpoint => 'bogus/mnt' } ] ) },       qr{/nfs/0/mountpoint}, 'and so is a relative mount point' );
    like( exception { fresh()->validate( %BASE, nfs => [ +{ %NFS, export     => 'bogus' } ] ) },           qr{/nfs/0/export},     'and an export that is not a path' );
    like( exception { fresh()->validate( %BASE, nfs => [ +{ %NFS, mountpoint => '/bogus/a b' } ] ) },      qr{/nfs/0/mountpoint}, 'and a space, which would split the line in fstab' );
    like( exception { fresh()->validate( %BASE, nfs => [ +{ %NFS, server     => "nfs.test.test'x" } ] ) }, qr{/nfs/0/server},     'and a quote, which would end the argument in the fragment' );
    like( exception { fresh()->validate( %BASE, nfs => [ +{ %NFS, options    => 'vers=4.1, hard' } ] ) },  qr{/nfs/0/options},    'and options with a space' );
    ok( !exception { fresh()->validate( %BASE, nfs => [ +{ %NFS, server => '2001:db8::5' } ] ) }, 'an IPv6 address is a server' );
};

subtest 'the fragment mounts each export with mount_nfs' => sub {
    my $fragment = fresh()->render( %BASE, script_dir => '/root/bin', nfs => [ {%NFS}, { %NFS, server => '192.0.2.5', mountpoint => '/bogus/mnt/two' } ] );
    my @calls    = $fragment =~ m{^\s*(/root/bin/mount_nfs\N*)$}mg;
    is_deeply(
        \@calls,
        [ q{/root/bin/mount_nfs 'nfs.test.test' '/bogus/export' '/bogus/mnt/nfs' 'vers=4.1,hard,noatime'}, q{/root/bin/mount_nfs '192.0.2.5' '/bogus/export' '/bogus/mnt/two' 'vers=4.1,hard,noatime'} ],
        'one call for each mount, with its options'
    ) or diag $fragment;

    unlike( fresh()->render( %BASE, script_dir => '/root/bin' ), qr{mount_nfs}, 'and none without nfs' );

    my $test = fresh()->render_file( 'tests/mounts.tt', %BASE, nfs => [ {%NFS} ] );
    unlike( $test, qr{skip_all}, 'the guest test runs for a guest with only an NFS mount' );
    like( $test, qr{--mountpoint[ ]'/bogus/mnt/nfs'.*remote-fs\[\.\]target}s, 'and asks that the mount is ordered before remote-fs.target' );
};

subtest 'deps: the NFS client only for a guest that mounts an export' => sub {
    is_deeply( [ fresh()->deps( nfs => [ {%NFS} ] ) ], ['nfs-common'], 'nfs-common with a mount' );
    is_deeply( [ fresh()->deps( nfs => [] ) ],         [],             'nothing with an empty list' );
    is_deeply( [ fresh()->deps() ], [], 'and nothing without one' );
};

subtest 'required_recipes: ufw lets the guest out to each server on 2049, and to no other' => sub {
    my %domain_conf = ( mounts        => { nfs => [ {%NFS}, { %NFS, server => '192.0.2.5', mountpoint => '/bogus/mnt/two' }, { %NFS, mountpoint => '/bogus/mnt/three' } ] } );
    my %prov        = ( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => '/nonexistent', distro => 'ubuntu', hv => Trog::Local->new() );
    Provisioner::Cookbook->resolve_dependencies(
        modules       => ['mounts'],
        domain_conf   => \%domain_conf,
        global_config => {%BASE},
        distro        => 'ubuntu',
        provisioner   => \%prov,
        domain        => $BASE{domain},
    );
    is_deeply( $domain_conf{ufw}{egress}, { 'nfs.test.test' => { 2049 => 1 }, '192.0.2.5' => { 2049 => 1 } }, 'ufw is asked for each server once, on 2049' );

    # ufw is configured once, from what each recipe of the domain asked of it.
    my %two = ( mounts => { nfs => [ {%NFS} ] }, sssd => { ldap_uri => 'ldaps://ldap.test.test:636' } );
    Provisioner::Cookbook->resolve_dependencies(
        modules       => [qw{mounts sssd}],
        domain_conf   => \%two,
        global_config => {%BASE},
        distro        => 'ubuntu',
        provisioner   => \%prov,
        domain        => $BASE{domain},
    );
    is_deeply( $two{ufw}{egress}, { 'nfs.test.test' => { 2049 => 1 }, 'ldap.test.test' => { 636 => 1 } }, 'and another recipe that asks ufw for egress does not take the place of the server' );

    my %none = ( mounts => { disks => [ { device => 'bogus-volume', mountpoint => '/bogus/mnt/vol' } ] } );
    is_deeply( { fresh()->required_recipes( %{ $none{mounts} } ) }, {}, 'and for nothing without nfs' );
};

subtest 'remote_mountpoints: an NFS mount, whose files are on the server' => sub {
    is_deeply( [ fresh()->remote_mountpoints( %BASE, nfs => [ {%NFS} ] ) ], ['/bogus/mnt/nfs'], 'so the salvage before a rebuild fetches nothing under it' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

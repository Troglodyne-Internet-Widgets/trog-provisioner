#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-vm.t - the domain XML, and what of it this hypervisor will take

=head1 DESCRIPTION

Every disk attribute here is gated on a version, because the fleet is not all
one version.  These build the same guest against an old hypervisor and a new one
and assert on the difference, which is the only part worth testing: whether the
XML is any faster is not a thing a unit test can know.

This lived in F<t/provision.t> while the XML was built by a family of subs in
F<bin/provision> concatenating strings.  It is a recipe now, so the test is a
recipe's.

=cut

use Test::More;
use Capture::Tiny qw{capture_stdout};
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use Test::MockModule qw{strict};
use Config::Simple();
use File::Which();
use IPC::Run3();
use Mojo::DOM();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Trog::HV();

# Loaded so Test::MockModule has a package to attach to, because Trog::HV
# requires its backend lazily, and for the MACs that guest_mac gives a guest.
use Trog::HV::Libvirt();
use Provisioner::Cookbook();

# The adapters of a guest on most hypervisors: a lease on the NAT bridge, and an
# address from the pool on the bridge of the LAN.
my %TWO_ADAPTERS = ( dhcp_nics => 'virbr0', static_nics => 'br0', ip_pool_br0 => '192.0.2.0/28', gateway_br0 => '192.0.2.1' );

# What bin/provision does with the recipe, in one call: make the storage the XML
# is going to name, then generate the files.  Reads back what was written rather
# than what was returned, because the file is what libvirt is handed.
sub domain_xml {
    my ( $config, $seed, %extra ) = @_;

    my $hv       = Trog::HV->new();
    my $domain   = $config->param('domain');
    my $dir      = $hv->domain_dir . "/$domain";
    my %settings = %{ $config->param( -block => 'default' ) };

    my $vm = Provisioner::Cookbook->load('vm')->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        hv            => $hv,
    );

    my %storage = $vm->create_storage( %settings, domain => $domain, seed => $seed );
    $vm->generate_files( $dir, %settings, %storage, domain => $domain, %extra );

    return File::Slurper::read_text("$dir/domain.xml");
}

sub conf {
    my (%params) = @_;
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/provision.conf", join( '', map { "$_=$params{$_}\n" } sort keys %params ) );
    return "$dir/provision.conf";
}

sub quietly {
    my ($code) = @_;
    my ( undef, @result ) = capture_stdout { $code->() };
    return wantarray ? @result : $result[0];
}

# --- The cloud-init seed --------------------------------------------------
#
# These three go to Trog::HV::cloudinit_iso as a hash.  Passing it anything
# else -- a single string, say -- is an odd number of elements in a hash
# assignment, which is a warning and then a seed with no files in it.
subtest 'the seed is built from all three NoCloud files' => sub {
    my $config = Config::Simple->new(
        conf(
            domain => 'vm.example.test', memory => 2048,
            cpus   => 2, size => 42949672960, image => 'https://example.test/img'
        )
    );

    my %got;
    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( has_tpm     => sub { 0 } );
    $hv_mock->redefine( pool        => sub { 1 } );
    $hv_mock->redefine( base_image  => sub { '/pool/baseimage-qcow2' } );
    $hv_mock->redefine( create_disk => sub { '/pool/vm.example.test-qcow2' } );
    $hv_mock->redefine( domain_dir  => sub { $_[0]->{domain_dir} } );

    # An unanswerable hypervisor is the untuned case: every disk knob is gated
    # on a version, and a version we could not ask for reads as "assume not".
    # What the domain looks like when the answers do come back is the subtest
    # after this one.
    $hv_mock->redefine( libvirt_version      => sub { 0 } );
    $hv_mock->redefine( qemu_version         => sub { 0 } );
    $hv_mock->redefine( pool_fstype          => sub { 'ext2/ext3' } );
    $hv_mock->redefine( pool_takes_direct_io => sub { 1 } );
    $hv_mock->redefine(
        cloudinit_iso => sub {
            my ( $self, $domain, %files ) = @_;
            %got = %files;
            return '/pool/seed.iso';
        }
    );

    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/vm.example.test";
    Trog::HV->forget();
    Trog::HV->new( uri => 'qemu+ssh://root@hv/system', domain_dir => $dir, %TWO_ADAPTERS );

    my %seed = (
        'user-data'      => "#cloud-config\n",
        'meta-data'      => "instance-id: vm.example.test\n",
        'network-config' => "version: 1\n",
    );
    my $xml = quietly( sub { domain_xml( $config, \%seed ) } );

    is_deeply( \%got, \%seed, 'all three reach the seed, as a hash' );
    like( $xml, qr{<source[ ]file='/pool/seed\.iso'/>}, 'and the ISO is attached to the domain' );
    like( $xml, qr{<name>vm\.example\.test</name>},     'which is named after the guest' );
    like( $xml, qr{<source[ ]bridge='br0'/>},           'on the outbound bridge' );
    unlike( $xml, qr/\[%/,  'with nothing of the template left in it' );
    unlike( $xml, qr/<tpm/, 'and no TPM, the hypervisor having none to make one mean anything' );

    # An emulated TPM keeps its state in a file beside the disk image, so a guest
    # is only given one where the hypervisor has hardware of its own to make that
    # file worth trusting.  See Trog::HV::has_tpm.
    $hv_mock->redefine( has_tpm => sub { 1 } );
    my $with_tpm = quietly( sub { domain_xml( $config, \%seed ) } );
    like( $with_tpm, qr{<tpm[ ]model='tpm-crb'>},                       'a hypervisor with a TPM gives its guests one' );
    like( $with_tpm, qr{<backend[ ]type='emulator'[ ]version='2\.0'/>}, 'emulated, and 2.0' );
    unlike( $with_tpm, qr/\[%/, 'still with nothing of the template left in it' );
    $hv_mock->redefine( has_tpm => sub { 0 } );

    foreach my $missing (qw{user-data meta-data network-config}) {
        my %partial = %seed;
        delete $partial{$missing};
        like(
            exception {
                quietly( sub { domain_xml( $config, \%partial ) } )
            },
            qr/No[ ]$missing[ ]to[ ]build[ ]the[ ]cloud-init[ ]seed/,
            "a missing $missing is an error"
        );
    }
};

# --- Disk tuning: what goes in the domain depends on what will take it -------
#
# Every attribute here is gated on a version, because the fleet is not all one
# version.  These build the same guest against an old hypervisor and a new one
# and assert on the difference, which is the only part of this worth testing:
# whether the XML is any faster is not a thing a unit test can know.
sub tuned_xml {
    my (%opts) = @_;

    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/vm.example.test";
    File::Slurper::Temp::write_text( "$dir/vm.example.test/mounts.txt", $opts{mounts} // "raw=/dev/sdb\n" )
      if $opts{extra_disk} || $opts{mounts};

    my $config = Config::Simple->new(
        conf(
            domain => 'vm.example.test',          memory => 2048, cpus => 4,
            size   => $opts{size} // 42949672960, image  => 'https://example.test/img',
            %{ $opts{config} // {} },
        )
    );

    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( has_tpm               => sub { 0 } );
    $hv_mock->redefine( pool                  => sub { 1 } );
    $hv_mock->redefine( base_image            => sub { '/pool/baseimage-qcow2' } );
    $hv_mock->redefine( create_disk           => sub { '/pool/vm.example.test-qcow2' } );
    $hv_mock->redefine( cloudinit_iso         => sub { '/pool/seed.iso' } );
    $hv_mock->redefine( domain_dir            => sub { $dir } );
    $hv_mock->redefine( libvirt_version       => sub { $opts{libvirt} } );
    $hv_mock->redefine( qemu_version          => sub { $opts{qemu} } );
    $hv_mock->redefine( pool_fstype           => sub { $opts{fstype}    // 'ext2/ext3' } );
    $hv_mock->redefine( pool_takes_direct_io  => sub { $opts{direct_io} // 1 } );
    $hv_mock->redefine( zfs_version           => sub { $opts{zfs_version} } );
    $hv_mock->redefine( qemu_img_options      => sub { +{ cluster_size => 1, extended_l2 => 1 } } );
    $hv_mock->redefine( virtiofsd_version     => sub { $opts{virtiofsd} } );
    $hv_mock->redefine( libvirtd_may_run_shim => sub { $opts{shim_allowed} // 1 } );
    $hv_mock->redefine( pci_device            => sub { $opts{pci}{ $_[1] } } );

    Trog::HV->forget();
    Trog::HV->new(
        uri        => $opts{uri} // 'qemu+ssh://root@hv/system',
        domain_dir => $dir,
        %{ $opts{hv} // \%TWO_ADAPTERS },
    );

    my %seed = (
        'user-data' => 'a', 'meta-data' => 'b', 'network-config' => 'c',
    );

    # The XML in scalar context, what it printed on the way in list context: the
    # printed half is the whole of what a downgraded cache mode tells anybody.
    my ( $said, $xml ) = capture_stdout { domain_xml( $config, \%seed ) };

    return wantarray ? ( $xml, $said ) : $xml;
}

# What the build said while making that domain, for the decisions whose whole
# point is telling somebody what to do about them.
sub tuned_output {
    my (%opts) = @_;
    my ( undef, $said ) = tuned_xml(%opts);
    return $said;
}

# libvirt encodes a version as major * 1_000_000 + minor * 1_000 + release, and
# so does everything that compares one here.  Spelled out because 0.9.8 and
# 9.8.0 are two very different numbers and only one of them is a real libvirt.
sub libvirt { my ( $major, $minor, $release ) = @_; return ( $major * 1_000_000 ) + ( $minor * 1_000 ) + $release }

# Whether the schema of libvirt takes a domain, as virt-xml-validate judges it.
# A skip where the tool is not installed, since it comes with libvirt.
sub libvirt_takes {
    my ( $xml, $name ) = @_;
  SKIP: {
        my $validate = File::Which::which('virt-xml-validate');
        skip 'no virt-xml-validate here to read the domain', 1 unless $validate;
        my $file = tempdir( CLEANUP => 1 ) . '/domain.xml';
        File::Slurper::Temp::write_text( $file, $xml );
        IPC::Run3::run3( [ $validate, $file, 'domain' ], \undef, \my $out, \my $err );
        is( $? >> 8, 0, $name ) or diag $out, $err;
    }
    return;
}

subtest 'a rebuild that keeps its disk writes the uuid libvirt already gave it' => sub {
    my $config = Config::Simple->new(
        conf(
            domain => 'vm.example.test', memory => 2048,
            cpus   => 2, size => 42949672960, image => 'https://example.test/img'
        )
    );

    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( has_tpm              => sub { 0 } );
    $hv_mock->redefine( pool                 => sub { 1 } );
    $hv_mock->redefine( base_image           => sub { '/pool/baseimage-qcow2' } );
    $hv_mock->redefine( create_disk          => sub { '/pool/vm.example.test-qcow2' } );
    $hv_mock->redefine( cloudinit_iso        => sub { '/pool/seed.iso' } );
    $hv_mock->redefine( domain_dir           => sub { $_[0]->{domain_dir} } );
    $hv_mock->redefine( libvirt_version      => sub { 0 } );
    $hv_mock->redefine( qemu_version         => sub { 0 } );
    $hv_mock->redefine( pool_fstype          => sub { 'ext2/ext3' } );
    $hv_mock->redefine( pool_takes_direct_io => sub { 1 } );

    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/vm.example.test";
    Trog::HV->forget();
    Trog::HV->new( uri => 'qemu+ssh://root@hv/system', domain_dir => $dir, %TWO_ADAPTERS );

    my %seed = (
        'user-data'      => "#cloud-config\n",
        'meta-data'      => "instance-id: vm.example.test\n",
        'network-config' => "version: 1\n",
    );

    # The rebuild that keeps a disk does not undefine the domain, because
    # undefining discards libvirt's record of its snapshots.  libvirt binds a
    # name to a uuid, so handed XML with a different one it refuses outright --
    # "domain already exists with uuid" -- which is where this came from.
    my $kept = quietly( sub { domain_xml( $config, \%seed, uuid => '35341952-6f2b-457a-a882-80f6c47e2d2c' ) } );
    like( $kept, qr{<uuid>35341952-6f2b-457a-a882-80f6c47e2d2c</uuid>}, 'the uuid it was handed is written into the domain' );

    # Absent on a first build, where there is no domain to take one from and
    # libvirt mints its own.  An empty element would be worse than none at all.
    my $fresh = quietly( sub { domain_xml( $config, \%seed ) } );
    unlike( $fresh, qr/<uuid>/, 'and no uuid element at all when there is none to carry' );

    Trog::HV->forget();
};

subtest 'a hypervisor from before any of this gets a domain it can still define' => sub {
    my $xml = tuned_xml( libvirt => libvirt( 0, 9, 0 ), qemu => libvirt( 1, 0, 0 ) );

    unlike( $xml, qr/discard=/,          'no discard, which libvirt 1.0.6 was the first to parse' );
    unlike( $xml, qr/discard_no_unref=/, 'no discard_no_unref, which needs qemu 8.1 behind it' );
    unlike( $xml, qr/<iothreads>/,       'no iothread pool' );
    unlike( $xml, qr/iothread='/,        'and nothing assigned to one' );
    unlike( $xml, qr/queues=/,           'no virtqueue count' );
    unlike( $xml, qr/<blockio/,          'and no sector sizes announced' );

    # The one knob that is not version gated: every libvirt takes a cache mode.
    like( $xml, qr/cache='none'/, "but it still gets a cache mode, which there is no version to gate" );
    unlike( $xml, qr/\[%/, 'with nothing of the template left in it' );
};

subtest 'a middling hypervisor gets exactly the half of it that it can take' => sub {

    # libvirt 5.0 / qemu 4.0.  Not a hypothetical: that is a machine that has
    # not been rebuilt since Ubuntu 20.04, and the point of the version table is
    # that such a machine gets the knobs it has rather than all or none of them.
    my $xml = tuned_xml( libvirt => libvirt( 5, 0, 0 ), qemu => libvirt( 4, 0, 0 ) );

    like( $xml, qr/discard='unmap'/, 'discard, which it has had since 1.0.6' );
    like( $xml, qr/iothread='1'/,    'an iothread, which it has had since 1.2.8' );
    like( $xml, qr/queues='4'/,      'virtqueues, since 3.9.0' );
    like( $xml, qr/<blockio/,        'and sector sizes, since 0.10.2' );

    unlike( $xml, qr/discard_no_unref=/, 'but not discard_no_unref, which wants libvirt 9.5 and qemu 8.1' );
    unlike( $xml, qr/<iothread[ ]id=/,   'and no queue mapping, which wants libvirt 10.0 and qemu 9.0' );
};

subtest 'a current hypervisor gets the lot' => sub {
    my $xml = tuned_xml( libvirt => 10_000_000, qemu => 9_000_000 );

    like( $xml, qr/<iothreads>1<\/iothreads>/, 'an iothread, so submission is off qemu main loop' );
    like( $xml, qr/iothread='1'/,              'and the disk is on it' );
    like( $xml, qr/queues='4'/,                'one virtqueue per vcpu' );
    like( $xml, qr/discard='unmap'/,           'the guest fstrim reaches the host' );
    like( $xml, qr/discard_no_unref='on'/,     'without unrefing the cluster it just freed' );
    like(
        $xml, qr/<blockio[ ]logical_block_size='512'[ ]physical_block_size='4096'\/>/,    ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'and the guest is told its sectors are 4K, before it lays a filesystem out for 512'
    );

    # A compute cost on every write, for space the guest never asked to reclaim.
    unlike( $xml, qr/detect_zeroes/, 'zero detection stays off unless it is asked for' );

    # The AIO backend is not turned on behind anybody's back.
    unlike( $xml, qr/io='io_uring'/, "and the AIO backend is left alone unless disk_io says otherwise" );

    my $asked = tuned_xml( libvirt => 10_000_000, qemu => 9_000_000, config => { disk_io => 'io_uring' } );
    like( $asked, qr/io='io_uring'/, 'which it does when it is asked' );

    my $old = tuned_xml( libvirt => 5_000_000, qemu => 4_000_000, config => { disk_io => 'io_uring' } );
    unlike( $old, qr/io=/, 'and not on a qemu that never had it, however loudly it is asked for' );
};

subtest 'more than one iothread is only spread where qemu can spread it' => sub {
    my %new = ( libvirt => 10_000_000, qemu => 9_000_000, config => { disk_iothreads => 4 } );

    my $xml = tuned_xml(%new);
    like( $xml, qr/<iothreads>4<\/iothreads>/, 'the domain gets the pool it asked for' );
    like( $xml, qr/<iothread[ ]id='4'\/>/,     'and the disk maps its queues across all of it' );
    unlike( $xml, qr/<driver[^>]*iothread='/, 'so it does not also name a single one, which is mutually exclusive' );

    # qemu 8.2 has iothreads but not iothread-vq-mapping, so the pool is still
    # worth having for several disks -- one disk just cannot spread across it.
    my $unmapped = tuned_xml( %new, qemu => 8_002_000 );
    like( $unmapped, qr/<iothreads>4<\/iothreads>/, 'a qemu without vq mapping still gets the pool' );
    like( $unmapped, qr/iothread='1'/,              'with the disk pinned to one of them' );
    unlike( $unmapped, qr/<iothread[ ]id=/, 'rather than a mapping it would refuse to start with' );
};

subtest 'zero iothreads is an answer, not an absent one' => sub {
    my $xml = tuned_xml( libvirt => 10_000_000, qemu => 9_000_000, config => { disk_iothreads => 0 } );
    unlike( $xml, qr/<iothreads>/, 'disk_iothreads=0 gives no iothread pool' ) or diag $xml;
    unlike( $xml, qr/iothread='/,  'and puts the disk on none' );
};

subtest 'the throttle is per disk, and says so when it cannot be honoured' => sub {
    my %limits = ( disk_total_iops_sec => 2000, disk_total_bytes_sec => 100_000_000 );

    my $xml = tuned_xml( libvirt => 10_000_000, qemu => 9_000_000, config => \%limits, extra_disk => 1 );
    like( $xml, qr/<total_iops_sec>2000<\/total_iops_sec>/, 'the limit reaches the domain' );

    # Per disk rather than per domain, libvirt having no domain-wide version of
    # this: a guest with three disks can do three times what the number says.
    my @throttled = grep { index( $_, '<iotune>' ) >= 0 } split( m/\n/, $xml );
    is( scalar @throttled, 2, 'the throttle lands on every disk, the extra one included' );

    # A limit that is not applied is worse than no limit: somebody believes in
    # it.  So this is the one knob here that is fatal rather than skipped.
    like(
        exception { tuned_xml( libvirt => libvirt( 0, 9, 0 ), qemu => 9_000_000, config => \%limits ) },
        qr/need[ ]libvirt[ ]0\.9\.8/, 'and a hypervisor too old to honor it fails the build'
    );

    like(
        exception {
            tuned_xml(
                libvirt => 10_000_000, qemu => 9_000_000,
                config  => { disk_total_iops_sec => 2000, disk_read_iops_sec => 1000 }
            );
        },
        qr/never[ ]both/,
        'as does asking for a total and one of its halves, which libvirt refuses'
    );
};

subtest 'cache=none is offered to whatever will actually take an O_DIRECT write' => sub {

    # Asked of the filesystem, not worked out from its name: tmpfs takes one on
    # a current kernel and ZFS has since 2.3, so a list of names that cannot
    # would today have both of them wrong.
    my $tmpfs = tuned_xml( libvirt => 10_000_000, qemu => 9_000_000, fstype => 'tmpfs', direct_io => 1 );
    like( $tmpfs, qr/cache='none'/, 'a filesystem that takes the write gets it, whatever it is called' );

    my $refused = tuned_xml( libvirt => 10_000_000, qemu => 9_000_000, fstype => 'ext2/ext3', direct_io => 0 );
    like( $refused, qr/cache='writeback'/, 'and one that refuses gets writeback, whatever it is called' );

    # Somebody who names a mode has a reason.
    my $asked = tuned_xml(
        libvirt => 10_000_000, qemu => 9_000_000, direct_io => 0,
        config  => { disk_cache => 'none' }
    );
    like( $asked, qr/cache='none'/, 'an explicit mode is obeyed as written either way' );
};

subtest 'a ZFS pool that refuses is told which of the two things it is' => sub {
    my %zfs = ( libvirt => 10_000_000, qemu => 9_000_000, fstype => 'zfs', direct_io => 0 );

    like(
        tuned_output( %zfs, zfs_version => '2.2.7' ), qr/Direct[ ]I\/O[ ]arrived[ ]in[ ]2\.3,[ ]so[ ]this[ ]wants[ ]an[ ]upgrade/,    ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'a release without Direct I/O at all is told to upgrade'
    );
    like(
        tuned_output( %zfs, zfs_version => '2.3.1' ), qr/zfs[ ]get[ ]direct/,
        'and one that has it is pointed at the pool and the dataset instead'
    );

    # 2.10 is a later release than 2.3, which a string comparison gets backwards
    # and would send somebody off to upgrade a version they already have.
    like(
        tuned_output( %zfs, zfs_version => '2.10.0' ), qr/zfs[ ]get[ ]direct/,
        'and 2.10 is read as later than 2.3, not earlier'
    );
};

# --- Where the guest is placed, and out of which pool -------------------------
subtest 'a guest goes in the slice and the pool its hypervisor names' => sub {

    # libvirt writes <resource><partition>/machine</partition></resource> into
    # every domain when nobody says otherwise, so saying nothing has to keep
    # meaning that -- a guest that quietly escapes the slice its hypervisor
    # was given is the failure this asserts against.
    my $default = tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ) );
    unlike( $default, qr/<partition>/, 'nothing written when the hypervisor names no partition' );
    like( $default, qr/<source[ ]pool='tf_disks'/, 'and the pool everything has always used' );

    # Both together, because both are named in one hypervisors.conf block and
    # they are the only two limits a guest can be held to: the pool is where a
    # filesystem quota bites, the partition is where a CPU cap does.  See
    # QUOTAS in Provisioner::Recipe::trogrunner.
    my $confined = tuned_xml(
        libvirt => libvirt( 10, 0, 0 ),
        qemu    => libvirt( 9,  0, 0 ),
        hv      => { %TWO_ADAPTERS, partition => '/machine/runner', pool_name => 'runner_disks' },
    );
    like( $confined, qr{<resource>\s*<partition>/machine/runner</partition>\s*</resource>}, 'the slice it was given' );                                                       ## no critic (RegularExpressions::ProhibitComplexRegexes)
    like( $confined, qr/<source[ ]pool='runner_disks'/,                                     'out of the pool it was given, rather than the literal that used to be here' );
};

subtest 'a guest of a session joins the NAT bridge, and asks for nothing the session cannot give' => sub {
    my %session = ( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), uri => 'qemu+ssh://runner@hv/session', hv => \%TWO_ADAPTERS );

    my $xml = tuned_xml(%session);
    like( $xml, qr{<interface[ ]type='bridge'>\s*<mac[ ]address='[^']+'/>\s*<source[ ]bridge='virbr0'/>}, 'the NAT interface is on the bridge of the network, through the bridge helper' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)
    unlike( $xml, qr/<source[ ]network=/, 'and names no network of the system daemon, which a session cannot use' );
    like( tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ) ), qr/<source[ ]network='default'/, 'while a guest of the system daemon stays on the network' );

    libvirt_takes( $xml, 'the schema of libvirt takes the domain' );

    like( tuned_xml( %session, mounts => "file=/bogus/disk.qcow2\nfuse=/bogus/fuse\n" ), qr{<source[ ]file='/bogus/disk[.]qcow2'/>}, 'an image file, which the account opens as itself' );
    like( exception { tuned_xml( %session, mounts => "dir=/bogus/share\n" ) },     qr/virtiofs[ ]share.*\#537/,                        'a virtiofs share, which waits on issue #537' );
    like( exception { tuned_xml( %session, mounts => "raw=/dev/sdb\n" ) },         qr/block[ ]device[ ]of[ ]the[ ]host/,               'a block device of the host' );
    like( exception { tuned_xml( %session, mounts => "otherpool=disk-qcow2\n" ) }, qr/pool[ ]otherpool.*only[ ]the[ ]pool[ ]of[ ]its/, 'and a volume of another pool' );
    like( exception { tuned_xml( %session, mounts => "raw=/dev/sdb\n" ) },         qr{system[ ]URI[ ]of[ ].*/system},                  'each says where the guest can be built instead' );
};

# A domain whose share has no virtiofsd is defined, and then does not start,
# with an error from libvirt that does not name the share.
subtest 'a virtiofs share needs a virtiofsd on the hypervisor' => sub {
    my %system = ( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), mounts => "dir=/bogus/share\n" );

    my $xml    = tuned_xml( %system, virtiofsd => 'virtiofsd 1.10.0' );
    my $binary = qr{<binary[ ]path='/usr/libexec/virtiofs-better'/>};
    my $source = qr{<source[ ]dir='/bogus/share'/>};
    like( $xml, qr{<filesystem[ ]type='mount'.*$binary\s*$source}, 'a hypervisor that runs one gets the share' );
    libvirt_takes( $xml, 'and the schema of libvirt takes the domain' );

    my $shares = qr{shares[ ]/bogus/share[ ]over[ ]virtiofs};
    my $cannot = qr{cannot[ ]start[ ]a[ ]virtiofsd};
    like( exception { tuned_xml(%system) },                                                                    qr{$shares.*$cannot.*bin/preflight}, 'one that does not refuses the guest, and says where to look' );
    like( exception { tuned_xml( %system, virtiofsd => 'virtiofsd 1.10.0', shim_allowed => 0 ) },              $cannot,                             'and so does one whose libvirtd may not run the shim' );
    like( tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), mounts => "raw=/dev/sdb\n" ), qr{<source[ ]dev='/dev/sdb'/>},      'while a guest with no share builds there' );
};

# --- The machine type, and the topology that follows from it -----------------
subtest 'a guest is a q35 unless it is configured otherwise' => sub {
    my $default = tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ) );
    like( $default, qr/<type[ ]arch='x86_64'[ ]machine='q35'>hvm<\/type>/, 'q35 by default, for the PCIe topology' );

    # A q35 guest has its interfaces behind root ports that libvirt allocates.
    # Pinning a slot on bus 0 there is either refused or an integrated endpoint
    # with no hotplug slot, and the name no longer follows from it either way.
    unlike( $default, qr/<address[ ]type='pci'[^>]*slot='0x0[34]'/, 'and its interfaces are left for libvirt to place' );

    my $i440fx = tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), config => { machine => 'pc' } );
    like( $i440fx, qr/<type[ ]arch='x86_64'[ ]machine='pc'>hvm<\/type>/, 'a guest can ask for the older machine' );
    like( $i440fx, qr/<address[ ]type='pci'[^>]*slot='0x03'[^>]*\/>/,    'where the slot of the NAT interface is pinned' );
    like( $i440fx, qr/<address[ ]type='pci'[^>]*slot='0x04'[^>]*\/>/,    'and of the bridge one, because the names come from them there' );

    # Pinning a version is how a guest keeps the same device model across a
    # host qemu upgrade, and q35 is a substring of every q35 version.
    my $pinned = tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), config => { machine => 'pc-q35-8.2' } );
    like( $pinned, qr/machine='pc-q35-8[.]2'/, 'a version can be named' );
    unlike( $pinned, qr/<address[ ]type='pci'[^>]*slot='0x0[34]'/, 'and it is still a PCIe machine' );
};

# --- The CPU topology the guest sees ------------------------------------------
#
# libvirt with no <topology> hands qemu one socket for each vCPU.  What libvirt
# reads is the product of the topology against <vcpu>, so these parse the
# domain and check that, rather than look for a line.
subtest 'a guest sees one socket with each vCPU as a core' => sub {
    foreach my $cpus ( 1, 4, 32 ) {
        my $xml = tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), config => { cpus => $cpus } );
        my $dom = Mojo::DOM->new->xml(1)->parse($xml);

        my $topology = $dom->at('domain > cpu > topology');
        ok( $topology, "a guest of $cpus vCPUs has a topology under its cpu" ) or do { diag $xml; next };
        my %t = map { local ($_) = $_; $_ => $topology->attr($_) // 1 } qw{sockets dies cores threads};

        is( $t{sockets},                                      1,                               "$cpus vCPUs: one socket" );
        is( $t{cores},                                        $cpus,                           "$cpus vCPUs: a core for each vCPU" );
        is( $t{threads},                                      1,                               "$cpus vCPUs: no sibling threads, the vCPUs being unpinned" );
        is( $t{sockets} * $t{dies} * $t{cores} * $t{threads}, $dom->at('domain > vcpu')->text, "$cpus vCPUs: the topology adds up to the vcpu count, which libvirt refuses otherwise" );
        is( $dom->at('domain > cpu')->attr('mode'),           'host-passthrough',              "$cpus vCPUs: and the cpu mode is the one configured" );
        libvirt_takes( $xml, "$cpus vCPUs: the schema of libvirt takes the domain" );
    }

    # A socket of no cores is no machine.  The schema refuses it, before
    # libvirt is asked.
    like(
        exception { tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), config => { cpus => 0 } ) },
        qr{/cpus:[ ]0[ ]<[ ]minimum\(1\)},
        'a guest of no vCPUs is refused by the schema of the recipe'
    );
};

# --- Which netplan entry gets the static IP ----------------------------------
# --- The adapters of the guest, and the bridges that they join ---------------

# Each <interface> of a domain, in order, as its type, MAC, source and PCI slot.
sub interfaces ($xml) {
    return map {
        my ($type)   = m{<interface[ ]type='(\w+)'>};
        my ($mac)    = m{<mac[ ]address='([^']+)'/>};
        my ($source) = m{<source[ ](?:network|bridge)='([^']+)'/>};
        my ($slot)   = m{slot='(0x\w+)'};
        [ $type, $mac, $source, $slot // 'none' ];
    } $xml =~ m{(<interface\b.*?</interface>)}g;
}

sub mac_of ($index) { return Trog::HV::Libvirt->guest_mac( 'vm.example.test', $index ) }

# What master rendered for these two guests before dhcp_nics and static_nics,
# from a block with virbr0 and br0, byte for byte.  A block with one bridge in
# each list gives its guests exactly this, so a guest whose block moves to the
# new keys does not change on its next rebuild.
my $ADAPTERS_OF_THE_SYSTEM = <<'XML';
    <interface type='network'>
      <mac address='52:54:00:cb:96:28'/>
      <source network='default'/>
      <model type='virtio'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x03' function='0x0'/>
    </interface>
    <interface type='bridge'>
      <mac address='52:54:00:cf:1d:0e'/>
      <source bridge='br0'/>
      <model type='virtio'/>
      <address type='pci' domain='0x0000' bus='0x00' slot='0x04' function='0x0'/>
    </interface>
XML

my $ADAPTERS_OF_A_SESSION = <<'XML';
    <interface type='bridge'>
      <mac address='52:54:00:cb:96:28'/>
      <source bridge='virbr0'/>
      <model type='virtio'/>
    </interface>
    <interface type='bridge'>
      <mac address='52:54:00:cf:1d:0e'/>
      <source bridge='br0'/>
      <model type='virtio'/>
    </interface>
XML

subtest 'one bridge in each list gives the two adapters that a guest always had' => sub {
    my $between = sub ($xml) { return join( q{}, $xml =~ m{(\N*<interface\b.*?</interface>\n)}g ) };

    my $system = tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), config => { machine => 'pc' } );
    is( $between->($system), $ADAPTERS_OF_THE_SYSTEM, 'on the system URI, the same text as before' );

    my $session = tuned_xml( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ), uri => 'qemu+ssh://runner@hv/session', hv => \%TWO_ADAPTERS );
    is( $between->($session), $ADAPTERS_OF_A_SESSION, 'and on a session' );
};

subtest 'a guest has an adapter on each bridge, dhcp_nics and then static_nics' => sub {
    my %versions = ( libvirt => libvirt( 10, 0, 0 ), qemu => libvirt( 9, 0, 0 ) );

    my $system = tuned_xml(
        %versions,
        config => { machine   => 'pc' },
        hv     => { dhcp_nics => 'virbr0 virbr2', static_nics => 'virbr1 br0', ip_pool_virbr1 => '10.0.0.0/25', gateway_virbr1 => '10.0.0.1', ip_pool_br0 => '192.0.2.0/28', prefix_br0 => 24 },
    );
    is_deeply(
        [ interfaces($system) ],
        [ [ 'network', mac_of(0), 'default', '0x03' ], [ 'bridge', mac_of(1), 'virbr2', '0x04' ], [ 'bridge', mac_of(2), 'virbr1', '0x05' ], [ 'bridge', mac_of(3), 'br0', '0x06' ] ],
        'in that order, the first on the default network, and the MAC and the slot of each from its place'
    ) or diag explain [ interfaces($system) ];

    # An installation whose guests build in a session, and get their
    # addresses on a network of their own.
    my $session = tuned_xml(
        %versions,
        uri => 'qemu+ssh://runner@hv/session',
        hv  => { dhcp_nics => ['virbr0'], static_nics => ['virbr1'], ip_pool_virbr1 => '10.0.0.0/25', gateway_virbr1 => '10.0.0.1' },
    );
    is_deeply(
        [ interfaces($session) ],
        [ [ 'bridge', mac_of(0), 'virbr0', 'none' ], [ 'bridge', mac_of(1), 'virbr1', 'none' ] ],
        'a session joins each bridge through the helper, with no network of the system daemon, from a list that Config::Simple made'
    ) or diag explain [ interfaces($session) ];

  SKIP: {
        my $validate = File::Which::which('virt-xml-validate');
        skip 'no virt-xml-validate here to read the domain', 1 unless $validate;
        my $file = tempdir( CLEANUP => 1 ) . '/domain.xml';
        File::Slurper::Temp::write_text( $file, $system );
        IPC::Run3::run3( [ $validate, $file, 'domain' ], \undef, \my $out, \my $err );
        is( $? >> 8, 0, 'the schema of libvirt takes the domain with four adapters' ) or diag $out, $err;
    }
};

# --- Devices of the hypervisor ------------------------------------------------
#
# libvirt defines a domain that names a device it cannot isolate, and the domain
# then does not start.  So the build refuses each such list, and says what to
# change.
my %GPU = (
    '0000:01:00.0' => { class => 0x0300, iommu_group => 11, group => [ '0000:01:00.0', '0000:01:00.1' ] },
    '0000:01:00.1' => { class => 0x0403, iommu_group => 11, group => [ '0000:01:00.0', '0000:01:00.1' ] },
);

subtest 'a guest gets each PCI device that hostdev names' => sub {
    my $xml = tuned_xml( libvirt => libvirt( 12, 0, 0 ), qemu => libvirt( 10, 2, 1 ), pci => \%GPU, config => { hostdev => '0000:01:00.0 0000:01:00.1' } );

    my $dom  = Mojo::DOM->new->xml(1)->parse($xml);
    my @devs = $dom->find('devices > hostdev')->each;
    is( scalar @devs,              2,     'two devices, as asked' );
    is( $devs[0]->attr('managed'), 'yes', 'and libvirt moves each to vfio-pci and back itself' );
    my @addresses;
    foreach my $dev (@devs) {
        my $address = $dev->at('source > address');
        push @addresses, join( q{,}, @{ $address->attr }{qw{domain bus slot function}} );
    }
    is_deeply(
        \@addresses,
        [ '0x0000,0x01,0x00,0x0', '0x0000,0x01,0x00,0x1' ],
        'at the addresses of the hypervisor'
    );
    libvirt_takes( $xml, 'and the schema of libvirt takes the domain' );

    my $twice = tuned_xml( libvirt => libvirt( 12, 0, 0 ), qemu => libvirt( 10, 2, 1 ), pci => \%GPU, config => { hostdev => '0000:01:00.0 0000:01:00.1 0000:01:00.0' } );
    is( scalar( () = $twice =~ m/<hostdev[ ]/g ), 2, 'an address named twice is one device' );

    my $none = tuned_xml( libvirt => libvirt( 12, 0, 0 ), qemu => libvirt( 10, 2, 1 ), pci => \%GPU );
    unlike( $none, qr/<hostdev/, 'a guest without hostdev gets no device' );
};

subtest 'a device that cannot be isolated is refused before libvirt sees it' => sub {
    my %case = (
        'half of an IOMMU group'     => [ { hostdev => '0000:01:00.0' }, \%GPU,                                                                        qr/shares[ ]IOMMU[ ]group[ ]11[ ]with[ ]0000:01:00[.]1/ ],
        'a device that is not there' => [ { hostdev => '0000:02:00.0' }, \%GPU,                                                                        qr/has[ ]no[ ]PCI[ ]device[ ]there/ ],
        'a hypervisor with no IOMMU' => [ { hostdev => '0000:01:00.0' }, { '0000:01:00.0' => { class => 0x0300, iommu_group => undef, group => [] } }, qr/has[ ]no[ ]IOMMU[ ]group/ ],
    );
    foreach my $name ( sort keys %case ) {
        my ( $config, $pci, $error ) = @{ $case{$name} };
        like( exception { tuned_xml( libvirt => libvirt( 12, 0, 0 ), qemu => libvirt( 10, 2, 1 ), pci => $pci, config => $config ) }, $error, "$name is refused" );
    }

    # The bridge of a group stays with the host, so it need not be named.
    my %bridged = (
        '0000:03:00.0' => { class => 0x0300, iommu_group => 4, group => [ '0000:00:03.0', '0000:03:00.0' ] },
        '0000:00:03.0' => { class => 0x0604, iommu_group => 4, group => [ '0000:00:03.0', '0000:03:00.0' ] },
    );
    my $xml = tuned_xml( libvirt => libvirt( 12, 0, 0 ), qemu => libvirt( 10, 2, 1 ), pci => \%bridged, config => { hostdev => '0000:03:00.0' } );
    is( scalar( () = $xml =~ m/<hostdev[ ]/g ), 1, 'a bridge in the group stays with the host' );

    like(
        exception { tuned_xml( libvirt => libvirt( 12, 0, 0 ), qemu => libvirt( 10, 2, 1 ), pci => \%GPU, uri => 'qemu:///session', config => { hostdev => '0000:01:00.0 0000:01:00.1' } ) },
        qr/hostdev[ ]needs[ ]the[ ]system[ ]URI/,
        'and a session, whose qemu cannot take a device, is refused'
    );
};

Test::NoWarnings::had_no_warnings();

done_testing;

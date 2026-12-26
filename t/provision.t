#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/provision.t - bin/provision: the order it does things in, and the XML it writes

=cut

use Test::More;
use Capture::Tiny qw{capture capture_stdout};
use Test::Fatal   qw{exception};
use IPC::Run3();
use POSIX();
use Time::HiRes();
use File::Temp qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use YAML::XS();
use Test::MockModule qw{strict};
use Pod::Usage();
use Config::Simple();

use FindBin;
use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo
use Trog::HV();
use Provisioner::Cookbook();                                                                         ## no critic (ProhibitUnusedImports) -- loaded so that Test::MockModule has a package to attach to

# Loaded so Test::MockModule has a package to attach to: Trog::HV requires its
# backend lazily, and it is named only as a string below.
use Trog::HV::Libvirt();      ## no critic (ProhibitUnusedImports)
use Trog::HV::OpenStack();    ## no critic (ProhibitUnusedImports)

# These patterns quotemeta a literal on purpose: a fixture string this test
# wrote itself, full of dots and slashes that would otherwise need escaping one
# at a time.  The policy is about production code, where a \Q...\E round
# anything but an interpolated value is usually an accident.
## no critic (RegularExpressions::PreventUselessMetacharacterEscapes)

# No skip_all if the prereqs are missing: a suite that passes because it never
# ran is worse than one that fails.  bin/provision loads Net::OpenSSH::More and
# Net::EmptyPort through Trog::Machine and Trog::Guest, so this explodes and
# tells you the kit is wrong rather than quietly reporting success.
my $script = "$FindBin::Bin/../bin/provision";
require_ok($script) or BAIL_OUT("$script does not load; the install is incomplete");

# --- The interface lives in POD, and pod2usage prints it ----------------------
subtest 'the POD documents the interface' => sub {
    open( my $fh, '>', \my $synopsis ) or die $!;
    Pod::Usage::pod2usage(
        -input    => $script,
        -output   => $fh,
        -exitval  => 'NOEXIT',
        -verbose  => 99,
        -sections => 'SYNOPSIS|OPTIONS',
    );
    close($fh) or die "Could not close the POD read out of $script: $!";
    like( $synopsis, qr/--hypervisor/,             'POD documents --hypervisor' );
    like( $synopsis, qr/--domaindir/,              'POD documents --domaindir' );
    like( $synopsis, qr/--existing/,               'POD documents --existing' );
    like( $synopsis, qr/--dryrun/,                 'POD documents --dryrun' );
    like( $synopsis, qr/--clone-on-nonreusable/,   'POD documents --clone-on-nonreusable' );
    like( $synopsis, qr/--destroy-on-nonreusable/, 'POD documents --destroy-on-nonreusable' );
    like( $synopsis, qr/--die-on-nonreusable/,     'POD documents --die-on-nonreusable' );
    like( $synopsis, qr/DOMAIN/,                   'POD documents the DOMAIN argument' );
};

# pod2usage exits rather than dying, so this has to be a real run.
subtest 'no domain exits with the usage' => sub {
    my $out = q{};
    IPC::Run3::run3( [ $^X, $script ], \undef, \$out, \$out );
    isnt( $?, 0, 'exits non-zero' );
    like( $out, qr/No[ ]domain[ ]passed/, 'saying what was missing' );
    like( $out, qr/Usage:/,               'and printing the usage out of the POD' );
};

# A run that names an option this does not have builds nothing.  --no-config is
# the one that was taken away, and a cron line or a script that still passes it
# would otherwise generate the configuration it asked not to.
subtest 'an option that is not there is refused rather than ignored' => sub {
    my $out = q{};
    IPC::Run3::run3( [ $^X, $script, '--no-config', 'vm.test' ], \undef, \$out, \$out );

    isnt( $?, 0, 'exits non-zero' );
    like( $out, qr/Unknown[ ]option:[ ]no-config/, 'naming the option' );
    like( $out, qr/Usage:/,                        'and printing the usage out of the POD' );
};

# A real run, since pod2usage exits rather than dying.  Safe: the refusal comes
# before any credential is asked for.
subtest 'the nonreusable options say different things, so only one is taken' => sub {
    my $out = q{};
    IPC::Run3::run3( [ $^X, $script, qw{--clone-on-nonreusable --destroy-on-nonreusable --die-on-nonreusable vm.test} ], \undef, \$out, \$out );

    isnt( $?, 0, 'passing more than one exits non-zero' );
    like( $out, qr/say[ ]different[ ]things/, 'saying why' );
    like( $out, qr/Usage:/,                   'and printing the usage out of the POD' );
};

# --- The hypervisor comes off the config, and --hypervisor beats it ----------
#
# Run main() as far as the hypervisor being built and then stop it, so we can
# see what it decided without letting it near a real libvirt or a real ssh.

subtest 'main() resolves the hypervisor before it touches anything' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/vm.example.test";
    File::Slurper::Temp::write_text(
        "$dir/vm.example.test/provision.conf",
        "libvirt_uri=qemu+ssh://root\@confhv/system\nips=203.0.113.10\n"
    );
    File::Slurper::Temp::write_text( "$dir/vm.example.test/users.yaml",  "users: []\n" );
    File::Slurper::Temp::write_text( "$dir/vm.example.test/data.tar.gz", "not really a tarball\n" );

    my $fakebin = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$fakebin/terraform", "#!/bin/sh\nexit 0\n" );
    chmod 0755, "$fakebin/terraform";
    local $ENV{PATH} = "$fakebin:$ENV{PATH}";

    my $no_fleet = tempdir( CLEANUP => 1 ) . '/hypervisors.conf';

    # The config generator runs first now; this test is about what happens
    # after it, so there is nothing for it to generate from.
    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( mkpath      => sub { 1 } );
    $hv_mock->redefine( file_exists => sub { 1 } );

    # no_auto: the modulino is already loaded from bin/provision, and there is
    # no Trog/Bin/Provisioner.pm for MockModule to go looking for.
    my $bin_mock = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );

    # A tripwire in the first thing provision_domain does, so this stops as soon
    # as the hypervisor has been resolved and nothing after it runs.
    $bin_mock->redefine( read_seed => sub { die "far enough\n" } );

    my $run = sub {
        my @args = @_;
        Trog::HV->forget();
        like( exception { Trog::Bin::Provisioner::main( '--hvconf', $no_fleet, @args ) }, qr/\Afar[ ]enough$/m, 'got as far as the hypervisor being built' );
        return Trog::HV->new();
    };

    my $hv = $run->( '--domaindir', $dir, 'vm.example.test' );
    is(
        $hv->uri, 'qemu+ssh://root@confhv/system',
        'libvirt_uri from provision.conf reaches the hypervisor object'
    );
    is( $hv->domain_dir, $dir, '--domaindir does too' );

    # A fleet with one hypervisor in it, so that a name has something to name.
    my $fleet = "$dir/hypervisors.conf";
    File::Slurper::Temp::write_text( $fleet, "[clihv]\nlibvirt_uri=qemu+ssh://root\@clihv/system\n" );

    $hv = $run->(
        '--domaindir', $dir, '--hvconf', $fleet,
        qw{--hypervisor clihv vm.example.test}
    );
    is( $hv->uri,  'qemu+ssh://root@clihv/system', '--hypervisor wins over the config' );
    is( $hv->name, 'clihv',                        'and the guest is built on the one it names' );
};

# --- Adopting the state a hypervisor already had -----------------------------
# --- Adopting what libvirt already has ---------------------------------------
# --- The config generator runs first -----------------------------------------
# The warning the generator prints is the most it can do: it writes
# configuration and destroys nothing, and it runs from cron to take backups.
# This program is the one that asks a hypervisor to clear_guest, so refusing is
# its job.
subtest 'a salvage that came away empty stops the run before anything is destroyed' => sub {

    # The real generator, so this is pinned to the interface it actually
    # publishes.  A defined stub would go on passing after somebody renamed
    # salvage_gaps out from under the caller.
    require "$FindBin::Bin/../bin/new_config";    ## no critic (Modules::RequireBarewordIncludes)
    my $gen = Test::MockModule->new( 'Trog::Provisioner::Config::Generator', no_auto => 1 );

    # Nothing unreadable: every first build of a machine looks like this, and a
    # domain with no guest yet is never salvaged at all.
    $gen->redefine( salvage_gaps => sub { () } );
    is( Trog::Bin::Provisioner::refuse_on_salvage_gaps(0), 1, 'no gaps, no refusal' );

    # A directory that is on the guest and came away empty.
    $gen->redefine(
        salvage_gaps => sub {
            return ( 'vm.test' => [ { recipe => 'redis', remote => '/var/lib/redis' } ] );
        }
    );

    my $why = exception { Trog::Bin::Provisioner::refuse_on_salvage_gaps(0) };
    like( $why, qr/Refusing[ ]to[ ]rebuild/,                            'it refuses' );
    like( $why, qr{redis[ ]read[ ]nothing[ ]out[ ]of[ ]/var/lib/redis}, 'naming the recipe and the path' );
    like( $why, qr/vm[.]test/,                                          'and the domain it was on' );
    like( $why, qr/--salvage-gaps-ok/,                                  'and the way past it' );

    # Said out loud, and then allowed, because somebody typed the flag.
    my @said;
    my $ok = do {
        local $SIG{__WARN__} = sub { push( @said, $_[0] ) };
        Trog::Bin::Provisioner::refuse_on_salvage_gaps(1);
    };
    is( $ok, 1, 'the override lets it through' );
    like( join( q{}, @said ), qr{redis[ ]read[ ]nothing[ ]out[ ]of[ ]/var/lib/redis}, 'still saying what is being lost' );
};

# It used to stop after clearing the guest and after rendering the XML -- what
# clear_guest and provision_guest do now -- so a dry run annihilated the domain,
# deleted both its volumes, made a fresh disk and a seed, and then reported that
# it had applied nothing.
# A dry run of a guest that does not exist yet.
#
# The one above mocks domain_exists true, so the case a first build is actually
# in never ran.  bin/provision asked the backend how to reach the address
# would_provision handed back -- and a cloud looks a guest up by name, so for one
# that does not exist that was a die rather than an address.  libvirt hid it by
# handing the placeholder straight back.  main() throws the address away on a dry
# run either way.
subtest 'a dry run of a guest that is not there yet' => sub {
    my $hv  = Test::MockModule->new('Trog::HV::OpenStack');
    my $bin = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    my $loc = Test::MockModule->new('Trog::Local');

    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/vm.test";
    File::Slurper::Temp::write_text( "$dir/vm.test/key.rsa",     "PRIVATE\n" );
    File::Slurper::Temp::write_text( "$dir/vm.test/key.rsa.pub", "ssh-rsa AAAA nobody\n" );
    File::Slurper::Temp::write_text( "$dir/vm.test/rsyncd.conf", "list = no\n" );
    File::Slurper::Temp::write_text( "$dir/vm.test/users.yaml",  "users:\n  - name: someadmin\n" );

    $hv->redefine( domain_dir    => sub { $dir } );
    $hv->redefine( domain_exists => sub { 0 } );
    $hv->redefine( describe      => sub { 'the cloud' } );
    fetchable( $loc, [] );

    # If anything asks, that is the bug: there is no guest to ask about.
    my $asked = 0;
    $hv->redefine( guest_ssh_ip => sub { $asked++; die "There is no guest called 'vm.test'\n" } );

    Trog::HV->forget();

    # Called for what it leaves behind: the instance that the code under test gets.
    Trog::HV->new( cloud => 'testcloud', domain_dir => $dir );

    my $config = Config::Simple->new( syntax => 'simple' );
    for my $item (
        (
            [ domain        => 'vm.test' ],   [ contact_email => 'nobody@vm.test' ],
            [ admin_user    => 'someadmin' ], [ transfer_ip   => '192.0.2.49' ],
            [ transfer_user => 'someadmin' ], [ transfer_port => 22 ],
        )
    ) {
        $config->param( @{$item}[ 0, 1 ] );
    }

    my ($user) = quietly( sub { Trog::Bin::Provisioner::provision_domain( config => $config, domain => 'vm.test', dryrun => 1 ) } );

    is( $asked, 0,           'nothing asked the cloud how to reach a guest it has not built' );
    is( $user,  'someadmin', 'and the dry run came back rather than dying' );

    Trog::HV->forget();
};

subtest 'a dry run applies nothing' => sub {
    my @applied;
    my $hv  = Test::MockModule->new('Trog::HV::Libvirt');
    my $bin = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    my $loc = Test::MockModule->new('Trog::Local');

    # Everything that reaches past the domain directory, named so a failure says
    # which one it was rather than that a mock died.
    $hv->redefine( domain_exists     => sub { 1 } );
    $hv->redefine( annihilate_domain => sub { push( @applied, 'annihilate_domain' ); 1 } );
    $hv->redefine( delete_volume     => sub { push( @applied, 'delete_volume' );     1 } );
    $hv->redefine( create_disk       => sub { push( @applied, 'create_disk' );       1 } );
    $hv->redefine( cloudinit_iso     => sub { push( @applied, 'cloudinit_iso' );     1 } );
    $hv->redefine( define_domain     => sub { push( @applied, 'define_domain' );     1 } );
    $hv->redefine( write_text        => sub { push( @applied, 'write_text' );        1 } );
    $hv->redefine( put_file          => sub { push( @applied, 'put_file' );          1 } );
    $hv->redefine( run_sudo          => sub { push( @applied, 'run_sudo' );          0 } );
    fetchable( $loc, [] );

    # The parts a dry run is supposed to do, faked out so the run reaches the end.
    $hv->redefine( lease_nic => sub { 'virbr0' } );
    $hv->redefine( virbr_ip  => sub { '192.168.122.1' } );
    $hv->redefine( sshd_port => sub { 22 } );
    $hv->redefine( guest_mac => sub { '52:54:00:aa:bb:cc' } );
    $hv->redefine( lease_ip  => sub { '192.168.122.50' } );
    $hv->redefine( is_local  => sub { 1 } );
    $hv->redefine( describe  => sub { 'the hypervisor' } );

    my $dir = tempdir( CLEANUP => 1 );
    $hv->redefine( domain_dir => sub { $dir } );
    mkdir "$dir/vm.test";

    # A key that is already there, which a dry run must not replace: the guest
    # that is up has its public half.
    File::Slurper::Temp::write_text( "$dir/vm.test/key.rsa",     "PRIVATE\n" );
    File::Slurper::Temp::write_text( "$dir/vm.test/key.rsa.pub", "ssh-rsa AAAA nobody\n" );
    File::Slurper::Temp::write_text( "$dir/vm.test/rsyncd.conf", "list = no\n" );
    File::Slurper::Temp::write_text( "$dir/vm.test/users.yaml",  "users:\n  - name: someadmin\n" );

    my $config = Config::Simple->new( syntax => 'simple' );
    for my $item (
        (
            [ domain      => 'vm.test' ],     [ contact_email => 'nobody@vm.test' ],
            [ ips         => '192.0.2.9' ],   [ gateway       => '192.0.2.254' ],
            [ resolvers   => '192.0.2.254' ], [ admin_user    => 'someadmin' ],
            [ size        => 21474836480 ],   [ cpus          => 2 ],           [ memory        => 4096 ],
            [ transfer_ip => '192.0.2.49' ],  [ transfer_user => 'someadmin' ], [ transfer_port => 22 ],
        )
    ) {
        $config->param( @{$item}[ 0, 1 ] );
    }

    quietly( sub { Trog::Bin::Provisioner::provision_domain( config => $config, domain => 'vm.test', dryrun => 1 ) } );

    is_deeply( \@applied, [], 'nothing outside the domain directory was touched' )
      or diag "applied: @applied";
    is( File::Slurper::read_text("$dir/vm.test/key.rsa"), "PRIVATE\n", 'the existing key is still the existing key' );
};

# A provision.conf in a directory of its own, holding %params, and its path.
my sub conf (%params) {
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/provision.conf", join( '', map { "$_=$params{$_}\n" } sort keys %params ) );
    return "$dir/provision.conf";
}

# The unit half of this -- every disk knob against every libvirt version -- is
# t/Provisioner-Recipe-vm.t.  What is left here is the integration claim: that a
# real provision still reaches the recipe, and that what bin/new_config wrote
# beside the domain is what ends up in the seed.
subtest 'a real provision reaches the vm recipe with what new_config wrote' => sub {
    my @applied;
    my $hv  = Test::MockModule->new('Trog::HV::Libvirt');
    my $loc = Test::MockModule->new('Trog::Local');

    my %seeded;
    $hv->redefine( domain_exists => sub { 0 } );

    # No domain yet, so no uuid to carry: the XML leaves the element out and
    # libvirt mints one, which is what a first build has always done.
    $hv->redefine( domain_uuid   => sub { undef } );
    $hv->redefine( delete_volume => sub { 1 } );
    $hv->redefine( pool          => sub { 1 } );
    $hv->redefine( base_image    => sub { '/bogus/pool/baseimage-qcow2' } );
    $hv->redefine( create_disk   => sub { '/bogus/pool/vm.test-qcow2' } );
    $hv->redefine( static_nics   => sub { ('br0') } );
    $hv->redefine( lease_nic     => sub { 'virbr0' } );
    $hv->redefine( has_tpm       => sub { 0 } );
    $hv->redefine( guest_mac     => sub { '52:54:00:aa:bb:cc' } );
    $hv->redefine( lease_ip      => sub { '192.168.122.50' } );

    # A guest never built before holds no lease to release.
    $hv->redefine( lease_ips            => sub { () } );
    $hv->redefine( is_local             => sub { 1 } );
    $hv->redefine( describe             => sub { 'the hypervisor' } );
    $hv->redefine( virbr_ip             => sub { '192.168.122.1' } );
    $hv->redefine( libvirt_version      => sub { 10_000_000 } );
    $hv->redefine( qemu_version         => sub { 9_000_000 } );
    $hv->redefine( pool_takes_direct_io => sub { 1 } );
    $hv->redefine( pool_fstype          => sub { 'ext4' } );
    $hv->redefine( write_text           => sub { push( @applied, 'write_text' ); 1 } );
    $hv->redefine( put_file             => sub { push( @applied, 'put_file' ); 1 } );
    $hv->redefine( run_sudo             => sub { push( @applied, 'run_sudo' ); 0 } );
    $hv->redefine( define_domain        => sub { push( @applied, 'define_domain' ); 1 } );
    $hv->redefine( cloudinit_iso        => sub { my ( undef, undef, %f ) = @_; %seeded = %f; return '/bogus/pool/seed.iso' } );
    my @authorized;
    fetchable( $loc, \@authorized );

    my $dir = tempdir( CLEANUP => 1 );
    $hv->redefine( domain_dir => sub { $dir } );
    mkdir "$dir/vm.test";

    # What bin/new_config leaves beside a domain, which is all this program
    # reads now.  Deliberately recognisable, so that finding it in the seed says
    # it came off disk rather than being rebuilt here.
    my %wrote = (
        'user-data'      => "#cloud-config\nfqdn: vm.test\n",
        'meta-data'      => "instance-id: vm.test\n",
        'network-config' => "network:\n  version: 1\n",
        'key.rsa.pub'    => "ssh-rsa AAAA nobody\n",
        'rsyncd.conf'    => "list = no\n",
    );
    for my $key ( keys %wrote ) { File::Slurper::Temp::write_text( "$dir/vm.test/$key", $wrote{$key} ); }

    my $config = Config::Simple->new(
        conf(
            domain     => 'vm.test',   memory => 2048, cpus => 2,
            size       => 42949672960, image  => 'https://example.test/img',
            admin_user => 'someadmin', distro => 'ubuntu',
        )
    );

    my ( $user, $ip ) = quietly( sub { Trog::Bin::Provisioner::provision_domain( config => $config, domain => 'vm.test' ) } );

    is_deeply(
        \%seeded,
        { map { $_ => $wrote{$_} } qw{user-data meta-data network-config} },
        'the seed is the three files new_config wrote, unaltered'
    );

    my $xml = File::Slurper::read_text("$dir/vm.test/domain.xml");
    like( $xml, qr{<name>vm\.test</name>},                    'the vm recipe wrote the domain XML' );
    like( $xml, qr{<source[ ]file='/bogus/pool/seed\.iso'/>}, 'naming the seed it just made' );
    unlike( $xml, qr/\[%/, 'with nothing of the template left in it' );

    ok( ( grep { $_ eq 'define_domain' } @applied ), 'and the domain was defined from it' );
    is_deeply(
        \@authorized,
        [ [ 'vm.test', "$dir/vm.test", 'ssh-rsa AAAA nobody' ] ],
        "the guest's key was authorized on the machine holding the payload, for the rsync modules of the domain and nothing else"
    );

    is( $user, 'someadmin',      'the admin user comes back' );
    is( $ip,   '192.168.122.50', 'with the address the guest leased' );
};

subtest 'a rebuild releases the leases the guests before it held' => sub {
    my @applied;
    my $hv  = Test::MockModule->new('Trog::HV::Libvirt');
    my $loc = Test::MockModule->new('Trog::Local');

    # A guest already there, and two leases on file for its MAC: the one it has,
    # and one an earlier rebuild left behind.  Measured on a hypervisor: a
    # rebuilt guest keeps its MAC and still gets a new address, and dnsmasq keeps the
    # old lease until it expires.
    $hv->redefine( domain_exists => sub { 1 } );

    # About leases, not about whether the rebuild may destroy the guest.
    $hv->redefine( rebuild_destroys_guest => sub { 0 } );
    $hv->redefine( domain_uuid            => sub { '35341952-6f2b-457a-a882-80f6c47e2d2c' } );
    $hv->redefine( annihilate_domain      => sub { push( @applied, 'annihilate_domain' ); 1 } );
    $hv->redefine( lease_ips              => sub { qw{192.168.122.97 192.168.122.96} } );
    $hv->redefine( release_dhcp_lease     => sub { push( @applied, "release $_[1]" ); 1 } );
    $hv->redefine( define_domain          => sub { push( @applied, 'define_domain' ); 1 } );
    $hv->redefine( delete_volume          => sub { 1 } );
    $hv->redefine( pool                   => sub { 1 } );
    $hv->redefine( base_image             => sub { '/bogus/pool/baseimage-qcow2' } );
    $hv->redefine( create_disk            => sub { '/bogus/pool/vm.test-qcow2' } );
    $hv->redefine( static_nics            => sub { ('br0') } );
    $hv->redefine( lease_nic              => sub { 'virbr0' } );
    $hv->redefine( has_tpm                => sub { 0 } );
    $hv->redefine( guest_mac              => sub { '52:54:00:aa:bb:cc' } );
    $hv->redefine( lease_ip               => sub { '192.168.122.98' } );
    $hv->redefine( is_local               => sub { 1 } );
    $hv->redefine( describe               => sub { 'the hypervisor' } );
    $hv->redefine( virbr_ip               => sub { '192.168.122.1' } );
    $hv->redefine( libvirt_version        => sub { 10_000_000 } );
    $hv->redefine( qemu_version           => sub { 9_000_000 } );
    $hv->redefine( pool_takes_direct_io   => sub { 1 } );
    $hv->redefine( pool_fstype            => sub { 'ext4' } );
    $hv->redefine( write_text             => sub { 1 } );
    $hv->redefine( put_file               => sub { 1 } );
    $hv->redefine( run_sudo               => sub { 0 } );
    $hv->redefine( cloudinit_iso          => sub { '/bogus/pool/seed.iso' } );
    fetchable( $loc, [] );

    my $dir = tempdir( CLEANUP => 1 );
    $hv->redefine( domain_dir => sub { $dir } );
    mkdir "$dir/vm.test";
    for my $item ( [ 'user-data', "#cloud-config\n" ], [ 'meta-data', "instance-id: vm.test\n" ], [ 'network-config', "network:\n  version: 1\n" ], [ 'key.rsa.pub', "ssh-rsa AAAA nobody\n" ], [ 'rsyncd.conf', "list = no\n" ] ) { File::Slurper::Temp::write_text( "$dir/vm.test/$item->[0]", $item->[1] ); }

    my $config = Config::Simple->new(
        conf(
            domain     => 'vm.test',   memory => 2048, cpus => 2,
            size       => 42949672960, image  => 'https://example.test/img',
            admin_user => 'someadmin', distro => 'ubuntu',
        )
    );

    quietly( sub { Trog::Bin::Provisioner::provision_domain( config => $config, domain => 'vm.test' ) } );

    is_deeply(
        [ grep { $_ eq 'annihilate_domain' || m/\Arelease[ ]/ || $_ eq 'define_domain' } @applied ],
        [ 'annihilate_domain', 'release 192.168.122.97', 'release 192.168.122.96', 'define_domain' ],
        'every lease the MAC held is released, after the old guest is gone and before the new one is defined'
    ) or diag "applied: @applied";
};

# Everything a provision_domain needs to reach the end, so the two subtests
# below differ in one thing: the answer the backend gives about rolling back.
sub rebuild_answering {
    my (%answers) = @_;

    my %seen = ( snapshots => [], cleared => {}, asked => [], cloned => [], uuid_asked => 0, checked => [] );
    my $hv   = Test::MockModule->new('Trog::HV::Libvirt');
    my $loc  = Test::MockModule->new('Trog::Local');

    # A case that expects the run to die reads what was seen through this.
    $answers{seen_into}{seen} = \%seen if $answers{seen_into};

    $hv->redefine(
        check_user_data => sub {
            push @{ $seen{checked} }, $_[1];
            die "the backend will not take this seed\n" if $answers{seed_refused};
            return 1;
        }
    );

    # The identity the rebuild has to carry forward.  A domain that is kept
    # rather than undefined keeps its uuid, and libvirt refuses to redefine it
    # under any other -- so this being asked for, and reaching the XML, is the
    # difference between a rebuild and "domain already exists with uuid".
    $hv->redefine(
        domain_uuid => sub {
            $seen{uuid_asked}++;
            return '35341952-6f2b-457a-a882-80f6c47e2d2c';
        }
    );

    $hv->redefine( rollback_possible => sub { my ( undef, undef, %o ) = @_; push @{ $seen{asked} }, $o{capacity}; return $answers{rollback_possible} } );
    $hv->redefine(
        create_snapshot => sub {
            my ( undef, undef, $n, %o ) = @_;
            push @{ $seen{snapshots} }, { name => $n, disk_only => $o{disk_only}, leave_down => $o{leave_down} };
            return 1;
        }
    );
    $hv->redefine( clear_guest => sub { my ( undef, undef, %o ) = @_; %{ $seen{cleared} } = %o; return 1 } );

    $hv->redefine( domain_exists => sub { 1 } );

    # Off unless a case asks for it, or every subtest about something else stops
    # to ask too.
    $hv->redefine( rebuild_destroys_guest => sub { $answers{destroys} ? 1 : 0 } );

    # Undef is a copy that did not happen, which the caller must not rebuild over.
    $hv->redefine(
        clone_guest_disk => sub {
            push @{ $seen{cloned} }, $_[1];
            return $answers{clone_fails} ? undef : '/bogus/pool/vm.test.bak-qcow2';
        }
    );
    $hv->redefine( define_domain        => sub { 1 } );
    $hv->redefine( pool                 => sub { 1 } );
    $hv->redefine( base_image           => sub { '/bogus/pool/baseimage-qcow2' } );
    $hv->redefine( create_disk          => sub { '/bogus/pool/vm.test-qcow2' } );
    $hv->redefine( cloudinit_iso        => sub { '/bogus/pool/seed.iso' } );
    $hv->redefine( static_nics          => sub { ('br0') } );
    $hv->redefine( lease_nic            => sub { 'virbr0' } );
    $hv->redefine( has_tpm              => sub { 0 } );
    $hv->redefine( guest_mac            => sub { '52:54:00:aa:bb:cc' } );
    $hv->redefine( lease_ip             => sub { '192.168.122.50' } );
    $hv->redefine( is_local             => sub { 1 } );
    $hv->redefine( describe             => sub { 'the hypervisor' } );
    $hv->redefine( virbr_ip             => sub { '192.168.122.1' } );
    $hv->redefine( libvirt_version      => sub { 10_000_000 } );
    $hv->redefine( qemu_version         => sub { 9_000_000 } );
    $hv->redefine( pool_takes_direct_io => sub { 1 } );
    $hv->redefine( pool_fstype          => sub { 'ext4' } );
    $hv->redefine( write_text           => sub { 1 } );
    $hv->redefine( put_file             => sub { 1 } );
    $hv->redefine( run_sudo             => sub { 0 } );
    fetchable( $loc, [] );

    my $dir = tempdir( CLEANUP => 1 );
    $hv->redefine( domain_dir => sub { $dir } );
    mkdir "$dir/vm.test";
    for my $item ( [ 'user-data', "#cloud-config\n" ], [ 'meta-data', "instance-id: vm.test\n" ], [ 'network-config', "network:\n  version: 1\n" ], [ 'key.rsa.pub', "ssh-rsa AAAA nobody\n" ], [ 'rsyncd.conf', "list = no\n" ] ) { File::Slurper::Temp::write_text( "$dir/vm.test/$item->[0]", $item->[1] ); }

    my $config = Config::Simple->new(
        conf(
            domain     => 'vm.test',   memory => 2048, cpus => 2,
            size       => 42949672960, image  => 'https://example.test/img',
            admin_user => 'someadmin', distro => 'ubuntu',
        )
    );

    my $said = capture_stdout { Trog::Bin::Provisioner::provision_domain( config => $config, domain => 'vm.test', nonreusable => $answers{nonreusable} ) };
    return ( $said, \%seen );
}

subtest 'a rebuild that can be rolled back is snapshotted before it happens' => sub {
    my ( $said, $seen ) = rebuild_answering( rollback_possible => 1 );

    is( scalar @{ $seen->{snapshots} }, 1, 'a rollback point was taken' );
    like( $seen->{snapshots}[0]{name}, qr/\A before-reprovision- \d{4}-\d{2}-\d{2}-\d{6} \z/, 'named for what it is and when it was taken' );

    # The size this build is asking for, which is what decides whether the disk
    # the snapshot lives in can be kept at all.
    is( $seen->{asked}[0],           42949672960, 'the backend was asked about the size being built' );
    is( $seen->{cleared}{keep_disk}, 1,           'and told to keep the disk the snapshot is inside' );

    like( $said, qr{bin/restore [ ] --name [ ] before-reprovision}, 'and the operator is told how to go back' );

    # Disk only, which is what takes a libvirt guest down -- and a snapshot of a
    # running domain that carries no memory is refused outright, error 84.  The
    # guest is about to be rebuilt, so there is no memory here worth writing.
    ok( $seen->{snapshots}[0]{disk_only},  'the rollback point is asked for disk-only, which is the only kind libvirt takes here' );
    ok( $seen->{snapshots}[0]{leave_down}, 'and asked to leave the guest down, the rebuild being about to take it apart anyway' );

    # Keeping the disk means leaving the domain defined, and libvirt binds a
    # name to a uuid: a rebuild that writes XML without the one it already has
    # is refused with "domain already exists with uuid", which is where this
    # came from.  Measured on a hypervisor, twice.
    ok( $seen->{uuid_asked}, 'and the uuid it is already bound to is asked for, to be carried into the new XML' );
};

subtest 'a seed the backend cannot send stops the run before the guest is touched' => sub {
    my ( undef, $seen ) = rebuild_answering( rollback_possible => 1 );
    is_deeply( $seen->{checked}, ["#cloud-config\n"], 'the backend is asked about the seed that the guest would get' );

    my %into;
    my $refused = exception { rebuild_answering( rollback_possible => 1, seed_refused => 1, seen_into => \%into ) };
    like( $refused, qr/will[ ]not[ ]take[ ]this[ ]seed/, 'a seed it refuses stops the run, with its reason' );
    is_deeply( $into{seen}{snapshots}, [], 'before a snapshot, which shuts a cloud guest down' );
    is_deeply( $into{seen}{cleared},   {}, 'and before the guest is cleared' );
};

subtest 'a rebuild that cannot be rolled back is not snapshotted, and says so by saying nothing' => sub {
    my ( $said, $seen ) = rebuild_answering( rollback_possible => 0 );

    # A snapshot here would be taken inside a disk that is about to be deleted,
    # which is worse than not taking one: it reads as a rollback that exists.
    is_deeply( $seen->{snapshots}, [], 'nothing was snapshotted, so nothing stopped the guest for one either' );
    is( $seen->{cleared}{keep_disk}, q{}, 'and the disk goes, the way it always did' );
    unlike( $said, qr{bin/restore}, 'with no rollback offered that would not be there' );
};

subtest 'a rebuild that would destroy the guest stops, unless it is told not to' => sub {

    # Nothing answers under prove, so this falls to the no-tty rule rather than
    # to a prompt.
    my $refused = exception { rebuild_answering( rollback_possible => 0, destroys => 1 ) };
    like( $refused, qr/Refusing[ ]to[ ]rebuild[ ]vm[.]test/, 'with nobody there to ask, it refuses rather than asking' );
    like( $refused, qr/--destroy-on-nonreusable/,            'and names the way past it' );

    my ( $said, $seen ) = rebuild_answering(
        rollback_possible => 0,
        destroys          => 1,
        nonreusable       => $Trog::Bin::Provisioner::NONREUSABLE{destroy},
    );
    like( $said, qr/Rebuilding[ ]vm[.]test[ ]destroys[ ]it/, 'told to destroy it, it says so out loud first' );
    is( $seen->{cleared}{keep_disk}, q{}, 'and goes on to clear the guest, which is what being told that means' );

    my $stopped = exception {
        rebuild_answering(
            rollback_possible => 0,
            destroys          => 1,
            nonreusable       => $Trog::Bin::Provisioner::NONREUSABLE{stop},
        );
    };
    like( $stopped, qr/Refusing[ ]to[ ]rebuild/, 'and told to refuse, it refuses without asking anybody' );
};

subtest 'asked to copy the disk aside, it copies before it destroys' => sub {
    my ( $said, $seen ) = rebuild_answering(
        rollback_possible => 0,
        destroys          => 1,
        nonreusable       => $Trog::Bin::Provisioner::NONREUSABLE{clone},
    );

    is_deeply( $seen->{cloned}, ['vm.test'], 'the backend was asked to copy the disk aside' );
    like( $said, qr/Copied[ ]vm[.]test's[ ]disk[ ]aside/, 'and says where the copy went' );
    like( $said, qr/nothing[ ]removes[ ]that/,            'and that nothing will clean it up for them' );
    is( $seen->{cleared}{keep_disk}, q{}, 'and only then is the guest cleared' );

    # A copy that did not happen must not be rebuilt over.
    my $refused = exception {
        rebuild_answering(
            rollback_possible => 0,
            destroys          => 1,
            clone_fails       => 1,
            nonreusable       => $Trog::Bin::Provisioner::NONREUSABLE{clone},
        );
    };
    like( $refused, qr/Could[ ]not[ ]copy[ ]vm[.]test's[ ]disk[ ]aside/, 'a copy that failed stops the rebuild' );
};

subtest 'a domain directory with no recipes is built as it stands' => sub {
    my $dir = tempdir( CLEANUP => 1 );

    my $out = quietly(
        sub {
            Trog::Bin::Provisioner::generate_config( 'vm.example.test', { domain_dir => $dir } );
        }
    );
    is( $out, 0, 'nothing to generate from, so nothing was generated' );
};
subtest 'the outbound adapter is found by MAC, not by name' => sub {
    my $mac = '52:54:00:AA:BB:CC';

    # A hypervisor whose guests have a lease and then an address, as most do.
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( static_nics => sub { ('br0') } );

    # cloud-init writes the MAC it matched on, so the entry identifies itself
    # whatever the guest ended up calling it.
    my $renamed = {
        network => {
            ethernets => {
                eth9   => { match => { macaddress => '52:54:00:11:22:33' }, addresses => ['10.0.0.1/24'] },
                wibble => { match => { macaddress => lc $mac },             addresses => ['203.0.113.1/24'] },
            }
        }
    };
    is(
        Trog::Bin::Provisioner::primary_adapter( $renamed, $mac ), 'wibble',
        'found by MAC even under a name nothing would have guessed'
    );

    is(
        Trog::Bin::Provisioner::primary_adapter( $renamed, uc $mac ), 'wibble',
        'and case does not matter'
    );

    # A guest from before any of this has no match stanza; fall back to the name.
    my $old = {
        network => {
            ethernets => {
                ens3 => { addresses => [] },
                ens4 => { addresses => ['203.0.113.1/24'] },
            }
        }
    };
    is(
        Trog::Bin::Provisioner::primary_adapter( $old, $mac ), 'ens4',
        'an older guest falls back to the derived name'
    );

    # Nothing matching at all is an error that says what it looked for.
    my $neither = { network => { ethernets => { enp0s9 => { addresses => [] } } } };
    my $err     = exception { Trog::Bin::Provisioner::primary_adapter( $neither, $mac ) };
    like( $err, qr/Could[ ]not[ ]find[ ]the[ ]outbound[ ]adapter/, 'otherwise it says so' );
    like( $err, qr/enp0s9/,                                        'listing what the guest does have' );

    like( exception { Trog::Bin::Provisioner::primary_adapter( {}, $mac ) }, qr/No[ ]ethernets[ ]at[ ]all/, 'and a netplan with no ethernets is its own error' );
};

# A guest that answers what netplan it has, and takes a new one.
{

    package Test::NetplanGuest;
    sub new          ( $class, $netplan )   { return bless { netplan => $netplan, put => [] }, $class }
    sub capture_sudo ( $self, @argv )       { push @{ $self->{asked} }, join( q{ }, @argv );                                 return $argv[0] eq 'cat' ? YAML::XS::Dump( $self->{netplan} ) : q{} }
    sub put_file     ( $self, $from, $, % ) { push @{ $self->{put} },   YAML::XS::Load( File::Slurper::read_binary($from) ); return 1 }
}

subtest 'the addresses of a domain go on the adapter of the first static bridge' => sub {
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    my @macs;
    $hv->redefine( guest_mac      => sub ( $self, $domain, $index ) { push @macs, $index; return "52:54:00:00:00:0$index" } );
    $hv->redefine( address_index  => sub { 2 } );
    $hv->redefine( address_nic    => sub { 'virbr1' } );
    $hv->redefine( address_prefix => sub ( $self, $nic, $address ) { return $nic eq 'virbr1' ? 26 : 0 } );

    my $netplan = { network => { ethernets => { ens5 => { match => { macaddress => '52:54:00:00:00:02' }, addresses => ['10.0.0.5/24'] }, ens3 => { match => { macaddress => '52:54:00:00:00:00' } } } } };
    my $guest   = Test::NetplanGuest->new($netplan);
    my $dir     = tempdir( CLEANUP => 1 );
    mkdir "$dir/web.test";
    my $config = { ips => '10.0.0.9' };
    my %args   = ( guest => $guest, hv => Trog::HV->new(), domain_dir => $dir, domain => 'web.test', built_for => 'host.test' );

    my $param = Test::MockModule->new('Config::Simple');
    $param->redefine( param => sub ( $self, $key ) { return $self->{$key} // () } );
    quietly( sub { Trog::Bin::Provisioner::merge_guest_addresses( %args, config => bless( {%$config}, 'Config::Simple' ) ) } );
    is_deeply( \@macs,                                                [2],                              'the MAC of the adapter whose address is the address of the guest' );
    is_deeply( $guest->{put}[0]{network}{ethernets}{ens5}{addresses}, [ '10.0.0.5/24', '10.0.0.9/26' ], 'which gets the address of the domain beside its own, with the prefix of the network of its bridge' );

    my $none = Test::NetplanGuest->new($netplan);
    is( Trog::Bin::Provisioner::merge_guest_addresses( %args, guest => $none, config => bless( {}, 'Config::Simple' ) ), 1, 'a domain with no address changes nothing' );
    ok( !$none->{asked}, 'and does not ask the guest' );

    $hv->redefine( address_index => sub { undef } );
    like(
        exception { Trog::Bin::Provisioner::merge_guest_addresses( %args, config => bless( {%$config}, 'Config::Simple' ) ) },
        qr/names[ ]no[ ]static_nics/,
        'and an address with no static adapter to put it on is refused'
    );
};

# What a reprovision did, without doing any of it: which machine it connected
# to, with whose key, and what it asked the hypervisor to destroy on the way.
my sub layered (%params) {
    my ( $domain, $reuse, $depends ) = @params{qw{domain reuse depends}};

    my $dir  = tempdir( CLEANUP => 1 );
    my %seen = ( cleared => [] );

    # The key each guest is opened with, on disk -- which is what a domain built
    # before there was a store still has.  Trog::Guest->key_path hands back the
    # file when there is one, and that is the case this subtest is about.
    foreach my $d ( grep { defined } $domain, $depends ) {
        mkdir "$dir/$d";
        File::Slurper::Temp::write_text( "$dir/$d/key.rsa", "PRIVATE\n" );
    }

    my $hv    = Test::MockModule->new('Trog::HV::Libvirt');
    my $bin   = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    my $guest = Test::MockModule->new('Trog::Guest');

    $hv->redefine( domain_dir  => sub { $dir } );
    $hv->redefine( guest_mac   => sub { '52:54:00:aa:bb:cc' } );
    $hv->redefine( clear_guest => sub { push( @{ $seen{cleared} }, $_[1] ); 1 } );

    # Left fatal rather than mocked to an answer.  A domain being layered onto
    # another's guest has no lease and no server of its own, so either question
    # is one with no answer, and the address is already in hand.
    $hv->redefine( lease_ip     => sub { die "went looking for a lease\n" } );
    $hv->redefine( guest_ssh_ip => sub { die "asked the hypervisor where to connect\n" } );

    $guest->redefine(
        new => sub {
            my ( $class, %guest_args ) = @_;
            @seen{qw{host key}} = @guest_args{qw{host key_path}};
            return bless {}, $class;
        }
    );
    $guest->redefine( put_file    => sub { 1 } );
    $guest->redefine( capture_cmd => sub { q{} } );

    # The guest-side work has subtests of its own; this is about which machine
    # that work is aimed at.
    $bin->redefine( read_seed             => sub { () } );
    $bin->redefine( authorize_guest_key   => sub { $seen{authorized} = $_[0]; 1 } );
    $bin->redefine( refresh_cloud_init    => sub { 1 } );
    $bin->redefine( merge_guest_addresses => sub { 1 } );
    $bin->redefine( place_guest_secrets   => sub { $seen{finished} = 1; 1 } );

    my $config = Config::Simple->new( conf( domain => $domain, admin_user => 'someadmin' ) );
    ( @seen{qw(user returned)} ) = quietly( sub { Trog::Bin::Provisioner::provision_domain( config => $config, domain => $domain, reuse => $reuse, reuser => 'someadmin', depends => $depends ) } );

    return %seen;
}

# Reusing a guest means provisioning onto one that is already up, which is how a
# shared host gets built: bar.test is layered onto the guest depends_on named
# rather than being given one of its own.  So $domain is not always the machine,
# and the two things that follow from that are what these check -- which address
# is connected to, and whether clearing $domain takes the target away with it.

subtest 'a domain layered onto the guest built for another' => sub {
    my %seen = layered( domain => 'bar.test', reuse => '192.168.122.50', depends => 'foo.test' );

    # foo.test's guest is the machine; bar.test has none, which is the whole
    # point of depending on one.  Deriving the address from bar.test's own MAC
    # asked for a lease that cannot exist -- and on OpenStack, for a server of
    # that name, which does not either.
    is( $seen{host}, '192.168.122.50', 'is reached where provisioning that one left it' );
    like( $seen{key}, qr{/foo[.]test/key[.]rsa\z}, "and opened with that guest's own key" );
    is( $seen{authorized}, 'foo.test', 'whose key is the one let in to fetch the payload of this domain, because the guest of foo.test fetches it' );

    is_deeply( $seen{cleared}, ['bar.test'], "any VM still standing under this domain's own name is taken away" );
    ok( $seen{finished}, 'and the reprovision runs to the end' );
    is( $seen{returned}, '192.168.122.50', 'handing back where the guest is' );
};

subtest 'a domain reprovisioned onto a guest of its own' => sub {
    my %seen = layered( domain => 'vm.test', reuse => '192.168.122.50' );

    is( $seen{host}, '192.168.122.50', 'is reached at the address --existing named' );
    is_deeply( $seen{cleared}, [], 'and nothing is annihilated, that name being the machine itself' );
    is( $seen{authorized}, 'vm.test', 'and its own key is let in again, so that a guest from before the restriction gets it' );
    ok( $seen{finished}, 'while the reprovision still runs to the end' );
};

subtest 'a dependency with no configuration is named as the one that is missing' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/tenant.test";
    File::Slurper::Temp::write_text( "$dir/tenant.test/provision.conf", "ips=203.0.113.11\ndepends_on=host.test\n" );
    File::Slurper::Temp::write_text( "$dir/tenant.test/users.yaml",     "users: []\n" );
    File::Slurper::Temp::write_text( "$dir/tenant.test/data.tar.gz",    "not really a tarball\n" );

    my $no_fleet = tempdir( CLEANUP => 1 ) . '/hypervisors.conf';

    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( mkpath       => sub { 1 } );
    $hv_mock->redefine( file_exists  => sub { 1 } );
    $hv_mock->redefine( prepare_host => sub { 1 } );

    # Every provision generates, and what is under test here is the guard that
    # reads what generation wrote.  So the generation is the step that is faked.
    my $bin_mock = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    $bin_mock->redefine( generate_config => sub { 1 } );

    Trog::HV->forget();
    my $err = exception {
        quietly( sub { Trog::Bin::Provisioner::main( '--hvconf', $no_fleet, '--domaindir', $dir, 'tenant.test' ) } )
    };

    # The guard read the tenant's own provision.conf, which is right there, so a
    # dependency that was never configured got past it and died in
    # Config::Simple instead -- naming neither file.
    like( $err, qr/No[ ]provision\.conf[ ]for[ ]host\.test/, 'the dependency is what it complains about' );
    like( $err, qr{\Q$dir/host.test/provision.conf\E},       'and it names the file that is actually absent' );
    unlike( $err, qr{\Q$dir/tenant.test/provision.conf\E}, 'rather than the one that is present' );
};

# _shared puts a domain onto the guest of another.  A host that is up is used as
# it is: rebuilding it would take away every other domain on it.
subtest 'a domain goes onto its shared host as it is, and the host is built only when it is not up' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    foreach my $d (qw{host.test tenant.test}) {
        mkdir "$dir/$d";
        File::Slurper::Temp::write_text( "$dir/$d/users.yaml",  "users: []\n" );
        File::Slurper::Temp::write_text( "$dir/$d/data.tar.gz", "not really a tarball\n" );
        File::Slurper::Temp::write_text( "$dir/$d/key.rsa",     "PRIVATE\n" );
    }
    File::Slurper::Temp::write_text( "$dir/host.test/provision.conf",   "ips=203.0.113.10\nadmin_user=hostadmin\n" );
    File::Slurper::Temp::write_text( "$dir/tenant.test/provision.conf", "ips=203.0.113.11\ndepends_on=host.test\n" );
    my $no_fleet = tempdir( CLEANUP => 1 ) . '/hypervisors.conf';

    my $up = 1;
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( mkpath             => sub { 1 } );
    $hv->redefine( file_exists        => sub { 1 } );
    $hv->redefine( prepare_host       => sub { 1 } );
    $hv->redefine( release_seed       => sub { 1 } );
    $hv->redefine( domain_exists      => sub { my ( undef, $d ) = @_; return $up && $d eq 'host.test' } );
    $hv->redefine( inspection_address => sub { '192.168.122.10' } );
    $hv->redefine( guest_ssh_ip       => sub { my ( undef, $config ) = @_; return ( $config->param('ips') )[0] } );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration    => sub { {} } );
    $cookbook->redefine( upstream_domains => sub { () } );

    # What happened to each guest, in order: its secrets placed, and its
    # makefile waited for.
    my ( @provisioned, @done );
    my $bin = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    $bin->redefine( generate_config     => sub { 1 } );
    $bin->redefine( place_guest_secrets => sub { my ( undef, $d ) = @_; push( @done, "secrets $d" ); return 1 } );
    $bin->redefine(
        provision_domain => sub {
            my (%args) = @_;
            push( @provisioned, { map { $_ => $args{$_} } qw{domain reuse reuser depends} } );
            return ( $args{reuser} // 'admin', $args{reuse} // '203.0.113.99' );
        }
    );

    my %opened;
    my $guest = Test::MockModule->new('Trog::Guest');
    $guest->redefine( key_path            => sub { my ( undef, $d, $file ) = @_; return $file } );
    $guest->redefine( new                 => sub { my ( $class, %a ) = @_; $opened{ $a{name} } = $a{key_path}; return bless {%a}, $class } );
    $guest->redefine( wait_for_ssh        => sub { 1 } );
    $guest->redefine( wait_for_cloud_init => sub { 1 } );
    $guest->redefine( wait_for_makefile   => sub { my ( undef, $d ) = @_; push( @done, "makefile $d" ); return 1 } );

    my $run = sub {
        @provisioned = @done = ();
        Trog::HV->forget();
        return exception {
            quietly( sub { Trog::Bin::Provisioner::main( '--hvconf', $no_fleet, '--domaindir', $dir, qw{--on-failure keep tenant.test} ) } )
        };
    };

    is( $run->(), undef, 'with the host up, the run goes to the end' );
    is_deeply(
        \@provisioned,
        [ { domain => 'tenant.test', reuse => '203.0.113.10', reuser => 'hostadmin', depends => 'host.test' } ],
        'only the tenant is provisioned, onto the host where it is, as its administrator'
    );
    like( $opened{'tenant.test'}, qr{/host[.]test/key[.]rsa\z}, 'with the key of the host' );
    is_deeply( \@done, [ 'secrets tenant.test', 'makefile tenant.test' ], 'and only the tenant gets its secrets, because the host keeps the ones it has' );

    $up = 0;
    is( $run->(), undef, 'with the host not up, the run goes to the end too' );
    is_deeply( [ map { $_->{domain} } @provisioned ], [qw{host.test tenant.test}], 'but the host is built first' );

    # setup.sh on the new host waits for the marker that place_guest_secrets
    # writes, so a host without it never starts make.
    is_deeply(
        \@done,
        [ 'secrets host.test', 'makefile host.test', 'secrets tenant.test', 'makefile tenant.test' ],
        'and the host gets its own secrets before its makefile is waited for'
    );
};

# Two guests become one: tenant.test has a guest of its own, and _shared now puts
# it onto host.test.  Its files come off its own guest first, which new_config
# does inside generate_config.  Then that guest goes, wherever in the fleet it
# is, before its addresses move onto the host, which is left as it is.
subtest 'two guests consolidated with _shared: salvaged, then the old one goes, then onto the host' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    foreach my $d (qw{host.test tenant.test}) {
        mkdir "$dir/$d";
        File::Slurper::Temp::write_text( "$dir/$d/users.yaml",  "users: []\n" );
        File::Slurper::Temp::write_text( "$dir/$d/data.tar.gz", "not really a tarball\n" );
        File::Slurper::Temp::write_text( "$dir/$d/key.rsa",     "PRIVATE\n" );
        File::Slurper::Temp::write_text( "$dir/$d/setup.sh",    "#!/bin/sh\n" );
    }
    File::Slurper::Temp::write_text( "$dir/host.test/provision.conf",   "ips=203.0.113.10\nadmin_user=hostadmin\n" );
    File::Slurper::Temp::write_text( "$dir/tenant.test/provision.conf", "ips=203.0.113.11\ndepends_on=host.test\n" );
    my $no_fleet = tempdir( CLEANUP => 1 ) . '/hypervisors.conf';

    my @did;
    my $old = bless { name => 'old' }, 'Trog::HV::Libvirt';
    my $hv  = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( mkpath             => sub { 1 } );
    $hv->redefine( file_exists        => sub { 1 } );
    $hv->redefine( prepare_host       => sub { 1 } );
    $hv->redefine( release_seed       => sub { 1 } );
    $hv->redefine( guest_mac          => sub { '52:54:00:aa:bb:cc' } );
    $hv->redefine( inspection_address => sub { '192.168.122.10' } );
    $hv->redefine( guest_ssh_ip       => sub { my ( undef, $config ) = @_; return ( $config->param('ips') )[0] } );
    $hv->redefine( domain_exists      => sub { my ( $self, $d ) = @_; return $self == $old ? $d eq 'tenant.test' : $d eq 'host.test' } );
    $hv->redefine( clear_guest        => sub { my ( $self, $d ) = @_; push( @did, ( $self == $old ? 'old hypervisor' : 'host hypervisor' ) . " clears $d" ); return 1 } );
    $hv->redefine( provision_guest    => sub { die "built a guest\n" } );

    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { my ( undef, $d ) = @_; return $d eq 'tenant.test' ? $old : undef } );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration    => sub { {} } );
    $cookbook->redefine( upstream_domains => sub { () } );

    my $bin = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    $bin->redefine( generate_config       => sub { my ($d) = @_; push( @did, "salvage and configure $d" ); return 1 } );
    $bin->redefine( read_seed             => sub { () } );
    $bin->redefine( authorize_guest_key   => sub { 1 } );
    $bin->redefine( refresh_cloud_init    => sub { my ( undef, undef, $d ) = @_; push( @did, "cloud-init of $d again" ); return 1 } );
    $bin->redefine( merge_guest_addresses => sub { my (%a) = @_; push( @did, "addresses of $a{domain} onto $a{built_for}" ); return 1 } );
    $bin->redefine( place_guest_secrets   => sub { 1 } );

    my $guest = Test::MockModule->new('Trog::Guest');
    $guest->redefine( key_path            => sub { my ( undef, $d, $file ) = @_; return $file } );
    $guest->redefine( new                 => sub { my ( $class, %a ) = @_; return bless {%a}, $class } );
    $guest->redefine( put_file            => sub { 1 } );
    $guest->redefine( capture_cmd         => sub { my ( $self, @argv ) = @_; my $cmd = join( q{ }, @argv ); push( @did, "run $1" ) if $cmd =~ m{at[ ]now[ ]-f[ ]/root/(setup-\S+)}; return q{} } );
    $guest->redefine( wait_for_ssh        => sub { 1 } );
    $guest->redefine( wait_for_cloud_init => sub { 1 } );
    $guest->redefine( wait_for_makefile   => sub { my ( $self, $d ) = @_; push( @did, "makefile of $d" ); return 1 } );

    Trog::HV->forget();
    my $err = exception {
        quietly( sub { Trog::Bin::Provisioner::main( '--hvconf', $no_fleet, '--domaindir', $dir, qw{--on-failure keep tenant.test} ) } )
    };
    is( $err, undef, 'the run goes to the end' );
    is_deeply(
        \@did,
        [
            'salvage and configure tenant.test',
            'old hypervisor clears tenant.test',
            'cloud-init of tenant.test again',
            'addresses of tenant.test onto host.test',
            'run setup-tenant.test.sh',
            'makefile of tenant.test',
        ],
        'the files come off the old guest, it goes from its own hypervisor, and only then does the domain move onto the host, which is not rebuilt'
    ) or diag explain \@did;
};

sub quietly {
    my ($code) = @_;
    my ( undef, @result ) = capture_stdout { $code->() };
    return wantarray ? @result : $result[0];
}

# What bin/new_config puts beside rsyncd.conf, which bin/provision names as the
# forced command of the key of the guest.
# Stands in for this machine as one where a guest can fetch: the sandbox is
# installed and runs, and the directory of guest keys can be written.  Each key
# that provision lets in goes onto @$authorized, as its name, its domain
# directory and the key.
sub fetchable {
    my ( $loc, $authorized ) = @_;
    for my $item (qw{sandbox_program_error sandbox_error guest_keys_error}) {
        $loc->redefine( $item => sub { undef } );
    }
    $loc->redefine( authorize_guest_key => sub { push( @$authorized, [ @_[ 1 .. 3 ] ] ); 1 } );
    return;
}

subtest 'the key of a guest is authorized only when its sandbox can run' => sub {
    my $hv  = Test::MockModule->new('Trog::HV::OpenStack');
    my $loc = Test::MockModule->new('Trog::Local');

    my $dir = tempdir( CLEANUP => 1 );
    $hv->redefine( domain_dir => sub { $dir } );
    Trog::HV->forget();
    Trog::HV->new( cloud => 'testcloud', domain_dir => $dir );
    mkdir "$dir/vm.test";
    File::Slurper::Temp::write_text( "$dir/vm.test/key.rsa.pub", "ssh-rsa AAAA nobody\n" );

    my @authorized;
    fetchable( $loc, \@authorized );

    like( ( ( exception { Trog::Bin::Provisioner::authorize_guest_key('vm.test') } ) // q{} ), qr/rsyncd[.]conf[ ]is[ ]not[ ]there/, 'a configuration with no modules is refused' );
    File::Slurper::Temp::write_text( "$dir/vm.test/rsyncd.conf", "list = no\n" );

    foreach my $check (qw{sandbox_program_error sandbox_error guest_keys_error}) {
        $loc->redefine( $check => sub { "the reason of $check" } );
        my $refused = ( exception { Trog::Bin::Provisioner::authorize_guest_key('vm.test') } ) // q{};
        like( $refused, qr/could[ ]fetch[ ]nothing/,        "a machine that fails $check is refused" );
        like( $refused, qr/the[ ]reason[ ]of[ ]\Q$check\E/, 'with the reason' );
        $loc->redefine( $check => sub { undef } );
    }
    is_deeply( \@authorized, [], 'and none of those let in a key that would fetch nothing' );

    is( Trog::Bin::Provisioner::authorize_guest_key('vm.test'), 1, 'with the sandbox there and working' );
    is_deeply( \@authorized, [ [ 'vm.test', "$dir/vm.test", 'ssh-rsa AAAA nobody' ] ], 'the key is let in for the domain directory of the guest' );
};

subtest 'the seed ISO is not ejected until cloud-init has read it' => sub {

    # The guest's MAC is derived from its name, so a rebuilt guest asks for --
    # and is given -- the lease it had last time.  libvirt's lease table keeps
    # that across a shutdown, so the address is usually already there before the
    # new guest has finished POSTing.  Ejecting the seed on the strength of it
    # pulled the ISO out seconds after start, and the guest came up with no
    # user, no keys and no netplan.  Order is the whole fix, so it is what this
    # asserts.
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/vm.example.test";
    File::Slurper::Temp::write_text( "$dir/vm.example.test/provision.conf", "admin_user=ubuntu\nips=203.0.113.10\n" );
    File::Slurper::Temp::write_text( "$dir/vm.example.test/users.yaml",     "users: []\n" );
    File::Slurper::Temp::write_text( "$dir/vm.example.test/data.tar.gz",    "not really a tarball\n" );

    my @order;

    my $hv_mock = Test::MockModule->new('Trog::HV::Libvirt');
    $hv_mock->redefine( mkpath      => sub { 1 } );
    $hv_mock->redefine( file_exists => sub { 1 } );
    $hv_mock->redefine( domain_dir  => sub { $dir } );
    $hv_mock->redefine( pool_path   => sub { "$dir/disks" } );
    $hv_mock->redefine( eject_cdrom => sub { push @order, 'eject'; 1 } );

    # release_seed deletes the ISO after the eject, which would ask a libvirt.
    $hv_mock->redefine( delete_volume => sub { 1 } );

    my $guest_mock = Test::MockModule->new('Trog::Guest');
    $guest_mock->redefine( wait_for_ssh        => sub { push @order, 'ssh';       $_[0] } );
    $guest_mock->redefine( wait_for_cloud_init => sub { push @order, 'cloudinit'; 1 } );
    $guest_mock->redefine( wait_for_makefile   => sub { push @order, 'makefile';  1 } );

    my $bin_mock = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    $bin_mock->redefine( provision_domain => sub { push @order, 'provision'; return ( 'ubuntu', '203.0.113.10' ) } );

    # The order of the steps after the configuration is what this is about, and
    # the domain directory here is written by hand rather than generated.
    $bin_mock->redefine( generate_config => sub { 1 } );

    # main() calls this itself, so mocking provision_domain does not cover it,
    # and what it does with the secret store is another subtest's business.
    $bin_mock->redefine( place_guest_secrets => sub { 1 } );

    Trog::HV->forget();
    my $no_fleet = tempdir( CLEANUP => 1 ) . '/hypervisors.conf';
    my $rc       = eval {
        Trog::Bin::Provisioner::main(
            '--hvconf',    $no_fleet,
            '--domaindir', $dir, 'vm.example.test'
        );
    };
    is( $@,  '', 'main() runs to the end' ) or diag $@;
    is( $rc, 0,  'and reports success' );

    is_deeply(
        \@order, [qw{provision ssh cloudinit eject makefile}],
        'the seed comes out after cloud-init is done, not before'
    );

    my ($eject) = grep { $order[$_] eq 'eject' } 0 .. $#order;
    my ($ci)    = grep { $order[$_] eq 'cloudinit' } 0 .. $#order;
    ok( $eject > $ci, 'and never on the strength of a lease alone' );
};

# --- Placing what a recipe reads but must not generate ------------------------
subtest 'a domain that asked for no secret has nothing to place' => sub {
    my $dir    = tempdir( CLEANUP => 1 );
    my $domain = 'nosecrets.test.test';
    mkdir "$dir/$domain";

    Trog::HV->forget();
    Trog::HV->new( uri => 'qemu+ssh://root@hv/system', domain_dir => $dir );

    ok( !-e "$dir/$domain/guest-secrets.yaml", 'new_config left no manifest, which is the state most guests are in' );

    # undef for the guest on purpose: anything carrying on past the manifest
    # reaches the store or the guest, and both of those are a method call on it.
    is( exception { Trog::Bin::Provisioner::place_guest_secrets( undef, $domain ) }, undef, 'so placing secrets does nothing, rather than dying on the way to a guest that wanted none' );
};

subtest 'the marker that setup.sh waits for is written after every secret' => sub {
    my $dir    = tempdir( CLEANUP => 1 );
    my $domain = 'withsecrets.test.test';
    mkdir "$dir/$domain";
    my $manifest = YAML::XS::Dump( { '/bogus/signing.key' => { ref => 'secret:g/signing/key', mode => '0600', owner => 'root:root' } } );
    File::Slurper::Temp::write_text( "$dir/$domain/guest-secrets.yaml", $manifest );

    Trog::HV->forget();
    Trog::HV->new( uri => 'qemu+ssh://root@hv/system', domain_dir => $dir );

    my $secrets = Test::MockModule->new('Trog::Secrets');
    $secrets->redefine( lookup => sub { return ( '/bogus/signing.key' => 'the key' ) } );
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { 'throwaway' } );

    my ( @did, %given );
    my $steps = Test::MockModule->new('Trog::Steps');
    $steps->redefine(
        apply => sub ( $class, $for, %opts ) {
            push( @did, "$opts{when} steps" );
            $given{$for} = $opts{secrets};
            return 0;
        }
    );

    my $written = 1;
    no warnings 'once';
    local *SecretsProbe::run_sudo   = sub { return 0 };
    local *SecretsProbe::write_text = sub { my ( undef, $path ) = @_; push( @did, $path ); return $written || $path ne Trog::Guest->secrets_marker('third.test.test') };
    use warnings;
    my $guest = bless {}, 'SecretsProbe';

    is( quietly( sub { Trog::Bin::Provisioner::place_guest_secrets( $guest, $domain ) } ), 1, 'the secrets are placed' );
    is_deeply( \@did,           [ '/bogus/signing.key', 'secrets steps', Trog::Guest->secrets_marker($domain) ], 'the files, then the steps on other machines, and the marker last' );
    is_deeply( $given{$domain}, { 'secret:g/signing/key' => 'the key' },                                         'and the steps get each secret by its reference in the store, so that the store is opened once' );

    @did = ();
    is( exception { Trog::Bin::Provisioner::place_guest_secrets( undef, 'none.test.test' ) }, undef, 'a domain with no manifest writes no marker, and touches no guest' );
    is_deeply( \@did, ['secrets steps'], 'and still gets its steps, with no secrets' );

    mkdir "$dir/third.test.test";
    File::Slurper::Temp::write_text( "$dir/third.test.test/guest-secrets.yaml", $manifest );
    $written = 0;
    like(
        exception {
            quietly( sub { Trog::Bin::Provisioner::place_guest_secrets( $guest, 'third.test.test' ) } )
        },
        qr/which[ ]its[ ]build[ ]waits[ ]for/,
        'and a marker that cannot be written stops the run, rather than a build that waits half an hour'
    );
};

subtest 'an owner that does not exist yet is a note, and any other failure to give the file away is a warning' => sub {
    my $dir      = tempdir( CLEANUP => 1 );
    my $manifest = YAML::XS::Dump( { '/bogus/signing.key' => { ref => 'secret:g/signing/key', mode => '0600', owner => 'svc:svc' } } );
    my $count    = 0;

    # One domain for each run, because place_guest_secrets places a domain once.
    my $fresh = sub {
        my $domain = "owned" . $count++ . ".test.test";
        mkdir "$dir/$domain";
        File::Slurper::Temp::write_text( "$dir/$domain/guest-secrets.yaml", $manifest );
        return $domain;
    };

    my $secrets = Test::MockModule->new('Trog::Secrets');
    $secrets->redefine( lookup => sub { return ( '/bogus/signing.key' => 'the key' ) } );
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { 'throwaway' } );
    my $steps = Test::MockModule->new('Trog::Steps');
    $steps->redefine( apply => sub { return 0 } );

    my $said = q{};
    my @asked;
    no warnings 'once';
    local *OwnerProbe::run_sudo     = sub { my ( undef, @argv ) = @_; return $argv[0] eq 'chown' ? 1 : 0 };
    local *OwnerProbe::capture_sudo = sub { my ( undef, @argv ) = @_; push( @asked, [@argv] ); return $said };
    local *OwnerProbe::write_text   = sub { return 1 };
    use warnings;
    my $guest = bless {}, 'OwnerProbe';

    foreach my $case ( [ q{chown: invalid user: 'svc:svc'}, 'user' ], [ q{chown: invalid group: 'svc:svc'}, 'group' ] ) {
        my ( $text, $what ) = @{$case};
        $said = "$text\n";
        Trog::HV->forget();
        Trog::HV->new( uri => 'qemu+ssh://root@hv/system', domain_dir => $dir );

        my @warned;
        local $SIG{__WARN__} = sub { push( @warned, @_ ) };
        my ($out) = capture_stdout { Trog::Bin::Provisioner::place_guest_secrets( $guest, $fresh->() ) };
        is_deeply( \@warned, [], "no warning when the $what is not on the guest yet" ) or diag @warned;
        like( $out, qr{/bogus/signing[.]key[ ]is[ ]root's[ ]for[ ]now}, 'there is a plain note instead' );
    }
    like( $asked[0][2], qr{LC_ALL=C[ ]chown}, 'and the text came from the chown itself, in a locale that does not translate it' );
    is( $asked[0][4], 'svc:svc', 'with the owner as one word' );

    $said = "chown: changing ownership of '/bogus/signing.key': Operation not permitted\n";
    Trog::HV->forget();
    Trog::HV->new( uri => 'qemu+ssh://root@hv/system', domain_dir => $dir );
    my @warned;
    {
        local $SIG{__WARN__} = sub { push( @warned, @_ ) };
        quietly( sub { Trog::Bin::Provisioner::place_guest_secrets( $guest, $fresh->() ) } );
    }
    is( scalar @warned, 1, 'any other reason that chown fails is still a warning' );
    like( $warned[0], qr{Could[ ]not[ ]give.*svc:svc.*not[ ]permitted}, 'which names the file, the owner and what chown said' );
};

subtest 'a secret that another guest issues is asked of that guest, and not of the store' => sub {
    my $dir    = tempdir( CLEANUP => 1 );
    my $domain = 'issued.test.test';
    mkdir "$dir/$domain";
    my $issue = { guest => 'ns.test.test', command => q{print 'the token'} };
    File::Slurper::Temp::write_text( "$dir/$domain/guest-secrets.yaml", YAML::XS::Dump( { '/bogus/web.token' => { issue => $issue, mode => '0600', owner => 'root:root' } } ) );

    Trog::HV->forget();
    Trog::HV->new( uri => 'qemu+ssh://root@hv/system', domain_dir => $dir );

    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { die "asked for the password of the store\n" } );

    my ( @asked, %wrote );
    my $answer = "a-token\n";
    no warnings 'once';

    # It reads a file with the loop variable of Config::Simple, which is $_.
    local *IssuerProbe::capture_sudo = sub { my ( undef, @argv ) = @_; push( @asked, [@argv] ); $_ = 'clobbered'; return $answer };
    local *SecretsProbe::run_sudo    = sub { return 0 };
    local *SecretsProbe::write_text  = sub { my ( undef, $path, $text ) = @_; $wrote{$path} = $text; return 1 };
    use warnings;

    my @issuers;
    my $steps = Test::MockModule->new('Trog::Steps');
    $steps->redefine( apply => sub { return 0 } );
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { push( @issuers, $_[1] ); return bless {}, 'IssuerProbe' } );

    is( quietly( sub { Trog::Bin::Provisioner::place_guest_secrets( bless( {}, 'SecretsProbe' ), $domain ) } ), 1, 'the secrets are placed, without the password of the store' );
    is_deeply( \@issuers, ['ns.test.test'],                                          'by the guest that the manifest names' );
    is_deeply( \@asked,   [ [ qw{sh -c}, q{exec 2>/dev/null; print 'the token'} ] ], 'which runs the command as root, as one argument of sh -c, with what it says on stderr kept out of the secret' );
    is( $wrote{'/bogus/web.token'}, "a-token\n", 'and the guest gets what it printed' );

    $answer = q{};
    like( exception { Trog::Bin::Provisioner::issue_secret( $domain, '/bogus/web.token', $issue ) }, qr/did[ ]not[ ]issue/, 'a command that prints nothing has failed' );
    $answer = "two\nlines\n";
    like( exception { Trog::Bin::Provisioner::issue_secret( $domain, '/bogus/web.token', $issue ) }, qr/did[ ]not[ ]issue/, 'and so has one that prints more than a secret' );

    $fleet->redefine( guest_of => sub { return } );
    like( exception { Trog::Bin::Provisioner::issue_secret( $domain, '/bogus/web.token', $issue ) }, qr/ns[.]test[.]test[ ]is[ ]not[ ]up/, 'and a guest that is not up is named' );
};

# A command that writes the secret to a file prints nothing that a log or a
# transcript of a run by hand could keep.  The issuing guest is this machine
# here: sh runs what bin/provision would run there.
subtest 'a secret that the command writes to a file is read from the file, which is then removed' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = "$dir/issued.key.b64";
    no warnings 'once';
    local *IssuerProbe::capture_sudo = sub {
        my ( undef, @argv ) = @_;
        IPC::Run3::run3( \@argv, \undef, \my $out, \undef );
        return $out;
    };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { return bless {}, 'IssuerProbe' } );

    my $issue  = { guest => 'relay.test.test', command => "echo registered; printf a-key > $file", file => $file };
    my $secret = quietly( sub { Trog::Bin::Provisioner::issue_secret( 'web.test.test', '/bogus/web.key', $issue ) } );
    is( $secret, 'a-key', 'the guest gets what the command wrote, and not what it printed' );
    ok( !-e $file, 'and the file does not stay on the issuing guest' );

    $issue->{command} = "printf a-key > $file; false";
    like(
        exception {
            quietly( sub { Trog::Bin::Provisioner::issue_secret( 'web.test.test', '/bogus/web.key', $issue ) } )
        },
        qr/did[ ]not[ ]issue/,
        'a command that fails has issued nothing, whatever it wrote'
    );
    ok( !-e $file, 'and its file is removed too' );

    File::Slurper::Temp::write_text( $file, 'a-stale-key' );
    $issue->{command} = 'true';
    like(
        exception {
            quietly( sub { Trog::Bin::Provisioner::issue_secret( 'web.test.test', '/bogus/web.key', $issue ) } )
        },
        qr/did[ ]not[ ]issue/,
        'a command that succeeds and writes nothing has issued nothing, whatever an earlier run left in the file'
    );
    ok( !-e $file, 'and what that run left is removed' );

    like( exception { Trog::Bin::Provisioner::issue_secret( 'web.test.test', '/bogus/web.key', { %$issue, file => "$dir/it's.key" } ) }, qr/not[ ]an[ ]absolute[ ]path/, 'a file that the shell would read as more than a path is refused' );
};

# The shell on the issuing guest is hung up or terminated after the command
# wrote the secret and before anything read it.  The shell runs here under
# sh, in a process group of its own, which is what a terminal signals; a fake
# relay_client writes the secret and then waits for the signal.
subtest 'the file of a secret is removed when the shell that issues it is hung up or terminated' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = "$dir/issued.key.b64";
    my $fake = "$dir/relay_client";
    File::Slurper::Temp::write_text( $fake, qq{#!/bin/sh\nprintf a-key > "\$2"\nexec sleep 30\n} );
    chmod( oct 700, $fake ) or die "Cannot chmod $fake: $!";

    my ( $signal, $written, $ended );
    no warnings 'once';
    local *IssuerProbe::capture_sudo = sub {
        my ( undef, @argv ) = @_;
        my $pid = fork // die "Cannot fork: $!";
        if ( !$pid ) {
            setpgrp( 0, 0 );
            open( STDOUT, '>', '/dev/null' ) or POSIX::_exit(127);
            exec { $argv[0] } @argv          or POSIX::_exit(127);    ## no critic (logicLAB::ProhibitShellDispatch) -- a shell in a process group of its own, to signal while it runs, which run3 cannot do
        }
        my $tries = 0;
        Time::HiRes::sleep(0.1) while !-s $file && $tries++ < 100;
        $written = -s $file;
        kill( $signal, -$pid );
        waitpid( $pid, 0 );
        $ended = $?;
        return q{};
    };
    use warnings;
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( guest_of => sub { return bless {}, 'IssuerProbe' } );

    my $issue = { guest => 'relay.test.test', command => "$fake --key-file $file", file => $file };
    foreach my $sig (qw{HUP TERM}) {
        $signal = $sig;
        like(
            exception {
                quietly( sub { Trog::Bin::Provisioner::issue_secret( 'web.test.test', '/bogus/web.key', $issue ) } )
            },
            qr/did[ ]not[ ]issue/,
            "a shell that gets SIG$sig has issued nothing"
        );
        ok( $written, 'after the command wrote the secret' );
        is( $ended & 127, 0, 'and the shell exited from its trap, rather than dying of the signal' ) or diag "it ended with $ended";
        ok( !-e $file, 'and the file does not stay on the issuing guest' );
        unlink $file;
    }
};

# The generator places the guest, so it has to place it in the fleet that
# --hvconf names, which is the one choose_hypervisor reads afterwards.
# The flags that generate_config handed the generator, less the domain at the
# end.  A flag is given its value, or 1 when it takes none, as --reserve does.
sub flags_given (@flags) {
    pop @flags;
    my %given;
    while ( defined( my $flag = shift @flags ) ) {
        $given{$flag} = ( @flags && $flags[0] !~ m/\A--/ ) ? shift @flags : 1;
    }
    return %given;
}

subtest 'the generator is handed the fleet that --hvconf names' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "_base:\n" );

    require "$FindBin::Bin/../bin/new_config";    ## no critic (Modules::RequireBarewordIncludes)
    my @flags;
    my $generator = Test::MockModule->new( 'Trog::Provisioner::Config::Generator', no_auto => 1 );
    $generator->redefine( main         => sub { @flags = @_; return 0 } );
    $generator->redefine( salvage_gaps => sub { return () } );

    quietly(
        sub {
            Trog::Bin::Provisioner::generate_config( 'vm.test.test', { domain_dir => $dir, recipes => "$dir/recipes.yaml", hvconf => '/bogus/fleet.conf' } );
        }
    );
    my %given = flags_given(@flags);
    is( $given{'--hvconf'}, '/bogus/fleet.conf', 'passed on to the generator' );

    quietly( sub { Trog::Bin::Provisioner::generate_config( 'vm.test.test', { domain_dir => $dir, recipes => "$dir/recipes.yaml" } ) } );
    %given = flags_given(@flags);
    ok( !exists $given{'--hvconf'},       'and not passed when there is none, so the generator reads the default' );
    ok( !exists $given{'--hypervisor'},   'nor --hypervisor' );
    ok( !exists $given{'--domaindir'},    'nor a domain directory that was only the default' );
    ok( !exists $given{'--salvage-from'}, 'nor --salvage-from, so the salvage reads under install_dir' );

    # The generator chooses the hypervisor, so --hypervisor and a --domaindir
    # from the command line go to it, as --hvconf does.
    quietly(
        sub {
            Trog::Bin::Provisioner::generate_config(
                'vm.test.test',
                {
                    domain_dir       => $dir,
                    domain_dir_given => $dir,
                    recipes          => "$dir/recipes.yaml",
                    hypervisor       => 'hv1',
                }
            );
        }
    );
    %given = flags_given(@flags);
    is( $given{'--hypervisor'}, 'hv1', '--hypervisor is passed on' );
    is( $given{'--domaindir'},  $dir,  'and so is a --domaindir from the command line' );
    ok( $given{'--reserve'}, 'a build has the guest reserved, on a hypervisor that gives it its address' );

    quietly( sub { Trog::Bin::Provisioner::generate_config( 'vm.test.test', { domain_dir => $dir, recipes => "$dir/recipes.yaml", salvage_from => '/bogus/old' } ) } );
    %given = flags_given(@flags);
    is( $given{'--salvage-from'}, '/bogus/old', '--salvage-from is passed on, so the salvage reads where the running guest keeps its state' );
    ok( !exists $given{'--address-change-ok'}, 'and a new address is asked about unless the operator took it on' );

    quietly( sub { Trog::Bin::Provisioner::generate_config( 'vm.test.test', { domain_dir => $dir, recipes => "$dir/recipes.yaml", address_change_ok => 1 } ) } );
    %given = flags_given(@flags);
    ok( $given{'--address-change-ok'}, '--address-change-ok is passed on, so the generator gives a guest that others use a new address' );

    quietly( sub { Trog::Bin::Provisioner::generate_config( 'vm.test.test', { domain_dir => $dir, recipes => "$dir/recipes.yaml", dryrun => 1 } ) } );
    %given = flags_given(@flags);
    ok( $given{'--dryrun'},   'a dry run is a dry run of the generator too' );
    ok( !$given{'--reserve'}, 'and makes no guest' );
};

# A domain added to a guest that is up gets its packages from these reruns, and
# cloud-init runs a module as it is told, whatever it needs.  The archives, the
# cache and the answers must be there before the package install asks for them.
subtest 'refresh_cloud_init gives the package install what first boot had' => sub {
    my ( @ran, @shipped, @removed );
    my $guest = Test::MockModule->new('Trog::Guest');
    $guest->redefine( put_file    => sub { my ( undef, @how )  = @_; push( @shipped, \@how );                   1 } );
    $guest->redefine( capture_cmd => sub { my ( undef, @argv ) = @_; push( @ran,     join( q{ }, @argv ) );     q{} } );
    $guest->redefine( run_sudo    => sub { my ( undef, @argv ) = @_; push( @removed, [ scalar(@ran), @argv ] ); 0 } );

    my $fake = bless {}, 'Trog::Guest';
    quietly( sub { Trog::Bin::Provisioner::refresh_cloud_init( $fake, qw{/bogus/domains layered.test ubuntu} ) } );
    my @modules = map { m/--name[ ](\S+)/ ? $1 : () } @ran;

    is_deeply( \@modules, [qw{cc_bootcmd cc_write_files cc_apt_configure cc_package_update_upgrade_install cc_users_groups}], 'the cache, the archives and the answers, then the packages' );
    is( scalar( grep { m/-f[ ]cloud-config[.]txt/ } @ran ), scalar @ran, 'each from the user-data of the domain' );

    # The user-data holds the private keys of the guest.
    is_deeply( \@shipped, [ [ '/bogus/domains/layered.test/user-data', 'cloud-config.txt', sudo => 1, mode => '0600' ] ], 'which only root can read on the guest' );
    is_deeply( \@removed, [ [ scalar(@ran), qw{rm -f cloud-config.txt} ] ], 'and which is gone once the last module has read it' );
    @ran = @shipped = @removed = ();

    # The modules are the distro recipe's to name, so a distribution of another
    # family changes them without a change here.
    my $distro = Test::MockModule->new('Provisioner::Recipe::ubuntu');
    $distro->redefine( rerun_modules => sub { qw{cc_other_repos} } );
    @ran = ();
    quietly( sub { Trog::Bin::Provisioner::refresh_cloud_init( bless( {}, 'Trog::Guest' ), '/bogus/domains', 'layered.test', undef ) } );
    is_deeply( [ map { m/--name[ ](\S+)/ ? $1 : () } @ran ], ['cc_other_repos'], 'the modules come from the distro recipe, ubuntu when provision.conf names none' );
};

# --- Upstream guests ---------------------------------------------------------
# The guests a domain needs up first, from a configuration of its own.
sub upstream_fixture {
    my (%extra) = @_;
    my $dir     = tempdir( CLEANUP => 1 );
    my $file    = "$dir/recipes.yaml";
    File::Slurper::Temp::write_text(
        $file,
        YAML::XS::Dump(
            {
                _base         => { _global      => { mirror => 'mirror.test' } },
                'mirror.test' => { aptmirror    => {} },
                'logs.test'   => { logcollector => {} },
                'web.test'    => { logshipper   => { host => 'logs.test' } },
                %extra,
            }
        )
    );
    return $file;
}

subtest 'upstream guests are built first, in order, in this run' => sub {
    my $recipes = upstream_fixture();
    my $bin     = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    my ( @built, %up );
    $bin->redefine( build_guest => sub { my %args = @_; push( @built, \%args ); return 0 } );
    $bin->redefine( guest_is_up => sub { return $up{ $_[0] } } );

    my $run = sub {
        my @args = @_;
        @built = ();
        return exception {
            quietly( sub { Trog::Bin::Provisioner::main( '--recipes', $recipes, @args ) } )
        };
    };

    is( $run->(qw{--hypervisor hv1 --salvage-gaps-ok --salvage-from /bogus/old --address-change-ok --existing 192.0.2.5 web.test}), undef, 'it runs to the end' );
    is_deeply( [ map { $_->{domain} } @built ],     [qw{mirror.test logs.test web.test}], 'the mirror, the collector that needs it, and then the domain' );
    is_deeply( [ map { $_->{hypervisor} } @built ], [qw{hv1 hv1 hv1}],                    'each on the hypervisor this run was told to use' );
    is_deeply( [ map { $_->{recipes} } @built ],    [ ($recipes) x 3 ],                   'from the same configuration' );
    ok( !$built[0]{salvage_gaps_ok} && !$built[0]{reuse} && !$built[0]{salvage_from} && !$built[0]{address_change_ok}, '--salvage-gaps-ok, --salvage-from, --address-change-ok and --existing are not for an upstream guest' );
    is_deeply( [ @{ $built[-1] }{qw{salvage_gaps_ok salvage_from address_change_ok reuse}} ], [ 1, '/bogus/old', 1, '192.0.2.5' ], 'but for the domain asked for' );

    my $said = capture_stdout { Trog::Bin::Provisioner::main( '--recipes', $recipes, 'web.test' ) };
    like( $said, qr/web[.]test[ ]names[ ]logs[.]test[ ]in[ ]logshipper[.]host/,   'it says which setting makes a guest needed' );
    like( $said, qr/logs[.]test[ ]names[ ]mirror[.]test[ ]in[ ]_global[.]mirror/, 'for the guests needed in turn too' );
    my $weak = 'in _global.mirror, so it is built after that guest when it can be';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $said, qr/\Q$weak\E/, 'and that it can build without a guest that a weak setting names' );

    %up = ( 'mirror.test' => 'hv9' );
    $run->('web.test');
    is_deeply( [ map { $_->{domain} } @built ], [qw{logs.test web.test}], 'a guest that is up is left alone, wherever it is' );

    %up   = ( 'mirror.test' => 'hv9', 'logs.test' => 'hv8' );
    $said = capture_stdout { Trog::Bin::Provisioner::main( '--recipes', $recipes, 'web.test' ) };
    my @lines = grep { m/mirror[.]test|logs[.]test/ } split( m/\n/, $said );
    is( scalar @lines, 1, 'the guests that are left up are said in one line, without the settings that name them' ) or diag $said;
    like( $lines[0] // q{}, qr/mirror[.]test[ ]on[ ]hv9,[ ]logs[.]test[ ]on[ ]hv8/, 'with the hypervisor of each' );
    %up = ( 'mirror.test' => 'hv9' );

    $run->(qw{--rebuild-upstream-guests web.test});
    is_deeply( [ map { $_->{domain} } @built ], [qw{mirror.test logs.test web.test}], 'and --rebuild-upstream-guests rebuilds it' );
    %up = ();

    $bin->redefine( build_guest => sub { my %args = @_; push( @built, \%args ); die "makefile failed\n" if $args{domain} eq 'mirror.test'; return 0 } );
    my $failed = $run->('web.test') // q{};
    like( $failed, qr/The[ ]build[ ]of[ ]mirror[.]test,/,       'a failed upstream stops the run' );
    like( $failed, qr/which[ ]web[.]test[ ]needs[ ]up[ ]first/, 'saying which domain needed it' );
    like( $failed, qr/makefile[ ]failed/,                       'and why it failed' );
    is( scalar @built, 1, 'before the next one' );

    # The mirror ships its logs to the collector, which downloads through the
    # mirror.  Both settings are weak, so neither guest waits for the other.
    $bin->redefine( build_guest => sub { my %args = @_; push( @built, \%args ); return 0 } );
    $recipes = upstream_fixture( 'mirror.test' => { aptmirror => {}, logshipper => { host => 'logs.test' } } );
    is( $run->('web.test'), undef, 'two guests that need each other only through weak settings are built' );
    is_deeply( [ map { $_->{domain} } @built ], [qw{mirror.test logs.test web.test}], 'the mirror first, then the collector, then the domain' );

    # A setting that no schema marks is strong.
    $recipes = upstream_fixture(
        'mirror.test' => { aptmirror    => {}, _global => { api => 'https://logs.test/v1' } },
        'logs.test'   => { logcollector => {}, _global => { api => 'https://mirror.test/v1' } },
    );
    like( $run->('web.test'), qr/mirror[.]test[ ]names[ ]logs[.]test[ ]in[ ]_global[.]api/, 'two guests that need each other through strong settings are refused, naming the setting' );
    is_deeply( \@built, [], 'before anything is built' );

    %up = ( 'mirror.test' => 'hv9' );
    like( $run->('web.test'), qr/cannot[ ]be[ ]built/, 'and so is a cycle with a guest that is not up' );
    is_deeply( \@built, [], 'still before anything is built' );

    %up = ( 'mirror.test' => 'hv9', 'logs.test' => 'hv9' );
    like( $run->('web.test'), qr/no[ ]terminal/, 'a cycle of guests that are up stops the run with nobody to ask' );
    is_deeply( \@built, [], 'before anything is built' );

    my $utils = Test::MockModule->new('Trog::Utils');
    my $answer;
    $utils->redefine( interactive => sub { 1 } );
    $utils->redefine( prompt      => sub { $answer } );

    $answer = 'n';
    like( $run->('web.test'), qr/web[.]test[ ]was[ ]not[ ]built/, 'with a terminal, it asks, and no stops it' );
    is_deeply( \@built, [], 'before anything is built' );

    $answer = 'y';
    is(
        exception {
            $said = capture_stdout { Trog::Bin::Provisioner::main( '--recipes', $recipes, 'web.test' ) }
        },
        undef,
        'and yes goes on'
    );
    like( $said, qr/mirror[.]test[ ]names[ ]logs[.]test[ ]in[ ]_global[.]api/, 'after it names the cycle' );
    like( $said, qr/none[ ]of[ ]them[ ]can[ ]be[ ]rebuilt/,                    'and what it stops' );
    is_deeply( [ map { $_->{domain} } @built ], ['web.test'], 'building only the domain, and leaving both guests of the cycle alone' );

    like( $run->(qw{--rebuild-upstream-guests web.test}), qr/cannot[ ]be[ ]built/, 'but --rebuild-upstream-guests, which would rebuild them, is refused' );
    like( $run->('logs.test'),                            qr/cannot[ ]be[ ]built/, 'and so is a guest of the cycle itself' );
};

subtest 'guest_is_up asks the whole fleet, whatever --hypervisor names' => sub {
    my ( %asked, $exists );
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( find => sub { ( undef, undef, %asked ) = @_; return bless {}, 'UpstreamProbe' } );
    no warnings 'once';
    local *UpstreamProbe::domain_exists = sub { $exists };
    local *UpstreamProbe::name          = sub { 'hv2' };
    use warnings;

    $exists = 1;
    is( Trog::Bin::Provisioner::guest_is_up( 'mirror.test', hypervisor => 'hv1', hvconf => '/bogus/hypervisors.conf' ), 'hv2', 'the hypervisor that has it' );
    ok( !exists $asked{hypervisor}, 'asking the fleet, and not only the hypervisor a missing guest goes to' );
    is( $asked{hvconf}, '/bogus/hypervisors.conf', 'the fleet of this run' );

    $exists = 0;
    is( Trog::Bin::Provisioner::guest_is_up('mirror.test'), undef, 'and nothing when none has it' );
};

subtest 'a failed build offers to go back to its snapshot' => sub {
    my @reverted;
    my $hv = Test::MockModule->new('Trog::HV');
    $hv->redefine( new => sub { bless {}, 'RollbackProbe' } );
    no warnings 'once';
    local *RollbackProbe::revert_snapshot = sub { push( @reverted, [ @_[ 1, 2 ] ] ); 1 };
    use warnings;

    local %Trog::Bin::Provisioner::SNAPSHOT = ( 'web.test' => 'before-reprovision-1' );
    my $offer = sub {
        my @args = @_;
        return capture_stdout { Trog::Bin::Provisioner::offer_rollback(@args) }
    };

    like( $offer->( 'new.test', 'rollback' ), qr/no[ ]guest[ ]before[ ]this[ ]run/,                          'a first build has nothing to go back to' );
    like( $offer->( 'web.test', 'keep' ),     qr/bin\/restore[ ]--name[ ]before-reprovision-1[ ]web[.]test/, 'keep leaves it, and says how to go back' );
    is_deeply( \@reverted, [], 'and reverts nothing' );

    like( $offer->( 'web.test', 'rollback' ), qr/back[ ]as[ ]it[ ]was/, 'rollback reverts' );
    is_deeply( \@reverted, [ [ 'web.test', 'before-reprovision-1' ] ], 'to the snapshot taken before the rebuild' );

    my $tty = tempdir( CLEANUP => 1 ) . '/tty';
    File::Slurper::Temp::write_text( $tty, "y\n" );
    local $Trog::Bin::Provisioner::TERMINAL = $tty;
    @reverted = ();
    $offer->( 'web.test', 'ask' );
    is( scalar @reverted, 1, 'ask reverts when the answer is yes' );

    local $Trog::Bin::Provisioner::TERMINAL = '/bogus/no-terminal';
    @reverted = ();
    like( $offer->( 'web.test', 'ask' ), qr/no[ ]terminal[ ]to[ ]ask[ ]on/, 'and with nobody to ask, it keeps the guest' );
    is_deeply( \@reverted, [], 'reverting nothing' );

    my $bin = Test::MockModule->new( 'Trog::Bin::Provisioner', no_auto => 1 );
    my @offered;
    $bin->redefine( offer_rollback => sub { push( @offered, [@_] ); 0 } );
    like(
        exception {
            Trog::Bin::Provisioner::with_rollback( 'web.test', 'keep', sub { die "makefile failed\n" } )
        },
        qr/\Amakefile[ ]failed$/m,
        'with_rollback dies with the error'
    );
    is_deeply( \@offered,                                                                         [ [ 'web.test', 'keep' ] ], 'after the offer' );
    is_deeply( [ Trog::Bin::Provisioner::with_rollback( 'web.test', 'keep', sub { ( 1, 2 ) } ) ], [ 1, 2 ],                   'and a build that works returns what it returned' );
};

subtest 'a run in the foreground of a tmux pane shows its state on the window' => sub {
    my @states;
    my $tmux = Test::MockModule->new('Trog::Tmux');
    $tmux->redefine( tmux    => sub { my ( $self, @args ) = @_; push @states, $args[5] if ( $args[4] // q{} ) eq '@provision_state'; return } );
    $tmux->redefine( watched => sub { return 0 } );
    $tmux->redefine( bell    => sub { return 1 } );
    my $badge;
    $tmux->redefine( badge => sub { return $badge } );

    # A tripwire in the first thing main does after the badge.
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    my %seen;
    $cookbook->redefine( configuration => sub { %seen = ( int => $SIG{INT}, term => $SIG{TERM} ); die "far enough\n" } );

    local $Trog::Bin::Provisioner::BADGE;
    $badge = bless { name => 'provision', pane => '%7' }, 'Trog::Tmux';
    local $Trog::Tmux::CURRENT = $badge;
    my $int_before = $SIG{INT};
    like( exception { Trog::Bin::Provisioner::main('web.test') }, qr/\Afar[ ]enough$/m, 'main got as far as the build' );
    is_deeply( \@states, ['building'], 'the badge says building before anything is built' );
    is( ref $seen{int},  'CODE',      'an interrupt exits, so that END says how the run ended' );
    is( ref $seen{term}, 'CODE',      'and so does SIGTERM' );
    is( $SIG{INT},       $int_before, 'and the handlers are put back after main' );

    @states = ();

    # What $? holds for a run that exited 7, and one that exited 255.
    my ( $exited_7, $exited_255 ) = ( 1792, 65_280 );
    local $? = $exited_7;
    Trog::Bin::Provisioner::finish_badge($exited_255);
    is_deeply( \@states, ['failed'], 'a run that exits with a failure ends as failed' );
    is( $?, $exited_7, 'and the exit status that END sees is left as it was' );
    @states = ();
    Trog::Bin::Provisioner::finish_badge(0);
    is_deeply( \@states, ['ok'], 'a run that exits with 0 ends as ok' );

    my $tty = tempdir( CLEANUP => 1 ) . '/tty';
    File::Slurper::Temp::write_text( $tty, "n\n" );
    local $Trog::Bin::Provisioner::TERMINAL = $tty;
    $badge->{state} = 'building';
    @states = ();
    is( Trog::Bin::Provisioner::ask_rollback( 'web.test', 'before-reprovision-1' ), 'keep', 'the question of the rollback is answered' );
    is_deeply( \@states, [qw{asking building}], 'and the badge said asking while it waited' );

    # Without a badge: no handlers, and nothing at the end.
    $badge = undef;
    local $Trog::Bin::Provisioner::BADGE;
    @states = ();
    like( exception { Trog::Bin::Provisioner::main('web.test') }, qr/\Afar[ ]enough$/m, 'a run with no badge gets as far' );
    is( $seen{int},                                        $int_before, 'and an interrupt stops it as it always did' );
    is( Trog::Bin::Provisioner::finish_badge($exited_255), undef,       'its end sets nothing' );
    is_deeply( \@states, [], 'and tmux hears nothing' );
};

done_testing;

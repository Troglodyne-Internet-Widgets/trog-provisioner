#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/hv.t - Trog::HV: connection URIs, paths, libvirt and capacity

=cut

# A -f or -x in here is asserting on a file this test just made, in a temporary
# directory nothing else can see.  There is no window for it to be wrong in, so
# the TOCTOU policies have nothing to catch.
## no critic (ValuesAndExpressions::ProhibitFiletest_f, ValuesAndExpressions::ProhibitFiletest_rwxRWX)

use Test::More;
use Test::Fatal   qw{exception};
use Capture::Tiny qw{capture_stdout};
use File::Temp    qw{tempdir};
use List::Util    qw{any};
use File::Basename();
use File::Slurper();
use File::Slurper::Temp();
use File::Which();
use Test::MockModule qw{strict};
use Config::Simple();
use IPC::Run3();
use Time::HiRes qw{sleep time};
use FindBin;

use FindBin::libs;
use Provisioner::Vars();

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo
use Trog::HV();
use Trog::Hypervisors();
use Provisioner::Cookbook();

# Loaded so Test::MockModule has a package to attach to: Trog::HV requires its
# backend lazily, and it is named only as a string below.
use Trog::HV::Libvirt();
use Trog::HV::Linode();    ## no critic (ProhibitUnusedImports) -- takes_key asks the class by name for its config_keys
use JSON::Validator::Schema::Troglodyne();

# Every subtest wants a hypervisor of its own, and new() hands back the last one
# it built unless you ask for something different.
sub fresh (@args) {
    Trog::HV->forget();
    return Trog::HV->new(@args);
}

# --- Defaults: no URI means we are the hypervisor -----------------------------
subtest 'default connection is local' => sub {
    my $hv = fresh();
    is( $hv->uri, 'qemu:///system', 'defaults to qemu:///system' );
    ok( $hv->is_local,  'is_local' );
    ok( !$hv->explicit, 'not explicit, so libvirt resolves its own default' );
    is( $hv->ssh_target, undef, 'no ssh target' );
    is( $hv->ssh,        undef, 'and nothing to connect to' );
};

subtest 'new() is a singleton' => sub {
    my $configured = fresh( uri => 'qemu+ssh://root@hv1.example.test/system' );
    is(
        Trog::HV->new()->uri, 'qemu+ssh://root@hv1.example.test/system',
        'a later new() with no arguments finds the hypervisor we configured'
    );
    is( Trog::HV->new(), $configured, 'and it is the very same object' );

    my $other = Trog::HV->new( uri => 'qemu+ssh://root@hv2.example.test/system' );
    isnt( $other, $configured, 'asking for a different URI builds a different one' );
    is(
        Trog::HV->new()->uri, 'qemu+ssh://root@hv2.example.test/system',
        'which becomes the one everything else sees'
    );
};

subtest 'explicitly asking for the local URI is still explicit' => sub {
    my $hv = fresh( uri => 'qemu:///system' );
    ok( $hv->is_local, 'still local' );
    ok( $hv->explicit, 'explicit' );
};

# --- URI parsing --------------------------------------------------------------
subtest 'qemu+ssh URI' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv1.example.test/system' );
    ok( !$hv->is_local, 'remote' );
    is( $hv->ssh_target, 'root@hv1.example.test', 'ssh target' );
    is( $hv->ssh_user,   'root',                  'ssh user' );
    is( $hv->ssh_port,   22,                      'port falls back to 22' );
};

subtest 'qemu+ssh URI with a port' => sub {
    my $hv = fresh( uri => 'qemu+ssh://admin@10.0.0.5:2222/system' );
    is( $hv->ssh_target, 'admin@10.0.0.5', 'ssh target' );
    is( $hv->ssh_port,   2222,             'port from URI' );
};

subtest 'bracketed IPv6 host' => sub {
    my $hv = fresh( uri => 'qemu+libssh2://[fe80::1]:22/system' );
    is( $hv->ssh_host, 'fe80::1', 'host unbracketed' );
    is( $hv->ssh_port, 22,        'port' );
};

subtest 'unparseable URI dies' => sub {
    Trog::HV->forget();
    like( exception { Trog::HV->new( uri => 'not a uri' ) }, qr/Could[ ]not[ ]parse[ ]libvirt[ ]connection[ ]URI/, 'dies loudly' );
};

# --- Transports that give us no shell ----------------------------------------
subtest 'a remote transport with no shell is refused up front' => sub {
    Trog::HV->forget();
    my $err = exception { Trog::HV->new( uri => 'qemu+tcp://hv2.example.test/system' ) };
    like( $err, qr/gives[ ]us[ ]no[ ]shell/, 'tcp:// is rejected rather than half-working' );
    like( $err, qr/qemu\+ssh:\/\/root/,      'and names the transport to use instead' );
};

# --- Paths --------------------------------------------------------------------
subtest 'pool and domain paths default the way they always did' => sub {
    my $hv = fresh();
    is( $hv->pool_path,  '/opt/terraform/disks', 'pool_path' );
    is( $hv->domain_dir, '/opt/domains',         'domain_dir' );

    my $set = fresh( uri => 'qemu+ssh://hv/system', pool_path => '/srv/pool', domain_dir => '/srv/domains' );
    is( $set->pool_path,  '/srv/pool',    'pool_path override' );
    is( $set->domain_dir, '/srv/domains', 'domain_dir override' );
};

# bin/new_config writes the directory of each domain under basedir, and
# bin/provision reads provision.conf under the default.
subtest 'the default domain directory is the basedir that the configuration names' => sub {
    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
    is( Trog::HV->default_domain_dir, '/opt/domains', 'with no recipes.yaml, /opt/domains' );

    File::Slurper::Temp::write_text( Trog::Config->path('recipes.yaml'), "_base:\n    _global:\n        admin_user: someadmin\n" );
    is( Trog::HV->default_domain_dir, '/opt/domains', 'and with one that names no basedir' );

    File::Slurper::Temp::write_text( Trog::Config->path('recipes.yaml'), "_base:\n    _global:\n        basedir: /bogus/domains\n" );
    is( Trog::HV->default_domain_dir, '/bogus/domains', 'and its basedir when it names one' );
    is( fresh()->domain_dir,          '/bogus/domains', 'which a hypervisor with none of its own takes' );
};

subtest 'a backend that leaves something out is told what' => sub {
    my @owed = qw{
      build block_keys capacity client_module
      domain_exists annihilate_domain guest_names guest_ssh_ip nat_address on_nat_network
      snapshot_names snapshot_current_name create_snapshot revert_snapshot
      prepare_host release_seed guest_volumes prune_base_images uri guest_disks
      define_domain cloudinit_iso eject_cdrom pool_path pool_target base_image
      create_disk lease_ip release_dhcp_lease guest_mac nic_slots nic_names has_tpm
    };

    {

        package Trog::HV::HalfDone;
        use parent -norequire, 'Trog::HV';
    }
    my $half = bless {}, 'Trog::HV::HalfDone';

    # In words, at the call, rather than "Can't locate object method" from
    # somewhere up in bin/provision.
    foreach my $method (@owed) {
        my $err = exception { $half->$method('vm.test') };
        ok( $err, "$method dies" );
        like( $err, qr/\ATrog::HV::HalfDone[ ]does[ ]not[ ]implement[ ]\Q$method\E,[ ]which[ ]every[ ]backend[ ]of[ ]Trog::HV[ ]has[ ]to$/, 'naming the backend and what it owes' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)
    }

    # And the two there are owe nothing.
    foreach my $backend ( Trog::HV->backends ) {
        my @missing = grep { $backend->can($_) == Trog::HV->can($_) } @owed;
        is_deeply( \@missing, [], "$backend implements every one of them" );
    }
};

subtest 'a cloud backend that leaves a call to its service out is told what' => sub {
    my @owed = qw{api server create_guest rebuild_guest};

    {

        package Trog::HV::Cloud::HalfDone;
        use parent -norequire, 'Trog::HV::Cloud';
    }
    my $half = bless {}, 'Trog::HV::Cloud::HalfDone';
    foreach my $method (@owed) {
        like( exception { $half->$method('vm.test') }, qr/\ATrog::HV::Cloud::HalfDone[ ]does[ ]not[ ]implement[ ]\Q$method\E,[ ]which[ ]every[ ]backend[ ]of[ ]Trog::HV::Cloud[ ]has[ ]to$/, "$method names the class that declares it" );    ## no critic (RegularExpressions::ProhibitComplexRegexes)
    }

    foreach my $backend ( grep { $_->isa('Trog::HV::Cloud') } Trog::HV->backends ) {
        my @missing = grep { $backend->can($_) == Trog::HV::Cloud->can($_) } @owed;
        is_deeply( \@missing, [], "$backend implements every one of them" );
    }
};

subtest 'what a guest names to be sized on a backend is a setting the schema declares' => sub {
    my %schema   = Provisioner::Cookbook->global_schema;
    my @backends = grep { local ($_) = $_; defined $_->size_key } Trog::HV->backends;

    ok scalar @backends, 'there are backends that size a guest by a key of their own, so this checks something';
    for my $backend (@backends) { ok exists $schema{properties}{ $backend->size_key }, "$backend sizes a guest by " . $backend->size_key . ', which _global accepts'; }
};

subtest 'a hypervisor can be given a pool and a slice of its own' => sub {

    # Both default to what every hypervisor built by the old tool has, so a
    # fleet that says nothing behaves exactly as it did.
    my $hv = fresh();
    is( $hv->pool_name, 'tf_disks', 'the pool everything has always used' );
    is( $hv->partition, undef,      'and no partition, which libvirt reads as /machine' );

    # Named because pool_path alone cannot do it: libvirt looks a pool up by
    # name, so a path given beside the name of a pool that already exists
    # somewhere else is ignored and every volume lands in the existing one --
    # silently, which is somebody believing in a quota that is not there.
    my $own = fresh(
        uri       => 'qemu+ssh://hv/system',
        pool_path => '/srv/vm-disks/runner',
        pool_name => 'runner_disks',
        partition => '/machine/runner',
    );
    is( $own->pool_name, 'runner_disks',         'the pool it was given' );
    is( $own->pool_path, '/srv/vm-disks/runner', 'at the path it was given' );
    is( $own->partition, '/machine/runner',      'and the slice its guests are placed in' );
};

subtest 'prepare_host installs virtiofs-better, and the rule that lets libvirtd run it' => sub {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    my ( @did, %files, $confinement, $session );
    $mock->redefine( mkpath          => sub { 1 } );
    $mock->redefine( is_session      => sub { $session } );
    $mock->redefine( file_exists     => sub ( $, $path ) { exists $files{$path} ? 1 : 0 } );
    $mock->redefine( put_file        => sub ( $, $from, $to, % ) { push @did, "put $to"; $files{$to} = q{}; 1 } );
    $mock->redefine( run_sudo        => sub ( $, @argv ) { push @did, "@argv"; 0 } );
    $mock->redefine( run_sudo_or_die => sub ( $, @argv ) { push @did, "@argv"; 1 } );
    $mock->redefine( capture_cmd     => sub ( $, $cmd ) { index( $cmd, q{attr/current} ) >= 0 ? $confinement : q{} } );

    # grep -rqsF $path /etc/apparmor.d, against the files above.
    $mock->redefine(
        run_cmd => sub ( $, @argv ) {
            ( any { index( $_, $argv[2] ) >= 0 } values %files ) ? 0 : 1;
        }
    );
    $mock->redefine(
        rewrite_lines => sub ( $, $path, %how ) {
            push @did, "rewrite $path";
            $files{$path} = join q{}, ( $files{$path} // q{} ), map { "$_\n" } @{ $how{add} };
            1;
        }
    );
    my $local = '/etc/apparmor.d/local/usr.sbin.libvirtd';

    $confinement = "libvirtd (enforce)\n";
    my $hv = fresh( uri => 'qemu+ssh://root@hv.test/system' );
    is( $hv->prepare_host('/bogus/virtiofs-better'), 1, 'a confined libvirtd on a new hypervisor is prepared' );
    is_deeply(
        \@did,
        [ 'put /usr/libexec/virtiofs-better', 'chmod 0755 /usr/libexec/virtiofs-better', "rewrite $local", 'apparmor_parser -r /etc/apparmor.d/usr.sbin.libvirtd' ],
        'with the shim, and then the rule in the file of local rules, and the profile loaded again'
    );
    is( $files{$local}, "/usr/libexec/virtiofs-better PUx,\n", 'the rule lets libvirtd run the shim' );
    ok( $hv->libvirtd_may_run_shim, 'and the next question sees the rule, and not the answer from before' );

    @did = ();
    is( $hv->prepare_host('/bogus/virtiofs-better'), 1, 'a second run is prepared' );
    is_deeply( \@did, [], 'and changes nothing' );

    %files = ( '/usr/libexec/virtiofs-better' => q{} );
    $hv    = fresh( uri => 'qemu+ssh://root@hv.test/system' );
    $hv->prepare_host('/bogus/virtiofs-better');
    is_deeply( \@did, [ "rewrite $local", 'apparmor_parser -r /etc/apparmor.d/usr.sbin.libvirtd' ], 'a hypervisor that has the shim and lost its rule gets the rule back' );

    ( @did, %files ) = ();
    $confinement = "unconfined\n";
    $hv          = fresh( uri => 'qemu+ssh://root@hv.test/system' );
    $hv->prepare_host('/bogus/virtiofs-better');
    is_deeply( \@did, [ 'put /usr/libexec/virtiofs-better', 'chmod 0755 /usr/libexec/virtiofs-better' ], 'a libvirtd that AppArmor does not confine gets no rule' );

    ( @did,         %files )   = ();
    ( $confinement, $session ) = ( "libvirtd (enforce)\n", 1 );
    $hv = fresh( uri => 'qemu+ssh://root@hv.test/session' );
    $hv->prepare_host('/bogus/virtiofs-better');
    is_deeply( \@did, [], 'and a session, which has no virtiofs share, gets neither' );
};

subtest 'an existing pool says where it is, and is believed' => sub {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { FakePoolVMM->new('/var/lib/libvirt/images') } );

    is(
        fresh( uri => 'qemu+ssh://hv/system' )->pool_target('tf_disks'), '/var/lib/libvirt/images',
        'read straight out of the pool XML'
    );
    is(
        fresh( uri => 'qemu+ssh://hv/system' )->pool_path, '/var/lib/libvirt/images',
        'and used, rather than where we would have put one'
    );

    # An explicit setting still wins; it is the guess we are replacing.
    is(
        fresh( uri => 'qemu+ssh://hv/system', pool_path => '/srv/pool' )->pool_path, '/srv/pool',
        'pool_path from the config still wins'
    );

    # No pool yet, or no libvirt to ask: fall back rather than blow up.
    $mock->redefine( vmm => sub { die "no libvirt here\n" } );
    is( fresh( uri => 'qemu+ssh://hv/system' )->pool_target('tf_disks'), undef,                  'undef when we cannot ask' );
    is( fresh( uri => 'qemu+ssh://hv/system' )->pool_path,               '/opt/terraform/disks', 'and the default stands' );
};

{

    package FakePoolVMM;

    sub new                                   { my ( $class, $path ) = @_; return bless { path => $path }, $class }
    sub get_storage_pool_by_name ( $self, $ ) { return FakePool->new( $self->{path} ) }
}

{

    package FakePool;

    sub new { my ( $class, $path ) = @_; return bless { path => $path }, $class }

    sub get_xml_description {
        my ($self) = @_;
        return qq{<pool type='dir'><name>tf_disks</name>} . qq{<target><path>$self->{path}</path><permissions><mode>0755</mode></permissions></target></pool>};
    }
}

# --- Which address we SSH to on the guest ------------------------------------
subtest 'guest_ssh_ip' => sub {
    my $dir = tempdir( CLEANUP => 1 );

    File::Slurper::Temp::write_text( "$dir/with.conf", "ips=203.0.113.10\n" );
    my $conf_with = Config::Simple->new("$dir/with.conf");

    File::Slurper::Temp::write_text( "$dir/without.conf", "size=42949672960\n" );
    my $conf_without = Config::Simple->new("$dir/without.conf");

    my $local = fresh();
    is(
        $local->guest_ssh_ip( $conf_with, '192.168.122.50' ), '192.168.122.50',
        'a local hypervisor uses the NAT lease, as it always did'
    );
    is(
        $local->guest_ssh_ip( $conf_without, '192.168.122.50' ), '192.168.122.50',
        'even with no static IP configured'
    );

    my $remote = fresh( uri => 'qemu+ssh://hv1/system' );
    is(
        $remote->guest_ssh_ip( $conf_with, '192.168.122.50' ), '203.0.113.10',
        'a remote hypervisor uses the bridged static IP, which we can actually route to'
    );

    # Whether this machine is on the NAT network of the hypervisor is whether
    # the hypervisor leased it an address there.
    my $mock   = Test::MockModule->new('Trog::HV::Libvirt');
    my $local_ = Test::MockModule->new('Trog::Local');
    $mock->redefine( lease_ips => sub { return qw{192.168.122.251 192.168.122.50} } );
    $local_->redefine( holds_address => sub ( $, $address ) { return $address eq '192.168.122.251' ? 1 : 0 } );

    $remote = fresh( uri => 'qemu+ssh://hv1/system' );
    is( $remote->guest_ssh_ip( $conf_without, '192.168.122.50' ), '192.168.122.50', 'a remote hypervisor that leased this machine an address on its NAT network uses the lease' );
    is( $remote->guest_ssh_ip( $conf_with,    '192.168.122.50' ), '203.0.113.10',   'but a static address still comes first' );

    $local_->redefine( holds_address => sub { return 0 } );
    $remote = fresh( uri => 'qemu+ssh://hv1/system' );
    my $err = exception { $remote->guest_ssh_ip( $conf_without, '192.168.122.50' ) };
    like( $err, qr/requires[ ]the[ ]guest[ ]to[ ]have[ ]a/, 'and says so when there is none, and this machine is not on that network' );
    like( $err, qr/\bips\b/,                                'naming the config key to set' );
    like( $err, qr/NAT[ ]network/,                          'and the other way to reach it' );
};

subtest 'address_report names each address of a new guest, and what it is' => sub {
    my $both = Trog::HV::Libvirt::address_report(qw{web.test 192.168.122.50 203.0.113.10});
    like( $both, qr/NAT[ ]lease:\s+192[.]168[.]122[.]50,/,    'the lease, as the NAT lease' );
    like( $both, qr/only[ ]the[ ]hypervisor[ ]and[ ]its/,     'which only the hypervisor and its guests reach' );
    like( $both, qr/static[ ]address:\s+203[.]0[.]113[.]10,/, 'and the address from ips, as the static one' );

    my $lease_only = Trog::HV::Libvirt::address_report( 'web.test', '192.168.122.50' );
    unlike( $lease_only, qr/static/, 'a guest with no ips has only its lease' );
};

subtest 'nat_address: the lease of a guest, when this machine can reach it' => sub {
    my $mock   = Test::MockModule->new('Trog::HV::Libvirt');
    my $local_ = Test::MockModule->new('Trog::Local');
    $mock->redefine( lease_ips => sub ( $, $network, %opts ) { return defined $opts{mac} ? ('192.168.122.50') : qw{192.168.122.251 192.168.122.50} } );

    $local_->redefine( holds_address => sub ( $, $address ) { return $address eq '192.168.122.251' ? 1 : 0 } );
    is( fresh( uri => 'qemu+ssh://hv1/system' )->nat_address('vm.test'), '192.168.122.50', 'from a machine on the NAT network of the hypervisor' );
    is( fresh()->nat_address('vm.test'),                                 '192.168.122.50', 'and from the hypervisor itself' );

    $local_->redefine( holds_address => sub { return 0 } );
    is( fresh( uri => 'qemu+ssh://hv1/system' )->nat_address('vm.test'), undef, 'and not from anywhere else' );
};

# --- The URI terraform gets is not always the one Sys::Virt gets -------------
# --- Local file operations degrade to plain filesystem calls ------------------
subtest 'local file helpers' => sub {
    my $hv  = fresh();
    my $dir = tempdir( CLEANUP => 1 );

    ok( !$hv->file_exists("$dir/nope"), 'file_exists false for missing' );
    ok( $hv->mkpath("$dir/a/b/c"),      'mkpath' );
    ok( -d "$dir/a/b/c",                'directory made' );

    $hv->write_text( "$dir/f", "hello\n" );
    ok( $hv->file_exists("$dir/f"), 'file_exists true after write' );
    is( $hv->read_text("$dir/f"), "hello\n", 'read_text' );

    $hv->remove("$dir/f");
    ok( !-f "$dir/f", 'remove' );

    is_deeply( [ sort $hv->list_dir($dir) ],     ['a'], 'list_dir names what is in a directory' );
    is_deeply( [ $hv->list_dir("$dir/nosuch") ], [],    'and says nothing about one that is not there' );

    $hv->remove_tree("$dir/a");
    ok( !-e "$dir/a", 'remove_tree takes the directory and what is under it' );
};

subtest 'append_line does not duplicate' => sub {
    my $hv  = fresh();
    my $dir = tempdir( CLEANUP => 1 );
    my $ak  = "$dir/.ssh/authorized_keys";

    $hv->append_line( $ak, 'ssh-rsa AAAA one' );
    $hv->append_line( $ak, 'ssh-rsa BBBB two' );
    $hv->append_line( $ak, 'ssh-rsa AAAA one' );

    my @lines = split( m/\n/, File::Slurper::read_text($ak) );
    is( scalar(@lines), 2, 'the repeated key was only written once' );
    is_deeply( \@lines, [ 'ssh-rsa AAAA one', 'ssh-rsa BBBB two' ], 'in order' );
};

# --- from_config --------------------------------------------------------------
subtest 'from_config reads provision.conf, the command line wins' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = "$dir/provision.conf";
    File::Slurper::Temp::write_text(
        $file,
        join(
            "\n", qw{
              libvirt_uri=qemu+ssh://confuser@confhv/system
              pool_path=/srv/pool
              domain_dir=/srv/domains
              dhcp_nics=virbr7
              static_nics=br7
              ip_pool_br7=192.0.2.0/28
              gateway_br7=192.0.2.1
              pool_name=runner_disks
              partition=/machine/runner
            }
          )
          . "\n"
    );

    my $config = Config::Simple->new($file);

    Trog::HV->forget();
    my $from_conf = Trog::HV->from_config($config);
    is( $from_conf->uri,        'qemu+ssh://confuser@confhv/system', 'uri from config' );
    is( $from_conf->ssh_target, 'confuser@confhv',                   'ssh host/user inferred from it' );
    is( $from_conf->pool_path,  '/srv/pool',                         'pool_path from config' );
    is( $from_conf->domain_dir, '/srv/domains',                      'domain_dir from config' );
    is_deeply( [ $from_conf->nic_bridges ], [qw{virbr7 br7}],             'the adapters from config, no probing' );
    is_deeply( $from_conf->nic_pool('br7'), { cidr => ['192.0.2.0/28'] }, 'and the pool of the static one, by a key that no backend names' );
    is( $from_conf->nic_gateway('br7'), '192.0.2.1',       'and its gateway' );
    is( $from_conf->pool_name,          'runner_disks',    'pool_name from config' );
    is( $from_conf->partition,          '/machine/runner', 'partition from config' );

    my $overridden = Trog::HV->from_config( $config, uri => 'qemu+ssh://cli/system' );
    is( $overridden->uri, 'qemu+ssh://cli/system', 'a uri passed here beats the one in the config' );

    # An empty option is one nobody gave, as new() reads it, so the file still
    # answers.
    my $unset = Trog::HV->from_config( $config, uri => q{}, domain_dir => q{} );
    is( $unset->uri,        'qemu+ssh://confuser@confhv/system', 'an empty uri does not hide libvirt_uri' );
    is( $unset->domain_dir, '/srv/domains',                      'nor an empty domain_dir the one in the file' );

    Trog::HV->forget();
    ok( Trog::HV->from_config(undef)->is_local, 'a missing config is just the local hypervisor' );

    like(
        exception { Trog::HV->from_config( { libvirt_uri => 'qemu:///system', bridge_device => 'br0', pool_cidr => '192.0.2.0/24' } ) },
        qr/now[ ]static_nics,[ ]pool_cidr,[ ]which/,
        'and a key that the adapters replaced is refused, with what to name instead'
    );
};

subtest 'takes_key: the keys that a block of each backend reads' => sub {
    my $libvirt = 'Trog::HV::Libvirt';
    ok( Trog::HV->takes_key( $libvirt,  'libvirt_uri' ),    'the key of its marker, by its name in the file' );
    ok( Trog::HV->takes_key( $libvirt,  'ip_db' ),          'a key of its config_keys' );
    ok( Trog::HV->takes_key( $libvirt,  'reserve_memory' ), 'a limit, which every block has' );
    ok( Trog::HV->takes_key( $libvirt,  'resolvers' ),      'and a key of the network' );
    ok( Trog::HV->takes_key( $libvirt,  'gateway_br0' ),    'a key of an adapter, for a backend that reads static_nics' );
    ok( !Trog::HV->takes_key( $libvirt, 'uri' ),            'not the name of its option, which the file does not use' );
    ok( !Trog::HV->takes_key( $libvirt, 'linode_token' ),   'nor a key of another backend' );

    ok( Trog::HV->takes_key( 'Trog::HV::Linode',  'region' ),      'a key of the other backend, for it' );
    ok( !Trog::HV->takes_key( 'Trog::HV::Linode', 'gateway_br0' ), 'and no key of an adapter, because its guests get the adapters of its service' );
};

subtest 'key_schema: the schema of one key of a block' => sub {
    my $libvirt = 'Trog::HV::Libvirt';
    is( Trog::HV->key_schema( $libvirt,           'static_nics' )->{type}, 'array',   'a property of the backend' );
    is( Trog::HV->key_schema( $libvirt,           'prefix_br0' )->{type},  'integer', 'the pattern that the key of an adapter matches' );
    is( Trog::HV->key_schema( $libvirt,           'linode_token' ),        undef,     'and none for a key that the backend does not read' );
    is( Trog::HV->key_schema( 'Trog::HV::Linode', 'prefix_br0' ),          undef,     'nor for the key of an adapter, to a backend with no static adapters' );
};

subtest 'block_schema: each backend describes the block of hypervisors.conf that it reads' => sub {
    my $libvirt = Trog::HV->block_schema('Trog::HV::Libvirt');
    is( $libvirt->{additionalProperties},                0,         'a block takes no key that the schema does not name' );
    is( $libvirt->{properties}{libvirt_uri}{'x-option'}, 'uri',     'with the option of a key whose name differs from it' );
    is( $libvirt->{properties}{max_memory}{type},        'integer', 'and a type for each key of the backend' );
    is( $libvirt->{properties}{reserve_cpus}{type},      'integer', 'and for each key of every block' );
    ok( $libvirt->{properties}{transfer_ip}{'x-reader'}, 'which marks the keys about the machine that reads the file' );
    ok( !$libvirt->{properties}{resolvers}{'x-reader'},  'and not those about the hypervisor' );
    is_deeply( [ sort keys %{ $libvirt->{patternProperties} } ], [qw{^gateway_. ^ip_addresses_. ^ip_pool_. ^prefix_.}], 'and the keys of an adapter, as patterns' );

    my $validator = JSON::Validator::Schema::Troglodyne->new;
    my %block     = ( libvirt_uri => 'qemu:///system', resolvers => ['192.0.2.1'], static_nics => ['br0'], gateway_br0 => '192.0.2.1' );
    is_deeply( [ $validator->validate( \%block, $libvirt ) ], [], 'a block of the file validates against it' );
    ok( scalar $validator->validate( { %block, bogus       => 1 },        $libvirt ), 'and a key that no backend reads does not' );
    ok( scalar $validator->validate( { %block, gateway_br0 => 'nope' },   $libvirt ), 'nor a gateway that is not an address' );
    ok( scalar $validator->validate( { %block, static_nics => ['b r0'] }, $libvirt ), 'nor a bridge that is not the name of a link' );

    my $linode = Trog::HV->block_schema('Trog::HV::Linode');
    ok( !exists $linode->{patternProperties},       'a backend that does not read static_nics takes no key of an adapter' );
    ok( !exists $linode->{properties}{libvirt_uri}, 'nor a key of another backend' );

    $libvirt->{properties}{bogus} = {};
    ok( !Trog::HV->block_schema('Trog::HV::Libvirt')->{properties}{bogus}, 'and each call gets a schema of its own to change' );

    my %key_of = Trog::HV::Libvirt->config_keys;
    is( $key_of{uri},   'libvirt_uri', 'config_keys pairs an option with its key from the schema' );
    is( $key_of{ip_db}, 'ip_db',       'and a key with no x-option with itself' );
};

subtest 'list_value: a list as hypervisors.conf gives it' => sub {
    is_deeply( [ Trog::HV::list_value('br0') ],                 ['br0'],          'one item, which Config::Simple gives as a string' );
    is_deeply( [ Trog::HV::list_value( [ 'br0', 'virbr1' ] ) ], [qw{br0 virbr1}], 'several, which it gives as an array' );
    is_deeply( [ Trog::HV::list_value('br0  virbr1,') ],        [qw{br0 virbr1}], 'and blanks and a trailing comma make no empty item' );
};

subtest 'a bridge nothing can find says where to name it' => sub {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( capture_cmd => sub { return q{} } );
    $mock->redefine( network_vmm => sub { die "no default network\n" } );
    my $hv = Trog::HV->candidate( uri => 'qemu+ssh://root@hv.test/system' );

    # The same key is read from either file, depending on whether there is a fleet.
    my $why = exception { $hv->lease_nic };
    like( $why, qr/Set[ ]dhcp_nics[ ]in[ ]this[ ]hypervisor's[ ]block/, 'in hypervisors.conf, where a fleet reads it' );
    like( $why, qr/in[ ]provision[.]conf[ ]if[ ]there[ ]is[ ]no/,       'or in provision.conf, without one' );
};

# --- has_tpm ------------------------------------------------------------------
subtest 'a guest gets a TPM only where one means something' => sub {
    my ( $asked, $answer );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( capture_cmd => sub { my ( undef, @argv ) = @_; $asked = join( q{ }, @argv ); return $answer } );

    # Both halves: hardware here, and swtpm to emulate one there.  The command
    # says yes or says nothing, so anything that is not yes is no.
    foreach my $case ( [ "yes\n", 1, 'both halves' ], [ '', 0, 'neither' ], [ undef, 0, 'a command that said nothing at all' ] ) {
        my ( $said, $expected, $what ) = @$case;
        Trog::HV->forget();
        my $hv = Trog::HV->new();
        $answer = $said;
        is( $hv->has_tpm, $expected, "$what: has_tpm is $expected" );
    }

    like( $asked, qr{/dev/tpmrm0}, 'asks the hypervisor for its own TPM' );
    like( $asked, qr{swtpm},       'and for something to emulate one with' );

    # Asked once: this is a shell out to the hypervisor, per guest built.
    Trog::HV->forget();
    my $hv = Trog::HV->new();
    $answer = "yes\n";
    $hv->has_tpm;
    $answer = '';
    is( $hv->has_tpm, 1, 'and the answer is remembered rather than asked again' );
};

# --- Remote path, exercised against a mocked connection -----------------------
#
# Net::OpenSSH::More connects in its constructor, so there is no way to build a
# real one without a real hypervisor.  Mock it, and assert on what we ask it to
# do -- which since nothing goes through sftp any more is entirely commands and
# the streams we hand them.
# The command that the far side runs, once its shell has set the variables
# that Trog::Machine::unpaged puts in front of it.
sub as_run (@cmd) {
    return ( $cmd[0] =~ s/\Aexport\ [^;]*;\ //r ) if @cmd == 1;
    splice @cmd, 0, 1 + @Trog::Machine::NO_PAGER if $cmd[0] eq 'env';
    return @cmd;
}

subtest 'remote work goes through commands with an exit status' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@fakehv:2222/system' );

    my ( @connected, @commands, %files );

    my $mock = Test::MockModule->new('Net::OpenSSH::More');
    $mock->redefine(
        new => sub {
            my ( $class, %opts ) = @_;
            @connected = %opts;
            return bless {}, $class;
        }
    );

    # Stand in for the far side: `tee PATH` writes its stdin there, `cat PATH`
    # reads it back, `test -f` answers for it.
    $mock->redefine(
        system => sub {
            my ( $self, $opts, @cmd ) = @_;
            push @commands, { opts => $opts, cmd => [@cmd] };

            my @argv = @cmd;
            shift @argv if $argv[0] eq 'sudo';

            if ( $argv[0] eq 'tee' ) {
                my $append = $argv[1] eq '-a';
                shift @argv if $append;

                my $content = $opts->{stdin_data};
                $content = do {
                    open( my $fh, '<', $opts->{stdin_file} ) or return 0;
                    local $/;
                    my $slurped = <$fh>;
                    close($fh) or die "Could not close $opts->{stdin_file}: $!";
                    $slurped;
                } if defined $opts->{stdin_file};

                $append ? ( $files{ $argv[1] } .= $content ) : ( $files{ $argv[1] } = $content );
                return 1;
            }
            return exists $files{ $argv[2] } ? 1 : 0 if $argv[0] eq 'test';
            return 1;
        }
    );

    # run_sudo goes through capture2, and this far side has passwordless sudo.
    $mock->redefine(
        capture2 => sub {
            my ( $self, $opts, @cmd ) = @_;
            push @commands, { opts => $opts, cmd => [@cmd] };

            my @argv = grep { $_ ne 'sudo' && $_ ne '-n' && $_ ne '-S' && $_ ne '-p' && length } @cmd;    ## no critic (ValuesAndExpressions::ProhibitDefinedBeforeLength) -- an argument of "0" is still an argument
            $files{ $argv[2] } = delete $files{ $argv[1] } if $argv[0] eq 'mv';

            $? = 0;                                                                                       ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real call
            return ( '', '' );
        }
    );
    $mock->redefine(
        capture => sub {
            my ( $self, $opts, @cmd ) = @_;
            push @commands, { opts => $opts, cmd => [@cmd] };
            return $files{ $cmd[1] };
        }
    );
    $mock->redefine( error => sub { 0 } );
    $mock->redefine(
        cmd => sub {
            my ( $self, @cmd ) = @_;
            @cmd = as_run(@cmd);
            push @commands, { cmd => [@cmd] };
            return ( '/tmp/staged.XXXX', '', 0 ) if "@cmd" eq 'mktemp';
            return ( "output of @cmd",   '', 0 );
        }
    );
    $mock->redefine(
        cmd_exit_code => sub {
            my ( $self, @cmd ) = @_;
            @cmd = as_run(@cmd);
            push @commands, { cmd => [@cmd] };
            my @argv = @cmd;
            shift @argv if $argv[0] eq 'sudo';

            return exists $files{ $argv[2] } ? 0 : 1 if $argv[0] eq 'test';
            if ( $argv[0] eq 'grep' ) {
                my ( $line, $file ) = @argv[ -2, -1 ];
                return 1 unless defined $files{$file};
                return ( grep { $_ eq $line } split( m/\n/, $files{$file} ) ) ? 0 : 1;
            }
            return 0;
        }
    );
    $mock->redefine( sftp => sub { die "nothing should be reaching sftp any more\n" } );

    # The connection is built from the URI, and only once.
    is( $hv->capture_cmd('id -un'), 'output of id -un', 'capture returns stdout' );
    my %opts = @connected;
    is( $opts{host}, 'fakehv', 'host from the URI' );
    is( $opts{user}, 'root',   'user from the URI' );
    is( $opts{port}, 2222,     'port from the URI' );
    ok( !$opts{use_persistent_shell}, 'the persistent shell is off, our commands are one-shot' );
    is( $hv->ssh, $hv->ssh, 'the connection is opened once and kept' );

    # Arguments go over as a list; Net::OpenSSH does the escaping we used to.
    my $nasty = "a b\tc 'quoted' \$HOME * ; rm -rf /";
    is( $hv->run_cmd( 'touch', $nasty ), 0, 'run returns the exit code' );
    is_deeply( $commands[-1]{cmd}, [ 'touch', $nasty ], 'unmangled, not pre-quoted' );

    # Content is poured down a command's stdin rather than put over sftp.
    $hv->write_text( '/tmp/plain', "hello\n" );
    is_deeply( $commands[-1]{cmd}, [ 'tee', '/tmp/plain' ], 'write_text tees it' );
    is( $commands[-1]{opts}{stdin_data}, "hello\n", 'with the content on stdin' );
    ok( $commands[-1]{opts}{timeout}, 'and a timeout, so a stall is an error' );
    is( $hv->read_text('/tmp/plain'), "hello\n", 'read_text cats it back' );
    ok( $hv->file_exists('/tmp/plain'), 'file_exists tests for it' );
    ok( !$hv->file_exists('/tmp/nope'), 'and is false for one that is not there' );

    # A privileged destination is staged and moved, because the content and the
    # sudo password both want stdin and cannot share it.
    ok( $hv->write_text( '/etc/rsyslog.d/10-vm.conf', "conf\n", sudo => 1 ), 'sudo write' );

    my ($tee) = grep { $_->{cmd}[0] eq 'tee' && $_->{cmd}[1] eq '/tmp/staged.XXXX' } @commands;
    ok( $tee, 'the content is teed unprivileged into a file we own' );
    is( $tee->{opts}{stdin_data}, "conf\n", 'with no password anywhere near it' );

    my $said = join '|', map { "@{$_->{cmd}}" } @commands;
    like( $said, qr{sudo[ ]-n[ ]mv[ ]/tmp/staged\.XXXX[ ]/etc/rsyslog\.d/10-vm\.conf}, 'then moved into place' );                               ## no critic (RegularExpressions::ProhibitComplexRegexes)
    like( $said, qr{sudo[ ]-n[ ]chown[ ]root:root},                                    'chowned' );
    like( $said, qr{sudo[ ]-n[ ]chmod[ ]0644},                                         'and chmodded, since tee would have used our umask' );
    is( $files{'/etc/rsyslog.d/10-vm.conf'}, "conf\n", 'and the bytes ended up there' );

    # put_file streams the local file down the same pipe.
    my $dir = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$dir/src", "payload\n" );
    ok( $hv->put_file( "$dir/src", '/usr/libexec/thing', sudo => 1 ), 'put_file' );
    is( $files{'/usr/libexec/thing'}, "payload\n", 'the bytes arrived' );

    # append_line adds to what is there.  It used to pull the file across, add
    # a line and push the whole thing back, so a read that came back empty
    # rewrote somebody's authorized_keys with one key in it.
    my $ak = '/root/.ssh/authorized_keys';
    $files{$ak} = "ssh-rsa THEIRS somebody\n";

    $hv->append_line( $ak, 'ssh-rsa AAAA one' );
    $hv->append_line( $ak, 'ssh-rsa BBBB two' );
    $hv->append_line( $ak, 'ssh-rsa AAAA one' );

    is(
        $files{$ak}, "ssh-rsa THEIRS somebody\nssh-rsa AAAA one\nssh-rsa BBBB two\n",
        'the keys already there survive, and the repeat was written once'
    );
    ok( ( grep { "@{$_->{cmd}}" =~ m/\Atee[ ]-a[ ]/ } @commands ), 'because it appends' );
    ok(
        !( grep { "@{$_->{cmd}}" eq "tee $ak" } @commands ),
        'and never rewrites the whole file, which is how you lock somebody out'
    );
};

# --- The backstop -------------------------------------------------------------
subtest 'a hang is an error with a name on it' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@fakehv/system' );

    my $mock = Test::MockModule->new('Net::OpenSSH::More');
    $mock->redefine( new    => sub { bless {}, shift } );
    $mock->redefine( system => sub { sleep 30; return 1 } );

    local $Trog::Machine::HANG_TIMEOUT = 1;

    my $started = time;
    my $err     = exception { $hv->write_text( '/tmp/somewhere', "x\n" ) };
    my $took    = time - $started;

    like( $err, qr/Gave[ ]up[ ]on[ ]the[ ]hypervisor/,  'we stop waiting' );
    like( $err, qr/qemu\+ssh:\/\/root\@fakehv\/system/, 'saying which one' );
    like( $err, qr/tee[ ]\/tmp\/somewhere/,             'and what we were doing' );
    like( $err, qr/permission\s+problem/,               'and what it usually means' );
    cmp_ok( $took, '<', 10, 'and we did it near the deadline, not after the sleep' );
};

# --- sudo that wants a password ----------------------------------------------
subtest 'a sudo password is asked for once and then remembered' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@needsauth/system' );

    my ( @attempts, $asked );
    my $mock = Test::MockModule->new('Net::OpenSSH::More');
    $mock->redefine( new => sub { bless {}, shift } );
    $mock->redefine(
        capture2 => sub {
            my ( $self, $opts, @cmd ) = @_;
            push @attempts, { cmd => [@cmd], stdin => $opts->{stdin_data} };

            # -n gets the message sudo gives when it cannot ask.
            if ( any { $_ eq '-n' } @cmd ) {
                $? = $Provisioner::Vars::STATUS_EXIT_1;    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real call
                return ( '', "sudo: a password is required\n" );
            }
            $? = 0;                                        ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real call
            return ( '', '' );
        }
    );

    Trog::Credentials->forget();
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { $asked++; return 'hunter2' } );

    is( $hv->run_sudo(qw{systemctl restart rsyslog}), 0, 'the command succeeds in the end' );
    is( $asked,                                       1, 'we asked for a password' );

    is_deeply(
        $attempts[0]{cmd}, [qw{sudo -n systemctl restart rsyslog}],
        'the first go is -n, so a password requirement fails rather than waits on a terminal'
    );
    is( $attempts[0]{stdin}, undef, 'and sends nothing' );
    is_deeply(
        $attempts[1]{cmd}, [ qw{sudo -S -p}, q{}, qw{systemctl restart rsyslog} ],
        'the retry reads the password from stdin'
    );
    is( $attempts[1]{stdin}, "hunter2\n", 'which is where the password went' );

    # ...and not again, for anything else on the same machine.
    is( $hv->run_sudo(qw{systemctl restart cron}), 0,           'a later command also succeeds' );
    is( $asked,                                    1,           'without asking a second time' );
    is( $attempts[-1]{stdin},                      "hunter2\n", 'the remembered password was reused' );
};

# Provisions that run at once share the storage pool, and libvirt refuses a
# refresh while one of them has a volume job on it.
subtest 'a refresh waits out the jobs of another provision on the pool' => sub {
    my $busy   = 0;
    my $calls  = 0;
    my $answer = sub { $calls++; die "libvirt error code: 1, message: internal error: pool 'tf_disks' has asynchronous jobs running.\n" if $calls <= $busy; return 1 };
    no warnings 'once';
    local *BusyPool::refresh = sub { return $answer->() };
    use warnings;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( pool => sub { bless {}, 'BusyPool' } );

    local $Trog::HV::Libvirt::POOL_BUSY_INTERVAL = 0;
    my $hv = fresh( uri => 'qemu+ssh://hv/system' );

    $busy = 2;
    my ( $said, $done ) = ( capture_stdout { $hv->refresh_pool } );
    ok( $done, 'a pool that is busy twice is refreshed on the third try' );
    is( $calls,                                3, 'asked three times' );
    is( scalar( () = $said =~ m/is[ ]busy/g ), 1, 'saying once that it waits' );

    ( $busy, $calls ) = ( 1000, 0 );
    local $Trog::HV::Libvirt::POOL_BUSY_WAIT = 0;
    my $err = exception {
        quietly( sub { $hv->refresh_pool } )
    };
    like( $err, qr/Could[ ]not[ ]refresh[ ]the[ ]storage[ ]pool[ ]tf_disks:/, 'a pool still busy at the limit is an error' );
    like( $err, qr/asynchronous[ ]jobs[ ]running/,                            'with the reason' );

    ( $busy, $calls ) = ( 0, 0 );
    $answer = sub { $calls++; die "libvirt error code: 38, message: cannot open directory\n" };
    like(
        exception {
            quietly( sub { $hv->refresh_pool } )
        },
        qr/cannot[ ]open[ ]directory/,
        'any other refusal is an error'
    );
    is( $calls, 1, 'at once' );
};

subtest 'a sudo password that is wrong three times stops the command' => sub {
    Trog::Machine::forget_sudo_passwords();
    my $hv = fresh( uri => 'qemu+ssh://root@wrongpass/system' );

    my @attempts;
    my $mock = Test::MockModule->new('Net::OpenSSH::More');
    $mock->redefine( new => sub { bless {}, shift } );
    $mock->redefine(
        capture2 => sub {
            my ( $self, $opts, @cmd ) = @_;
            push @attempts, $opts->{stdin_data};
            $? = $Provisioner::Vars::STATUS_EXIT_1;    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real call
            return ( '', defined $opts->{stdin_data} ? "Sorry, try again.\n" : "sudo: a password is required\n" );
        }
    );
    my $asked = 0;
    Trog::Credentials->forget();
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { $asked++; return "guess$asked" } );

    my ( $said, $err ) = Capture::Tiny::capture_stderr(
        sub {
            exception { $hv->run_sudo(qw{systemctl restart rsyslog}) }
        }
    );
    like( $err, qr/Could[ ]not[ ]authenticate[ ]sudo/, 'it gives up' );
    is( $asked, 3, 'after asking for a password three times' );
    is_deeply( \@attempts, [ undef, "guess1\n", "guess2\n", "guess3\n" ], 'and trying each, after the first go with none' );
    is( scalar( () = $said =~ m/Sorry,[ ]try[ ]again/g ), 2, 'saying so between the wrong ones' );
};

subtest 'with no terminal to ask at, say what to configure' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@noterminal/system' );
    Trog::Machine::forget_sudo_passwords();

    my $mock = Test::MockModule->new('Net::OpenSSH::More');
    $mock->redefine( new      => sub { bless {}, shift } );
    $mock->redefine( capture2 => sub { $? = $Provisioner::Vars::STATUS_EXIT_1; return ( '', "sudo: a password is required\n" ) } );    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real call

    local $Trog::Credentials::TERMINAL = '/bogus/tty';

    my $err = exception { $hv->run_sudo(qw{systemctl restart rsyslog}) };
    like( $err, qr/wants[ ]a[ ]password,[ ]and[ ]it[ ]could[ ]not[ ]be[ ]asked[ ]for/, 'says what happened' );                         ## no critic (RegularExpressions::ProhibitComplexRegexes)
    like( $err, qr{Cannot[ ]ask[ ]for[ ]sudo[ ]at[ ]a[ ]terminal:[ ]/bogus/tty},       'and why it could not ask' );
    like( $err, qr/NOPASSWD/,                                                          'and what to put in sudoers' );
    like( $err, qr/\broot\b/,                                                          'for the right user' );
};

subtest 'the sudo password is asked for the same way every other one is' => sub {
    Trog::HV->forget();
    Trog::Machine->forget_sudo_passwords();
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $mock = Test::MockModule->new('Net::OpenSSH::More');
    $mock->redefine( new => sub { bless {}, shift } );
    $mock->redefine(
        capture2 => sub {
            my ( $self, $opts, @cmd ) = @_;

            # -n is the probe; it fails by design, which is what sends us to ask.
            if ( any { $_ eq '-n' } @cmd ) {
                $? = $Provisioner::Vars::STATUS_EXIT_1;    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real call
                return ( '', "sudo: a password is required\n" );
            }
            $? = 0;                                        ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real call
            return ( '', '' );
        }
    );

    # One way of asking, in Trog::Credentials, rather than a second one here
    # with Term::ReadKey doing its own echo suppression.
    my @asked;
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { push @asked, $_[1]; 'hunter2' } );

    quietly( sub { $hv->run_sudo(qw{true}) } );

    is( scalar @asked, 1, 'asked once' );
    like( $asked[0], qr/\[sudo\][ ]password[ ]for[ ]root/, 'saying who it is for' );
    like( $asked[0], qr/hv/,                               'and which machine' );
};

# --- Building things, which is what terraform used to do ----------------------
subtest 'a disk is an overlay on the base image' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my @created;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume_path => sub { undef } );
    $mock->redefine( pool        => sub { FakeBuildPool->new( \@created ) } );

    my $path = quietly(
        sub {
            $hv->create_disk(
                'vm.example.test-qcow2',
                backing => '/opt/terraform/disks/baseimage-qcow2', capacity => 42949672960
            );
        }
    );

    is( $path, '/opt/terraform/disks/vm.example.test-qcow2', 'made, and its path came back' );
    like( $created[0], qr{<name>vm\.example\.test-qcow2</name>},  'named' );
    like( $created[0], qr{<capacity[ ]unit='bytes'>42949672960<}, 'sized' );
    like(
        $created[0], qr{<backingStore><path>/opt/terraform/disks/baseimage-qcow2</path>},    ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'laid over the base image rather than copying it'
    );
    like( $created[0], qr{<format[ ]type='qcow2'/></backingStore>}, 'which is qcow2 too' );

    # One that is already there is left alone: it is a guest's filesystem.
    $mock->redefine( volume_path => sub { '/opt/terraform/disks/vm.example.test-qcow2' } );
    is(
        $hv->create_disk( 'vm.example.test-qcow2', backing => '/base', capacity => 1 ),
        '/opt/terraform/disks/vm.example.test-qcow2', 'an existing disk is returned, not remade'
    );
    is( scalar @created, 1, 'and nothing new was created' );
};

# --- What the hypervisor will actually take -----------------------------------
subtest 'a feature needs its libvirt, its qemu, and sometimes its qemu-img' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( libvirt_version  => sub { 10_000_000 } );                                 # 10.0.0
    $mock->redefine( qemu_version     => sub { 8_002_000 } );                                  # 8.2.0, which noble ships
    $mock->redefine( qemu_img_options => sub { +{ cluster_size => 1, extended_l2 => 1 } } );

    ok( $hv->supports('discard'),          'discard, on a libvirt long past 1.0.6' );
    ok( $hv->supports('discard_no_unref'), 'discard_no_unref, whose qemu 8.1 this qemu is past' );
    ok( $hv->supports('extended_l2'),      'extended_l2, which this qemu-img offers' );

    # The whole reason both halves are asked: libvirt 10 parses the mapping
    # quite happily and qemu 8.2 has no idea what to do with it, and the domain
    # defines and then will not start.
    ok( !$hv->supports('iothread_mapping'), 'but not queue mapping, which wants a qemu 9.0 this is not' );

    # A libvirt too old to pass the option along is a reason not to pay for the
    # probe at all, which is why the version is checked first.
    my $asked = 0;
    $mock->redefine( libvirt_version  => sub { 7_000_000 } );
    $mock->redefine( qemu_img_options => sub { $asked++; return {} } );
    $hv = fresh( uri => 'qemu+ssh://root@hv/system' );
    ok( !$hv->supports('extended_l2'), 'a libvirt older than 8.0 does not get extended_l2' );
    is( $asked, 0, 'and qemu-img was not asked, the answer being decided before the command' );
};

subtest 'an unanswerable hypervisor is assumed to support nothing' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { die "no libvirt here\n" } );

    is( $hv->libvirt_version, 0, 'a connection that will not answer is a zero' );
    is( $hv->qemu_version,    0, 'for both of them' );
    ok( !$hv->supports('discard'), 'and nothing is emitted on the strength of it' );
};

subtest 'whether a pool takes O_DIRECT is asked of it, not inferred from its name' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my @ran;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( run_cmd => sub { my ( $self, @argv ) = @_; push @ran, \@argv; return 0 } );

    ok( $hv->pool_takes_direct_io, 'a pool whose filesystem takes the write says so' );

    my $command = join( ' ', @{ $ran[0] } );
    like( $command, qr/oflag=direct/,                         'by doing the same O_DIRECT open qemu is about to do' );
    like( $command, qr/bs=4096/,                              'with a block a direct write can actually be aligned to' );
    like( $command, qr{/opt/terraform/disks/\.odirect-probe}, 'in the pool, which is the filesystem in question' );
    like( $command, qr/rm[ ]-f/,                              'and takes the probe file away again' );

    # Named filesystems are exactly what this stopped doing: tmpfs takes an
    # O_DIRECT write on a current kernel and ZFS has since 2.3, so a list of
    # names that supposedly cannot would today be wrong about both of them.
    $hv = fresh( uri => 'qemu+ssh://root@hv/system' );
    $mock->redefine( run_cmd => sub { return 1 } );
    ok( !$hv->pool_takes_direct_io, 'and one that refuses it says that instead' );

    $mock->redefine( run_cmd => sub { die "asked twice\n" } );
    ok( !$hv->pool_takes_direct_io, 'the answer is kept, a build asking once per disk' );
};

subtest 'how big a qcow2 has to be before its layout changes' => sub {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( libvirt_version  => sub { 10_000_000 } );
    $mock->redefine( qemu_version     => sub { 9_000_000 } );
    $mock->redefine( qemu_img_options => sub { +{ cluster_size => 1, extended_l2 => 1 } } );

    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    # Subclusters are the point of the exercise: every guest disk is an overlay
    # on the shared base image, and without them a 4K write into a hole rewrites
    # a whole cluster out of the backing file.  Size has nothing to do with it.
    my %small = $hv->qcow2_tuning( 40 * $Provisioner::Vars::GB );
    ok( $small{extended_l2}, 'a 40G overlay gets subcluster allocation' );
    is( $small{cluster_size},   undef, 'at the default cluster size' );
    is( $small{metadata_cache}, undef, 'and qemu is left to size its own metadata cache' );

    # 128 GiB is where the default 32 MiB of metadata cache stops covering the
    # whole image once extended L2 entries have doubled in width.
    my %boundary = $hv->qcow2_tuning( 128 * $Provisioner::Vars::GB );
    is( $boundary{cluster_size}, undef, 'the last size the default cluster still covers is left alone' );

    my %large = $hv->qcow2_tuning( 200 * $Provisioner::Vars::GB );
    is( $large{cluster_size},   $Provisioner::Vars::MB, 'past it, 1M clusters buy the coverage back' );
    is( $large{metadata_cache}, undef,                  'which is enough on its own, so the cache is still qemu default' );

    # And past what even that covers, the cache is raised rather than the
    # clusters made coarser again.
    my %huge = $hv->qcow2_tuning( 8 * $Provisioner::Vars::TB );
    is( $huge{cluster_size},   $Provisioner::Vars::MB,       '8T keeps the 1M clusters' );
    is( $huge{metadata_cache}, 128 * $Provisioner::Vars::MB, 'and asks for the metadata cache it actually needs' );

    # Host memory, held for as long as the domain runs, and not counted by
    # anything in Trog::Hypervisors.  So there is a ceiling on it.
    my %vast = $hv->qcow2_tuning( 64 * $Provisioner::Vars::TB );
    is( $vast{metadata_cache}, 256 * $Provisioner::Vars::MB, 'up to a limit, past which it stops asking' );
};

subtest 'the disk is created with the tuning that was decided for it' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my @created;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume_path  => sub { undef } );
    $mock->redefine( pool         => sub { FakeBuildPool->new( \@created ) } );
    $mock->redefine( qcow2_tuning => sub { ( extended_l2 => 1, cluster_size => 1048576 ) } );

    quietly( sub { $hv->create_disk( 'big-qcow2', backing => '/base', capacity => 200 * $Provisioner::Vars::GB ) } );

    like( $created[0], qr{<clusterSize[ ]unit='bytes'>1048576</clusterSize>}, 'the cluster size reaches the volume' );
    like( $created[0], qr{<features><extended_l2/></features>},               'and so does subcluster allocation' );

    # Neither is retrofittable: both are properties of the image as created, so
    # a disk that already exists stays exactly as it is.  It is a filesystem.
    $mock->redefine( volume_path => sub { '/opt/terraform/disks/big-qcow2' } );
    is(
        $hv->create_disk( 'big-qcow2', backing => '/base', capacity => 200 * $Provisioner::Vars::GB ),
        '/opt/terraform/disks/big-qcow2', 'an existing disk is not remade to suit a new opinion'
    );
    is( scalar @created, 1, 'and nothing new was created' );
};

# --- Keeping a guest's disk across a rebuild ----------------------------------

{

    package FakeVolume;

    sub new { my ( $class, %info ) = @_; return bless {%info}, $class }
    sub get_info { my ($self) = @_; return { capacity => $self->{capacity} } }
}

{

    # A connection with one domain, whatever it is asked for, or none when it
    # is given undef: libvirt dies on a name it does not have.
    package FakeDomainVMM;

    sub new ( $class, $domain ) { return bless { domain => $domain }, $class }

    sub get_domain_by_name ( $self, $ ) {
        return $self->{domain} // die "Domain not found\n";
    }
}

{

    package FakeStoppableDomain;

    sub new             { my ( $class, $active, $stopped ) = @_; return bless { active => $active, stopped => $stopped }, $class }
    sub is_active       { my ($self) = @_; return $self->{active} }
    sub destroy         { my ($self) = @_; ${ $self->{stopped} }++; return 1 }
    sub get_uuid_string { return '35341952-6f2b-457a-a882-80f6c47e2d2c' }
}

subtest 'what a disk was made with is read off the disk rather than remembered' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $asked;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume_path => sub { '/opt/terraform/disks/vm.test-qcow2' } );
    $mock->redefine( capture_cmd => sub { my ( undef, @argv ) = @_; $asked = join( q{ }, @argv ); return '{"cluster-size":65536,"format-specific":{"data":{"extended-l2":true}}}' } );

    $hv->disk_layout('vm.test-qcow2');

    # The command, not just the answer.  Both of these shipped broken because
    # the mock returned a good answer to a question that could not be asked: the
    # disk is 0600 libvirt-qemu:kvm, and the guest holding it open means qemu-img
    # cannot open it without -U.  Either way the sub returned empty, which reads
    # as "no snapshots" and switches the whole feature off.
    like( $asked, qr/\b sudo \b/, 'asked as root, the disk not being ours' );
    like( $asked, qr/-U\b/,       'and forcing a share, the guest having it open' );

    is_deeply(
        $hv->disk_layout('vm.test-qcow2'),
        { cluster_size => 65536, extended_l2 => 1 },
        'the cluster size it was made with, and whether it has subclusters'
    );

    # Undef rather than a guess, because disk_reusable reads a guess as
    # "reusable" -- and keeping a disk laid out the wrong way pins the guest to
    # that layout for as long as it lives.
    $mock->redefine( capture_cmd => sub { 'qemu-img: command not found' } );
    is( $hv->disk_layout('vm.test-qcow2'), undef, 'anything that is not JSON is undef' );

    $mock->redefine( volume_path => sub { undef } );
    is( $hv->disk_layout('vm.test-qcow2'), undef, 'and so is a volume that is not there' );
};

subtest 'the snapshots in a disk are read out of the table qemu-img prints' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    # As qemu-img 8.2 prints it, header and all.
    my $listing = <<'LIST';
Snapshot list:
ID        TAG               VM SIZE                DATE     VM CLOCK     ICOUNT
1         trog-pristine         0 B 2026-09-17 00:44:03 00:00:00.000          0
2         before-reprovision-17    0 B 2026-09-17 00:45:01 00:00:00.000          0
LIST

    my $asked;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume_path => sub { '/opt/terraform/disks/vm.test-qcow2' } );
    $mock->redefine( capture_cmd => sub { my ( undef, @argv ) = @_; $asked = join( q{ }, @argv ); return $listing } );

    is_deeply(
        [ $hv->disk_snapshot_names('vm.test-qcow2') ],
        [qw{trog-pristine before-reprovision-17}],
        'the tags, and not the header sitting above them'
    );

    $mock->redefine( capture_cmd => sub { q{} } );
    is_deeply( [ $hv->disk_snapshot_names('vm.test-qcow2') ], [], 'a disk with none says none' );
};

subtest 'a disk can be kept only when it is the disk that would be made now' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume       => sub { FakeVolume->new( capacity => 42949672960 ) } );
    $mock->redefine( qcow2_tuning => sub { ( extended_l2  => 1 ) } );
    $mock->redefine( disk_layout  => sub { { cluster_size => 65536, extended_l2 => 1 } } );

    ok $hv->disk_reusable( 'vm.test',  42949672960 ), 'the same size, laid out the same way';
    ok !$hv->disk_reusable( 'vm.test', 85899345920 ), 'a different size is a different disk';

    # Neither of these can be retrofitted onto an image that exists, so a
    # hypervisor that would lay one out differently now cannot keep this one.
    $mock->redefine( disk_layout => sub { { cluster_size => 1048576, extended_l2 => 1 } } );
    ok !$hv->disk_reusable( 'vm.test', 42949672960 ), 'and neither is a different cluster size';

    $mock->redefine( disk_layout => sub { { cluster_size => 65536, extended_l2 => 0 } } );
    ok !$hv->disk_reusable( 'vm.test', 42949672960 ), 'nor subcluster allocation it does not have';

    $mock->redefine( disk_layout => sub { { cluster_size => 65536, extended_l2 => 1 } } );
    $mock->redefine( volume      => sub { undef } );
    ok !$hv->disk_reusable( 'vm.test', 42949672960 ), 'and a guest with no disk yet has none to keep';
};

subtest 'a rollback needs a disk that can be kept and something to put it back to' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( domain_exists       => sub { 1 } );
    $mock->redefine( disk_reusable       => sub { 1 } );
    $mock->redefine( disk_snapshot_names => sub { return qw{trog-pristine} } );

    ok $hv->rollback_possible( 'vm.test', capacity => 42949672960 ), 'a disk that can be kept, with a pristine snapshot in it';

    # The case that would otherwise fail in the middle of the rebuild, after the
    # rollback point had been taken and announced: a guest built before any of
    # this has a perfectly reusable disk and nothing in it to revert to.
    $mock->redefine( disk_snapshot_names => sub { return qw{before-reprovision-17} } );
    ok !$hv->rollback_possible( 'vm.test', capacity => 42949672960 ), 'a disk with no pristine snapshot cannot be put back';

    $mock->redefine( disk_snapshot_names => sub { return qw{trog-pristine} } );
    $mock->redefine( disk_reusable       => sub { 0 } );
    ok !$hv->rollback_possible( 'vm.test', capacity => 42949672960 ), 'nor can a disk that is about to be deleted';

    $mock->redefine( disk_reusable => sub { 1 } );
    $mock->redefine( domain_exists => sub { 0 } );
    ok !$hv->rollback_possible( 'vm.test', capacity => 42949672960 ), 'and a first build has nothing to go back to';
};

subtest 'stopping a domain leaves it defined' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $stopped = 0;
    my $mock    = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { FakeDomainVMM->new( FakeStoppableDomain->new( 1, \$stopped ) ) } );

    ok $hv->stop_domain('vm.test'), 'a running domain stops';
    is( $stopped, 1, 'by being destroyed, which is libvirt for switched off' );

    $mock->redefine( vmm => sub { FakeDomainVMM->new( FakeStoppableDomain->new( 0, \$stopped ) ) } );
    ok $hv->stop_domain('vm.test'), 'one that is already off is nothing to do';
    is( $stopped, 1, 'and is not asked twice' );

    $mock->redefine( vmm => sub { FakeDomainVMM->new(undef) } );
    ok !$hv->stop_domain('vm.test'), 'and a domain that is not there says so';
};

subtest 'the rollback point is a disk-only snapshot, or is not taken at all' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my @asked;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( rollback_possible => sub { 1 } );
    $mock->redefine( create_snapshot   => sub { my ( undef, undef, $snapname, %o ) = @_; push @asked, [ $snapname, @o{qw(disk_only leave_down)} ]; return 1 } );

    my $name = $hv->snapshot_before_rebuild( 'vm.test', capacity => 42949672960 );

    like( $name, qr/\A before-reprovision- \d{4}-\d{2}-\d{2}-\d{6} \z/, 'the name is the day and second an operator reads back and types at bin/restore' );

    # Disk only, and not merely as an economy.  The guest is about to be
    # rebuilt, so its memory is worth nothing -- and on libvirt asking for
    # disk_only is what takes the domain down, which is the only state that
    # backend will snapshot a disk in.  Left down for the same reason: the
    # rebuild takes it apart next, so starting it here would be to stop it again.
    is_deeply( \@asked, [ [ $name, 1, 1 ] ], 'taken disk-only and left down, which is what the rebuild wants of both backends' );

    # create_snapshot warns and returns false rather than dying, and the name is
    # what the caller offers an operator as the way home.
    $mock->redefine( create_snapshot => sub { return 0 } );
    is( $hv->snapshot_before_rebuild( 'vm.test', capacity => 1 ), undef, 'a snapshot that would not take is no rollback point' );

    @asked = ();
    $mock->redefine( rollback_possible => sub { 0 } );
    is( $hv->snapshot_before_rebuild( 'vm.test', capacity => 1 ), undef, 'and nothing worth going back to is not snapshotted at all' );
    is_deeply( \@asked, [], 'nor is anything asked of the backend for a snapshot that is not coming' );
};

{

    package FakeSnapshotDomain;

    sub new       { my ( $class, $active, $seen, $refuse ) = @_; return bless { active => $active, seen => $seen, refuse => $refuse }, $class }
    sub is_active { my ($self) = @_; return $self->{active} }
    sub destroy   { my ($self) = @_; $self->{active} = 0; push @{ $self->{seen} }, 'destroy'; return 1 }
    sub create    { my ($self) = @_; $self->{active} = 1; push @{ $self->{seen} }, 'create';  return 1 }

    sub create_snapshot {
        my ( $self, $xml, $flags ) = @_;
        push @{ $self->{seen} }, { xml => $xml, flags => $flags };
        die "libvirt would not take it\n" if $self->{refuse};
        return 1;
    }
}

subtest 'a running guest is snapshotted whole, and only disk_only takes it down' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    # The XML and the flags, which nothing exercised before: t/snapshot.t
    # redefines create_snapshot in every case, so a combination libvirt refuses
    # outright was able to ship and sit here.
    my @seen;
    my $running = FakeSnapshotDomain->new( 1, \@seen );
    my $mock    = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { FakeDomainVMM->new($running) } );

    ok( $hv->create_snapshot( 'vm.test', 'whole' ), 'a running guest is snapshotted' );
    like( $seen[0]{xml}, qr{<memory[ ]snapshot='internal'/>}, 'with its memory in the XML, which is what makes it a full system snapshot' );
    ok( !( $seen[0]{flags} & Sys::Virt::DomainSnapshot::CREATE_LIVE() ), 'and without LIVE, which asks not to pause the guest and is only allowed when the memory goes outside the disk' );
    ok( !( grep { $_ eq 'destroy' } @seen ),                             'and the guest is left running, which is the point of a live snapshot' );

    @seen = ();
    my $stoppable = FakeSnapshotDomain->new( 1, \@seen );
    $mock->redefine( vmm => sub { FakeDomainVMM->new($stoppable) } );

    ok( $hv->create_snapshot( 'vm.test', 'disk', disk_only => 1 ), 'and disk_only is snapshotted too' );
    is( $seen[0], 'destroy', 'having taken the guest down first, which is the only state libvirt snapshots a disk in' );
    unlike( $seen[1]{xml}, qr/<memory/, 'no memory in the XML' );
    ok( !( $seen[1]{flags} & Sys::Virt::DomainSnapshot::CREATE_LIVE() ), 'and no LIVE here either, which nothing this takes is ever allowed to carry' );
    is( $seen[2], 'create', 'and the guest goes back up, an operator having asked for a snapshot rather than a shutdown' );

    # The rebuild path, which is about to take the guest apart: starting it here
    # would only be to stop it again a moment later.
    @seen = ();
    my $doomed = FakeSnapshotDomain->new( 1, \@seen );
    $mock->redefine( vmm => sub { FakeDomainVMM->new($doomed) } );

    ok( $hv->create_snapshot( 'vm.test', 'doomed', disk_only => 1, leave_down => 1 ), 'leave_down snapshots as well' );
    is( $seen[0], 'destroy', 'stopping the guest' );
    ok( !( grep { $_ eq 'create' } @seen ), 'and leaving it down, which is what that caller asked for' );

    # A guest that was running when we were handed it goes back up even when
    # libvirt would not take the snapshot.  Leaving it off because the snapshot
    # failed is the surprise this whole option exists to avoid.
    @seen = ();
    my $refused = FakeSnapshotDomain->new( 1, \@seen, 'refuse' );
    $mock->redefine( vmm => sub { FakeDomainVMM->new($refused) } );

    my @warned;
    {
        local $SIG{__WARN__} = sub { push @warned, @_ };
        ok( !$hv->create_snapshot( 'vm.test', 'nope', disk_only => 1 ), 'a snapshot libvirt will not take says so' );
    }
    like( $warned[0], qr/Snapshot[ ]of[ ]vm[.]test[ ]failed/, 'and says why' );
    is( $seen[-1], 'create', 'and the guest still goes back up, a refusal being no reason to leave it off' );

    # The case an operator hits without asking for anything: a guest that is
    # already off has no memory to capture, so there is only one snapshot to
    # take of it.
    @seen = ();
    my $off = FakeSnapshotDomain->new( 0, \@seen );
    $mock->redefine( vmm => sub { FakeDomainVMM->new($off) } );

    ok( $hv->create_snapshot( 'vm.test', 'cold' ), 'a guest that is already off is snapshotted without disk_only being asked for' );
    unlike( $seen[0]{xml}, qr/<memory/, 'with no memory element, there being no memory' );
    ok( !( $seen[0]{flags} & Sys::Virt::DomainSnapshot::CREATE_LIVE() ), 'and no LIVE, there being neither a guest to leave running nor memory to write' );
};

subtest 'the disk is copied aside as a volume of its own, with the guest stopped' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my @did;
    my $pool = FakeBuildPool->new( [] );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume      => sub { FakeBuildVolume->new( '/opt/terraform/disks/vm.test-qcow2', 42949672960 ) } );
    $mock->redefine( volume_path => sub { undef } );
    $mock->redefine( pool        => sub { $pool } );
    $mock->redefine( stop_domain => sub { push @did, 'stop_domain'; return 1 } );

    my $path = quietly( sub { $hv->clone_guest_disk('vm.test') } );

    is( $path,   '/opt/terraform/disks/vm.test.bak-qcow2', 'the copy is a volume of its own, named for the guest it came from' );
    is( $did[0], 'stop_domain',                            'and the guest was stopped before it was read, a live qcow2 copying torn' );

    my ($cloned) = $pool->cloned;
    like( $cloned->{xml}, qr{<name>vm[.]test[.]bak-qcow2</name>}, 'libvirt was asked for that name' );

    # The claim the POD makes: a copy depending on the base image stops working
    # the day somebody prunes it.
    unlike( $cloned->{xml}, qr/backingStore/, 'and for a volume standing on its own, with no backing store declared' );

    # Rebuilding twice is when writing over the older copy takes the wanted one.
    @did = ();
    $mock->redefine( volume_path => sub { '/opt/terraform/disks/vm.test.bak-qcow2' } );
    my $kept = quietly( sub { $hv->clone_guest_disk('vm.test') } );
    is( $kept, '/opt/terraform/disks/vm.test.bak-qcow2', 'a copy that is there already is handed back' );
    is_deeply( \@did, [], 'without stopping the guest or copying over it' );

    $mock->redefine( volume_path => sub { undef } );
    $mock->redefine( volume      => sub { undef } );
    is( quietly( sub { $hv->clone_guest_disk('vm.test') } ), undef, 'and a guest with no disk has none to copy' );

    # A refusal must not read as "there was nothing to copy": the caller rebuilds
    # over the disk on the strength of a copy having been made.
    $mock->redefine( volume => sub { FakeBuildVolume->new( '/opt/terraform/disks/vm.test-qcow2', 42949672960 ) } );
    $mock->redefine( pool   => sub { FakeBuildPool->new( [], refuse => 1 ) } );

    like(
        exception {
            quietly( sub { $hv->clone_guest_disk('vm.test') } )
        },
        qr/libvirt[ ]would[ ]not[ ]copy[ ]it/,
        'a copy libvirt would not make dies, rather than answering undef like a guest with no disk'
    );
};

subtest 'a rebuild that cannot keep the disk is one that destroys the guest' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( domain_exists => sub { 1 } );
    $mock->redefine( disk_reusable => sub { 0 } );

    ok( $hv->rebuild_destroys_guest( 'vm.test', capacity => 42949672960 ), 'a guest whose disk cannot be kept is one the rebuild takes apart' );

    $mock->redefine( disk_reusable => sub { 1 } );
    ok( !$hv->rebuild_destroys_guest( 'vm.test', capacity => 42949672960 ), 'and one whose disk can be kept is built over instead' );

    # A first build has nothing to lose, and stopping to ask about one would
    # stop every new domain there is.
    $mock->redefine( domain_exists => sub { 0 } );
    $mock->redefine( disk_reusable => sub { 0 } );
    ok( !$hv->rebuild_destroys_guest( 'vm.test', capacity => 42949672960 ), 'and a domain that is not there yet has nothing to destroy' );
};

subtest 'starting a domain leaves it running' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my @seen;
    my $off  = FakeSnapshotDomain->new( 0, \@seen );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { FakeDomainVMM->new($off) } );

    ok( $hv->start_domain('vm.test'), 'a domain that is off starts' );
    is_deeply( \@seen, ['create'], 'by being created, which is libvirt for switched on' );

    @seen = ();
    my $on = FakeSnapshotDomain->new( 1, \@seen );
    $mock->redefine( vmm => sub { FakeDomainVMM->new($on) } );

    ok( $hv->start_domain('vm.test'), 'one that is already running is nothing to do' );
    is_deeply( \@seen, [], 'and is not asked twice' );

    $mock->redefine( vmm => sub { FakeDomainVMM->new(undef) } );
    ok( !$hv->start_domain('vm.test'), 'and a domain that is not there says so' );
};

subtest 'a domain that already exists hands back the uuid libvirt gave it' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my $ignored = 0;
    my $mock    = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { FakeDomainVMM->new( FakeStoppableDomain->new( 0, \$ignored ) ) } );

    is( $hv->domain_uuid('vm.test'), '35341952-6f2b-457a-a882-80f6c47e2d2c', 'the uuid it is already bound to' );

    # Undef rather than an error: a first build has no domain to ask, and the
    # template leaves the element out so libvirt mints one.  The rebuild that
    # keeps a disk is the only caller that finds anything here.
    $mock->redefine( vmm => sub { FakeDomainVMM->new(undef) } );
    is( $hv->domain_uuid('vm.test'), undef, 'and nothing at all for a domain that does not exist yet' );
};

subtest 'a rebuild that keeps the disk stops the guest rather than undefining it' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my ( @did, @deleted );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( stop_domain        => sub { push @did,     'stop_domain';       return 1 } );
    $mock->redefine( annihilate_domain  => sub { push @did,     'annihilate_domain'; return 1 } );
    $mock->redefine( revert_disk        => sub { push @did,     "revert $_[2]";      return 1 } );
    $mock->redefine( delete_volume      => sub { push @deleted, $_[1];               return 1 } );
    $mock->redefine( release_dhcp_lease => sub { push @did,     'release';           return 1 } );
    $mock->redefine( domain_exists      => sub { 1 } );
    $mock->redefine( guest_mac          => sub { '52:54:00:aa:bb:cc' } );
    $mock->redefine( lease_ips          => sub { return ('192.168.122.9') } );
    $mock->redefine( prune_base_images  => sub { push @did, 'prune'; return () } );

    quietly( sub { $hv->clear_guest( 'vm.test', keep_disk => 1 ) } );

    ok( !( grep { $_ eq 'prune' } @did ), 'no disk went, so no base image is looked at' );

    ok( ( grep { $_ eq 'stop_domain' } @did ),          'the guest is stopped' );
    ok( !( grep { $_ eq 'annihilate_domain' } @did ),   'and not undefined, which would take the record libvirt keeps of its snapshots' );
    ok( ( grep { $_ eq 'revert trog-pristine' } @did ), 'the disk goes back to the state it was made in' );
    is_deeply( \@deleted, ['vm.test-cloudinit.iso'], 'the seed goes and the disk stays' );
    ok( ( grep { $_ eq 'release' } @did ), 'and the leases are released, which has nothing to do with the disk' );
};

subtest 'a rebuild that cannot keep the disk clears all of it, the way it always did' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my ( @did, @deleted );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( stop_domain        => sub { push @did,     'stop_domain';       return 1 } );
    $mock->redefine( annihilate_domain  => sub { push @did,     'annihilate_domain'; return 1 } );
    $mock->redefine( revert_disk        => sub { push @did,     'revert';            return 1 } );
    $mock->redefine( delete_volume      => sub { push @deleted, $_[1];               return 1 } );
    $mock->redefine( release_dhcp_lease => sub { return 1 } );
    $mock->redefine( domain_exists      => sub { 1 } );
    $mock->redefine( guest_mac          => sub { '52:54:00:aa:bb:cc' } );
    $mock->redefine( lease_ips          => sub { return ('192.168.122.9') } );
    $mock->redefine( prune_base_images  => sub { push @did, 'prune'; return () } );

    quietly( sub { $hv->clear_guest('vm.test') } );

    is_deeply( \@deleted, [ 'vm.test-qcow2', 'vm.test-cloudinit.iso' ], 'both volumes go' );
    ok( ( grep { $_ eq 'prune' } @did ), 'and an old base image that the disk was the last one on goes too' );

    # A pool that cannot be read is no reason to stop a rebuild.
    $mock->redefine( prune_base_images => sub { die "pool is gone\n" } );
    my $warned = '';
    {
        local $SIG{__WARN__} = sub { $warned .= $_[0] };
        is( quietly( sub { $hv->clear_guest('vm.test') } ), 1, 'a rebuild goes on when the old base images cannot be removed' );
    }
    ok( index( $warned, 'Could not remove the old base images: pool is gone' ) >= 0, 'with a warning that says why' ) or diag $warned;
    ok( ( grep { $_ eq 'annihilate_domain' } @did ),                                 'the domain is undefined' );
    ok( !( grep { $_ eq 'revert' } @did ),                                           'and nothing is reverted, there being nothing kept to revert' );
};

subtest 'a disk is snapshotted the moment it is made, while it is still empty' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my ( @created, @snapped );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume_path   => sub { undef } );
    $mock->redefine( pool          => sub { FakeBuildPool->new( \@created ) } );
    $mock->redefine( snapshot_disk => sub { push @snapped, [ @_[ 1, 2 ] ]; return 1 } );

    quietly( sub { $hv->create_disk( 'vm.test-qcow2', backing => '/base', capacity => 42949672960 ) } );

    is_deeply(
        \@snapped, [ [ 'vm.test-qcow2', 'trog-pristine' ] ],
        'taken against the disk just created, because there is no later moment when it is empty'
    );

    # The failure that actually happens, rather than the one that is easy to
    # imagine: qemu-img refusing a disk it may not open exits non-zero, which is
    # a false return and not an exception.  Measured on a hypervisor, where the
    # pristine snapshot was silently never taken and the build said nothing.
    {
        @snapped = ();
        my @refused;
        local $SIG{__WARN__} = sub { push @refused, @_ };
        $mock->redefine( snapshot_disk => sub { return 0 } );

        my $still = quietly( sub { $hv->create_disk( 'vm.test-qcow2', backing => '/base', capacity => 42949672960 ) } );
        is( $still, '/opt/terraform/disks/vm.test-qcow2', 'a disk qemu-img would not snapshot is still built' );
        like( $refused[0], qr/cannot [ ] be [ ] rolled [ ] back/, 'and the rollback it will not have is said out loud' );
    }

    # Best effort: a disk that could not be snapshotted is still built, and
    # rollback_possible is what notices afterwards that there is nowhere to go
    # back to.  A build that stopped here would be a worse trade.
    @snapped = ();
    my @warned;
    local $SIG{__WARN__} = sub { push @warned, @_ };
    $mock->redefine( snapshot_disk => sub { die "no qemu-img on this hypervisor\n" } );

    my $path = quietly( sub { $hv->create_disk( 'vm.test-qcow2', backing => '/base', capacity => 42949672960 ) } );

    is( $path, '/opt/terraform/disks/vm.test-qcow2', 'the disk is built regardless' );
    like( $warned[0], qr/cannot [ ] be [ ] rolled [ ] back/, 'and the rollback it will not have is said out loud' );
};

subtest 'the cloud-init seed is an ISO labelled cidata' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my ( @ran, %written );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( mkpath       => sub { 1 } );
    $mock->redefine( write_text   => sub { $written{ $_[1] } = $_[2]; return 1 } );
    $mock->redefine( refresh_pool => sub { 1 } );
    $mock->redefine( iso_maker    => sub { 'xorriso' } );
    $mock->redefine( run_cmd      => sub { my ( $s, @c ) = @_; push @ran, [@c]; return 0 } );

    my $path = quietly(
        sub {
            $hv->cloudinit_iso(
                'vm.example.test',
                'user-data'      => "#cloud-config\n",
                'meta-data'      => "instance-id: vm\n",
                'network-config' => "version: 1\n"
            );
        }
    );

    is( $path, '/opt/terraform/disks/vm.example.test-cloudinit.iso', 'lands in the pool' );

    my ($iso) = grep { $_->[0] eq 'xorriso' } @ran;
    is_deeply( [ @{$iso}[ 0, 1, 2 ] ], [qw{xorriso -as mkisofs}], 'xorriso in mkisofs mode' );
    ok( ( grep { $_ eq 'cidata' } @$iso ), 'labelled cidata, which is how NoCloud finds it' );
    ok( ( grep { m/user-data\z/ } @$iso ), 'with the user-data' );

    is( scalar( grep { m{/user-data\z} } keys %written ), 1, 'the files were written out first' );
    ok( ( grep { $_->[0] eq 'rm' } @ran ), 'and the workdir cleaned up after' );

    # The user-data holds private keys, and the workdir is in /tmp.
    my ($workdir) = map { local ($_) = $_; File::Basename::dirname($_) } grep { m{/user-data\z} } keys %written;
    is_deeply( $ran[0], [ qw{chmod 0700}, $workdir ], 'the workdir is closed to every other user before anything is written into it' );

    @ran = ();
    $mock->redefine( run_cmd => sub { my ( $s, @c ) = @_; push @ran, [@c]; return $c[0] eq 'chmod' ? 1 : 0 } );
    %written = ();
    like(
        exception {
            quietly( sub { $hv->cloudinit_iso( 'vm.test.test', 'user-data' => "#cloud-config\n" ) } )
        },
        qr/Could[ ]not[ ]close/,
        'a workdir that cannot be closed, as one that another user made first, stops the build'
    );
    is_deeply( \%written, {}, 'before the seed is written into it' );
};

# The seed holds the private keys of the guest, and libvirt does not need it
# once cloud-init has read it.  A domain that still names a file that is gone
# does not start, so the file goes only after the eject.
subtest 'the seed leaves the pool once it is ejected' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my ( @did, $ejects );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( eject_cdrom   => sub { push @did, [ eject_cdrom   => $_[1] ]; return $ejects } );
    $mock->redefine( delete_volume => sub { push @did, [ delete_volume => $_[1] ]; return 1 } );

    $ejects = 1;
    is( $hv->release_seed('vm.test.test'), 1, 'released' );
    is_deeply( \@did, [ [ eject_cdrom => 'vm.test.test' ], [ delete_volume => 'vm.test.test-cloudinit.iso' ] ], 'ejected, and then deleted' );

    @did    = ();
    $ejects = 0;
    is( $hv->release_seed('vm.test.test'), 0, 'a seed that did not come out is not released' );
    is_deeply( \@did, [ [ eject_cdrom => 'vm.test.test' ] ], 'and stays in the pool, so the domain can still start' );
};

subtest 'the base image is fetched once' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );

    my ( @ran, @volumes );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume_path        => sub { undef } );
    $mock->redefine( refresh_pool       => sub { 1 } );
    $mock->redefine( pool_path          => sub { '/pool' } );
    $mock->redefine( run_cmd            => sub { my ( $s, @c ) = @_; push @ran, join( ' ', @c ); return 0 } );
    $mock->redefine( image_volumes      => sub { @volumes } );
    $mock->redefine( published_checksum => sub { undef } );
    $mock->redefine( capture_cmd        => \&mktemp_said );

    quietly( sub { $hv->base_image('https://example.test/noble.img') } );

    ok(
        ( grep { m/curl[ ]\N*\.partial/ } @ran ),
        'downloaded to a partial name, so libvirt never sees a half a file'
    );
    ok( ( grep { m/\Aln[ ]\N*\.partial\N*[ ]/ } @ran ), 'and linked into place after' );

    # Already there: no fetch at all.
    @ran     = ();
    @volumes = ( { name => 'baseimage-a', path => '/opt/terraform/disks/baseimage-qcow2', tag => undef } );
    is(
        $hv->base_image('https://example.test/noble.img'), '/opt/terraform/disks/baseimage-qcow2',
        'an image already in the pool is used as it is'
    );
    is_deeply( \@ran, [], 'nothing was fetched' );

    # An explicit name is the volume of that name, current or not.
    $mock->redefine( volume_path => sub { "/pool/$_[1]" } );
    is( $hv->base_image( 'https://example.test/noble.img', 'chosen' ), '/pool/chosen', 'a name that the caller gives is the volume of that name' );
    is_deeply( \@ran, [], 'and nothing asks whether it is current' );

    # No image and no URL is an error, not an empty download.
    $mock->redefine( volume_path => sub { undef } );
    like( exception { $hv->base_image(undef) }, qr/No[ ]image[ ]URL[ ]configured/, 'and nothing to fetch is an error' );

    # With no URL, nothing says which distribution the call is for, so the one
    # volume that a pool held before is the answer, and pools that have it keep it.
    my @asked;
    $mock->redefine( volume_path => sub { push @asked, $_[1]; return $_[1] eq 'baseimage-qcow2' ? '/pool/baseimage-qcow2' : undef } );
    is( $hv->base_image(undef), '/pool/baseimage-qcow2', 'with no URL, the volume that a pool held before is found' );
    is_deeply( \@asked, ['baseimage-qcow2'], 'and no other name is looked for' );
    isnt(
        Trog::HV::Libvirt::image_volume_name('https://example.test/ubuntu/noble.img'),
        Trog::HV::Libvirt::image_volume_name('https://example.test/fedora/noble.img'),
        'while an image with a URL has a family of its own for each distribution'
    );
};

# The URL of a distribution moves, so a volume named after the URL held the
# image of the day that the pool first fetched it, for as long as the pool lived.
subtest 'base_image: a build that has moved on is fetched to a volume of its own' => sub {
    my $hv     = fresh();
    my $url    = 'https://example.test/noble/current/noble.img';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $family = Trog::HV::Libvirt::image_volume_name($url);

    my $old_sum = 'a' x 64;
    my $new_sum = 'b' x 64;

    my ( @ran, @read, %path, @volumes, $published, %sum );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( pool_path          => sub { '/pool' } );
    $mock->redefine( refresh_pool       => sub { 1 } );
    $mock->redefine( run_cmd            => sub { my ( $s, @c ) = @_; push @ran, join( ' ', @c ); return $c[0] eq 'ln' && $path{ File::Basename::basename( $c[2] ) } ? 1 : 0 } );
    $mock->redefine( capture_cmd        => \&mktemp_said );
    $mock->redefine( volume_path        => sub { $path{ $_[1] } } );
    $mock->redefine( image_volumes      => sub { @volumes } );
    $mock->redefine( published_checksum => sub { $published } );
    $mock->redefine( file_checksum      => sub { push @read, $_[1]; return $sum{ $_[1] } } );

    my $old     = { name => $family, path => "/pool/$family", tag => undef, mtime => 100 };
    my $partial = mktemp_said( undef, 'mktemp', "/pool/$family.partial.XXXXXX" );
    chomp $partial;
    %sum = ( $old->{path} => $old_sum, $partial => $new_sum );

    # The pool has the build that is published.
    @volumes   = ($old);
    $published = $old_sum;
    is( quietly( sub { $hv->base_image($url) } ), $old->{path}, 'a copy with the published checksum is the one that is used' );
    is_deeply( \@ran, [], 'and nothing is downloaded' );

    # A build is named after its checksum, so no file is read to tell.
    my $tagged = { name => "$family-" . substr( $old_sum, 0, 12 ), path => '/pool/tagged', tag => substr( $old_sum, 0, 12 ), mtime => 200 };
    @volumes = ( $tagged, $old );
    @read    = ();
    is( quietly( sub { $hv->base_image($url) } ), '/pool/tagged', 'the newest build is the one that is used' );
    is_deeply( [ \@ran, \@read ], [ [], [] ], 'with no download and no checksum of a file' );

    # The distribution published a new build.
    @volumes   = ( $tagged, $old );
    $published = $new_sum;
    my $built = "$family-" . substr( $new_sum, 0, 12 );
    $path{$built} = undef;
    @ran = ();
    my $said = quietly( sub { $hv->base_image($url) } );
    like( $said, qr{\A/pool/\Q$built\E\z}, 'a new checksum is a volume with a new name' ) or diag explain [ $said, \@ran ];
    ok( ( grep { m{\Acurl\b\N*[ ]-o[ ]\Q$partial\E[ ]\Q$url\E\z} } @ran ), 'downloaded to a partial name' );
    ok( ( grep { $_ eq "ln $partial /pool/$built" } @ran ),                'and linked to a name of its own' );
    ok( ( grep { $_ eq "rm -f $partial" } @ran ),                          'and the partial name goes' );
    my %touched = map { $_ => 1 } split q{ }, join q{ }, @ran;
    ok( !( grep { $touched{$_} } $old->{path}, $tagged->{path} ),         'and the volumes that guests are built on are not touched' );
    ok( !( grep { m/\A(?:rm|curl)\b\N*[ ]\/pool\/\Q$family\E\z/ } @ran ), 'least of all written over' );

    # The file is named after what it is.  A build can land between the sums and the download.
    $sum{$partial} = 'c' x 64;
    $built         = "$family-" . ( 'c' x 12 );
    @ran           = ();
    like( quietly( sub { $hv->base_image($url) } ), qr{\A/pool/\Q$built\E\z}, 'a build that moved again is named by its own checksum' );

    # That build is in the pool already: nothing is put over it.
    $path{$built} = "/pool/$built";
    @ran = ();
    is( quietly( sub { $hv->base_image($url) } ), "/pool/$built", 'a build that is there already is used' );
    ok( ( grep { $_ eq "rm -f $partial" } @ran ),    'and the copy that was fetched again goes' );
    ok( !( grep { m/\A(?:mv|ln[ ]-\w*f)\b/ } @ran ), 'rather than replace it' );

    # No checksum for the download is a failure, because it has no name.
    $sum{$partial} = undef;
    $path{$built}  = undef;
    @ran           = ();
    like(
        exception {
            quietly( sub { $hv->base_image($url) } )
        },
        qr/Could[ ]not[ ]checksum/,
        'a file that cannot be read has no name'
    );
    ok( ( grep { $_ eq "rm -f $partial" } @ran ), 'and does not stay in the pool' );
};

subtest 'base_image: a build that cannot be compared is not a reason to fail' => sub {
    my $hv     = fresh();
    my $url    = 'https://example.test/noble/current/noble.img';
    my $family = Trog::HV::Libvirt::image_volume_name($url);

    my ( @ran, @volumes );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( pool_path          => sub { '/pool' } );
    $mock->redefine( refresh_pool       => sub { 1 } );
    $mock->redefine( run_cmd            => sub { my ( $s, @c ) = @_; push @ran, join( ' ', @c ); return 0 } );
    $mock->redefine( volume_path        => sub { undef } );
    $mock->redefine( image_volumes      => sub { @volumes } );
    $mock->redefine( published_checksum => sub { undef } );
    $mock->redefine( capture_cmd        => \&mktemp_said );

    @volumes = ( { name => 'newer', path => '/pool/newer', tag => 'abc', mtime => 2 }, { name => 'older', path => '/pool/older', tag => 'def', mtime => 1 } );
    is( quietly( sub { $hv->base_image($url) } ), '/pool/newer', 'with no sums, the newest volume is used' );
    is_deeply( \@ran, [], 'and nothing is fetched' );

    @volumes = ();
    quietly( sub { $hv->base_image($url) } );
    ok( ( grep { m{\Aln[ ]/pool/\Q$family\E[.]partial[.]\w{6}[ ]/pool/\Q$family\E\z} } @ran ), 'with no sums and no volume, the image is downloaded under the name that it had before builds' );
};

# Two builds that started at once, when the pool held no current build, ran
# curl to one partial name.  The first moved the file into place, and the other
# found no file to checksum, while its curl went on writing into that volume.
subtest 'base_image: two runs that fetch one build at once each get it' => sub {
    my $hv     = fresh();
    my $url    = 'https://example.test/noble/current/noble.img';
    my $family = Trog::HV::Libvirt::image_volume_name($url);
    my $sum    = 'b' x 64;
    my $built  = "$family-" . substr( $sum, 0, 12 );
    my $stale  = { name => "$family-" . ( 'a' x 12 ), path => "/pool/$family-" . ( 'a' x 12 ), tag => 'a' x 12, mtime => 100 };

    # The pool directory, path to content, which the commands below change as
    # they would on the hypervisor.
    my ( %fs, @ran, $other, $started, $made );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( pool_path          => sub { '/pool' } );
    $mock->redefine( refresh_pool       => sub { 1 } );
    $mock->redefine( image_volumes      => sub { ($stale) } );
    $mock->redefine( published_checksum => sub { $sum } );
    $mock->redefine( volume_path        => sub { exists $fs{"/pool/$_[1]"} ? "/pool/$_[1]" : undef } );
    $mock->redefine( file_checksum      => sub { defined $fs{ $_[1] }      ? $sum          : undef } );
    $mock->redefine(
        capture_cmd => sub {
            my ( $s, @c ) = @_;
            return q{} unless $c[0] eq 'mktemp';
            my $path = $c[1] =~ s/X{6}\z/sprintf 'Tmp%03d', ++$made/er;
            $fs{$path} = q{};
            return "$path\n";
        }
    );
    $mock->redefine(
        run_cmd => sub {
            my ( $s,   @c )    = @_;
            my ( $cmd, @args ) = @c;
            push @ran, join( ' ', @c );
            if ( $cmd eq 'curl' ) {
                $fs{ $args[-2] } = 'image';

                # The other run starts while this curl is still writing, and finishes first.
                $other = quietly( sub { $hv->base_image($url) } ) unless $started++;
                return 0;
            }
            return exists $fs{ $args[-1] } ? 0 : 1 if $cmd eq 'chmod' || $cmd eq 'test';
            if ( $cmd eq 'rm' ) { delete $fs{ $args[-1] }; return 0 }
            if ( $cmd eq 'mv' ) {
                return 1 unless exists $fs{ $args[0] };
                $fs{ $args[1] } = delete $fs{ $args[0] };
                return 0;
            }
            if ( $cmd eq 'ln' ) {
                return 1 if exists $fs{ $args[1] } || !exists $fs{ $args[0] };
                $fs{ $args[1] } = $fs{ $args[0] };
                return 0;
            }
            return 0;
        }
    );

    my $mine;
    is(
        exception {
            $mine = quietly( sub { $hv->base_image($url) } )
        },
        undef,
        'the run that finishes second does not die'
    );
    is( $other, "/pool/$built", 'the run that finishes first installs the build' );
    is( $mine,  "/pool/$built", 'and the run that finishes second uses that volume' );
    is_deeply( [ grep { m/[.]partial/ } keys %fs ], [], 'and neither run leaves its download in the pool' ) or diag explain \%fs;
    is( scalar( grep { m/\Acurl\b/ } @ran ),          2, 'each run fetches the image: the cost of the race, which only runs that find a stale build at once pay' );
    is( scalar( grep { m/\Achmod[ ]0644[ ]/ } @ran ), 2, 'and makes its download readable, as a volume is' );
};

subtest 'base_image: a link that fails, with no volume of that name, is an error' => sub {
    my $hv     = fresh();
    my $url    = 'https://example.test/noble/current/noble.img';
    my $family = Trog::HV::Libvirt::image_volume_name($url);
    my $sum    = 'b' x 64;

    my @ran;
    my %fails = map { $_ => 1 } qw{ln mv test};
    my $mock  = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( pool_path          => sub { '/pool' } );
    $mock->redefine( refresh_pool       => sub { 1 } );
    $mock->redefine( image_volumes      => sub { () } );
    $mock->redefine( published_checksum => sub { $sum } );
    $mock->redefine( volume_path        => sub { undef } );
    $mock->redefine( file_checksum      => sub { $sum } );
    $mock->redefine( capture_cmd        => \&mktemp_said );
    $mock->redefine( run_cmd            => sub { my ( $s, @c ) = @_; push @ran, join( ' ', @c ); return $fails{ $c[0] } ? 1 : 0 } );

    like(
        exception {
            quietly( sub { $hv->base_image($url) } )
        },
        qr/Could[ ]not[ ]put[ ]the[ ]base[ ]image[ ]in[ ]place/,
        'a link that fails for a reason other than a volume that is there dies'
    );
    ok( ( grep { m{\Arm[ ]-f[ ]/pool/\Q$family\E[.]partial[.]\w{6}\z} } @ran ), 'and the download does not stay in the pool' ) or diag explain \@ran;

    @ran = ();
    $mock->redefine( capture_cmd => sub { q{} } );
    like(
        exception {
            quietly( sub { $hv->base_image($url) } )
        },
        qr/Could[ ]not[ ]make[ ]a[ ]file/,
        'a pool where mktemp makes no file is an error'
    );
    ok( !( grep { m/\Acurl\b/ } @ran ), 'before anything is fetched' );
};

subtest 'prune_base_images removes the downloads that no run is still writing' => sub {
    my $hv   = fresh();
    my $pool = tempdir( CLEANUP => 1 );
    my $old  = time - $Trog::HV::Libvirt::PARTIAL_AGE - 60;
    my $new  = time - $Trog::HV::Libvirt::PARTIAL_AGE + 60;

    my %file = (
        'baseimage-noble.img-0123456789ab.partial.Ab12Cd' => $old,
        'baseimage-noble.img-0123456789ab.partial'        => $old,
        'chosen.partial.Xy34Zw'                           => $old,
        'baseimage-noble.img-0123456789ab.partial.Ef56Gh' => $new,
        'baseimage-noble.img-0123456789ab'                => $old,
        'vm.test.test-qcow2'                              => $old,
    );
    foreach my $name ( keys %file ) {
        File::Slurper::Temp::write_text( "$pool/$name", q{} );
        utime $file{$name}, $file{$name}, "$pool/$name" or die "Could not date $pool/$name: $!";
    }

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( pool_path    => sub { $pool } );
    $mock->redefine( refresh_pool => sub { 1 } );
    $mock->redefine( base_volumes => sub { () } );

    quietly( sub { $hv->prune_base_images } );
    my @left = sort grep { -e "$pool/$_" } keys %file;
    is_deeply(
        \@left,
        [ sort qw{baseimage-noble.img-0123456789ab.partial.Ef56Gh baseimage-noble.img-0123456789ab vm.test.test-qcow2} ],
        'a download older than PARTIAL_AGE goes, of either name, while one that is still written and every volume stay'
    );
};

subtest 'published_checksum reads the sums that sit beside the image' => sub {
    my $hv = fresh();

    my ( $asked, $res );
    my $http = Test::MockModule->new('HTTP::Tiny');
    $http->redefine( get => sub { $asked = $_[1]; return $res } );

    my $sum = 'ab' x 32;
    $res = { success => 1, content => ( 'cd' x 32 ) . " *other.img\n" . uc($sum) . " *noble.img\n" };
    is( $hv->published_checksum('https://example.test/noble/current/noble.img'), $sum,                                            'the sum of the line for the file, in lower case' );
    is( $asked,                                                                  'https://example.test/noble/current/SHA256SUMS', 'from the directory of the image' );

    $res = { success => 1, content => "$sum  noble.img\n" };
    is( $hv->published_checksum('https://example.test/noble/current/noble.img'), $sum, 'a text mode line says the same' );

    $res = { success => 1, content => "$sum *noble.img.sha\n" };
    is( $hv->published_checksum('https://example.test/noble/current/noble.img'), undef, 'a file that merely starts the same is not the file' );

    $res = { success => 0, status => 404 };
    is( $hv->published_checksum('https://example.test/noble/current/noble.img'), undef, 'no sums, no answer' );
    is( $hv->published_checksum(undef),                                          undef, 'and no URL, none either' );
};

subtest 'published_checksum reads the layouts of the other distributions' => sub {
    my $hv = fresh();

    my ( @asked, %files );
    my $http = Test::MockModule->new('HTTP::Tiny');
    $http->redefine(
        get => sub {
            push @asked, $_[1];
            my ($name) = $_[1] =~ m{([^/]+)\z};
            return exists $files{$name} ? { success => 1, content => $files{$name} } : { success => 0, status => 404 };
        }
    );

    my $sum   = 'ab' x 32;
    my $other = 'cd' x 32;
    my $url   = 'https://example.test/dist/images/img.qcow2';

    # Fedora, Rocky and Alma: BSD lines, and a comment, and a signature.
    %files = ( CHECKSUM => "-----BEGIN PGP SIGNED MESSAGE-----\nHash: SHA256\n\n# img.qcow2: 1 bytes\nSHA256 (other.qcow2) = $other\nSHA256 (img.qcow2) = " . uc($sum) . "\n-----BEGIN PGP SIGNATURE-----\n" );
    is( $hv->published_checksum($url), $sum,                                          'a CHECKSUM file of BSD lines gives the sum of the file' );
    is( $asked[0],                     'https://example.test/dist/images/SHA256SUMS', 'after the sha256sum layout was tried' );
    is( $asked[1],                     'https://example.test/dist/images/CHECKSUM',   'in the same directory' );

    %files = ( CHECKSUM => "SHA512 (img.qcow2) = " . ( 'ef' x 64 ) . "\nSHA256 (img.qcow2.sig) = $other\n" );
    is( $hv->published_checksum($url), undef, 'a line of another hash, or of another file, is not the sum' );

    # One file for the one image.
    %files = ( 'img.qcow2.CHECKSUM' => "SHA256 (img.qcow2) = $sum\n" );
    is( $hv->published_checksum($url), $sum, 'a CHECKSUM file that is named after the image' );

    %files = ( 'img.qcow2.sha256' => "$sum\n" );
    is( $hv->published_checksum($url), $sum, 'a file of the bare sum of the image' );

    %files = ( 'img.qcow2.sha256sum' => "$sum  img.qcow2\n" );
    is( $hv->published_checksum($url), $sum, 'and a sha256sum line in a file for the image' );

    # A bare sum in a file for a directory of images is not for this image.
    %files = ( SHA256SUMS => "$sum\n" );
    is( $hv->published_checksum($url), undef, 'a bare sum in the sums of a directory says nothing about which image it is' );

    # The first file with a line for the image wins.
    %files = ( SHA256SUMS => "$other  elsewhere.img\n", CHECKSUM => "SHA256 (img.qcow2) = $sum\n" );
    is( $hv->published_checksum($url), $sum, 'a file with no line for the image is passed over' );

    %files = ();
    is( $hv->published_checksum($url), undef, 'a distribution with none of them gets no answer, and not an error' );
};

subtest 'parse_checksums' => sub {
    my $sum = 'ab' x 32;
    is( Trog::HV::Libvirt::parse_checksums( "$sum *a.img\r\n", 'a.img' ),             $sum,  'a line that ends in CRLF' );
    is( Trog::HV::Libvirt::parse_checksums( "SHA256 (a b.img) = $sum\n", 'a b.img' ), $sum,  'a file name with a space in the BSD layout' );
    is( Trog::HV::Libvirt::parse_checksums( "$sum\n", 'a.img' ),                      undef, 'a bare sum is refused unless the file is for one image' );
    is( Trog::HV::Libvirt::parse_checksums( "$sum\n", 'a.img', 1 ),                   $sum,  'and taken when it is' );
    is( Trog::HV::Libvirt::parse_checksums( undef, 'a.img' ),                         undef, 'no text, no sum' );
};

subtest 'file_checksum asks the hypervisor, and base_volumes lists the builds newest first' => sub {
    my $hv = fresh();

    my ( $said, @cmds );
    my $sum  = '0f' x 32;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( capture_cmd => sub { my ( undef, @argv ) = @_; push @cmds, \@argv; return $said } );

    $said = "$sum  /pool/it's here\n";
    is( $hv->file_checksum(q{/pool/it's here}), $sum, 'the sum that sha256sum prints' );
    is_deeply( $cmds[0], [ 'sha256sum', q{/pool/it's here} ], 'with the path as one word of the list' );
    $said = "sha256sum: nothing\n";
    is( $hv->file_checksum('/pool/x'), undef, 'and nothing when it does not answer' );

    my $family = 'baseimage-noble.img-0123456789ab';
    my @names  = ( 'baseimage-qcow2', 'vm.test-qcow2', $family, "$family-aaaaaaaaaaaa", "$family-bbbbbbbbbbbb", 'baseimage-other.img-ba9876543210' );
    my $pool   = bless { volumes => [ map { local ($_) = $_; FakeBaseVolume->new( name => $_, path => "/pool/$_" ) } @names ] }, 'FakeBaseVolumes';
    $mock->redefine( pool => sub { $pool } );

    @cmds = ();
    $said = join q{}, map { "$_->[0] /pool/$_->[1]\n" } [ 100, $family ], [ 300, "$family-aaaaaaaaaaaa" ], [ 200, "$family-bbbbbbbbbbbb" ], [ 50, 'baseimage-other.img-ba9876543210' ];
    my @volumes = $hv->base_volumes();
    is_deeply( [ map { $_->{name} } @volumes ], [ "$family-aaaaaaaaaaaa", "$family-bbbbbbbbbbbb", $family, 'baseimage-other.img-ba9876543210' ], 'the builds of base_image, newest first, and no volume that has a name of its own' );
    is_deeply( [ map { $_->{tag} } @volumes[ 0, 1, 2 ] ], [ 'aaaaaaaaaaaa', 'bbbbbbbbbbbb', undef ], 'with the tag of each, and none for a volume from before builds' );
    is( scalar @cmds, 1, 'from one command' );
    is_deeply( [ map { $_->{name} } $hv->image_volumes($family) ], [ "$family-aaaaaaaaaaaa", "$family-bbbbbbbbbbbb", $family ], 'and the family is the builds of one image' );

    $said = q{};
    is( ( $hv->base_volumes )[0]{mtime}, 0, 'a volume with no date has none' );
};

subtest 'a build is known by its tag, and a volume from before builds by its file' => sub {
    my $hv  = fresh();
    my $sum = 'ab' x 32;

    my @read;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( file_checksum => sub { push @read, $_[1]; return $sum } );

    ok( $hv->is_build( { tag => substr( $sum, 0, 12 ), path => '/p' }, $sum ), 'a tag that starts the sum is the build' );
    ok( !$hv->is_build( { tag => 'f' x 12, path => '/p' }, $sum ), 'another tag is not' );
    is_deeply( \@read, [], 'and neither reads the file' );

    ok( $hv->is_build( { tag  => undef, path => '/p' }, $sum ),     'a volume from before builds is read, and is the build when the sums agree' );
    ok( !$hv->is_build( { tag => undef, path => '/p' }, 'c' x 64 ), 'and is not when they differ' );
};

# A disk is an overlay on its base volume, so a volume that one still names
# cannot go.
subtest 'prune_base_images removes what no disk is backed by, and never the newest' => sub {
    my $hv = fresh();

    my $family = 'baseimage-noble.img-0123456789ab';
    my ( $newest, $middle, $oldest ) = map { "$family-$_" } qw{cccccccccccc bbbbbbbbbbbb aaaaaaaaaaaa};
    my @bases = (
        { name => $newest, path => "/pool/$newest", family => $family, tag => 'cccccccccccc', mtime => 300 },
        { name => $middle, path => "/pool/$middle", family => $family, tag => 'bbbbbbbbbbbb', mtime => 200 },
        { name => $oldest, path => "/pool/$oldest", family => $family, tag => 'aaaaaaaaaaaa', mtime => 100 },
    );

    my ( %backing, @deleted, @asked );
    my $pool = bless { volumes => [ ( map { local ($_) = $_; FakeBaseVolume->new( name => $_->{name}, path => $_->{path} ) } @bases ), map { local ($_) = $_; FakeBaseVolume->new( name => $_, path => "/pool/$_" ) } qw{one-qcow2 two-qcow2 one-cloudinit.iso} ] }, 'FakeBaseVolumes';

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( base_volumes    => sub { @bases } );
    $mock->redefine( pool            => sub { $pool } );
    $mock->redefine( prune_partials  => sub { () } );
    $mock->redefine( delete_volume   => sub { push @deleted, $_[1]; return 1 } );
    $mock->redefine( disk_owner_says => sub { my ( undef, @argv ) = @_; push @asked, join( q{ }, @argv ); return $backing{ $argv[-1] } } );

    my $json = sub { my ($file) = @_; return defined $file ? qq({"format":"qcow2","full-backing-filename":"/other/dir/$file"}) : '{"format":"qcow2"}' };
    %backing = (
        '/pool/one-qcow2'         => $json->($middle),
        '/pool/two-qcow2'         => $json->($newest),
        '/pool/one-cloudinit.iso' => '{"format":"raw"}',
    );

    quietly( sub { $hv->prune_base_images } );
    is_deeply( \@deleted, [$oldest], 'an old volume that no disk is backed by goes' ) or diag explain \@deleted;
    ok( ( grep { m{qemu-img[ ]info[ ]-U[ ]--output=json[ ]/pool/one-qcow2\z} } @asked ), 'found by asking qemu-img for the backing file of each disk' );
    ok( !( grep { index( $_, 'baseimage' ) >= 0 } @asked ),                              'and not of the base volumes' );

    # The last disk on the middle volume goes.
    @deleted = ();
    $backing{'/pool/one-qcow2'} = $json->(undef);
    quietly( sub { $hv->prune_base_images } );
    is_deeply( [ sort @deleted ], [ sort $middle, $oldest ], 'with nothing on it, the next one goes' );

    # Nothing is on any of them: the newest still stays.
    @deleted = ();
    %backing = map { local ($_) = $_; $_ => $json->(undef) } keys %backing;
    quietly( sub { $hv->prune_base_images } );
    ok( !( grep { $_ eq $newest } @deleted ), 'the newest volume of the image stays, though no disk is backed by it' );

    # A volume that cannot be read could be backed by anything.
    @deleted = ();
    $backing{'/pool/two-qcow2'} = undef;
    my $warned = '';
    {
        local $SIG{__WARN__} = sub { $warned .= $_[0] };
        quietly( sub { $hv->prune_base_images } );
    }
    is_deeply( \@deleted, [], 'a disk that qemu-img does not answer for keeps every volume' );
    like( $warned, qr/Could[ ]not[ ]read[ ]the[ ]backing[ ]file[ ]of[ ]two-qcow2/, 'and says so' );

    # A directory in the pool, such as the pool of a session, has no backing
    # file, and qemu-img refuses it.
    @deleted = @asked = ();
    %backing = map { local ($_) = $_; $_ => $json->(undef) } keys %backing;
    push @{ $pool->{volumes} }, FakeBaseVolume->new( name => 'session', path => '/pool/session', type => Sys::Virt::StorageVol::TYPE_DIR() );
    $warned = '';
    {
        local $SIG{__WARN__} = sub { $warned .= $_[0] };
        quietly( sub { $hv->prune_base_images } );
    }
    is_deeply( [ sort @deleted ], [ sort $middle, $oldest ], 'a directory in the pool does not stop the old volumes going' );
    ok( !( grep { m{/pool/session\z} } @asked ), 'because qemu-img is not asked about it' );
    is( $warned, '', 'and nothing warns' );
    pop @{ $pool->{volumes} };

    # The newest is not known without dates.
    @deleted         = ();
    %backing         = map { local ($_) = $_; $_ => $json->(undef) } keys %backing;
    $bases[1]{mtime} = 0;
    $warned          = '';
    {
        local $SIG{__WARN__} = sub { $warned .= $_[0] };
        quietly( sub { $hv->prune_base_images } );
    }
    is_deeply( \@deleted, [], 'volumes with no date are all kept' );
    like( $warned, qr/Could[ ]not[ ]date/, 'with a word about why' );

    # Two images each keep their newest.
    $bases[1]{mtime} = 200;
    my $other = 'baseimage-other.img-ba9876543210';
    push @bases, { name => $other, path => "/pool/$other", family => $other, tag => undef, mtime => 10 };
    @deleted = ();
    quietly( sub { $hv->prune_base_images } );
    ok( !( grep { $_ eq $other } @deleted ), 'an image with one volume keeps it' );

    # Nothing to do.
    @bases   = ( $bases[0] );
    @deleted = @asked = ();
    is_deeply( [ quietly( sub { $hv->prune_base_images } ) ], [], 'a pool with one volume of an image removes nothing' );
    is_deeply( \@asked,                                       [], 'and does not read the disks to find out' );
};

{

    package FakeBaseVolume;

    sub new      ( $class, %info ) { return bless {%info}, $class }
    sub get_name ($self)           { return $self->{name} }
    sub get_path ($self)           { return $self->{path} }
    sub get_info ($self)           { return { type => $self->{type} // Sys::Virt::StorageVol::TYPE_FILE() } }
}

{

    package FakeBaseVolumes;

    sub list_all_volumes ($self) { return @{ $self->{volumes} } }
}

# One volume for every URL meant that the first image a hypervisor fetched was
# the image of every guest after it, whichever release the guest named.
subtest 'base_image: each image has a volume of its own' => sub {
    my $hv = fresh();
    my @asked;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( volume_path        => sub { my ( $s, $name )   = @_; push @asked, $name;   return "/pool/$name" } );
    $mock->redefine( image_volumes      => sub { my ( $s, $family ) = @_; push @asked, $family; return { name => $family, path => "/pool/$family", tag => undef } } );
    $mock->redefine( published_checksum => sub { undef } );

    my $noble    = 'https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img';
    my $resolute = 'https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-amd64.img';
    my $mirror   = 'https://mirror.test.test/resolute/current/resolute-server-cloudimg-amd64.img';

    isnt( $hv->base_image($resolute), $hv->base_image($noble), 'an image of resolute is not the image of noble' );
    my $file = 'baseimage-resolute-server-cloudimg-amd64.img-';
    is( substr( $asked[0], 0, length $file ), $file, 'and its volume is named after its file, readably' );
    like( substr( $asked[0], length $file ), qr/\A[[:xdigit:]]{12}\z/, 'and a hash of its URL' );
    isnt( $hv->base_image($mirror), $hv->base_image($resolute), 'and one file name from two places is two volumes' );
    is( $hv->base_image($noble), $hv->base_image($noble), 'while one URL is always the same volume' );

    @asked = ();
    $hv->base_image( $noble, 'chosen' );
    is_deeply( \@asked, ['chosen'], 'a name that the caller gives is used as it is' );
};

{

    package FakeBuildPool;

    sub new { my ( $class, $created, %opts ) = @_; return bless { created => $created, %opts }, $class }

    sub create_volume {
        my ( $self, $xml ) = @_;
        push @{ $self->{created} }, $xml;
        my ($name) = $xml =~ m{<name>([^<]+)</name>};
        return FakeBuildVolume->new("/opt/terraform/disks/$name");
    }

    sub cloned ($self) { return @{ $self->{cloned} // [] } }

    sub clone_volume {
        my ( $self, $xml, $source ) = @_;
        die "libvirt would not copy it\n" if $self->{refuse};
        push @{ $self->{cloned} }, { xml => $xml, from => $source };
        my ($name) = $xml =~ m{<name>([^<]+)</name>};
        return FakeBuildVolume->new("/opt/terraform/disks/$name");
    }
}

{

    package FakeBuildVolume;

    sub new { my ( $class, $path, $capacity ) = @_; return bless { path => $path, capacity => $capacity }, $class }
    sub get_path ($self) { return $self->{path} }
    sub get_info ($self) { return { capacity => $self->{capacity} // 42949672960 } }
}

# What mktemp says on the hypervisor for capture_cmd(@argv): the template with
# its Xs filled in, and an empty answer for any other command.
sub mktemp_said ( $, @argv ) {
    return q{} unless $argv[0] eq 'mktemp';
    return ( $argv[1] =~ s/X{6}\z/Ab12Cd/r ) . "\n";
}

sub quietly {
    my ($code) = @_;
    my ( undef, @result ) = capture_stdout { $code->() };
    return wantarray ? @result : $result[0];
}

# --- Guest identity, which is what makes device names knowable ---------------
subtest 'a guest MAC is derived from its name and does not move' => sub {
    my $hv = fresh();

    my $nat    = $hv->guest_mac( 'vm.example.test', 0 );
    my $bridge = $hv->guest_mac( 'vm.example.test', 1 );

    like( $nat, qr/\A52:54:00(:[\da-f]{2}){3}\z/, 'a QEMU-prefixed MAC' );
    isnt( $nat, $bridge, 'the two interfaces differ' );

    is(
        $hv->guest_mac( 'vm.example.test', 0 ), $nat,
        'the same guest gets the same MAC every time, so its lease survives a rebuild'
    );
    isnt( $hv->guest_mac( 'other.example.test', 0 ), $nat, 'a different guest does not' );

    # Any hypervisor agrees, since it comes from the name and nothing else.
    is(
        fresh( uri => 'qemu+ssh://hv2/system' )->guest_mac( 'vm.example.test', 0 ), $nat,
        'and so does another hypervisor'
    );

    my $two = fresh( dhcp_nics => 'virbr0', static_nics => 'br0', ip_pool_br0 => '192.0.2.0/28', gateway_br0 => '192.0.2.1' );
    is_deeply( [ $two->nic_slots ], [ 3, 4 ], 'the slots are pinned, so a guest calls its interfaces the same thing every time' );
};

subtest 'what a guest will call its interfaces is the hypervisor to say' => sub {
    my $hv = fresh( dhcp_nics => 'virbr0', static_nics => 'br0', ip_pool_br0 => '192.0.2.0/28', gateway_br0 => '192.0.2.1' );

    is_deeply( [ $hv->nic_names ],   [qw{ens3 ens4}], 'the prefix and the pinned slots, NAT first' );
    is_deeply( [ $hv->guest_disks ], ['vd*'],         'and its disks are on virtio, so not sda, which is the seed' );

    # 'ens' is systemd's answer for a PCI NIC on the i440fx the domain XML asks
    # for.  Another machine type names them another way -- enp0s3 is the common
    # one -- so the two places that write a network configuration ask for the
    # name rather than building one out of a prefix they assumed.
    {

        package Trog::HV::Weird;
        use parent -norequire, 'Trog::HV::Libvirt';
        sub nic_prefix { return 'enp0s' }
    }

    is_deeply(
        [ bless( {%$hv}, 'Trog::HV::Weird' )->nic_names ],
        [qw{enp0s3 enp0s4}],
        'and a hypervisor whose guests name them otherwise says so once'
    );
};

# A stand-in for one network of Sys::Virt, with the bridge that it names.
{

    package Test::HvNetwork;
    sub new             ( $class, %a ) { return bless {%a}, $class }
    sub get_bridge_name ($self)        { return $self->{bridge} }

    package Test::HvNetworks;
    sub new                 ( $class, %by_name ) { return bless {%by_name}, $class }
    sub get_network_by_name ( $self, $name )     { return $self->{$name} // die "Network not found: no network with matching name '$name'\n" }
}

subtest 'the NAT bridge is the bridge of the default network, and not the last virbr' => sub {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( network_vmm => sub { Test::HvNetworks->new( default => Test::HvNetwork->new( bridge => 'virbr0' ), guests => Test::HvNetwork->new( bridge => 'virbr1' ) ) } );

    my $hv = Trog::HV->candidate( uri => 'qemu+ssh://root@hv.test.test/system' );
    is( $hv->lease_nic, 'virbr0', 'a second network on virbr1 does not move the NAT adapter of every guest onto it' );
    is_deeply( [ $hv->dhcp_nics ], ['virbr0'], 'and without dhcp_nics, that is the one adapter that takes a lease' );
};

subtest 'dhcp_nics and static_nics: one adapter on each bridge, in that order' => sub {
    my %block = (
        uri            => 'qemu+ssh://runner@hv.test.test/session',
        dhcp_nics      => 'virbr0, virbr2',
        static_nics    => 'virbr1 br0',
        ip_pool_virbr1 => '10.0.0.0/25',
        gateway_virbr1 => '10.0.0.1',
        ip_pool_br0    => '192.0.2.64/26',
        prefix_br0     => 24,
    );
    my $hv = Trog::HV->candidate(%block);

    is_deeply( [ $hv->nic_bridges ], [qw{virbr0 virbr2 virbr1 br0}], 'the bridge of each index: dhcp_nics and then static_nics' );
    is_deeply( [ $hv->nic_slots ],   [ 3, 4, 5, 6 ],                 'in slots from 3' );
    is_deeply( [ $hv->nic_names ],   [qw{ens3 ens4 ens5 ens6}],      'so named in that order' );
    is( $hv->lease_nic,     'virbr0', 'the first of dhcp_nics takes the lease' );
    is( $hv->address_nic,   'virbr1', 'the first of static_nics has the address of the guest' );
    is( $hv->address_index, 2,        'at the index after the adapters of dhcp_nics' );
    is_deeply( $hv->static_pools, { virbr1 => { cidr => ['10.0.0.0/25'] }, br0 => { cidr => ['192.0.2.64/26'] } }, 'and each static adapter has its own pool' );

    my $plain = Trog::HV->candidate( uri => 'qemu+ssh://root@hv.test.test/system', dhcp_nics => 'virbr0', static_nics => 'br0', ip_pool_br0 => '192.0.2.0/28', gateway_br0 => '192.0.2.1' );
    is_deeply( [ $plain->nic_slots ], [ 3, 4 ], 'one bridge in each list is the two adapters that a guest always had' );
    is( $plain->address_index, 1, 'with its address on the second' );

    my $leased = Trog::HV->candidate( uri => 'qemu+ssh://root@hv.test.test/system', dhcp_nics => 'virbr0' );
    is( $leased->address_index, undef, 'and a block with no static adapter gives its guests no address' );

    my $refused = sub (%changed) {
        my %args = ( %block, name => 'hv1', %changed );
        delete @args{ grep { !defined $args{$_} } keys %args };
        my $why = exception { Trog::HV->candidate(%args) };
        return $why // q{};
    };
    like( $refused->( static_nics    => 'virbr1 bad/name' ),              qr{hv1[ ]name[ ]'bad/name',[ ]which[ ]is[ ]not},             'a name that is not a link' );
    like( $refused->( dhcp_nics      => 'virbr0 averyveryverylongname' ), qr/not[ ]the[ ]name[ ]of[ ]a[ ]bridge/,                      'one longer than the kernel takes' );
    like( $refused->( dhcp_nics      => 'virbr0, virbr1' ),               qr/name[ ]virbr1[ ]twice/,                                   'a bridge in both lists' );
    like( $refused->( ip_pool_br0    => undef ),                          qr/br0[ ]in[ ]static_nics[ ]for[ ]hv1[ ]has[ ]no[ ]pool/,    'a static adapter with no pool' );
    like( $refused->( gateway_virbr1 => undef ),                          qr/name[ ]its[ ]gateway:[ ]gateway_virbr1/,                  'a first static adapter with no gateway' );
    like( $refused->( gateway_virbr1 => '2001:db8::1' ),                  qr/'2001:db8::1',[ ]which[ ]is[ ]not[ ]an[ ]IPv4/,           'a gateway that is not IPv4' );
    like( $refused->( ip_pool_br0    => 'lan' ),                          qr/pool[ ]of[ ]br0[ ]for[ ]hv1[ ]names[ ]'lan'/,             'a pool that names no address' );
    like( $refused->( ip_pool_br9    => '198.51.100.0/24' ),              qr/bridge[ ]br9,[ ]which[ ]static_nics[ ]does[ ]not[ ]name/, 'and a pool of a bridge outside the two lists' );
};

subtest 'a static address gets the prefix of the network of its bridge' => sub {
    my $hv = sub (%block) {
        delete @block{ grep { !defined $block{$_} } keys %block };
        return Trog::HV->candidate( uri => 'qemu+ssh://root@hv.test.test/system', name => 'hv1', static_nics => 'virbr1', gateway_virbr1 => '10.0.0.1', %block );
    };

    my $own = $hv->( ip_pool_virbr1 => '10.0.0.0/26' );
    is( $own->nic_prefix_length('virbr1'), 26,            'the prefix of a pool that holds the gateway, because the pool is the network' );
    is( $own->nic_network('virbr1'),       '10.0.0.0/26', 'which is the network of the bridge' );

    my $part = $hv->( ip_pool_virbr1 => '10.0.0.64/26', prefix_virbr1 => 24, ip_addresses_virbr1 => '10.0.0.9 10.0.0.200/25' );
    is( $part->nic_prefix_length('virbr1'),              24,            'prefix_NIC for a pool that is a part of a larger network' );
    is( $part->nic_network('virbr1'),                    '10.0.0.0/24', 'around the gateway' );
    is( $part->address_prefix( 'virbr1', '10.0.0.70' ),  24,            'so an address of the pool gets the prefix of the network, and not the /26 of the pool' );
    is( $part->address_prefix( 'virbr1', '10.0.0.9' ),   24,            'and so does an address written with none' );
    is( $part->address_prefix( 'virbr1', '10.0.0.200' ), 25,            'while one written with a prefix keeps it' );

    my $refused = sub (%block) {
        my $why = exception { $hv->(%block) };
        return $why // q{};
    };
    like( $refused->( ip_pool_virbr1 => '10.0.0.64/26' ), qr/no[ ]prefix[ ]that[ ]its[ ]block[ ]says .* prefix_virbr1[ ]=/, 'a part of a larger network with no prefix_NIC, rather than a guest that cannot reach its gateway' );
    like( $refused->( ip_pool_virbr1 => '10.0.1.0/26', prefix_virbr1       => 24 ),            qr{10[.]0[.]1[.]0/26[ ]outside[ ]10[.]0[.]0[.]0/24}, 'a pool outside the network of its gateway' );
    like( $refused->( ip_pool_virbr1 => '10.0.0.0/26', prefix_virbr1       => 31 ),            qr/prefix_virbr1[ ]for[ ]hv1[ ]is[ ]'31'/,           'a prefix longer than a network of guests can have' );
    like( $refused->( ip_pool_virbr1 => '10.0.0.0/26', ip_addresses_virbr1 => '10.0.0.9/33' ), qr{names[ ]'10[.]0[.]0[.]9/33'},                     'and an address with a prefix that is not one' );
};

subtest 'a block that names the keys that the adapters replaced is refused' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = "$dir/hypervisors.conf";
    File::Slurper::Temp::write_text( $file, "[hv1]\nlibvirt_uri = qemu+ssh://root\@hv.test.test/system\nvirbr_device = virbr0\nbridge_device = br0\ngateway = 192.0.2.1\npool_addresses = 192.0.2.5\n" );

    my $why = exception { Trog::Hypervisors->load($file)->hypervisor('hv1') };
    $why //= q{};
    like( $why, qr/\[hv1\][ ]in[ ] .* names[ ]/,                           'naming the block' );
    like( $why, qr/bridge_device,[ ]which[ ]is[ ]now[ ]static_nics/,       'and each key, with what took its place' );
    like( $why, qr/virbr_device,[ ]which[ ]is[ ]now[ ]dhcp_nics/,          'the NAT bridge' );
    like( $why, qr/gateway,[ ]which[ ]is[ ]now[ ]gateway_NIC/,             'the gateway' );
    like( $why, qr/pool_addresses,[ ]which[ ]is[ ]now[ ]ip_addresses_NIC/, 'and the pool' );
};

subtest 'a hypervisor of a service refuses the adapters of a guest' => sub {
    foreach my $block ( [ linode_token => 'secret:linode/api/password' ], [ cloud => 'testcloud' ], [ solusvm => 'https://solusvm.test.test' ] ) {
        like(
            exception { Trog::HV->candidate( @$block, name => 'cloud1', static_nics => 'br0', ip_pool_br0 => '192.0.2.0/24' ) },
            qr/static_nics[ ]for[ ]cloud1[ ]name[ ]the[ ]adapters.*Remove/,
            "$block->[0]: rather than building guests without the adapters and addresses that the block asks for"
        );
    }
};

subtest 'setting: a block may hold a secret: reference, as recipes.yaml may' => sub {
    my @opened;
    my $secrets = Test::MockModule->new('Trog::Secrets');
    $secrets->redefine(
        lookup => sub ( $class, $file, $password, %needed ) {
            push @opened, \%needed;
            return map { $_ => "resolved($needed{$_})" } keys %needed;
        }
    );
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { return 'the passphrase' } );

    my $hv = fresh( uri => 'qemu:///system', pool_name => 'secret:pool/name/password', partition => '/machine/somebody' );

    is( $hv->pool_name, 'resolved(secret:pool/name/password)', 'a value that is a reference is what the store holds' );
    is( $hv->partition, '/machine/somebody',                   'and one that is not is itself' );
    is( $hv->uri,       'qemu:///system',                      'as is a value that only looks like a URL' );
    is( scalar @opened, 1,                                     'the store was opened once' );
    is_deeply( $opened[0], { pool_name => 'secret:pool/name/password' }, 'for the one value that needed it' );

    $hv->pool_name;
    $hv->pool_name;
    $hv->pool_name;
    is( scalar @opened, 1, 'and not again for a value already resolved' );

    fresh( uri => 'qemu:///system' )->pool_name;
    is( scalar @opened, 1, 'a hypervisor with no reference in its block never opens it at all' );
};

subtest 'image_for_distro: libvirt builds from the distro\'s cloud image' => sub {
    my $ubuntu = Provisioner::Cookbook->load('ubuntu');
    is( fresh()->image_for_distro($ubuntu), $ubuntu->base_image, 'the URL the distro recipe names, which base_image downloads' );
};

subtest 'image_for_distro: and the image of the release a domain names' => sub {
    my $ubuntu = Provisioner::Cookbook->load('ubuntu');
    is( fresh()->image_for_distro( $ubuntu, 'resolute' ), $ubuntu->base_image('resolute'), 'resolute, for a domain on resolute' );
};

# A preflight check asks each hypervisor for an image of each pair, so a domain
# that names a release has to be among them.
subtest 'leases are looked up by MAC, not by name' => sub {
    my $hv = fresh( uri => 'qemu+ssh://hv/system' );

    my @asked;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { FakeLeaseVMM->new( \@asked ) } );

    is( $hv->lease_ip( 'default', mac => '52:54:00:aa:bb:cc' ), '192.168.122.50',    'found' );
    is( $asked[0],                                              '52:54:00:aa:bb:cc', 'and dnsmasq was asked about that MAC, not sifted afterwards' );

    # The hostname match is still there, and is still a substring match: a guest
    # called vm.example.test matches a lease for sub.vm.example.test.
    is( $hv->lease_ip( 'default', hostname => 'vm.example.test' ), '192.168.122.50', 'hostname still works' );
    is( $hv->lease_ip( 'default', hostname => 'nothing.here' ),    undef,            'and misses when it should' );

    # What collect_artifacts and ask_guest reach a guest at: the lease of its
    # first interface, which answers whether or not its static address came up.
    my @macs;
    $mock->redefine( guest_mac => sub { my ( undef, $domain, $nic ) = @_; push @macs, "$domain/$nic"; return '52:54:00:aa:bb:cc' } );
    @asked = ();
    is( $hv->inspection_address('vm.example.test'), '192.168.122.50', 'a guest is inspected at its lease' );
    is_deeply( \@macs, ['vm.example.test/0'], 'the lease of its first interface' );
};

{

    package FakeLeaseVMM;

    sub new                              { my ( $class, $asked ) = @_; return bless { asked => $asked }, $class }
    sub get_network_by_name ( $self, $ ) { return FakeNet->new( $self->{asked} ) }
}

{

    package FakeNet;

    # What dnsmasq has on file, in the order it lists them, when a test says;
    # one lease otherwise.  The default is in the sub rather than on the
    # variable, because this block runs after the subtests above it do.
    our @LEASES;

    sub new { my ( $class, $asked ) = @_; return bless { asked => $asked }, $class }

    sub get_dhcp_leases {
        my ( $self, $mac ) = @_;
        push @{ $self->{asked} }, $mac;
        return @LEASES if @LEASES;
        return ( { ipaddr => '192.168.122.50', mac => '52:54:00:aa:bb:cc', hostname => 'vm.example.test' } );
    }
}

subtest 'a session reads disks only through the fixed appliance of libguestfs' => sub {
    my $fixed = 0;
    my $mock  = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( run_cmd     => sub ( $hv, @argv ) { return $argv[-1] eq 'virt-cat' ? 0 : 1 } );
    $mock->redefine( file_exists => sub ( $hv, $path ) { $fixed && $path eq "$Trog::HV::Libvirt::GUESTFS_APPLIANCE/README.fixed" } );

    my $note = fresh( uri => 'qemu+ssh://runner@hv/session' )->note_libguestfs;
    ok( !$note->{ok}, 'libguestfs without the appliance is not enough for a session' );
    like( $note->{what}, qr/No[ ]fixed[ ]appliance/, 'saying what is missing' );
    like( $note->{fix},  qr/bin\/runner_account/,    'and what builds it' );
    ok( fresh( uri => 'qemu+ssh://admin@hv/system' )->note_libguestfs->{ok}, 'root on the system URI reads the kernel itself, and needs none' );
    is_deeply( [ fresh( uri => 'qemu+ssh://admin@hv/system' )->guestfs_env ], [], 'so a tool there gets no LIBGUESTFS_PATH' );

    $fixed = 1;
    ok( fresh( uri => 'qemu+ssh://runner@hv/session' )->note_libguestfs->{ok}, 'with the appliance, the session passes' );
    is_deeply( [ fresh( uri => 'qemu+ssh://runner@hv/session' )->guestfs_env ], [ 'env', "LIBGUESTFS_PATH=$Trog::HV::Libvirt::GUESTFS_APPLIANCE" ], 'and a tool there boots that appliance' );
};

subtest 'a session reads its leases from the system daemon, and runs qemu-img as itself' => sub {
    ok( fresh( uri  => 'qemu+ssh://runner@hv/session' )->is_session, 'a session URI is a session' );
    ok( !fresh( uri => 'qemu+ssh://runner@hv/system' )->is_session,  'and the system URI is not' );
    ok( !fresh()->is_session, 'nor is the default' );

    # virsh runs on the hypervisor, where the host and the transport mean nothing.
    is( fresh( uri => 'qemu+ssh://runner@hv/session' )->local_uri,                       'qemu:///session', 'on the hypervisor, a session is the session of the login user' );
    is( fresh( uri => 'qemu+ssh://admin@hv:2222/system?keyfile=/bogus/key' )->local_uri, 'qemu:///system',  'and the system URI is the system daemon, with no port and no query' );
    is( fresh( uri => 'qemu:///session' )->local_uri,                                    'qemu:///session', 'and a local URI is itself' );
    is( fresh()->local_uri, q{}, 'and with no URI, it is empty, so that libvirt selects its default as vmm lets it' );

    is_deeply( [ fresh( uri => 'qemu+ssh://runner@hv/session' )->local_connect ],                   [qw{-c qemu:///session}], 'a tool on the hypervisor gets -c and the daemon of the URI' );
    is_deeply( [ fresh( uri => 'qemu+ssh://runner@hv/session' )->local_connect('qemu:///system') ], [qw{-c qemu:///system}],  'or the daemon that it is given' );
    is_deeply( [ fresh()->local_connect ], [], 'and with no URI, no -c at all' );

    my $hv   = fresh( uri => 'qemu+ssh://runner@hv/session' );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');

    # The session has no network of the system daemon to ask.
    my @asked;
    $mock->redefine( vmm         => sub { die "the session was asked for a lease\n" } );
    $mock->redefine( network_vmm => sub { FakeLeaseVMM->new( \@asked ) } );
    is( $hv->lease_ip( 'default', mac => '52:54:00:aa:bb:cc' ), '192.168.122.50', 'the lease comes from the connection that has the network' );

    my @ran;
    $mock->redefine( volume_path => sub { '/bogus/pool/vm.test.test-qcow2' } );
    $mock->redefine( run_cmd     => sub ( $, @argv ) { push @ran, "user: @argv";                  0 } );
    $mock->redefine( run_sudo    => sub ( $, @argv ) { push @ran, "root: @argv";                  0 } );
    $mock->redefine( capture_cmd => sub ( $, @argv ) { push @ran, 'says: ' . join( q{ }, @argv ); q{} } );
    $hv->snapshot_disk( 'vm.test.test-qcow2', 'trog-pristine' );
    $hv->revert_disk( 'vm.test.test-qcow2', 'trog-pristine' );
    $hv->disk_snapshot_names('vm.test.test-qcow2');
    is_deeply(
        \@ran,
        [ 'user: qemu-img snapshot -c trog-pristine /bogus/pool/vm.test.test-qcow2', 'user: qemu-img snapshot -a trog-pristine /bogus/pool/vm.test.test-qcow2', q{says: qemu-img snapshot -l -U /bogus/pool/vm.test.test-qcow2} ],
        'qemu-img runs as the account, which owns the disks of its session'
    );

    @ran = ();
    my $system = fresh( uri => 'qemu+ssh://runner@hv/system' );
    $system->snapshot_disk( 'vm.test.test-qcow2', 'trog-pristine' );
    $system->disk_snapshot_names('vm.test.test-qcow2');
    is_deeply(
        \@ran,
        [ 'root: qemu-img snapshot -c trog-pristine /bogus/pool/vm.test.test-qcow2', q{says: sudo -n qemu-img snapshot -l -U /bogus/pool/vm.test.test-qcow2} ],
        'and as root on the system URI, where libvirt gives each disk to libvirt-qemu'
    );
};

subtest 'network_vmm: the system daemon of the same host, read-only, for a session' => sub {
    my @opened;
    my $virt = Test::MockModule->new('Sys::Virt');
    $virt->redefine( new => sub ( $class, %args ) { push @opened, \%args; return bless {}, 'FakeVirtConnection' } );

    my $hv = fresh( uri => 'qemu+ssh://runner@hv/session' );
    $hv->network_vmm;
    $hv->network_vmm;
    is_deeply( \@opened, [ { uri => 'qemu+ssh://runner@hv/system', readonly => 1 } ], 'once, as the same user, with no write access' );

    @opened = ();
    $hv     = fresh( uri => 'qemu+ssh://runner@hv/system' );
    is( $hv->network_vmm, $hv->vmm, 'and on the system URI it is the connection itself' );
    is( scalar @opened,   1,        'which opens only one' );
};

subtest 'a rebuilt guest can hold two leases, and the newest is the address it has' => sub {
    my $hv = fresh( uri => 'qemu+ssh://hv/system' );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm => sub { FakeLeaseVMM->new( [] ) } );

    # Measured on a hypervisor: a guest rebuilt under the same name kept its
    # MAC, got 192.168.122.97, and dnsmasq kept its old 192.168.122.96 on file too --
    # which is what collect_artifacts and ask_guest then connected to, and hung
    # on, for as long as ssh would wait for an address nobody was at.
    my $mac   = '52:54:00:9c:8b:34';
    my @stale = ( { ipaddr => '192.168.122.96', mac => $mac, expirytime => 1_788_997_000 } );
    my @now   = ( { ipaddr => '192.168.122.97', mac => $mac, expirytime => 1_789_000_600 } );

    local @FakeNet::LEASES = ( @stale, @now );
    is( $hv->lease_ip( 'default', mac => $mac ), '192.168.122.97', 'the newer of the two' );

    local @FakeNet::LEASES = ( @now, @stale );
    is( $hv->lease_ip( 'default', mac => $mac ), '192.168.122.97', 'in whichever order dnsmasq lists them' );

    # All of them, for releasing what the guests before this one left behind.
    is_deeply( [ $hv->lease_ips( 'default', mac => $mac ) ], [qw{192.168.122.97 192.168.122.96}], 'and every one of them, newest first' );
};

subtest 'a command that names its own timeout is not called hung before it' => sub {

    # The hang guard of Trog::Machine exists to notice a command that should return promptly and does
    # not.  wait_for_makefile's is `sudo timeout 180m bash -c 'until atq is
    # empty ...'`, which is meant to block for as long as the guest takes to
    # build -- and the ten minute alarm killed it regardless, so every setup
    # timeout above ten minutes was decorative and a guest still compiling came
    # back as a failure.  Only the remote path reaches that guard, which is why
    # this never appeared against a local hypervisor.
    is(
        Trog::Machine::hang_limit('virsh list --all'), $Trog::Machine::HANG_TIMEOUT,
        'an ordinary command gets the default'
    );

    is(
        Trog::Machine::hang_limit("sudo timeout 180m bash -c 'until :; do :; done'"),
        10_860, 'one that says 180m gets 180m and a minute'
    );

    is(
        Trog::Machine::hang_limit('sudo timeout 90 something'), $Trog::Machine::HANG_TIMEOUT,
        'and one shorter than the default does not lower it'
    );

    is( Trog::Machine::hang_limit(undef), $Trog::Machine::HANG_TIMEOUT, 'undef is the default' );
};

# --- What libvirt refuses stops the run ---------------------------------------
subtest 'libvirt refusing to set up, start or remove something is an error' => sub {
    my %refuse;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm       => sub { FakeRefusingVMM->new( \%refuse ) } );
    $mock->redefine( pool_path => sub { '/bogus/pool' } );

    my $hv = fresh( uri => 'qemu+ssh://hv/system' );
    is( exception { $hv->define_domain('<domain/>') }, undef, 'nothing refused, nothing to say' );

    %refuse = ( set_autostart => 1 );
    like( exception { $hv->define_domain('<domain/>') }, qr/Could[ ]not[ ]set[ ]vm\.test[ ]to[ ]start[ ]with[ ]the[ ]host:[ ]set_autostart[ ]refused/, 'a domain that will not autostart' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)

    %refuse = ( create => 1 );
    like( exception { $hv->define_domain('<domain/>') }, qr/Could[ ]not[ ]start[ ]vm\.test:[ ]create[ ]refused/, 'a domain that will not start' );

    %refuse = ( build => 1 );
    like(
        exception {
            quietly( sub { fresh( uri => 'qemu+ssh://hv/system' )->pool } )
        },
        qr/Could[ ]not[ ]build[ ]the[ ]storage[ ]pool[ ]tf_disks[ ]at[ ]\/bogus\/pool:[ ]build[ ]refused/,    ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'a pool that will not build'
    );

    %refuse = ( create => 1 );
    like(
        exception {
            quietly( sub { fresh( uri => 'qemu+ssh://hv/system' )->pool } )
        },
        qr/Could[ ]not[ ]start[ ]the[ ]storage[ ]pool[ ]tf_disks:[ ]create[ ]refused/,                        ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'a pool that will not start'
    );

    %refuse = ( refresh => 1 );
    like(
        exception {
            quietly( sub { fresh( uri => 'qemu+ssh://hv/system' )->refresh_pool } )
        },
        qr/Could[ ]not[ ]refresh[ ]the[ ]storage[ ]pool[ ]tf_disks:[ ]refresh[ ]refused/,                     ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'a pool that will not refresh'
    );

    %refuse = ( undefine => 1 );
    like( exception { $hv->annihilate_domain('vm.test') }, qr/Could[ ]not[ ]undefine[ ]vm\.test:[ ]undefine[ ]refused/, 'a domain that will not go' );

    %refuse = ( destroy => 1 );
    is( $hv->annihilate_domain('vm.test'), 1, 'one that is already off is not stopped at all, so it still goes' );

    %refuse = ( destroy => 1, running => 1 );
    like( exception { $hv->annihilate_domain('vm.test') }, qr/Could[ ]not[ ]stop[ ]vm\.test:[ ]destroy[ ]refused/, 'but a running one that will not stop is an error' );
};

{

    package FakeRefusingVMM;

    sub new                      ( $class, $refuse ) { return bless { refuse => $refuse }, $class }
    sub get_storage_pool_by_name ( $, $ )            { die "no such pool\n" }
    sub define_storage_pool      ( $self, $ )        { return FakeRefusing->new( $self->{refuse} ) }
    sub define_domain            ( $self, $ )        { return FakeRefusing->new( $self->{refuse} ) }
    sub get_domain_by_name       ( $self, $ )        { return FakeRefusing->new( $self->{refuse} ) }
}

{

    package FakeRefusing;

    # A pool or a domain, refusing whatever the test has named, and running only
    # when it names that too.
    sub new ( $class, $refuse ) { return bless { refuse => $refuse }, $class }
    sub get_name ($)            { return 'vm.test' }
    sub is_active     ($self)      { return $self->{refuse}{running} ? 1 : 0 }
    sub set_autostart ( $self, $ ) { return $self->or_refuse('set_autostart') }
    sub create        ($self)      { return $self->or_refuse('create') }
    sub build         ( $self, $ ) { return $self->or_refuse('build') }
    sub refresh       ($self)      { return $self->or_refuse('refresh') }
    sub destroy       ($self)      { return $self->or_refuse('destroy') }
    sub undefine      ( $self, @ ) { return $self->or_refuse('undefine') }

    sub or_refuse ( $self, $what ) {
        die "$what refused\n" if $self->{refuse}{$what};
        return 1;
    }
}

# --- What bin/debug_boot asks a backend for ------------------------------------
{

    package FakeConsoleDomain;
    sub new                 ( $class, %what ) { return bless {%what}, $class }
    sub get_xml_description ( $self, @ )      { return $self->{xml} }
}

# The definition of a guest, near enough: the serial libvirt gives it, and a
# display.
sub console_xml {
    my (%opt) = @_;
    my $serial =
      $opt{file}
      ? "<serial type='file'>\n      <source path='$opt{file}'/>\n    </serial>"
      : "<serial type='pty'>\n      <target type='isa-serial' port='0'/>\n    </serial>";
    return "<domain type='kvm'><devices>\n    $serial\n  </devices></domain>";
}

subtest 'a backend says which debug_boot actions it can do' => sub {
    is_deeply( [ Trog::HV->debug_actions ], [], 'the base class none, so an unknown backend debugs nothing' );

    my @libvirt = Trog::HV::Libvirt->debug_actions;
    ok( ( grep { $_ eq 'single' } @libvirt ),  'libvirt names an action that needs its disk' );
    ok( ( grep { $_ eq 'console' } @libvirt ), 'and the console' );
};

subtest 'a console capture redirects the serial port and restarts the guest' => sub {
    my %seen = ( defined => undef, restarted => 0 );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( domain_definition => sub { $seen{defined} // console_xml() } );
    $mock->redefine( define_domain     => sub { $seen{defined} = $_[1]; 1 } );
    $mock->redefine( restart_domain    => sub { $seen{restarted}++;     1 } );

    my $hv = bless( {}, 'Trog::HV::Libvirt' );
    is( $hv->console_log_path('vm.test'), '/tmp/vm.test-console.log', 'one capture file per guest' );

    is( $hv->console_capture( 'vm.test', wait => 0 ), 1, 'it reports that it restarted the guest' );
    like( $seen{defined}, qr{<serial[ ]type='file'>},                        'the serial is a file now' );
    like( $seen{defined}, qr{<source[ ]path='/tmp/vm\.test-console\.log'/>}, 'named for the guest' );
    unlike( $seen{defined}, qr{<serial[ ]type='pty'>}, 'and is no longer a pty' );
    is( $seen{restarted}, 1, 'restarted, because the boot to read has not happened yet' );

    # Twice would mean two <serial> elements, which libvirt refuses.
    like( exception { $hv->console_capture( 'vm.test', wait => 0 ) }, qr/already[ ]logs[ ]its[ ]console/, 'a capture that is on is not started again' );

    # libvirt reformats what it is handed, so the file serial comes back with
    # its source on a line of its own.  Matching the one-liner is how the undo
    # silently did nothing.
    $seen{defined} = console_xml( file => '/tmp/vm.test-console.log' );
    $hv->console_capture_off('vm.test');
    like( $seen{defined}, qr{<serial[ ]type='pty'>}, 'and taking it off puts the pty back' );

    $mock->redefine( domain_definition => sub { '<domain type=\'kvm\'><devices></devices></domain>' } );
    like( exception { $hv->console_capture( 'no-serial.test', wait => 0 ) }, qr/no[ ]pty[ ]serial[ ]port/, 'a guest with no pty serial port is refused' );
};

subtest 'the console of a libvirt guest is read off the hypervisor as root' => sub {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    my $asked;
    $mock->redefine( capture_sudo => sub { my ( undef, @argv ) = @_; $asked = join( q{ }, qw{sudo -n}, @argv ); return "boot line\n" } );

    my $hv = bless( {}, 'Trog::HV::Libvirt' );
    is( $hv->console_output('vm.test'), "boot line\n", 'what the capture holds' );
    like( $asked, qr{\Asudo[ ]-n[ ]cat[ ]/tmp/vm[.]test-console[.]log\z}, 'read with sudo, because libvirt writes it as root' );

    $mock->redefine( capture_sudo => sub { q{} } );
    is( $hv->console_output('vm.test'), undef, 'and an empty capture is no console at all' );
};

subtest 'the vnc access of a libvirt guest is a port and the tunnel to it' => sub {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm        => sub { FakeDomainVMM->new( FakeConsoleDomain->new( xml => "<domain><devices><graphics type='vnc' port='5910' autoport='yes' listen='127.0.0.1'>\n</graphics></devices></domain>" ) ) } );
    $mock->redefine( ssh_target => sub { 'someadmin@hv.test' } );
    $mock->redefine( describe   => sub { 'hv.test' } );

    my ( $advice, $port ) = bless( {}, 'Trog::HV::Libvirt' )->vnc_access('vm.test');
    is( $port, 5910, 'the port libvirt allocated, as libvirt reports it' );
    ok( index( $advice, q{ssh -N -L 5910:127.0.0.1:5910 someadmin@hv.test} ) >= 0, 'and the tunnel to reach it, because the display is on loopback' ) or diag $advice;

    # Measured on libvirt 10.0.0: an autoport display reads port='-1' until the
    # domain runs.  That is the absence of a port, not port -1.
    $mock->redefine( vmm => sub { FakeDomainVMM->new( FakeConsoleDomain->new( xml => q{<graphics type='vnc' port='-1' autoport='yes'>} ) ) } );
    like( exception { bless( {}, 'Trog::HV::Libvirt' )->vnc_access('vm.test') }, qr/no[ ]display[ ]to[ ]connect[ ]to/, 'port -1 is no port' );

    $mock->redefine( vmm => sub { FakeDomainVMM->new( FakeConsoleDomain->new( xml => q{<graphics type='spice' port='5901'>} ) ) } );
    like( exception { bless( {}, 'Trog::HV::Libvirt' )->vnc_access('vm.test') }, qr/no[ ]display[ ]to[ ]connect[ ]to/, 'and a display that is not vnc is not this one' );

    $mock->redefine( vmm => sub { FakeDomainVMM->new(undef) } );
    like( exception { bless( {}, 'Trog::HV::Libvirt' )->vnc_access('gone.test') }, qr/No[ ]domain[ ]called[ ]gone[.]test/, 'a guest that is not there is named' );
};

subtest 'each backend names the client it talks through' => sub {
    my %client = (
        'Trog::HV::Libvirt'   => ['Sys::Virt'],
        'Trog::HV::OpenStack' => ['OpenStack::MetaAPI'],
        'Trog::HV::Linode'    => [ 'Linode::API',     '0.004' ],
        'Trog::HV::SolusVM'   => [ 'SolusVM::Client', '0.001' ],
    );

    foreach my $backend ( sort Trog::HV->backends ) {
        is_deeply( [ $backend->client_module ], $client{$backend}, "$backend says which module reaches its hypervisor" );
    }
};

subtest 'a backend loads where its client is not installed' => sub {

    # The whole point: an installation of libvirt machines runs every script
    # without any cloud's client, and a fleet of clouds without Sys::Virt.
    my $hide = <<'PERL';
unshift( @INC, sub { my ( undef, $file ) = @_; die "not installed here\n" if $file =~ m{\A(?:Sys/Virt|OpenStack/MetaAPI|Linode/API|SolusVM/Client)[.]pm\z}; return } );
require Trog::HV;
my @backends = Trog::HV->backends;
my @pulled = grep { $INC{$_} } qw{Sys/Virt.pm OpenStack/MetaAPI.pm Linode/API.pm SolusVM/Client.pm};
print scalar(@backends) . " backends, clients loaded: " . ( join( q{,}, @pulled ) || 'none' ) . "\n";
PERL

    IPC::Run3::run3( [ $^X, "-I$FindBin::Bin/../lib", '-e', $hide ], \undef, \my $out, \my $err );
    is( $?,   0,                                    'every backend compiles with every client hidden' ) or diag($err);
    is( $out, "4 backends, clients loaded: none\n", 'and loading them pulls in none of them' );
};

subtest 'a client that will not load says which, and how to install it' => sub {
    my $hv   = fresh( uri => 'qemu+ssh://root@hv.test/system' );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');

    # File::Which rather than Sys::Virt, because the client of a backend is
    # exactly the thing this machine is allowed not to have.
    $mock->redefine( client_module => sub { return 'File::Which' } );
    is( $hv->require_client,               'File::Which', 'a client that is there is loaded and named' );
    is( Trog::HV::Libvirt->require_client, 'File::Which', 'and a class answers it too, for a caller with no hypervisor built' );

    my $ok = $hv->check_client;
    is( $ok->{ok}, 1, 'the check passes' );
    like( $ok->{what}, qr/\AFile::Which[ ]\d/, 'saying the version it found' );

    $mock->redefine( client_module => sub { return 'Trog::No::Such::Client' } );
    my $err = exception { $hv->require_client };
    like( $err, qr/the[ ]hypervisor[ ]at[ ]qemu[+]ssh:.*[ ]talks[ ]to[ ]its[ ]hypervisor[ ]through[ ]Trog::No::Such::Client/, 'a missing one names the hypervisor and the module' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)
    like( $err, qr/cpanm[ ]Trog::No::Such::Client\n\z/,                                                                       'and ends with the command that installs it' );
    unlike( $err, qr/[@]INC[ ]entries[ ]checked/, 'without the list of every directory perl looked in' );

    $mock->redefine( client_module => sub { return '../Evil' } );
    like( exception { $hv->require_client }, qr/will[ ]not[ ]load/, 'a name that is not a module name is refused before it is turned into a path' );

    $mock->redefine( client_module => sub { return 'Trog::No::Such::Client' } );
    my $bad = $hv->check_client;
    is( $bad->{ok}, 0, 'and the check fails' );
    like( $bad->{what}, qr/Trog::No::Such::Client[ ]will[ ]not[ ]load/, 'naming the module' );
    like( $bad->{fix},  qr/cpanm[ ]Trog::No::Such::Client/,             'with the fix to print' );

    # A client too old is as unusable as one that is absent, and says so
    # differently: 0.003 of Linode::API is what the Linode backend needs.
    $mock->redefine( client_module => sub { return ( 'File::Which', '999.0' ) } );
    like( exception { $hv->require_client }, qr/cpanm[ ]File::Which~999[.]0/, 'a version too old asks for the version that is wanted' );
};

subtest 'what a block is asked is a subset of what a hypervisor is asked' => sub {
    foreach my $backend ( sort Trog::HV->backends ) {
        my %full  = map { $_ => 1 } $backend->preflight_checks;
        my @block = $backend->preflight_block_checks;

        is_deeply( [ grep { !$full{$_} } @block ], [], "$backend asks nothing of a block that it does not ask of a hypervisor" );

        # The two that need this machine and the block, and nothing else.
        ok( ( grep { $_ eq 'check_client' } @block ),         "$backend says whether its client is here" );
        ok( ( grep { $_ eq 'check_transfer_route' } @block ), "$backend says where the guests of a block fetch from" );
    }
};

subtest 'runner_sudoers grants the lease release, with its arguments pinned' => sub {
    my %args  = ( user => 'runner', lease_helper => '/usr/lib/libvirt/libvirt_leaseshelper' );
    my $grant = Trog::HV::Libvirt->runner_sudoers(%args);

  SKIP: {
        my $visudo = File::Which::which('visudo') // ( -x '/usr/sbin/visudo' ? '/usr/sbin/visudo' : undef );
        skip 'no visudo here to read the grant', 1 unless $visudo;
        my $file = tempdir( CLEANUP => 1 ) . '/90-trog-runner-runner';
        File::Slurper::Temp::write_text( $file, $grant );
        IPC::Run3::run3( [ $visudo, '-c', '-f', $file ], \undef, \my $out, \my $err );
        is( $? >> 8, 0, 'visudo takes the grant, which bin/runner_account also asks before it installs one' ) or diag $out, $err;
    }

    # How sudo matches the command, here in perl.  The pattern is a POSIX
    # extended expression, which perl reads the same way for this one, once
    # (?^:) turns off the /x of this file: a space in it is a space.
    my @patterns = map { qr/(?^:$_)/ } $grant =~ m/[ ](\^.+?\$)[,\n]/g;
    is( scalar @patterns, 1, 'one command, with its arguments pinned' );
    my sub allowed ($argv) {
        return any { $argv =~ $_ } @patterns;
    }

    ok( allowed('del ip 192.0.2.7'),      'the lease release of release_dhcp_lease' );
    ok( !allowed('del ip 192.0.2.7; id'), 'not a lease release with more after it' );
    ok( !allowed('add ip 192.0.2.7'),     'and not another verb of the helper' );
    unlike( $grant, qr/qemu-img/, 'and no qemu-img, which the account of a session runs as itself' );

    like( exception { Trog::HV::Libvirt->runner_sudoers( %args, lease_helper => '/bogus/lease,helper' ) }, qr/sudoers[ ]file[ ]can[ ]hold/, 'a path that sudoers reads as syntax' );
    like( exception { Trog::HV::Libvirt->runner_sudoers( %args, user         => 'ALL' ) },                 qr/sudoers[ ]file[ ]can[ ]hold/, 'and a user that is a keyword' );
};

subtest 'nic_gateway and nic_pool: the network of a static adapter' => sub {
    my $hv   = sub { my (%block) = @_; return Trog::HV->new( Trog::HV->options_from_block( { libvirt_uri => 'qemu:///system', static_nics => 'br0', %block } ) ) };
    my %pool = ( ip_pool_br0 => '192.0.2.0/26' );

    is( $hv->( %pool, gateway_br0 => '192.0.2.1' )->nic_gateway('br0'),       '192.0.2.1', 'the gateway that the block names for the bridge' );
    is( Trog::HV->new( libvirt_uri => 'qemu:///system' )->nic_gateway('br0'), undef,       'and none when it names none' );
    like( exception { $hv->( %pool, gateway_br0 => 'gw.test.test' ) }, qr/'gw[.]test[.]test',[ ]which[ ]is[ ]not[ ]an[ ]IPv4[ ]address/, 'a name in place of an address is refused' );
    like( exception { $hv->( %pool, gateway_br0 => '192.0.2.0/24' ) }, qr/not[ ]an[ ]IPv4[ ]address/,                                    'and so is a network' );

    my %gw = ( gateway_br0 => '192.0.2.1', prefix_br0 => 24 );
    is_deeply( $hv->( %gw, ip_pool_br0 => '192.0.2.0/26, 192.0.2.128/27', ip_addresses_br0 => '192.0.2.200 192.0.2.201' )->nic_pool('br0'), { cidr => [qw{192.0.2.0/26 192.0.2.128/27}], addresses => [qw{192.0.2.200 192.0.2.201}] }, 'the pool of the bridge, each key a list, whether commas or spaces separate it' );
    is_deeply( $hv->( %gw, ip_pool_br0 => [qw{192.0.2.0/26 192.0.2.128/27}] )->nic_pool('br0'), { cidr => [qw{192.0.2.0/26 192.0.2.128/27}] }, 'from the list that Config::Simple makes of one, without a key the block does not name' );
};

subtest 'a tool is looked for on the hypervisor with the shell, and its name is an argument and not part of the script' => sub {
    my $hv = fresh( uri => 'qemu+ssh://root@hv/system' );
    my @asked;
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( run_cmd => sub ( $, @argv ) { push @asked, [@argv]; return $argv[-1] eq 'genisoimage' ? 0 : 1 } );

    is( $hv->iso_maker, 'genisoimage', 'the first one that is there' );
    is_deeply(
        \@asked,
        [ map { [ qw{sh -c}, 'command -v "$1" >/dev/null 2>&1', 'sh', $_ ] } qw{xorriso genisoimage} ],
        'each asked of sh -c as $1, so that nothing in a name can be read as shell syntax'
    );
};

{

    package FakeNodeDevice;

    sub new                 ( $class, $xml ) { return bless { xml => $xml }, $class }
    sub get_xml_description ($self)          { return $self->{xml} }

    package FakeNodeVMM;

    sub new ( $class, %xml ) { return bless {%xml}, $class }

    sub get_node_device_by_name ( $self, $name ) {
        return FakeNodeDevice->new( $self->{$name} // die "Node device not found\n" );
    }
}

subtest 'a node device that is not PCI is no PCI device' => sub {
    my $hv   = fresh( uri => 'qemu+ssh://root@hv/system' );
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine(
        vmm => sub {
            FakeNodeVMM->new(
                pci_0000_01_00_0 => '<device><name>pci_0000_01_00_0</name><capability type="pci"><class>0x030000</class><iommuGroup number="11"><address domain="0x0000" bus="0x01" slot="0x00" function="0x0"/></iommuGroup></capability></device>',
                pci_0000_02_00_0 => '<device><name>pci_0000_02_00_0</name><capability type="usb_device"><bus>1</bus></capability></device>',
            );
        }
    );

    is_deeply( $hv->pci_device('0000:01:00.0'), { class => 0x0300, iommu_group => 11, group => ['0000:01:00.0'] }, 'a PCI device gives its class and its group' );
    is( $hv->pci_device('0000:02:00.0'), undef, 'and a node device with no pci capability gives undef, and does not die' );
    is( $hv->pci_device('0000:03:00.0'), undef, 'as does an address with no node device' );
};

done_testing;

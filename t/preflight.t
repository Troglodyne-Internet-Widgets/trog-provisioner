#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/preflight.t - bin/preflight: what it checks, and what it tells you to do about it

=cut

use Test::More;
use Capture::Tiny    qw{capture_stdout};
use Test::MockModule qw{strict};
use Test::Fatal      qw{exception};
use File::Temp       qw{tempdir};
use List::Util();
use Time::HiRes();
use File::Slurper();
use File::Slurper::Temp();
use FindBin;
use FindBin::libs;
use Provisioner::Cookbook();

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

use Trog::HV();

# Loaded so Test::MockModule has a package to attach to: Trog::HV requires its
# backend lazily, and it is named only as a string below.
use Trog::HV::Libvirt();
use Trog::HV::OpenStack();
use Trog::HV::Linode();

# These patterns quotemeta a literal on purpose: a fixture string this test
# wrote itself, full of dots and slashes that would otherwise need escaping one
# at a time.  The policy is about production code, where a \Q...\E round
# anything but an interpolated value is usually an accident.
## no critic (RegularExpressions::PreventUselessMetacharacterEscapes)

my $script = "$FindBin::Bin/../bin/preflight";
require_ok($script) or BAIL_OUT("$script does not load; the install is incomplete");

# Captured at the file descriptor, which is what Capture::Tiny does, rather than
# by localising the glob.  Some checks run a command, and IPC::Run3 saves and
# restores the real STDOUT around one -- an in-memory handle in its place is not
# something it can hand back, and everything printed after the first such check
# goes missing rather than failing.
# Answers capture_quiet of the hypervisor.  The library has no sub of its own by
# that name, it takes Trog::Machine's, so a strict mock can define it, and
# after that it can only redefine it.
sub mock_quiet ( $mock, $code ) {
    my $how = defined &Trog::HV::Libvirt::capture_quiet ? 'redefine' : 'define';
    return $mock->$how( capture_quiet => $code );
}

sub quietly {
    my ($code) = @_;

    my ( $said, @result ) = capture_stdout { $code->() };
    return wantarray ? ( $result[0], $said ) : $result[0];
}

# Stands in for the api a cloud hypervisor talks through.
{

    package Test::PreflightCloud;

    sub new { my ( $c, %a ) = @_; return bless {%a}, $c }
    sub auth     ($self) { return $self }
    sub services ($self) { return @{ $self->{services} } }

    sub look_by_id_or_name {
        my ( $self, $kind, $name ) = @_;
        die "Cannot find '$kind' for id/name '$name'\n" unless List::Util::any { $_ eq $name } @{ $self->{$kind} // [] };
        return { name => $name };
    }

    # Glance filters on the os_ properties that image_for_distro asks by.
    sub list_images {
        my ( $self, %query ) = @_;
        return grep {
            my $image = $_;
            List::Util::all { ( $image->{$_} // q{} ) eq $query{$_} } keys %query
        } @{ $self->{images} // [] };
    }
}

sub cloud_hv {
    my (%opts) = @_;

    my $api = Test::PreflightCloud->new(
        services => [qw{compute image network volumev3}],
        flavors  => ['m1.medium'],
        networks => ['internal'],
        images   => [ { id => 'img-noble', os_distro => 'ubuntu', os_version => '24.04', status => 'active' } ],
        %{ $opts{api} // {} },
    );

    Trog::HV->forget();
    my $hv = Trog::HV->new( cloud => 'testcloud', network => 'internal', %{ $opts{hv} // {} } );

    my $mock = Test::MockModule->new('Trog::HV::OpenStack');
    $mock->redefine( api => sub { $api } );

    return ( $hv, $mock );
}

subtest 'a cloud is checked for what a cloud can be wrong about' => sub {
    my ( $hv, $mock ) = cloud_hv();

    my ($ok) = quietly( sub { $hv->check_reachable } );
    ok $ok->{ok}, 'a credential that authenticates and a catalog with the three services';

    ($ok) = quietly( sub { $hv->check_cloud_resources } );
    ok $ok->{ok}, 'a network the cloud has, the flavors the guests name, and an image for the distro in use';
    like $ok->{what}, qr/from[ ]img-noble/, 'naming the image the distro recipe gets';

    # Getting one of these wrong otherwise fails a provision minutes in, with an
    # error from the API rather than from us.
    my $in_config = Test::MockModule->new('Provisioner::Cookbook');
    $in_config->redefine( globals_in_use => sub { return ('m1.nope') } );
    my ($failed) = quietly( sub { $hv->check_cloud_resources } );
    ok !$failed->{ok}, 'and it notices a flavor a guest names that the cloud has not got';
    like $failed->{what}, qr/flavor[ ]'m1\.nope'/, 'naming the flavor';
    $in_config->unmock('globals_in_use');

    my ( $bare, $bare_mock ) = cloud_hv( api => { images => [] } );
    ($failed) = quietly( sub { $bare->check_cloud_resources } );
    ok !$failed->{ok}, 'and a cloud with no image for the distro';
    like $failed->{fix}, qr/os_distro=ubuntu[ ]and[ ]os_version=24[.]04/, 'saying which properties an image needs';

    my ( $thin, $thin_mock ) = cloud_hv( api => { services => [qw{compute volumev3}] } );
    ($failed) = quietly( sub { $thin->check_reachable } );
    ok !$failed->{ok}, 'a catalog without Glance or Neutron cannot build a guest';
    like $failed->{what}, qr/image,[ ]network/, 'and it says which are missing';
};

subtest 'a cloud runs out of quota, not of hardware' => sub {
    my ( $hv, $mock ) = cloud_hv();

    my $capacity = { guests => 4, memory_free => 8192, memory_mb => 51200, memory_committed => 32768, cpus => 40, cpus_committed => 20, cpus_free => 19, disk_free => 1024 };
    $mock->redefine( capacity   => sub { return $capacity } );
    $mock->redefine( max_guests => sub { 10 } );

    my ($ok) = quietly( sub { $hv->check_cloud_quota } );
    ok $ok->{ok}, 'room for one more';
    like $ok->{what}, qr{4/10[ ]instances}, 'and it says how much room';

    $mock->redefine( capacity => sub { return { %$capacity, memory_free => 0, cpus_free => 0 } } );
    my ($failed) = quietly( sub { $hv->check_cloud_quota } );
    ok !$failed->{ok}, 'and none is a failure';
    like $failed->{what}, qr/memory/, 'naming what ran out';

    $mock->redefine( capacity => sub { return { %$capacity, guests => 10 } } );
    ($failed) = quietly( sub { $hv->check_cloud_quota } );
    ok !$failed->{ok}, 'so is being at the instance cap';
    like $failed->{what}, qr/instances/, 'which is said as such';

    Trog::HV->forget();
};

subtest 'libvirt packs its version into one integer, and the check says it dotted' => sub {
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    my $sv = Test::MockModule->new('Sys::Virt');
    $hv->redefine( vmm => sub { bless {}, 'Sys::Virt' } );

    foreach my $case ( [ 10000000, '10.0.0', 'major only' ], [ 9004000, '9.4.0', 'and minor' ], [ 8000012, '8.0.12', 'and release' ] ) {
        my ( $packed, $dotted, $why ) = @$case;
        $sv->redefine( get_library_version => sub { $packed } );

        my ($result) = quietly( sub { Trog::HV->new()->check_libvirt } );
        is( $result->{what}, "libvirt answers, running $dotted", $why );
    }
};

subtest 'Sys::Virt has to be in step with the hypervisor' => sub {

    # Sys::Virt binds the API of the libvirt release it was built against, so a
    # mismatch shows up as a missing constant rather than as a version error.
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    my $sv = Test::MockModule->new('Sys::Virt');

    $hv->redefine( vmm                 => sub { bless {}, 'Sys::Virt' } );
    $sv->redefine( get_library_version => sub { 10000000 } );

    $sv->redefine( VERSION => sub { '10.0.0' } );
    my ($result) = quietly( sub { Trog::HV->new()->check_sys_virt_in_step } );
    ok( $result->{ok}, 'the same release passes' );
    like( $result->{what}, qr/Sys::Virt[ ]10\.0\.0[ ]matches[ ]libvirt[ ]10\.0\.0/, 'saying both versions' );

    # A release apart in either direction is out of step.
    foreach my $version (qw{9.4.0 11.0.0}) {
        $sv->redefine( VERSION => sub { $version } );
        ($result) = quietly( sub { Trog::HV->new()->check_sys_virt_in_step } );
        ok( !$result->{ok}, "$version against 10.0.0 fails" );
        like( $result->{fix}, qr/bring[ ]this[ ]machine[ ]to[ ]10\.0\.0/, 'and says which way to move' );
    }

    # A patch release apart is not: lockstep is on major.minor.
    $sv->redefine( get_library_version => sub { 10000004 } );
    $sv->redefine( VERSION             => sub { '10.0.0' } );
    ($result) = quietly( sub { Trog::HV->new()->check_sys_virt_in_step } );
    ok( $result->{ok}, '10.0.0 against 10.0.4 is in step' );
};

subtest 'a hypervisor that will not answer is reported, not thrown' => sub {
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( vmm => sub { die "no route to host\n" } );

    my ($result) = quietly( sub { Trog::HV->new()->check_libvirt } );
    ok( !$result->{ok}, 'libvirt check fails' );

    ($result) = quietly( sub { Trog::HV->new()->check_sys_virt_in_step } );
    ok( !$result->{ok}, 'and so does the version check, rather than dying on the way' );
    like( $result->{fix}, qr/Fix[ ]that[ ]first/, 'pointing at the one above it' );
};

subtest 'passwordless sudo is the one that would hang the run' => sub {
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');

    $hv->redefine( run_cmd => sub { 0 } );
    my ($result) = quietly( sub { Trog::HV->new()->check_passwordless_sudo } );
    ok( $result->{ok}, 'sudo -n succeeding passes' );

    $hv->redefine( run_cmd => sub { 1 } );
    ($result) = quietly( sub { Trog::HV->new()->check_passwordless_sudo } );
    ok( !$result->{ok}, 'and failing does not' );
    like( $result->{fix}, qr/NOPASSWD/,                        'the guidance is the sudoers line' );
    like( $result->{fix}, qr/hangs[ ]rather[ ]than[ ]failing/, 'and says why it matters more than it looks' );
    like( $result->{fix}, qr/take[ ]it[ ]away[ ]again/,        'and that it is a real grant of root' );

    # The narrow grant of bin/runner_account pins the arguments of the lease
    # helper, so it is asked about with the arguments that a release passes.
    my @asked;
    $hv->redefine( file_exists => sub { return $_[1] eq '/usr/libexec/libvirt_leaseshelper' ? 1 : 0 } );
    $hv->redefine(
        run_cmd => sub {
            my ( undef, @argv ) = @_;
            push @asked, "@argv";
            return "@argv" eq 'sudo -n -l /usr/libexec/libvirt_leaseshelper del ip 192.0.2.1' ? 0 : 1;
        }
    );
    ($result) = quietly( sub { Trog::HV->new()->check_passwordless_sudo } );
    ok( $result->{ok}, 'a grant that pins the arguments of the lease helper passes' ) or diag explain \@asked;
    like( $result->{what}, qr{/usr/libexec/libvirt_leaseshelper}, 'naming the helper where this hypervisor has it' );
};

subtest 'rsync is the one thing both ends have to have' => sub {
    my $hv    = Test::MockModule->new('Trog::HV::Libvirt');
    my $which = Test::MockModule->new('File::Which');

    $hv->redefine( is_local => sub { 0 } );
    $hv->redefine( describe => sub { 'someadmin@hv.test' } );

    # Both there.
    $hv->redefine( run_cmd => sub { 0 } );
    $which->redefine( which => sub { '/usr/bin/rsync' } );
    my ($result) = quietly( sub { Trog::HV->new()->check_rsync } );
    ok( $result->{ok}, 'rsync at both ends passes' );

    # Missing on the hypervisor.
    $hv->redefine( run_cmd => sub { 1 } );
    ($result) = quietly( sub { Trog::HV->new()->check_rsync } );
    ok( !$result->{ok}, 'missing on the hypervisor fails' );
    like( $result->{what}, qr/someadmin\@hv[.]test/,  'naming the end that has not got it' );
    like( $result->{fix},  qr/apt[ ]install[ ]rsync/, 'and how to fix it' );

    # Missing here, which is just as fatal and much easier to overlook: this is
    # the machine that runs the rsync, not the one it talks to.
    $hv->redefine( run_cmd => sub { 0 } );
    $which->redefine( which => sub { undef } );
    ($result) = quietly( sub { Trog::HV->new()->check_rsync } );
    ok( !$result->{ok}, 'missing here fails too' );
    like( $result->{what}, qr/this[ ]machine/, 'naming this end' );

    # A local hypervisor is one machine, and is not asked twice about it.
    $hv->redefine( is_local => sub { 1 } );
    $hv->redefine( run_cmd  => sub { die 'a local hypervisor should not be asked over ssh' } );
    $which->redefine( which => sub { '/usr/bin/rsync' } );
    ($result) = quietly( sub { Trog::HV->new()->check_rsync } );
    ok( $result->{ok}, 'and a local hypervisor is answered for by this machine' );
};

subtest 'a machine where bubblewrap cannot make a sandbox is one that no guest can fetch from' => sub {
    my $local = Test::MockModule->new('Trog::Local');

    for my $item (qw{sandbox_error sandbox_program_error guest_keys_error}) {
        $local->redefine( $item => sub { undef } );
    }
    my $keys = $Trog::Utils::GUEST_KEYS;
    $local->redefine( guest_keys => sub { return $keys } );
    my ($result) = quietly( sub { Trog::HV->new()->check_sandbox } );
    ok( $result->{ok}, 'a sandbox that bwrap makes passes' );

    foreach my $check (qw{sandbox_program_error guest_keys_error}) {
        $local->redefine( $check => sub { "the reason of $check" } );
        ($result) = quietly( sub { Trog::HV->new()->check_sandbox } );
        ok( !$result->{ok}, "a machine that fails $check fails" );
        like( $result->{what}, qr/the[ ]reason[ ]of[ ]\Q$check\E/,      'with the reason' );
        like( $result->{fix},  qr/sudo[ ]scripts\/setup_transfer_user/, 'and what sets it up' );
        $local->redefine( $check => sub { undef } );
    }

    $keys = '/bogus/shared/guest-keys';
    $local->redefine( guest_keys_error => sub { "$keys is not there" } );
    ($result) = quietly( sub { Trog::HV->new()->check_sandbox } );
    my $env = qr{sudo[ ]env[ ]TROG_GUEST_KEYS=/bogus/shared/guest-keys};
    like( $result->{fix}, qr{$env[ ]scripts/setup_transfer_user}, 'an installation that names its own directory of guest keys is told to set up that one' );
    $local->redefine( guest_keys_error => sub { undef } );

    $local->redefine( sandbox_error => sub { 'bwrap could not make a sandbox: setting up uid map: Permission denied' } );
    ($result) = quietly( sub { Trog::HV->new()->check_sandbox } );
    ok( !$result->{ok}, 'one that it cannot fails' );
    like( $result->{what}, qr/uid[ ]map:[ ]Permission[ ]denied/, 'with what bwrap said' );
    like( $result->{fix},  qr/apt[ ]install[ ]bubblewrap/,       'and how to install it' );
    like( $result->{fix},  qr/AppArmor/,                         'and what refuses it when it is installed' );
};

subtest 'a guest whose fetch account cannot enter the payload gets no makefile' => sub {
    my $local    = Test::MockModule->new('Trog::Local');
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    my @asked;
    my $why;
    $local->redefine( transfer_reach_error => sub ( $self, @args ) { @asked = @args; return $why } );
    my $me = getpwuid $<;
    $local->redefine( transfer_user => sub { $me } );
    $cookbook->redefine( base_globals     => sub { return { transfer_user => 'nobody' } } );
    $cookbook->redefine( base_data_source => sub { '/bogus/data' } );

    my $hv = Trog::HV->new();
    my ($result) = quietly( sub { $hv->check_transfer_reach } );
    ok( $result->{ok}, 'an account that can enter them passes' );
    is_deeply( \@asked, [ 'nobody', $hv->domain_dir, '/bogus/data' ], 'asked of the account that the installation names, for the directory of domains and the data source' );

    $why = 'nobody cannot enter /bogus/scratch, because its group has no search permission there (mode 0700)';
    ($result) = quietly( sub { $hv->check_transfer_reach } );
    ok( !$result->{ok}, 'one that cannot fails' );
    is( $result->{what}, "A guest cannot fetch its payload: $why", 'with the directory and why' );
    like( $result->{fix}, qr{chmod[ ]g\+x}, 'and how to open it' );

    $cookbook->redefine( base_globals     => sub { return {} } );
    $cookbook->redefine( base_data_source => sub { die "no recipes.yaml\n" } );
    $why = undef;
    quietly( sub { $hv->check_transfer_reach } );
    is_deeply( \@asked, [ $me, $hv->domain_dir ], 'and with no account named, this one, and no data source when the settings name none' );

    $cookbook->redefine( base_globals => sub { return { transfer_user => 'bogus-no-such-account' } } );
    $why   = 'never asked';
    @asked = ();
    ($result) = quietly( sub { $hv->check_transfer_reach } );
    ok( $result->{ok}, 'an account that is not on this machine passes, because the machine that guests fetch from is another one' );
    like( $result->{what}, qr{\Abogus-no-such-account[ ]is[ ]no[ ]account}, 'and says so' );
    is_deeply( \@asked, [], 'without judging the directories here' );
};

subtest 'a machine without a gpg that reads keys cannot trust an archive' => sub {
    my $deb = Test::MockModule->new('Provisioner::Packager::Deb');

    $deb->redefine( gpg_error => sub { undef } );
    my ($result) = quietly( sub { Trog::HV->new()->check_gpg } );
    ok( $result->{ok}, 'a gpg that reads keys passes' );

    $deb->redefine( gpg_error => sub { 'gpg is GnuPG 2.2.4, and --show-keys needs 2.2.8 or later' } );
    ($result) = quietly( sub { Trog::HV->new()->check_gpg } );
    ok( !$result->{ok}, 'one that does not fails' );
    like( $result->{what}, qr/GnuPG[ ]2[.]2[.]4/,     'with what is wrong' );
    like( $result->{fix},  qr/apt[ ]install[ ]gpg$/m, 'and how to install it' );
};

# Every other check can pass while this one cannot, and then the run dies
# minutes in on a curl, naming the image URL rather than the permissions that
# refused it.  That is how a hypervisor whose pool had just been moved onto a
# fresh dataset reported itself ready and then could not build anything.
subtest 'a storage pool nothing can write to is a hypervisor nothing can be built on' => sub {
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');

    $hv->redefine( pool_path => sub { '/bogus/pool' } );
    $hv->redefine( describe  => sub { 'someadmin@hv.test' } );

    $hv->redefine( run_cmd => sub { 0 } );
    my ($result) = quietly( sub { Trog::HV->new()->check_pool_writable } );
    ok( $result->{ok}, 'a pool that takes a write passes' );
    like( $result->{what}, qr{/bogus/pool}, 'naming the pool it wrote into' );

    $hv->redefine( run_cmd => sub { 1 } );
    ($result) = quietly( sub { Trog::HV->new()->check_pool_writable } );
    ok( !$result->{ok}, 'and one that refuses the write does not' );
    like( $result->{what}, qr/someadmin\@hv[.]test/, 'naming the hypervisor it asked' );
    like( $result->{fix},  qr/chown/,                'the guidance is the ownership' );

    # Both halves of the fix, because the filesystem one alone does not survive:
    # libvirt takes a built pool's ownership from the pool definition.
    like( $result->{fix}, qr/pool-dumpxml/, 'and says the pool definition has to agree' );

    # And why it is not simply sudo'd, which is the obvious wrong fix: base_image
    # deliberately does not either.
    like( $result->{fix}, qr/sudo[ ]here[ ]would/, 'and why sudo is not the answer' );

    # Not being able to find the pool at all is a different answer to not being
    # able to write to it, and wants different guidance.
    $hv->redefine( pool_path => sub { undef } );
    ($result) = quietly( sub { Trog::HV->new()->check_pool_writable } );
    ok( !$result->{ok}, 'a pool that cannot be located fails too' );
    like( $result->{fix}, qr/pool-list/, 'and says how to find what pools there are' );
};

# The package of virtiofsd once went missing from a hypervisor while
# virtiofs-better stayed, and each guest with a share was defined and then did
# not start.  A test that the shim is there passed all along.
subtest 'virtiofs-better has to run a virtiofsd' => sub {
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( describe    => sub { 'someadmin@hv.test' } );
    $hv->redefine( file_exists => sub { $_[1] eq '/usr/libexec/virtiofs-better' ? 1 : 0 } );

    # The shim answers --version, and libvirtd runs under apparmor or not.  A
    # grep of /etc/apparmor.d finds the shim named in a profile or not.
    my ( @asked, $confinement, $named );
    my $ask = sub ( $, @argv ) {
        my $cmd = join q{ }, @argv;
        push @asked, $cmd;
        return index( $cmd, q{attr/current} ) >= 0 ? $confinement : "virtiofsd 1.10.0\n";
    };
    $hv->redefine( capture_cmd => $ask );
    mock_quiet( $hv, $ask );
    $hv->redefine( run_cmd => sub ( $, @argv ) { return $argv[0] eq 'grep' && $named ? 0 : 1 } );

    ( $confinement, $named ) = ( "libvirtd (enforce)\n", 1 );
    my ($result) = quietly( sub { Trog::HV->candidate()->check_virtiofs } );
    ok( $result->{ok}, 'a shim that runs a virtiofsd, and that a profile allows, passes' );
    like( $result->{what}, qr/virtiofsd[ ]1[.]10[.]0/,                     'and says which one' );
    like( $asked[0],       qr{\A/usr/libexec/virtiofs-better[ ]--version}, 'which the shim itself was asked, so the virtiofsd it runs answers' );

    ( $confinement, $named ) = ( "libvirtd (enforce)\n", 0 );
    ($result) = quietly( sub { Trog::HV->candidate()->check_virtiofs } );
    ok( !$result->{ok}, 'a libvirtd that apparmor confines, with no rule for the shim, fails' );
    like( $result->{what}, qr/apparmor/,                                          'saying that apparmor is why' );
    like( $result->{fix},  qr{local/usr[.]sbin[.]libvirtd.*apparmor_parser[ ]-r}, 'and the rule to add, and how to load it' );

    ( $confinement, $named ) = ( "unconfined\n", 0 );
    ($result) = quietly( sub { Trog::HV->candidate()->check_virtiofs } );
    ok( $result->{ok}, 'while a libvirtd that apparmor does not confine needs no rule' );

    $hv->redefine( capture_cmd => sub { q{} }, capture_quiet => sub { q{} } );
    ($result) = quietly( sub { Trog::HV->candidate()->check_virtiofs } );
    ok( !$result->{ok}, 'a shim whose virtiofsd says nothing fails' );
    like( $result->{what}, qr/someadmin\@hv[.]test/,      'naming the hypervisor it asked' );
    like( $result->{fix},  qr/apt[ ]install[ ]virtiofsd/, 'and the package to install' );

    $hv->redefine( capture_cmd => sub { die "Gave up on it\n" }, capture_quiet => sub { die "Gave up on it\n" } );
    ($result) = quietly( sub { Trog::HV->candidate()->check_virtiofs } );
    ok( !$result->{ok}, 'and so does one that hangs' );

    $hv->redefine( file_exists => sub { 0 } );
    ($result) = quietly( sub { Trog::HV->candidate()->check_virtiofs } );
    ok( $result->{ok}, 'a hypervisor with no shim yet passes, because it has built no guest to share into' );
    like( $result->{what}, qr/No[ ]\/usr\/libexec\/virtiofs-better/, 'and says so' );

    $hv->redefine( file_exists => sub { 1 } );
    $hv->redefine( is_session  => sub { 1 } );
    ($result) = quietly( sub { Trog::HV->candidate()->check_virtiofs } );
    ok( $result->{ok}, 'and so does a session, which has no virtiofs share' );
};

subtest 'a guest has to have an address of ours to fetch from' => sub {
    my $hv    = Test::MockModule->new('Trog::HV::Libvirt');
    my $local = Test::MockModule->new('Trog::Local');

    $hv->redefine( virbr_ip => sub { '192.168.122.1' } );

    $local->redefine( transfer_ip => sub { '192.168.122.251' } );
    my ($result) = quietly( sub { Trog::HV->new()->check_transfer_ip } );
    ok( $result->{ok}, 'an address a guest can route to passes' );
    like( $result->{what}, qr/192[.]168[.]122[.]251/, 'and says which one, since nothing else names it' );

    # A workstation on none of the hypervisor's networks. The guest's very first
    # target fetches from here, so this is the whole run failing later.
    $local->redefine( transfer_ip => sub { undef } );
    ($result) = quietly( sub { Trog::HV->new()->check_transfer_ip } );
    ok( !$result->{ok}, 'no route to the guest network fails' );
    like( $result->{fix}, qr/transfer_ip/, 'and points at the setting that overrides it' );
    like( $result->{fix}, qr/_global/,     'in the block it goes in' );

    # Reported, not thrown: a hypervisor that will not answer about its bridge
    # is one more line in the list rather than the end of the run.
    $hv->redefine( virbr_ip => sub { die "no brctl\n" } );
    ($result) = quietly( sub { Trog::HV->new()->check_transfer_ip } );
    ok( !$result->{ok}, 'a hypervisor that cannot say where its guests live fails' );
};

# A directory the operator owns and this tool only reads.  It is fetched off
# this machine during the build, so an absent one fails a recipe's target part
# way through -- and rsync's error for it names neither the recipe nor the
# domain.
subtest 'a directory a recipe fetches has to be on this machine' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    my $hv  = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( ssh_host => sub { 'hv.test' } );

    my $present = "$dir/dotfiles";
    mkdir $present;

    my $write = sub {
        File::Slurper::Temp::write_text( "$dir/recipes.yaml", $_[0] );
        Provisioner::Cookbook->forget();
        return;
    };

    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    # skel is said once in _base for the whole fleet, so this is the usual shape.
    $write->("---\n_base:\n    adminconfig:\n        skel: \"$present\"\none.test:\n    adminconfig:\n");
    my ($result) = quietly( sub { Trog::HV->new()->check_fetch_sources } );
    ok( $result->{ok}, 'a directory that is there passes' );

    $write->("---\n_base:\n    adminconfig:\n        skel: \"$dir/gone\"\none.test:\n    adminconfig:\ntwo.test:\n    openvpnclient:\n        cert_dir: $dir/alsogone\n");
    ($result) = quietly( sub { Trog::HV->new()->check_fetch_sources } );
    ok( !$result->{ok}, 'one that is not fails' );
    like( $result->{what}, qr/\b2[ ]fetched[ ]directories/,       'counting the paths rather than the domains that wanted them' );
    like( $result->{fix},  qr{\Q$dir/gone\E[ ]\Q(adminconfig)\E}, 'naming the path and the recipe that asked' );
    like( $result->{fix},  qr{alsogone[ ]\Q(openvpnclient)\E},    'for each of them' );
    like( $result->{fix},  qr{rsync[ ]-a[ ]hv[.]test:},           'and how to bring one over from the hypervisor' );

    # Nothing to check is not a failure: a fleet may run no recipe that fetches
    # a directory of the operator's at all.
    $write->("---\none.test:\n    ntp:\n");
    ($result) = quietly( sub { Trog::HV->new()->check_fetch_sources } );
    ok( $result->{ok}, 'and a configuration that fetches nothing passes' );
};

subtest 'the configuration it copies from has to be there' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    my ($result) = quietly( sub { Trog::HV->new()->check_config } );
    ok( !$result->{ok}, 'an empty directory fails' );
    like( $result->{what}, qr/recipes\.yaml,[ ]admin_authorized_keys/, 'naming what is missing' );
    like( $result->{fix},  qr/ssh-import-id/,                          'and how to seed the keys' );

    foreach my $file (qw{recipes.yaml admin_authorized_keys}) {
        open( my $fh, '>', "$dir/$file" ) or die $!;
        close($fh)                        or die "Could not close $dir/$file: $!";
    }

    # Nobody authorized is not a configuration a guest can be built from, and an
    # empty file would otherwise pass here and stop bin/new_config instead --
    # one round trip later, which is the thing this check exists to save.
    ($result) = quietly( sub { Trog::HV->new()->check_config } );
    ok( !$result->{ok}, 'a key file with nothing in it is no better than none' );
    like( $result->{what}, qr/admin_authorized_keys/, 'and that is the one it names' );

    File::Slurper::Temp::write_text( "$dir/admin_authorized_keys", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAsomebodyskey somebody\n" );

    # The files being there says nothing about whether they say who
    # administers a guest, which bin/new_config reads for the first domain it
    # generates.
    ($result) = quietly( sub { Trog::HV->new()->check_config } );
    ok( !$result->{ok}, 'an empty recipes.yaml is a configuration with no settings in it' );
    like( $result->{what}, qr/settings[ ]every[ ]guest/, 'which it says' );
    like( $result->{fix},  qr/ipmap_to_globals/,         'and how an older installation brings them across' );

    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "---\n_base:\n  _global:\n    basedir: /bogus\n    admin_user: someadmin\n    admin_gecos: Some Admin\n    admin_email: someadmin\@test.test\n" );
    Provisioner::Cookbook->forget();

    ($result) = quietly( sub { Trog::HV->new()->check_config } );
    ok( $result->{ok}, 'and passes once they are there' );

    # bin/new_config validates the _global of each domain, so a key in one
    # domain that nothing reads stops that domain, and is refused here first.
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "---\n_base:\n  _global:\n    basedir: /bogus\n    admin_user: someadmin\n    admin_gecos: Some Admin\n    admin_email: someadmin\@test.test\none.test.test:\n  _global:\n    wibble: 1\n" );
    Provisioner::Cookbook->forget();

    ($result) = quietly( sub { Trog::HV->new()->check_config } );
    ok( !$result->{ok}, 'a key in the _global of one domain that nothing declares fails' );
    like( $result->{fix}, qr/one[.]test[.]test/, 'naming the domain' );
    like( $result->{fix}, qr{/wibble:},          'and the key' );
    Provisioner::Cookbook->forget();
};

# Saying the keys are missing is check_config's; offering to fetch them is not.
# A verdict is a thing to print, and this is a thing to ask -- so it lives apart,
# and the asking has to be impossible when there is nobody to answer.
subtest 'the missing keys can be seeded, but only at a terminal' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    my $path = "$dir/admin_authorized_keys";

    my $utils   = Test::MockModule->new('Trog::Utils');
    my $prompt  = Test::MockModule->new('IO::Prompter');
    my $machine = Test::MockModule->new('Trog::Machine');

    my ( @ran, @answers );
    $machine->redefine( run_cmd => sub { my ( $self, @argv ) = @_; push @ran, join( ' ', @argv ); return 0 } );
    $prompt->redefine( prompt => sub { return shift @answers } );

    # The unattended run the provisioning workflow makes.  A question there has
    # nowhere to be answered from, so it would block rather than fail -- which is
    # worse than the check simply reporting the file is missing.
    $utils->redefine( interactive => sub { 0 } );
    @answers = qw{gh somebody};
    my ($rc) = quietly( sub { Trog::Bin::Preflight::seed_admin_keys() } );
    is( $rc, 0, 'with nobody there it does not ask' );
    is_deeply( \@ran, [], 'and runs nothing' );

    $utils->redefine( interactive => sub { 1 } );
    @answers = qw{gh somebody};
    ($rc) = quietly( sub { Trog::Bin::Preflight::seed_admin_keys() } );
    is( $rc, 1, 'asked and answered, it seeds' );
    is_deeply( \@ran, ["ssh-import-id -o $path gh:somebody"], 'from the identity the answers named' );

    # Neither gh nor lp is how somebody says no, and ssh-import-id knows no
    # other service to be handed.
    @ran     = ();
    @answers = qw{nope somebody};
    ($rc) = quietly( sub { Trog::Bin::Preflight::seed_admin_keys() } );
    is( $rc, 0, 'an answer it cannot import from is a decline, not an error' );
    is_deeply( \@ran, [], 'running nothing' );

    # check_config fails an empty file as it fails a missing one, so the offer
    # has to be made for both.
    @ran = ();
    open( my $empty, '>', $path ) or die "Could not write $path: $!";
    close($empty)                 or die "Could not close $path: $!";
    @answers = qw{gh somebody};
    ($rc) = quietly( sub { Trog::Bin::Preflight::seed_admin_keys() } );
    is( $rc, 1, 'an empty file is offered a seed' );
    is_deeply( \@ran, ["ssh-import-id -o $path gh:somebody"], 'into that file' );

    @ran = ();
    open( my $fh, '>', $path )                                                or die "Could not write $path: $!";
    print {$fh} "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAsomebodyskey somebody\n" or die "Could not write $path: $!";
    close($fh)                                                                or die "Could not close $path: $!";

    @answers = qw{gh somebody};
    ($rc) = quietly( sub { Trog::Bin::Preflight::seed_admin_keys() } );
    is( $rc, 0, 'and a file already there is never offered for' );
    is_deeply( \@ran, [], 'nor anything run against it' );
};

subtest 'every check reports rather than dying, so one run gets the whole list' => sub {

    # Being told about the sudo, and then a fix later about the missing
    # xorriso, is two round trips where one would do.
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( is_local  => sub { 1 } );
    $hv->redefine( run_cmd   => sub { 1 } );              # no passwordless sudo
    $hv->redefine( iso_maker => sub { die "none\n" } );
    $hv->redefine( vmm       => sub { die "no\n" } );

    # And whether or not this machine has a virtiofs-better that runs.
    $hv->redefine( virtiofsd_version => sub { 'virtiofsd 1.10.0' } );

    # The count is of the failures above, whether or not this machine has bwrap.
    my $local = Test::MockModule->new('Trog::Local');
    for my $item (qw{sandbox_error sandbox_program_error guest_keys_error}) {
        $local->redefine( $item => sub { undef } );
    }

    my $dir = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    my ( $rc, $out ) = quietly( sub { Trog::Bin::Preflight::main() } );
    is( $rc, 1, 'exits non-zero' );

    like( $out, qr/sudo/,                          'the sudo failure is in there' );
    like( $out, qr/ISO[ ]builder/,                 'and the ISO builder' );
    like( $out, qr/libvirt/,                       'and libvirt' );
    like( $out, qr/Missing[ ]or[ ]empty[ ]in/,     'and the configuration' );
    like( $out, qr/9[ ]things[ ]to[ ]fix[ ]first/, 'counted, all in one run, the checks of the bridges of the guests among them' );
};

subtest '--credentials reads the passwords before any check asks for one' => sub {

    # A Linode token lives in the secret store, so a check that asks Linode
    # needs its passphrase, and a run with nobody at the terminal can only give
    # it on standard input.
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( is_local  => sub { 1 } );
    $hv->redefine( run_cmd   => sub { 1 } );
    $hv->redefine( iso_maker => sub { die "none\n" } );
    $hv->redefine( vmm       => sub { die "no\n" } );

    my $loaded      = 0;
    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( load => sub { $loaded++; return 1 } );

    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );

    quietly( sub { Trog::Bin::Preflight::main() } );
    is( $loaded, 0, 'without it, standard input is left alone' );

    quietly( sub { Trog::Bin::Preflight::main('--credentials') } );
    is( $loaded, 1, 'with it, the passwords are read, once' );
};

subtest 'which hypervisors need a port forwarded to us, and which do not' => sub {
    my $local = Test::MockModule->new('Trog::Local');
    $local->redefine( sshd_port     => sub { 22 } );
    $local->redefine( holds_address => sub { my ( undef, $address ) = @_; return $address eq '192.0.2.10' ? 1 : 0 } );
    my $answered = 0;
    $local->redefine( answers_on => sub { return $answered } );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( global_config => sub { return {} } );

    # A guest on a machine of ours shares a network with us, and the routing
    # table answers when the configuration is generated.
    my $libvirt = Trog::HV::Libvirt->build( uri => 'qemu:///system' );
    my $result  = $libvirt->check_transfer_route;
    ok $result->{ok}, 'a machine of ours needs nothing forwarded';
    like $result->{what}, qr/across[ ]our[ ]own[ ]network/, 'because its guests are on a network we share';

    # A guest a service addresses is not, so it reaches us from outside.
    my $cloud = Trog::HV::OpenStack->build( cloud => 'testcloud' );
    $result = $cloud->check_transfer_route;
    ok !$result->{ok}, 'a cloud with nothing named cannot be reached at all';
    like $result->{fix}, qr/transfer_ip\s+=/, 'and is told which settings to write';

    $cloud->{transfer_ip} = '10.0.0.5';
    $result = $cloud->check_transfer_route;
    ok !$result->{ok}, 'nor one told to use an address nothing on the internet routes to';
    like $result->{what}, qr/private[ ]address/, 'which it says';

    # Unless it is ours, on a network the backend says its guests are on.
    my $shared = Test::MockModule->new('Trog::HV');
    $shared->redefine( guest_network_of => sub { my ( undef, $address ) = @_; return $address =~ m/\A 10[.]0[.]0[.]/x ? '10.0.0.0/24' : undef } );

    $result = $cloud->check_transfer_route;
    ok !$result->{ok}, 'a private address on a guest network is still refused when it is not ours';
    like $result->{fix}, qr/no[ ]guest[ ]there[ ]is[ ]on[ ]a[ ]network\s+with[ ]it/, 'saying the other way a private address can work';

    $local->redefine( holds_address => sub { my ( undef, $address ) = @_; return $address =~ m/\A (?:192[.]0[.]2[.]10|10[.]0[.]0[.]5) \z/x ? 1 : 0 } );
    $result = $cloud->check_transfer_route;
    ok $result->{ok}, 'and passes once it is an address of this machine on the network of a guest';
    like $result->{what}, qr/10[.]0[.]0[.]5:22 .* on[ ]10[.]0[.]0[.]0\/24/x, 'naming the network they share';

    $cloud->{transfer_ip} = '10.9.9.9';
    $local->redefine( holds_address => sub { return 1 } );
    $result = $cloud->check_transfer_route;
    ok !$result->{ok}, 'while an address of ours on no guest network is refused as before';
    $shared->unmock('guest_network_of');
    $local->redefine( holds_address => sub { my ( undef, $address ) = @_; return $address eq '192.0.2.10' ? 1 : 0 } );

    $cloud->{transfer_ip} = '192.0.2.10';
    $result = $cloud->check_transfer_route;
    ok $result->{ok}, 'an address of this machine is reachable as it is';
    like $result->{what}, qr/192[.]0[.]2[.]10:22/, 'at the port this machine listens on';

    $cloud->{transfer_ip}   = '198.51.100.7';
    $cloud->{transfer_port} = 2222;
    $result                 = $cloud->check_transfer_route;
    ok !$result->{ok}, 'an address that is not ours and does not answer is a failure';
    like $result->{fix}, qr/forward[ ]2222[ ]to[ ]the[ ]sshd[ ]here/,  'saying what has to forward what';
    like $result->{fix}, qr/does[ ]not[ ]answer[ ]its[ ]own[ ]public/, 'and that a gateway may be hiding a forward that works';

    # The same address, once something answers on it.
    $answered = 1;
    $result   = $cloud->check_transfer_route;
    ok $result->{ok}, 'and one that answers is taken as forwarded here';
    like $result->{what}, qr/something[ ]forwards[ ]it[ ]here/, 'which is what answering means';
};

# check_config is the check that says a _global is refused.  The transfer
# checks read the same block unvalidated, so the refusal is one failure in the
# list and not three.
subtest 'a refused _global still says where guests fetch from' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "---\n_base:\n  _global:\n    transfer_ip: 192.0.2.10\n    wibble: 1\n" );
    Provisioner::Cookbook->forget();

    ok( exception { Provisioner::Cookbook->base_globals() }, 'globals refuses this _global' );

    my $local = Test::MockModule->new('Trog::Local');
    $local->redefine( sshd_port     => sub { 22 } );
    $local->redefine( holds_address => sub { my ( undef, $address ) = @_; return $address eq '192.0.2.10' ? 1 : 0 } );

    my $cloud  = Trog::HV::OpenStack->build( cloud => 'testcloud' );
    my $result = $cloud->check_transfer_ip;
    ok( $result->{ok}, 'check_transfer_ip still finds the address' );
    like( $result->{what}, qr/192[.]0[.]2[.]10/, 'the one _global names' );

    $result = $cloud->check_transfer_route;
    ok( $result->{ok}, 'and check_transfer_route still judges the route to it' ) or diag $result->{what};

    Provisioner::Cookbook->forget();
};

subtest 'a distro pinned to an image that has moved on is worth saying so about' => sub {
    my $ubuntu = Test::MockModule->new('Provisioner::Recipe::ubuntu');

    # Current, so there is nothing to report.
    $ubuntu->redefine( current_release => sub { return 'noble' } );
    is_deeply( Trog::HV->new()->note_stale_image, { ok => 1 }, 'a pin that is current says nothing' );

    # A release behind.
    $ubuntu->redefine( current_release => sub { return 'plucky' } );
    my $note = Trog::HV->new()->note_stale_image;
    ok( !$note->{ok}, 'a pin that has fallen behind is reported' );
    like( $note->{fix}, qr/noble/,  'naming what it builds on' );
    like( $note->{fix}, qr/plucky/, 'and what it would build on now' );

    # A mirror that will not answer is not a reason to hold up a provision, so
    # a distribution with no answer gets no note rather than a wrong one.
    $ubuntu->redefine( current_release => sub { return undef } );
    is_deeply( Trog::HV->new()->note_stale_image, { ok => 1 }, 'and a distribution that could not be asked says nothing either' );
};

subtest 'a fleet with no package mirror is told what that costs' => sub {
    my $dir = tempdir( CLEANUP => 1 );

    my $write = sub {
        File::Slurper::Temp::write_text( "$dir/recipes.yaml", $_[0] );
        Provisioner::Cookbook->forget();
        return Trog::HV->new()->note_apt_mirror;
    };

    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    # A fresh installation has no domains, and so nothing to say this about.
    is_deeply( $write->("---\n_base:\n    nosnap:\n"), { ok => 1 }, 'nothing configured yet, nothing said' );

    my $note = $write->("---\nweb.example.net:\n    nginx:\n");
    ok( !$note->{ok}, 'domains but no mirror is worth saying' );
    like( $note->{fix}, qr/bin\/new_guest[ ]--hostname[ ]aptmirror\.example\.net[ ]aptmirror/, 'naming the command, under the parent the fleet already uses' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)

    # The more annoying of the two: the work is done and nothing is using it.
    $note = $write->("---\nweb.example.net:\n    nginx:\naptmirror.example.net:\n    aptmirror:\n        releases: [noble]\n");
    ok( !$note->{ok}, 'a mirror nobody points at is worth saying louder' );
    like( $note->{what}, qr/aptmirror\.example\.net[ ]mirrors[ ]the[ ]archive/, 'naming the guest that is doing the mirroring' );
    like( $note->{fix},  qr/mirror:[ ]aptmirror\.example\.net/,                 'and the line that would use it' );

    # Either spelling counts as pointing at one.
    is_deeply( $write->("---\n_base:\n    _global:\n        mirror: aptmirror.example.net\nweb.example.net:\n    nginx:\n"), { ok => 1 }, 'a mirror in _base _global is enough' );
    is_deeply( $write->("---\nweb.example.net:\n    ubuntu:\n        mirror: http://m.test/ubuntu\n"),                       { ok => 1 }, 'as is one in a domain distro block' );
};

subtest 'a fleet with nothing keeping its logs is told so, once there is a sink' => sub {
    my $dir = tempdir( CLEANUP => 1 );

    # No leftovers on the hypervisor for most of this: the upgrade case has its
    # own subtest below, and it short-circuits everything else when it fires.
    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( list_dir => sub { return () } );
    $hv->redefine( describe => sub { return 'the hypervisor' } );

    my $write = sub {
        File::Slurper::Temp::write_text( "$dir/recipes.yaml", $_[0] );
        Provisioner::Cookbook->forget();
        return Trog::HV->new()->note_log_destination;
    };

    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    # Logging is opt-in, so a fleet that has not asked for it has nothing said
    # about it -- unlike a mirror, which every guest pays for not having.
    is_deeply( $write->("---\nweb.example.net:\n    nginx:\n"), { ok => 1 }, 'no collector and no shipper says nothing' );

    my $note = $write->("---\nlogs.example.net:\n    logcollector:\n");
    ok( !$note->{ok}, 'a sink with nothing shipping to it is worth saying' );
    like( $note->{what}, qr/logs\.example\.net[ ]collects[ ]logs/, 'naming the guest doing the collecting' );
    like( $note->{fix},  qr/host:[ ]logs\.example\.net/,           'and the line that would use it' );

    is_deeply(
        $write->("---\n_base:\n    logshipper:\n        host: logs.example.net\nlogs.example.net:\n    logcollector:\n"),
        { ok => 1 }, 'and nothing once the fleet points at it'
    );
};

subtest 'the drop-ins provisioning used to write are worth pointing at' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "---\nweb.example.net:\n    nginx:\nold.example.net:\n    nginx:\n" );
    Provisioner::Cookbook->forget();

    my $hv = Test::MockModule->new('Trog::HV::Libvirt');
    $hv->redefine( describe => sub { return 'the hypervisor' } );

    # Only the per-domain ones this tool wrote.  20-ufw.conf and 50-default.conf
    # are the distribution's, and a 10- file for a domain nobody has configured
    # is somebody else's business.
    $hv->redefine(
        list_dir => sub {
            return qw{10-web.example.net.conf 10-old.example.net.conf 10-notours.example.conf 20-ufw.conf 50-default.conf};
        }
    );

    my $note = Trog::HV->new()->note_log_destination;
    ok( !$note->{ok}, 'leftovers are worth a note' );
    like( $note->{what}, qr/\A2[ ]rsyslog[ ]drop-ins/, 'counting only the ones written for a domain we know about' );
    unlike( $note->{fix}, qr/notours|20-ufw|50-default/, 'and leaving everything else on that machine alone' );

    # Comma-joined with no spaces, or the brace expansion it prints cannot be
    # pasted into a shell.
    like( $note->{fix}, qr/\Q{old.example.net,web.example.net}\E/, 'the removal command is one that would actually run' );
};

subtest 'a secret written into the configuration in the clear is worth saying' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    my $secret = 'hunter2-in-the-clear';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    File::Slurper::Temp::write_text(
        "$dir/recipes.yaml",
        "---\nweb.test.test:\n" . "    mail:\n        names:\n            someuser:\n                password: $secret\n                gecos: A\n" . "    pdns:\n        api_key: secret:dns/pdns/password\n" . "    backup:\n        key_file: backup.rsa\n" . "    mariadb:\n        root_pw: $secret\n"
    );

    my $note = Trog::HV->new()->note_plaintext_secrets;
    ok( !$note->{ok}, 'a literal password is reported' );
    like( $note->{at} // $note->{fix}, qr/mail\.names\.someuser\.password/, 'naming the field' );
    like( $note->{fix},                qr/mariadb\.root_pw/,                'and a field whose name ends in _pw' );

    # Never the value.  A note that printed a password to say a password was
    # printed would be its own answer.
    unlike( $note->{fix},  qr/\Q$secret\E/, 'and never the secret itself' );
    unlike( $note->{what}, qr/\Q$secret\E/, 'in either half of it' );

    # Already a reference: the store holds it, which is the whole point.
    unlike( $note->{fix}, qr/api_key/, 'a secret: reference is not complained about' );

    # key_file holds a filename.  Telling somebody to put "backup.rsa" in the
    # store would be advice about nothing.
    unlike( $note->{fix}, qr/key_file/, 'and neither is a field naming a file' );
};

subtest 'a pasted private key is found wherever it was written' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    # Not under a field named for a secret, so the name rule does not see it.
    # This is how a key pasted into the wrong field gets found at all.
    File::Slurper::Temp::write_text(
        "$dir/recipes.d/bot.test.test.yaml",
        "---\nbot.test.test:\n    koan:\n        deploy_material: |\n" . "            -----BEGIN OPENSSH PRIVATE KEY-----\n            b3BlbnNzaC1rZXktdjEA\n            -----END OPENSSH PRIVATE KEY-----\n"
    );

    my $note = Trog::HV->new()->note_plaintext_secrets;
    ok( !$note->{ok}, 'the key is reported' );
    like( $note->{fix}, qr/deploy_material/, 'by where it was written' );
    unlike( $note->{fix}, qr/BEGIN[ ]OPENSSH/, 'and without reproducing it' );
};

subtest 'a configuration that keeps its secrets in the store says nothing' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "---\nweb.test.test:\n    pdns:\n        api_key: secret:t/pdns/password\n" );
    is_deeply( Trog::HV->new()->note_plaintext_secrets, { ok => 1 }, 'nothing to say' );
};

subtest 'a feed that a recipe hands deluged is not a secret in the configuration' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;

    # distrowatch gives deluged the URL of a feed, which deluged marks as a
    # secret.  The note reads the files, so neither that nor a mirror written
    # under distrowatch, which is not a secret field, is in the clear.
    File::Slurper::Temp::write_text( "$dir/recipes.yaml",          "---\nseed.test.test:\n    deluged: {}\n    distrowatch: ~\n" );
    File::Slurper::Temp::write_text( "$dir/recipes.d/mirror.yaml", "---\nmirror.test.test:\n    distrowatch:\n        feed_url: https://mirror.test.test/torrents.xml\n" );
    is_deeply( Trog::HV->new()->note_plaintext_secrets, { ok => 1 }, 'nothing to say' );

    File::Slurper::Temp::write_text( "$dir/recipes.d/mirror.yaml", "---\nmirror.test.test:\n    deluged:\n        rss:\n            feeds:\n                - url: https://mirror.test.test/torrents.xml\n" );
    like( Trog::HV->new()->note_plaintext_secrets->{fix} // q{}, qr/mirror[.]test[.]test[.]deluged[.]rss[.]feeds\[0\][.]url/, 'but the same URL written under deluged is, because the schema of deluged marks it' );
};

subtest 'every other block in the file is judged too, without contacting one' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $conf = "$dir/hypervisors.conf";
    File::Slurper::Temp::write_text( $conf, <<'CONF' );
[hv1]
libvirt_uri=qemu:///system

[account]
linode_token=secret:linode/api/password

[cloud]
cloud=openstack
transfer_ip=203.0.113.9
transfer_port=2222

[muddle]
libvirt_uri=qemu:///system
cloud=openstack
CONF

    my $fleet = Trog::Hypervisors->load($conf);

    # The client of a kind of hypervisor this installation does not have is
    # exactly what is not installed, so stand one in.
    my $linode = Test::MockModule->new('Trog::HV::Linode');
    $linode->redefine( client_module => sub { return 'Trog::No::Such::Client' } );

    # Nothing here may reach a hypervisor: these are the doors, and a block
    # that opens one has cost a preflight an authentication it did not need.
    $linode->redefine( api => sub { die "the account was asked something\n" } );
    my $stack = Test::MockModule->new('Trog::HV::OpenStack');
    $stack->redefine( api => sub { die "the cloud was asked something\n" } );
    my $machines = Test::MockModule->new('Trog::HV::Libvirt');
    $machines->redefine( vmm => sub { die "libvirt was asked something\n" } );

    # The one thing a transfer address is worth asking, and it is a connection
    # rather than an answer about this machine.
    my $answers = 0;
    my $local   = Test::MockModule->new('Trog::Local');
    $local->redefine( answers_on => sub { $answers++; return 1 } );

    my ( $failed, $said ) = do {
        my @f;
        my $out = capture_stdout( sub { @f = Trog::Bin::Preflight::rest_of_fleet( $fleet, Trog::HV->candidate( uri => 'qemu:///system', name => 'hv1' ) ) } );
        ( \@f, $out );
    };

    unlike( $said, qr/\[hv1\]/, 'the hypervisor checked in full is not reported twice' );
    like( $said, qr/ok[ ]+\[cloud\][ ]OpenStack::MetaAPI/,                     'a block whose client is installed passes' );
    like( $said, qr/\[cloud\][ ]OpenStack::MetaAPI[ ][\d.]+[ ]is[ ]installed/, 'naming the client it would use, and its version' );
    like( $said, qr/FAILED[ ]\[account\][ ]Trog::No::Such::Client/,            'one whose client is missing fails, named' );
    like( $said, qr/Trog::No::Such::Client[ ]will[ ]not[ ]load[ ]here/,        'saying that client will not load' );
    like( $said, qr/FAILED[ ]\[muddle\][ ]does[ ]not[ ]say[ ]what/,            'and so does one that names two kinds of hypervisor' );

    # The one this was written for: a cloud nobody gave an address to fetch
    # from used to be found when a guest was placed there, mid-run.
    like( $said, qr/FAILED[ ]\[account\][ ]Nothing[ ]says[ ]where[ ]guests/,   'a cloud with no transfer address is reported' );
    like( $said, qr/ok[ ]+\[cloud\][ ]Guests[ ]here[ ]fetch/,                  'and one that has a forward that answers passes' );
    like( $said, qr/fetch[ ]from[ ]203[.]0[.]113[.]9:2222/,                    'from the address and port its block names' );
    like( $said, qr/which[ ]answers,[ ]so[ ]something[ ]forwards[ ]it[ ]here/, 'saying that is what makes it all right' );

    # A machine of ours settles this from the routing table, and is not asked
    # for the NAT bridge that its own full check would want.
    like( $said, qr/\[muddle\]/, 'a block that is neither is still reported' );
    unlike( $said, qr/NAT[ ]bridge/, 'a libvirt block is not asked what its full check would ask' );

    is( $answers, 1, 'the one connection made is made once, for the one block with an address' );

    is( scalar @$failed, 3, 'the failures are returned, so the run exits non-zero' );
    like( join( q{}, map { $_->{fix} } @$failed ), qr/cpanm[ ]Trog::No::Such::Client/,          'the missing client says what installs it' );
    like( join( q{}, map { $_->{fix} } @$failed ), qr/it[ ]can[ ]only[ ]be[ ]one[ ]hypervisor/, 'and the muddled block says what is wrong with it' );

    # And a run says all of it, so one preflight covers the whole file.
    my $libvirt = Test::MockModule->new('Trog::HV::Libvirt');
    $libvirt->redefine( is_local => sub { 1 } );
    $libvirt->redefine( run_cmd  => sub { 0 } );
    $libvirt->redefine( vmm      => sub { die "no\n" } );

    my ( $rc, $whole ) = quietly( sub { Trog::Bin::Preflight::main( '--hvconf', $conf, '--hypervisor', 'hv1' ) } );
    is( $rc, 1, 'a fleet with a block nothing can build on fails the run' );
    like( $whole, qr/The[ ]rest[ ]of[ ]the[ ]fleet/,  'the section is printed by a run' );
    like( $whole, qr/cpanm[ ]Trog::No::Such::Client/, 'and the fixes from it are in the list at the end' );
};

# The POD of rest_of_fleet says each answer is printed as it arrives, so one
# block is reported before the next is asked anything.
subtest 'each block of the fleet is reported before the next is checked' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $conf = "$dir/hypervisors.conf";
    File::Slurper::Temp::write_text( $conf, "[hv1]\nlibvirt_uri=qemu:///system\n\n[two]\nlibvirt_uri=qemu:///system\n\n[three]\nlibvirt_uri=qemu:///system\n" );
    my $fleet = Trog::Hypervisors->load($conf);

    my @happened;
    my $preflight = Test::MockModule->new( 'Trog::Bin::Preflight', no_auto => 1 );
    $preflight->redefine( block_verdicts => sub { my ( undef, $name ) = @_; push( @happened, "check $name" ); return { ok => 1, what => $name } } );
    $preflight->redefine( report => sub { my (%v) = @_; push( @happened, "report $v{what}" ); return \%v } );

    quietly( sub { Trog::Bin::Preflight::rest_of_fleet( $fleet, Trog::HV->candidate( uri => 'qemu:///system', name => 'hv1' ) ) } );

    my @expected = map { ( "check $_", "report $_" ) } grep { $_ ne 'hv1' } $fleet->names;
    is( scalar @expected, 4, 'two other blocks to judge' );
    is_deeply( \@happened, \@expected, 'and each is reported before the next is checked' ) or diag explain \@happened;
};

# The space free at the pool and at what encloses it, as a scratch guest reported
# them for a 200M quota of each kind on a 2G filesystem.
subtest 'a pool is unlimited only when it has as much room as what encloses it' => sub {
    my %xfs_project = ( path => '/mnt/x/pool', mount => '/mnt/x', avail => 209_715_200, mount_avail => 2_006_650_880 );
    ok( !Trog::HV::Libvirt::pool_is_unlimited( \%xfs_project,                           'xfs' ), 'an XFS project quota is a limit' );
    ok( Trog::HV::Libvirt::pool_is_unlimited( { %xfs_project, avail => 2_006_650_880 }, 'xfs' ), 'and a directory with none is not' );

    my %ext4_project = ( path => '/mnt/e/pool', mount => '/mnt/e', avail => 209_711_104, mount_avail => 1_916_170_240 );
    ok( !Trog::HV::Libvirt::pool_is_unlimited( \%ext4_project,                                              'ext2/ext3' ), 'an ext4 project quota is a limit' );
    ok( !Trog::HV::Libvirt::pool_is_unlimited( { %ext4_project, path => '/mnt/e', avail => 1_916_170_240 }, 'ext2/ext3' ), 'and so is a filesystem of its own' );

    my %zfs_quota = ( path => '/tp/limited', mount => '/tp/limited', avail => 209_584_128, zpool_avail => 1_878_851_584 );
    ok( !Trog::HV::Libvirt::pool_is_unlimited( \%zfs_quota, 'zfs' ), 'a ZFS dataset with a quota is a limit' );
    ok(
        Trog::HV::Libvirt::pool_is_unlimited( { %zfs_quota, path => '/tp/open', mount => '/tp/open', avail => 1_878_786_048 }, 'zfs' ),
        'and a dataset without one is not, though it is a mount point of its own'
    );

    ok( !Trog::HV::Libvirt::pool_is_unlimited( undef,                                'xfs' ), 'nothing is said about a pool that could not be measured' );
    ok( !Trog::HV::Libvirt::pool_is_unlimited( { %zfs_quota, zpool_avail => undef }, 'zfs' ), 'or about a zpool that did not answer' );
};

subtest 'the pool quota note asks the hypervisor, and advises for its filesystem' => sub {
    my ( $fstype, $said, @asked );
    my $pools = bless {}, 'Trog::Test::Pools';
    no warnings 'once';
    local *Trog::Test::Pools::get_storage_pool_by_name = sub { return 1 };

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm         => sub { return $pools } );
    $mock->redefine( pool_name   => sub { return 'bogus' } );
    $mock->redefine( pool_path   => sub { return q{/bogus/it's here} } );
    $mock->redefine( pool_fstype => sub { return $fstype } );
    mock_quiet( $mock, sub { my ( undef, @argv ) = @_; push( @asked, join( q{ }, @argv ) ); return $said } );
    my $note = sub { ( $fstype, $said ) = @_; @asked = (); return Trog::HV->candidate( uri => 'qemu:///system' )->note_pool_quota };

    my $result = $note->( 'zfs', "/bogus/pool\n 1878786048 tp/open /bogus/pool\n1878786048\n1878851584\n" );
    ok( !$result->{ok}, 'a ZFS dataset with as much room as its zpool is worth a note' ) or diag explain $result;
    like( $result->{what}, qr/the[ ]zpool[ ]tp[ ]has[ ]free/,                        'naming the zpool' );
    like( $result->{fix},  qr/zfs[ ]create[ ]-o[ ]quota=500G[ ]tp\/vm-disks\/bogus/, 'and a dataset in it' );
    is( scalar @asked, 1, 'from one command' );
    like( $asked[0], qr{[ ]sh[ ]/bogus/it's[ ]here\z}, 'with the path as an argument of the script, and not in it' );

    ok( $note->( 'zfs', "/bogus/pool\n 209584128 tp/limited /bogus/pool\n209584128\n1878851584\n" )->{ok}, 'a dataset with a quota is not' );

    $result = $note->( 'xfs', "/srv/pool\n 2006650880 /dev/sda2 /srv\n2006650880\n" );
    my $project = q{xfs_quota -x -c 'project -s -p /srv/pool 42' /srv};    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $result->{fix}, qr/\Q$project\E/,       'XFS gets a project quota on the pool as it is' );
    like( $result->{fix}, qr/rootflags=prjquota/, 'and is told that a remount does not turn it on' );
    unlike( $result->{fix}, qr/pool_path/, 'and the pool does not move' );

    $result = $note->( 'ext2/ext3', "/srv/pool\n 1916170240 /dev/sda2 /srv\n1916170240\n" );
    like( $result->{fix}, qr/tune2fs[ ]-O[ ]project,quota[ ]\/dev\/sda2/, 'ext4 gets its features added' );
    like( $result->{fix}, qr/linux-modules-extra/,                        'and is told where quota_v2 is' );

    like( $note->( 'btrfs', "/srv/pool\n 1916170240 /dev/sda2 /srv\n1916170240\n" )->{fix}, qr/pool_path[ ]=/, 'anything else gets a filesystem of its own, and moves' );

    ok( $note->( 'xfs', q{} )->{ok}, 'a pool directory that is not there says nothing' );

    local *Trog::Test::Pools::get_storage_pool_by_name = sub { die "no pool\n" };
    ok( $note->( 'xfs', "/srv/pool\n 1 /dev/sda2 /srv\n1\n" )->{ok}, 'and neither does a pool that libvirt does not have yet' );
    is( scalar @asked, 0, 'without asking the hypervisor anything' );
};

subtest 'a copy of the image in the pool that is not the published one is worth saying so about' => sub {
    my $pools = bless {}, 'Trog::Test::Pools';
    no warnings 'once';
    local *Trog::Test::Pools::get_storage_pool_by_name = sub { return 1 };

    my $url       = 'https://images.example.test/noble/current/noble.img';
    my $published = 'ab' x 32;
    my ( @volumes, $sums );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( distros_in_use => sub { return ( [ 'ubuntu', 'noble' ], [ 'ubuntu', 'noble' ] ) } );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( vmm                => sub { return $pools } );
    $mock->redefine( pool_name          => sub { return 'bogus' } );
    $mock->redefine( image_for_distro   => sub { return $url } );
    $mock->redefine( image_volumes      => sub { return @volumes } );
    $mock->redefine( published_checksum => sub { return $sums } );
    $mock->redefine( file_checksum      => sub { return 'cd' x 32 } );

    my $hv  = Trog::HV->candidate( uri => 'qemu:///system' );
    my $now = Time::HiRes::time();
    my $day = 86400;

    ok( ( grep { $_ eq 'note_stale_base_image' } $hv->preflight_notes ),               'a libvirt hypervisor runs it' );
    ok( !( grep { $_ eq 'note_stale_base_image' } Trog::HV::Linode->preflight_notes ), 'and a cloud, which has no base volume, does not' );

    # A copy from before builds that differs, 12 days old.
    @volumes = ( { name => 'baseimage-noble.img-0123456789ab', path => '/pool/a', tag => undef, mtime => $now - 12 * $day - 60 } );
    $sums    = $published;
    my $result = $hv->note_stale_base_image;
    ok( !$result->{ok}, 'a copy that differs from the published sums is reported' ) or diag explain $result;
    like( $result->{what}, qr/bogus[ ]pool/,                                              'naming the pool' );
    like( $result->{what}, qr/up[ ]to[ ]12[ ]days[ ]old/,                                 'and the age of the copy' );
    like( $result->{fix},  qr/baseimage-noble[.]img-0123456789ab[ ]is[ ]12[ ]days[ ]old/, 'and the volume that it is' );
    is( scalar( () = $result->{fix} =~ m/days[ ]old/g ), 1, 'once, for an image that two domains build on' );

    # A copy that is the published build.
    @volumes = ( { name => 'baseimage-noble.img-0123456789ab-' . substr( $published, 0, 12 ), path => '/pool/b', tag => substr( $published, 0, 12 ), mtime => $now - 90 * $day } );
    is_deeply( $hv->note_stale_base_image, { ok => 1 }, 'a copy with the published checksum says nothing, however old' );

    # A newest copy that matches, over an older one that does not.
    @volumes = ( $volumes[0], { name => 'older', path => '/pool/c', tag => 'f' x 12, mtime => $now - 400 * $day } );
    is_deeply( $hv->note_stale_base_image, { ok => 1 }, 'and only the newest copy of an image is compared' );

    # Nothing to compare.
    $sums    = undef;
    @volumes = ( { name => 'a', path => '/pool/a', tag => undef, mtime => $now - 12 * $day } );
    is_deeply( $hv->note_stale_base_image, { ok => 1 }, 'sums that cannot be fetched say nothing' );

    $sums    = $published;
    @volumes = ();
    is_deeply( $hv->note_stale_base_image, { ok => 1 }, 'a pool with no copy says nothing' );

    local *Trog::Test::Pools::get_storage_pool_by_name = sub { die "no pool\n" };
    @volumes = ( { name => 'a', path => '/pool/a', tag => undef, mtime => $now - 12 * $day } );
    is_deeply( $hv->note_stale_base_image, { ok => 1 }, 'and neither does a pool that libvirt does not have yet' );
};

subtest 'the client of the hypervisor being checked is the first thing checked' => sub {
    my $hv = Trog::HV->candidate( uri => 'qemu:///system' );
    is( ( $hv->preflight_checks )[0], 'check_client', 'because every check after it fails for a reason that is not theirs' );

    my $mock = Test::MockModule->new('Trog::HV::Libvirt');
    $mock->redefine( client_module => sub { return 'Trog::No::Such::Client' } );

    my $result = $hv->check_client;
    is( $result->{ok}, 0, 'a hypervisor whose client is not here fails it' );
    like( $result->{fix}, qr/cpanm[ ]Trog::No::Such::Client/, 'saying what to install' );
};

# A libvirt network of the system daemon, as Sys::Virt gives one: its name, its
# bridge, whether it runs and starts with the host, and its XML.
{

    package Test::PreflightNetwork;
    sub new                 ( $class, %a ) { return bless {%a}, $class }
    sub get_name            ($self)        { return $self->{name} }
    sub get_bridge_name     ($self)        { return $self->{bridge} }
    sub is_active           ($self)        { return $self->{active} }
    sub get_autostart       ($self)        { return $self->{autostart} }
    sub get_xml_description ( $self, @ )   { return $self->{xml} }

    package Test::PreflightVmm;
    sub new               ( $class, @networks ) { return bless { networks => \@networks }, $class }
    sub list_all_networks ($self)               { return @{ $self->{networks} } }
}

# The hypervisor of a session whose guests have a lease on virbr0, and an
# address from a pool on the network of virbr1.  Its keys are refused when they
# are undef, so a subtest takes one away with undef.
sub guest_network_hv (%changed) {
    Trog::HV->forget();
    my %block = (
        uri                 => 'qemu+ssh://runner@hv1.test.test/session',
        name                => 'clod',
        dhcp_nics           => 'virbr0',
        static_nics         => 'virbr1',
        gateway_virbr1      => '10.0.0.1',
        ip_pool_virbr1      => '10.0.0.64/26',
        ip_addresses_virbr1 => '10.0.0.5',
        prefix_virbr1       => 24,
        %changed,
    );
    delete @block{ grep { !defined $block{$_} } keys %block };
    return Trog::HV->new(%block);
}

sub default_network (%a) {
    return Test::PreflightNetwork->new(
        name => 'default', bridge => 'virbr0', active => 1, autostart => 1,
        xml  => "<network><name>default</name><forward mode='nat'/><bridge name='virbr0'/><ip address='192.168.122.1' netmask='255.255.255.0'><dhcp><range start='192.168.122.2' end='192.168.122.254'/></dhcp></ip></network>",
        %a,
    );
}

sub guest_network (%a) {
    return Test::PreflightNetwork->new(
        name => 'clod', bridge => 'virbr1', active => 1, autostart => 1,
        xml  => "<network><name>clod</name><forward mode='nat'/><bridge name='virbr1' stp='on' delay='0'/><ip address='10.0.0.1' prefix='24'/></network>",
        %a,
    );
}

subtest 'each bridge of a guest has to be on the hypervisor' => sub {
    my $mock    = Test::MockModule->new('Trog::HV::Libvirt');
    my %bridges = map { $_ => 1 } qw{virbr0 virbr1};
    $mock->redefine( run_cmd => sub ( $hv, @argv ) { "@argv" =~ m{\Atest[ ]-d[ ]/sys/class/net/(\S+)/bridge\z} or die "not expecting @argv\n"; return $bridges{$1} ? 0 : 1 } );

    my $hv = guest_network_hv();
    my ($result) = quietly( sub { $hv->check_guest_bridges } );
    ok( $result->{ok}, 'both there' );
    like( $result->{what}, qr/virbr0,[ ]virbr1/, 'naming them' );

    delete $bridges{virbr1};
    ($result) = quietly( sub { $hv->check_guest_bridges } );
    ok( !$result->{ok}, 'one missing fails' );
    like( $result->{what}, qr/No[ ]bridge[ ]virbr1[ ]on/,                            'naming it' );
    like( $result->{fix},  qr/--hypervisor[ ]clod[ ]--nic[ ]virbr1[ ]--via[ ]ADMIN/, 'and the helper that makes its network, through an account that can' );
};

subtest 'a network that owns a bridge of a guest runs, and starts with the host' => sub {
    my $mock     = Test::MockModule->new('Trog::HV::Libvirt');
    my @networks = ( default_network(), guest_network() );
    $mock->redefine( network_vmm => sub { Test::PreflightVmm->new(@networks) } );

    my $hv = guest_network_hv( static_nics => 'virbr1 br0', ip_pool_br0 => '192.0.2.64/26', prefix_br0 => 24 );
    my ($result) = quietly( sub { $hv->check_guest_networks } );
    ok( $result->{ok}, 'both up, and br0 belongs to no network, so nothing starts it' ) or diag explain $result;

    @networks = ( default_network(), guest_network( autostart => 0 ) );
    ($result) = quietly( sub { $hv->check_guest_networks } );
    ok( !$result->{ok}, 'a network that would not come back after a reboot fails' );
    like( $result->{what}, qr/network[ ]clod[ ]does[ ]not[ ]run/,        'naming it' );
    like( $result->{fix},  qr/bin\/guest_network[ ]--hypervisor[ ]clod/, 'with the helper' );
    my $system = qr{virsh[ ]'-c'[ ]'qemu:///system'};
    like(
        $result->{fix},
        qr/$system[ ]net-start[ ]clod;[ ]$system[ ]net-autostart[ ]clod/,
        'and what virsh would do, on the system daemon that has the network, also from a session'
    );

    @networks = ( default_network( active => 0 ), guest_network() );
    ($result) = quietly( sub { $hv->check_guest_networks } );
    like( $result->{what}, qr/network[ ]default[ ]does[ ]not[ ]run/, 'and so does a default network that is down' );

    # lease_ip reads the leases of the default network, so the adapter of the
    # lease has to be on its bridge.
    @networks = ( default_network(), guest_network() );
    ($result) = quietly( sub { guest_network_hv( dhcp_nics => 'virbr1', static_nics => undef, gateway_virbr1 => undef, ip_pool_virbr1 => undef, ip_addresses_virbr1 => undef, prefix_virbr1 => undef )->check_guest_networks } );
    ok( !$result->{ok}, 'a first DHCP adapter that is not on the default network fails' );
    like( $result->{what}, qr/dhcp_nics,[ ]is[ ]not[ ]the[ ]bridge[ ]of[ ]the[ ]default/, 'saying so' );
    like( $result->{fix},  qr/$system[ ]net-info[ ]default/,                              'and how to ask the system daemon for its bridge' );
};

subtest 'qemu-bridge-helper has to let the account of a session join each bridge' => sub {
    my $mock  = Test::MockModule->new('Trog::HV::Libvirt');
    my %files = (
        '/etc/qemu/bridge.conf'             => "# the bridges of the host\nallow br0\ninclude /etc/qemu/trog-runner-runner.conf\n",
        '/etc/qemu/trog-runner-runner.conf' => "allow virbr0\nallow virbr1\n",
    );
    $mock->redefine( read_text => sub ( $hv, $path ) { return $files{$path} // die "no $path\n" } );

    my $hv = guest_network_hv();
    my ($result) = quietly( sub { $hv->check_bridge_acl } );
    ok( $result->{ok}, 'each bridge allowed, one of them in an included file' );
    like( $result->{what}, qr/lets[ ]runner[ ]join[ ]virbr0,[ ]virbr1/, 'naming the account and the bridges' );

    $files{'/etc/qemu/trog-runner-runner.conf'} = "allow virbr0\n";
    ($result) = quietly( sub { $hv->check_bridge_acl } );
    ok( !$result->{ok}, 'a bridge that nothing allows fails' );
    like( $result->{what}, qr/does[ ]not[ ]let[ ]runner[ ]join[ ]virbr1\z/,          'naming it, and only it' );
    like( $result->{fix},  qr/--hypervisor[ ]clod[ ]--nic[ ]virbr1[ ]--via[ ]ADMIN/, 'with the helper that adds it' );

    $files{'/etc/qemu/trog-runner-runner.conf'} = "allow all\ndeny virbr1\n";
    ($result) = quietly( sub { $hv->check_bridge_acl } );
    like( $result->{what}, qr/does[ ]not[ ]let[ ]runner[ ]join[ ]virbr1\z/, 'a deny wins over allow all, as it does in the helper' );

    delete $files{'/etc/qemu/trog-runner-runner.conf'};
    ($result) = quietly( sub { $hv->check_bridge_acl } );
    ok( !$result->{ok}, 'an include that cannot be read fails' );
    like( $result->{fix}, qr{Could[ ]not[ ]read[ ]/etc/qemu/trog-runner-runner[.]conf}, 'saying which' );

    ($result) = quietly( sub { guest_network_hv( uri => 'qemu+ssh://root@hv1.test.test/system' )->check_bridge_acl } );
    ok( $result->{ok}, 'and the system daemon needs none of it' );
};

subtest 'the pool of the guests is inside the network of its bridge, behind its gateway' => sub {
    my $mock     = Test::MockModule->new('Trog::HV::Libvirt');
    my @networks = ( default_network(), guest_network() );
    $mock->redefine( network_vmm => sub { Test::PreflightVmm->new(@networks) } );

    # The address of the host on a bridge that no libvirt network owns.
    my %on_host = ( br0 => '192.0.2.5/24' );
    mock_quiet( $mock, sub ( $hv, @argv ) { my $dev = $argv[-1]; return defined $on_host{$dev} ? "2: $dev    inet $on_host{$dev} brd 192.0.2.255 scope global $dev\n" : q{} } );

    my ($result) = quietly( sub { guest_network_hv()->check_guest_pool } );
    ok( $result->{ok}, 'a pool inside 10.0.0.0/24, behind 10.0.0.1' ) or diag explain $result;
    like( $result->{what}, qr{virbr1[ ]in[ ]10[.]0[.]0[.]0/24,[ ]the[ ]network[ ]clod}, 'saying where' );

    ($result) = quietly( sub { guest_network_hv( gateway_virbr1 => '10.0.0.254' )->check_guest_pool } );
    ok( !$result->{ok}, 'a gateway that is not the host on the network fails' );
    like( $result->{fix}, qr/gateway_virbr1[ ]is[ ]10[.]0[.]0[.]254,/,                   'saying what the gateway is' );
    like( $result->{fix}, qr/host[ ]on[ ]clod[ ]is[ ]10[.]0[.]0[.]1[.]/,                 'and what it should be' );
    like( $result->{fix}, qr/bin\/guest_network[ ]--hypervisor[ ]clod[ ]--nic[ ]virbr1/, 'and the helper' );

    # The guests would be given a /25 on a network that is a /24.
    ($result) = quietly( sub { guest_network_hv( prefix_virbr1 => 25 )->check_guest_pool } );
    ok( !$result->{ok}, 'a prefix that is not the one of the network of the bridge fails' );
    like( $result->{fix}, qr{clod[ ]is[ ]10[.]0[.]0[.]0/24},                  'naming the network' );
    like( $result->{fix}, qr{block[ ]puts[ ]virbr1[ ]in[ ]10[.]0[.]0[.]0/25}, 'and the one of the block' );

    # The pool that the block names, against the network that libvirt says.
    @networks = ( default_network(), guest_network( xml => "<network><name>clod</name><forward mode='nat'/><bridge name='virbr1'/><ip address='10.0.0.1' prefix='24'/></network>" ) );
    ($result) = quietly( sub { guest_network_hv( ip_pool_virbr1 => '10.0.0.0/23', prefix_virbr1 => 23, ip_addresses_virbr1 => undef )->check_guest_pool } );
    like( $result->{fix}, qr{0/23[ ]of[ ]ip_pool_virbr1[ ]is[ ]outside}, 'and a pool that is larger than that network' );
    @networks = ( default_network(), guest_network() );

    # A second static adapter on the default network, with its pool in the
    # range of its DHCP.
    my %on_default = ( static_nics => 'virbr1 virbr0', dhcp_nics => 'virbr9', ip_pool_virbr0 => '192.168.122.64/26', prefix_virbr0 => 24 );
    ($result) = quietly( sub { guest_network_hv(%on_default)->check_guest_pool } );
    ok( !$result->{ok}, 'a pool on a network that leases the same addresses fails' );
    like( $result->{what}, qr/pool[ ]of[ ]virbr0[ ]does[ ]not[ ]fit/,                    'naming the bridge, and only that one' );
    like( $result->{fix},  qr{64/26[ ]of[ ]ip_pool_virbr0[ ]is[ ]in[ ]a[ ]DHCP[ ]range}, 'saying so' );

    my %lan = ( static_nics => 'virbr1 br0', ip_pool_br0 => '192.0.2.64/26', prefix_br0 => 24 );
    ($result) = quietly( sub { guest_network_hv(%lan)->check_guest_pool } );
    ok( $result->{ok}, 'a bridge that no libvirt network owns is judged by the address of the host on it' ) or diag explain $result;
    like( $result->{what}, qr{0/24,[ ]where[ ]the[ ]host[ ]is[ ]192[.]0[.]2[.]5/24}, 'and says so' );

    ($result) = quietly( sub { guest_network_hv( %lan, prefix_br0 => 25 )->check_guest_pool } );
    ok( !$result->{ok}, 'where a prefix that is not the one of the host fails' );
    like( $result->{fix}, qr{block[ ]puts[ ]br0[ ]in[ ]192[.]0[.]2[.]0/25}, 'naming both' );

    delete $on_host{br0};
    ($result) = quietly( sub { guest_network_hv(%lan)->check_guest_pool } );
    ok( $result->{ok}, 'and a bridge with no address of the host on it is not for this to judge' );
    like( $result->{what}, qr/br0,[ ]whose[ ]network[ ]nothing[ ]here[ ]knows/, 'which it says' );

    ($result) = quietly( sub { guest_network_hv( static_nics => undef, gateway_virbr1 => undef, ip_pool_virbr1 => undef, ip_addresses_virbr1 => undef, prefix_virbr1 => undef )->check_guest_pool } );
    ok( $result->{ok}, 'and nor is a block with no static adapter' );
};

done_testing();

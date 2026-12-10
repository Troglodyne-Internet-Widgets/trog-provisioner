#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/runner_account.t - bin/runner_account: the account it makes on a hypervisor,
and what it refuses to make or take away

=head1 DESCRIPTION

The hypervisor is a fake: a hash of what it has, and mocks of the
L<Trog::HV::Libvirt> calls that ask it and change it.  A second run against
what the first one left is how the test knows each step asks before it acts.

=cut

use Test::More;
use Capture::Tiny    qw{capture_stdout};
use Test::MockModule qw{strict};
use Test::Fatal      qw{exception};
use Test::Deep       qw{cmp_bag};
use File::Temp       qw{tempdir};
use File::Slurper::Temp();
use File::Which();
use IPC::Run3();
use FindBin;
use FindBin::libs;

## no critic (CompileTime) -- set before anything reads the configuration directory.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

# Loaded so Test::MockModule has a package to attach to.
use Trog::HV::Libvirt();

my $script = "$FindBin::Bin/../bin/runner_account";
require_ok($script) or BAIL_OUT("$script does not load");

my $dir    = tempdir( CLEANUP => 1 );
my $hvconf = "$dir/hypervisors.conf";
File::Slurper::Temp::write_text( $hvconf, "[hv1]\nlibvirt_uri = qemu+ssh://someadmin\@hv.test.test/system\ndhcp_nics = virbr0\nstatic_nics = br0\nip_pool_br0 = 192.0.2.0/28\ngateway_br0 = 192.0.2.1\n" );

my $keyfile = "$dir/operator.pub";

# As long as a real ed25519 key, because a line is matched on its key, and a
# short key is refused for matching half of a file.
File::Slurper::Temp::write_text( $keyfile, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBogusBogusBogusBogusBogusBogusBogusBogus operator\@test.test\n" );

my @create = ( '--hvconf', $hvconf, qw{--hypervisor hv1 --user runner --pool-name runner_disks --pool-path /bogus/vm-disks/runner --quota 500G}, qw{--cores 4 --io-weight 50}, '--authorize', $keyfile );
my @remove = ( '--hvconf', $hvconf, qw{--hypervisor hv1 --user runner --pool-name runner_disks --pool-path /bogus/vm-disks/runner --remove} );

# Where the steps put the limits of the user slice, the bridges and the hook.
my $DROPIN   = '/etc/systemd/system/user-1001.slice.d/50-trog-runner.conf';
my $HELPER   = '/usr/lib/qemu/qemu-bridge-helper';                            ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $ACL      = '/etc/qemu/trog-runner-runner.conf';                           ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $BRIDGES  = '/etc/qemu/bridge.conf';
my $APT_HOOK = '/etc/apt/apt.conf.d/90trog-qemu-bridge-helper';
my $LINGER   = '/var/lib/systemd/linger/runner';
my $FIXED    = '/var/lib/trog-provisioner/guestfs-appliance/README.fixed';

# What the fake hypervisor has.  Each test starts from a fresh one.
sub fresh_state {
    return {
        sudo          => 'Sudo version 1.9.15p5',
        fstype        => { '/bogus/vm-disks' => 'zfs' },
        datasets      => { 'tank/vm-disks'   => { mountpoint => '/bogus/vm-disks' } },
        files         => { $HELPER           => q{}, '/usr/lib/libvirt/libvirt_leaseshelper' => q{} },
        users         => {},
        pools         => {},
        dirs          => {},
        owners        => {},
        caps          => {},
        session_pools => {},
        kvm           => 1,
        apt           => 1,
        guestfs       => 1,
        root          => [],
    };
}

# The dataset whose mountpoint is the longest prefix of $path, as zfs list
# answers for a path.
sub dataset_holding ( $state, $path ) {
    my @holding = sort { length $a <=> length $b } grep { index( "$path/", "$state->{datasets}{$_}{mountpoint}/" ) == 0 } keys %{ $state->{datasets} };
    return $holding[-1] // q{};
}

# What the fake answers to each command it is asked, by the first words of the
# command.  Each answer gets the state and the first quoted argument.
my @ANSWERS = (
    [ 'sudo -V'                                    => sub ( $s, $arg, @ ) { $s->{sudo} } ],
    [ 'command -v qemu-img'                        => sub ( $s, $arg, @ ) { '/usr/bin/qemu-img' } ],
    [ 'command -v libguestfs-make-fixed-appliance' => sub ( $s, $arg, @ ) { $s->{guestfs} ? '/usr/sbin/libguestfs-make-fixed-appliance' : undef } ],
    [ 'mktemp'                                     => sub ( $s, $arg, @ ) { '/tmp/staged' } ],
    [ 'stat -f'                                    => sub ( $s, $arg, @ ) { $s->{fstype}{$arg} } ],
    [ 'zfs list -H -o name'                        => sub ( $s, $arg, @ ) { index( $arg, q{/} ) == 0 ? dataset_holding( $s, $arg ) : exists $s->{datasets}{$arg} ? $arg : undef } ],
    [ 'zfs get -H -o value mountpoint'             => sub ( $s, $arg, @ ) { $s->{datasets}{$arg}{mountpoint} } ],
    [ 'zfs get -H -o value quota'                  => sub ( $s, $arg, @ ) { $s->{datasets}{$arg}{quota} } ],
    [ 'getent passwd'                              => sub ( $s, $arg, @ ) { $s->{users}{$arg} ? "$arg:x:1001:1001::/home/$arg:/bin/sh"             : undef } ],
    [ 'id -nG'                                     => sub ( $s, $arg, @ ) { $s->{users}{$arg} ? join( q{ }, $arg, @{ $s->{users}{$arg}{groups} } ) : undef } ],
    [ 'id -un'                                     => sub ( $s, $arg, @ ) { $s->{operator} // 'someadmin' } ],
    [ 'getent group'                               => sub ( $s, $arg, @ ) { $s->{groups}{$arg} ? "$arg:x:990:" : undef } ],
    [ 'sudo -n stat -c %G:%a'                      => sub ( $s, $arg, @ ) { $s->{stat}{$arg} } ],
    [ 'id -u'                                      => sub ( $s, $arg, @ ) { $s->{users}{$arg}      ? 1001  : undef } ],
    [ 'id -g'                                      => sub ( $s, $arg, @ ) { $s->{users}{$arg}      ? 1001  : undef } ],
    [ 'sudo -n cat'                                => sub ( $s, $arg, @ ) { $s->{unreadable}{$arg} ? undef : $s->{files}{$arg} } ],
    [
        'sudo -n find' => sub ( $s, $arg, $cmd ) {
            my $images = index( $cmd, q{! -name baseimage-*} ) < 0;
            ( grep { $images || !m{/baseimage-[^/]*\z} } @{ $s->{dirs}{$arg} // [] } )[0];
        }
    ],
    [ 'stat -c %U:%a' => sub ( $s, $arg, @ ) { my $o = $s->{owners}{$arg} // return undef; join q{:}, $o->{user} // 'root', $o->{mode} // 755 } ],
    [ 'getcap'        => sub ( $s, $arg, @ ) { $s->{caps}{$arg} ? "$arg cap_net_admin=ep" : undef } ],
    [
        'sudo -n systemd-run' => sub ( $s, $arg, $cmd ) {
            my $pool = $s->{session_pools}{$arg} // return undef;
            return "<pool type='dir'><target><path>$pool->{path}</path></target></pool>" if $cmd =~ m/[ ]pool-dumpxml[ ]/;
            return sprintf "Name:           %s\nState:          %s\nAutostart:      %s\n", $arg, $pool->{running} ? 'running' : 'inactive', $pool->{autostart} ? 'yes' : 'no';
        }
    ],
    [ 'systemctl is-active' => sub ( $s, $arg, $cmd ) { my ($unit) = $cmd =~ m/(\S+)\z/; $s->{users}{runner} && !$s->{stopped}{$unit} ? 'active' : 'inactive' } ],
    [
        'ls -1' => sub ( $s, $arg, @ ) {
            join "\n", map { m{\A\Q$arg\E/([^/]+)\z} ? $1 : () } sort keys %{ $s->{files} };
        }
    ],
);

# What each root command does to the state, by its first words.  Each gets the
# state and the arguments, and returns the exit status.
my @ROOT = (
    [ 'useradd'    => sub ( $s, @a ) { $s->{users}{ $a[-1] } = { groups => [] };        0 } ],
    [ 'usermod'    => sub ( $s, @a ) { push @{ $s->{users}{ $a[-1] }{groups} }, $a[-2]; 0 } ],
    [ 'chown'      => sub ( $s, @a ) { $s->{owners}{ $a[-1] }{user} = $a[-2] =~ s/:\z//r; 0 } ],
    [ 'groupadd'   => sub ( $s, @a ) { $s->{groups}{ $a[-1] } = 1; 0 } ],
    [ 'chmod 0660' => sub ( $s, @a ) { $s->{stat}{$_} =~ s/:\d+\z/:660/ for @a[ 2 .. $#a ]; 0 } ],

    # A file in gone is there for stat and not for chgrp, as a -wal is when
    # the last connection to the database closes in between.  chgrp changes
    # the others, and fails.
    [
        'chgrp' => sub ( $s, @a ) {
            my @gone = grep { $s->{gone}{$_} } @a[ 2 .. $#a ];
            delete @{ $s->{stat} }{@gone};
            $s->{stat}{$_} =~ s/\A[^:]*/$a[1]/ for grep { !$s->{gone}{$_} } @a[ 2 .. $#a ];
            @gone ? 1 : 0;
        }
    ],
    [ 'chmod -R'                => sub ( $s, @a ) { $s->{readable}{ $a[-1] }     = $a[-2];             0 } ],
    [ 'chmod'                   => sub ( $s, @a ) { $s->{owners}{ $a[-1] }{mode} = $a[-2] =~ s/\A0//r; 0 } ],
    [ 'loginctl enable-linger'  => sub ( $s, @a ) { $s->{files}{$LINGER}         = q{};                0 } ],
    [ 'loginctl disable-linger' => sub ( $s, @a ) { delete $s->{files}{$LINGER}; 0 } ],
    [ 'systemctl stop'          => sub ( $s, @a ) { $s->{stopped}{ $a[-1] } = 1; 0 } ],
    [
        'systemd-run' => sub ( $s, @a ) {
            my ($verb) = grep { m/\Apool-/ } @a;
            return 1                                                           if $verb eq 'pool-build';
            return ( $s->{session_pools}{ $a[-4] } = { path => $a[-1] } ) && 0 if $verb eq 'pool-define-as';
            my $pool = $s->{session_pools}{ $a[-1] } // return 1;
            return 1               if $verb eq 'pool-start' && $pool->{running}++;
            $pool->{autostart} = 1 if $verb eq 'pool-autostart';
            return 0;
        }
    ],
    [ 'setcap -r'     => sub ( $s, @a ) { delete $s->{caps}{ $a[-1] }; 0 } ],
    [ 'setcap'        => sub ( $s, @a ) { $s->{caps}{ $a[-1] }            = 1;                                                                                      0 } ],
    [ 'zfs create'    => sub ( $s, @a ) { $s->{datasets}{ $a[-1] }        = { mountpoint => '/bogus/vm-disks/runner', quota => substr( $a[-2], length 'quota=' ) }; 0 } ],
    [ 'zfs set'       => sub ( $s, @a ) { $s->{datasets}{ $a[-1] }{quota} = substr( $a[-2], length 'quota=' );                                                      0 } ],
    [ 'zfs destroy'   => sub ( $s, @a ) { delete $s->{datasets}{ $a[-1] }; 0 } ],
    [ 'visudo'        => sub ( $s, @a ) { $s->{visudo_refuses} ? 1 : 0 } ],
    [ 'rmdir'         => sub ( $s, @a ) { $s->{rmdir}{ $a[-1] } = 1;             0 } ],
    [ 'install -d -g' => sub ( $s, @a ) { $s->{stat}{ $a[-1] }  = "$a[3]:$a[5]"; 0 } ],
    [ 'install -d'    => sub ( $s, @a ) { 0 } ],
    [ 'install'       => sub ( $s, @a ) { $s->{files}{ $a[-1] } = $s->{files}{ $a[-2] }; 0 } ],
    [
        'rm -rf' => sub ( $s, @a ) {
            delete @{ $s->{files} }{ grep { index( $_, "$a[-1]/" ) == 0 } keys %{ $s->{files} } };
            0;
        }
    ],
    [ 'libguestfs-make-fixed-appliance' => sub ( $s, @a ) { $s->{files}{"$a[-1]/README.fixed"} = 'fixed'; 0 } ],
    [ 'rm -f'                           => sub ( $s, @a ) { delete $s->{files}{ $a[-1] };                 0 } ],
    [ 'userdel'                         => sub ( $s, @a ) { delete $s->{users}{ $a[-1] };                 0 } ],
    [ 'systemctl daemon-reload'         => sub ( $s, @a ) { 0 } ],
);

# The first entry of @$table whose words begin $command, or a death that names
# the command, so that a step the fake does not know fails the test.
sub entry_for ( $table, $command ) {
    my ($entry) = grep { index( "$command ", "$_->[0] " ) == 0 } @$table;
    return $entry->[1] // die "the fake hypervisor was not expecting: $command\n";
}

# Runs $code with Trog::HV::Libvirt answering from $state, and returns what
# $code returns.
sub with_hypervisor ( $state, $code ) {
    my $mock = Test::MockModule->new('Trog::HV::Libvirt');

    # capture_quiet and capture_sudo are the methods of Trog::Machine, so the
    # one that the library reaches for is a thin layer over the same answers.
    my $answer = sub ( $hv, @argv ) {

        # A read as root goes through sh, so that the redirect is inside sudo.
        my $cmd = @argv > 4 && "@argv[ 0 .. 3 ]" eq 'sudo -n sh -c' && $argv[4] =~ m/exec[ ]cat/ ? "sudo -n cat $argv[-1]" : "@argv";

        # The first word of the path, or the last argument, as the caller
        # puts what it is asked about last.
        my $arg = $cmd =~ m/\Asudo[ ]-n[ ]find[ ]/ ? $argv[3] : $argv[-1];
        return entry_for( \@ANSWERS, $cmd )->( $state, $arg // q{}, $cmd ) // q{};
    };
    $mock->redefine( capture_cmd => sub ( $hv, @argv ) { $answer->( $hv, @argv ) } );
    $mock->define( capture_quiet => sub ( $hv, @argv ) { $answer->( $hv, @argv ) } );
    $mock->redefine(
        run_sudo => sub ( $hv, @argv ) {
            push @{ $state->{root} }, "@argv";
            return entry_for( \@ROOT, "@argv" )->( $state, @argv );
        }
    );
    $mock->redefine(
        run_cmd => sub ( $hv, @argv ) {
            return $state->{kvm} ? 0 : 1 if "@argv" eq 'test -c /dev/kvm';
            return $state->{apt} ? 0 : 1 if "@argv" eq 'test -d /etc/apt/apt.conf.d';
            my $file = $state->{files}{ $argv[-1] };
            return defined $file           ? 1 : 0 if "@argv[0..4]" eq 'sudo -n test ! -e';
            return ( $file // q{} ) ne q{} ? 0 : 1 if "@argv[0..3]" eq 'sudo -n test -s';
            die "the fake hypervisor was not expecting: @argv\n";
        }
    );
    $mock->redefine(
        write_text => sub ( $hv, $path, $text, %opts ) {
            chomp( $state->{files}{$path} = $text );
            return 1;
        }
    );
    $mock->redefine( file_exists => sub ( $hv, $path ) { exists $state->{files}{$path} ? 1 : 0 } );
    $mock->redefine( remove      => sub ( $hv, $path ) { delete $state->{files}{$path}; 1 } );

    # Without autovivification, so that asking for a pool does not make one.
    $mock->redefine( pool_target => sub ( $hv, $name ) { my $pool = $state->{pools}{$name}; $pool ? $pool->{path} : undef } );
    $mock->redefine(
        define_pool => sub ( $hv, $name, $path, %perm ) {
            $state->{pools}{$name} = { path => $path, %perm, volumes => [] };
            return Test::FakePool->new( $state, $name );
        }
    );
    $mock->redefine( vmm => sub ($hv) { Test::FakeVmm->new($state) } );

    return $code->();
}

{

    package Test::FakePool;
    sub new ( $class, $state, $name ) { return bless { state => $state, name => $name }, $class }
    sub is_active                     { return 1 }
    sub create                        { return 1 }
    sub destroy                       { return 1 }
    sub undefine ($self)              { delete $self->{state}{pools}{ $self->{name} }; return 1 }

    sub list_all_volumes ($self) {
        return map { local ($_) = $_; Test::FakeVolume->new($_) } @{ $self->{state}{pools}{ $self->{name} }{volumes} };
    }

    package Test::FakeVolume;
    sub new      ( $class, $name ) { return bless { name => $name }, $class }
    sub get_name ($self)           { return $self->{name} }

    package Test::FakeVmm;
    sub new                      ( $class, $state ) { return bless { state => $state }, $class }
    sub get_storage_pool_by_name ( $self, $name )   { return Test::FakePool->new( $self->{state}, $name ) }
}

# systemd reads the unit, because a unit that systemd ignores sets no limit.
# Skips where this machine has no systemd-analyze.
sub reads_as_a_slice ($text) {
    my $analyze = File::Which::which('systemd-analyze');
  SKIP: {
        skip 'no systemd-analyze here to read the slice', 1 unless $analyze;
        my $unit = "$dir/user-1001.slice";
        File::Slurper::Temp::write_text( $unit, "$text\n" );
        IPC::Run3::run3( [ $analyze, 'verify', $unit ], \undef, \my $out, \my $err );
        is( $? >> 8, 0, 'systemd-analyze verify takes the slice' ) or diag $out, $err;
    }
    return;
}

sub run_tool ( $state, @args ) {
    my $rc;
    my $said = with_hypervisor(
        $state,
        sub {
            capture_stdout { $rc = Trog::Bin::RunnerAccount::main(@args) }
        }
    );
    return ( $rc, $said );
}

subtest 'the plan refuses what a step would read as syntax' => sub {
    my %ok   = ( user => 'runner', pool_name => 'runner_disks', pool_path => '/bogus/vm-disks/runner', quota => '500G' );
    my $plan = sub (%args) { Trog::HV::Libvirt->runner_account_plan( %ok, %args ) };

    like( exception { $plan->( user      => 'Run ner' ) },       qr/not[ ]a[ ]name[ ]useradd[ ]takes/, 'a user useradd would refuse' );
    like( exception { $plan->( pool_path => '/bogus/../etc' ) }, qr/absolute[ ]path/,                  'a pool path that climbs out' );
    like( exception { $plan->( pool_path => 'relative/dir' ) },  qr/absolute[ ]path/,                  'a relative pool path' );
    like( exception { $plan->( quota     => 'lots' ) },          qr/not[ ]a[ ]size/,                   'a quota zfs cannot read' );
    like( exception { $plan->( cores     => 0 ) },               qr/1[ ]or[ ]more/,                    'no CPU at all' );
    like( exception { $plan->( cores     => '4c' ) },            qr/number[ ]of[ ]cores/,              'cores that are not a number' );
    like( exception { $plan->( cores     => 0.5 ) },             qr/whole[ ]number/,                   'a part of a core' );
    is( $plan->( cores => 1 )->{cores}, 1, 'and one core is the least' );
    like( exception { $plan->( io_weight => 0 ) },     qr/from[ ]1[ ]to[ ]10000/, 'an IOWeight systemd refuses' );
    like( exception { $plan->( pool_name => undef ) }, qr/needs[ ]a[ ]pool_name/, 'and an account with no pool' );
};

subtest 'cores is what the user slice gets' => sub {
    my $state = fresh_state();
    run_tool( $state, ( grep { $_ ne '--cores' && $_ ne '4' } @create ), '--cores', 32 );
    my $dropin = $state->{files}{$DROPIN} // q{};
    like( $dropin, qr/^CPUQuota=3200%$/m, '32 cores of the host, in the slice of the uid of the account' );
    reads_as_a_slice($dropin);

    $state = fresh_state();
    my %limit = map { $_ => 1 } qw{--cores 4 --io-weight 50};
    run_tool( $state, grep { !$limit{$_} } @create );
    ok( !exists $state->{files}{$DROPIN}, 'and no drop-in without a limit to put in it' );
};

subtest 'without libguestfs there is no appliance to build' => sub {
    my $state = fresh_state();
    $state->{guestfs} = 0;

    my ($rc) = run_tool( $state, @create );
    is( $rc, 0, 'the account is still made' );
    ok( !exists $state->{files}{$FIXED}, 'with no appliance' );
    is( ( grep { index( $_, 'guestfs' ) >= 0 } @{ $state->{root} } ), 0, 'and nothing of libguestfs ran as root' );
};

subtest 'a dry run asks, says, and changes nothing' => sub {
    my $state = fresh_state();

    my ( $rc, $said ) = run_tool( $state, @create, q{--dryrun} );
    is( $rc, 0, 'it exits 0' );
    is_deeply( $state->{root}, [], 'and runs nothing as root' );
    like( $said, qr/would[ ]make[ ]the[ ]user[ ]runner/,                        'it says it would make the user' );
    like( $said, qr{would[ ]make[ ]the[ ]ZFS[ ]dataset[ ]tank/vm-disks/runner}, 'and the dataset, a child of the one on the parent directory' );
    like( $said, qr/Nothing[ ]changed:[ ]15[ ]step/,                            'and counts every step' );
};

subtest 'a run makes the account, and a second run finds nothing to do' => sub {
    my $state = fresh_state();

    my ( $rc, $said ) = run_tool( $state, @create );
    is( $rc, 0, 'it exits 0' );
    is_deeply( $state->{users}{runner}{groups}, ['kvm'], 'the user exists, in the kvm group, and not in the libvirt group' );
    like( $state->{files}{'/home/runner/.ssh/authorized_keys'}, qr/operator\@test[.]test/, 'the key of --authorize can log in as it' );
    is( $state->{datasets}{'tank/vm-disks/runner'}{quota}, '500G', 'the dataset has the quota' );
    is_deeply( $state->{owners}{'/bogus/vm-disks/runner'}, { user => 'runner', mode => 700 },                                                      'and belongs to the user alone' );
    is_deeply( $state->{pools},                            {},                                                                                     'and no pool of the system daemon' );
    is_deeply( $state->{session_pools},                    { runner_disks => { path => '/bogus/vm-disks/runner', running => 1, autostart => 1 } }, 'but a pool in the session of the user, running and started with it, which placement asks for its free space' );
    my ($defined) = grep { index( $_, 'pool-define-as' ) >= 0 } @{ $state->{root} };
    like( $defined, qr{\Asystemd-run[ ]},                         'defined through systemd-run' );
    like( $defined, qr{[ ]--machine=runner\@[.]host[ ]--user[ ]}, 'as the user, in its own systemd manager' );
    ok( exists $state->{files}{$LINGER}, 'the user lingers, so its guests outlive the login that started them' );

    my $dropin = $state->{files}{$DROPIN};
    like( $dropin, qr/CPUQuota=400%\nIOWeight=50/, 'the user slice has the caps' );
    reads_as_a_slice($dropin);

    is( $state->{files}{$ACL}, "allow virbr0", 'the user may join the bridge of the leases, and not the static bridge of the block that makes the account' );
    like( $state->{files}{$BRIDGES}, qr{^include[ ]\Q$ACL\E$}m, 'which bridge.conf includes' );
    ok( $state->{caps}{$HELPER}, 'the bridge helper has the capability to add a tap device to a bridge' );
    like( $state->{files}{$APT_HOOK}, qr{setcap[ ]cap_net_admin\+ep[ ]\Q$HELPER\E}, 'and an apt hook gives it back after an upgrade' );
    ok( exists $state->{files}{$FIXED}, 'the fixed appliance of libguestfs is built, which the user reads the disks of its guests with' );
    is( $state->{readable}{ File::Basename::dirname($FIXED) }, 'a+rX', 'and every user may read it, its kernel too' );

    my $grant = $state->{files}{'/etc/sudoers.d/90-trog-runner-runner'};
    like( $grant, qr/^runner[ ]ALL=\(root\)[ ]NOPASSWD:/m, 'the grant for the user is installed' );

    my @order       = map  { m/\A(\S+(?:[ ]\S+)?)/ ? $1 : $_ } @{ $state->{root} };
    my ($checked)   = grep { $order[$_]         =~ m/\Avisudo/ } 0 .. $#order;
    my ($installed) = grep { $state->{root}[$_] =~ m{sudoers[.]d} } 0 .. $#order;
    ok( defined $checked && $checked < $installed, 'visudo checks the file before it is installed' );

    $state->{root} = [];
    ( $rc, $said ) = run_tool( $state, @create );
    is_deeply( $state->{root}, [], 'the second run runs nothing as root' );
    like( $said, qr/Done:[ ]0[ ]step/,                                            'and says so' );
    like( $said, qr{libvirt_uri:[ ]qemu\+ssh://runner\@hv[.]test[.]test/session}, 'it prints the hypervisors entry, with the account and its session in the URI' );
    unlike( $said, qr/partition/, 'and no partition, which a session cannot have' );
    my ($account) = $said =~ m/^[ ]+account:\n((?:[ ]+\w+:[^\n]*\n)+)/m;
    cmp_bag( [ map { s/\A\s+//r } split m/\n/, $account // q{} ], [ 'quota: 500G', 'cores: 4', 'io_weight: 50' ], 'and the account block that makes bin/provision keep it so' );

    # A changed quota is one step, not a rebuild.
    $state->{root} = [];
    run_tool( $state, map { $_ eq '500G' ? '1T' : $_ } @create );
    is_deeply( $state->{root}, ['zfs set quota=1T tank/vm-disks/runner'], 'a new quota sets the quota, and nothing else' );
};

subtest '--bridge gives the account those bridges, and takes away the others' => sub {
    my $state = fresh_state();
    $state->{files}{$ACL} = "allow virbr0\nallow br0";

    my ( $rc, $said ) = run_tool( $state, @create, qw{--bridge virbr0 --bridge virbr1} );
    is( $rc,                   0,                            'it exits 0' ) or diag $said;
    is( $state->{files}{$ACL}, "allow virbr0\nallow virbr1", 'the file holds the bridges given, and not the bridge that it allowed before' );

    like( exception { run_tool( $state, @create, qw{--bridge br/0} ) }, qr{bridge[ ]'br/0'[ ]is[ ]not[ ]the[ ]name[ ]of[ ]a[ ]link}, 'and a bridge that is not the name of a link is refused' );
};

subtest 'it refuses a hypervisor that cannot hold the account' => sub {
    my $state = fresh_state();

    $state->{sudo} = 'Sudo version 1.9.9';
    like( exception { run_tool( $state, @create ) }, qr/older[ ]than[ ]1[.]9[.]10/, 'a sudo that cannot read the patterns of the grant' );
    $state->{sudo} = 'Sudo version 1.9.15p5';

    $state->{kvm} = 0;
    like( exception { run_tool( $state, @create ) }, qr{no[ ]/dev/kvm}, 'a host without KVM' );
    $state->{kvm} = 1;

    delete $state->{files}{$HELPER};
    like( exception { run_tool( $state, @create ) }, qr/no[ ]qemu-bridge-helper/, 'a host without the bridge helper, which puts a guest of a session on a bridge' );
    $state->{files}{$HELPER} = q{};

    $state->{apt} = 0;
    like( exception { run_tool( $state, @create ) }, qr/after[ ]a[ ]package[ ]upgrade/, 'a host with no apt to hook, where an upgrade drops the capability' );
    $state->{apt} = 1;

    $state->{fstype}{'/bogus/vm-disks'} = 'xfs';
    my $error = exception { run_tool( $state, @create ) };
    like( $error, qr/only[ ]on[ ]ZFS/, 'a pool that is not on ZFS' );
    like( $error, qr/xfs_quota/,       'with the advice of note_pool_quota for that filesystem' );
    $state->{fstype}{'/bogus/vm-disks'} = 'zfs';

    $state->{datasets}{'tank/vm-disks'}{mountpoint} = '/bogus';
    like( exception { run_tool( $state, @create ) }, qr/would[ ]not[ ]mount[ ]at/, 'a parent directory that is not where a dataset is mounted' );
    $state->{datasets}{'tank/vm-disks'}{mountpoint} = '/bogus/vm-disks';

    is_deeply( $state->{root}, [], 'and each refusal comes before anything changes' );

    $state->{session_pools}{runner_disks} = { path => '/bogus/elsewhere' };
    like( exception { run_tool( $state, @create ) }, qr/already[ ]has[ ]a[ ]pool[ ]runner_disks[ ]at/, 'and a pool name that the session already has somewhere else' );
    is( $state->{session_pools}{runner_disks}{path}, '/bogus/elsewhere', 'which it leaves alone' );
};

subtest 'a pool that the session marked running by itself is finished, not built again' => sub {
    my $state = fresh_state();
    $state->{session_pools}{runner_disks} = { path => '/bogus/vm-disks/runner', running => 1 };

    my ($rc) = run_tool( $state, @create );
    is( $rc, 0, 'it exits 0' );
    ok( $state->{session_pools}{runner_disks}{autostart}, 'with the autostart that a run which stopped before it never set' );
    is_deeply( [ grep { m/pool-(?:define-as|build|start)/ } @{ $state->{root} } ], [], 'and without a define, a build or a start, which a running pool refuses' );
};

subtest 'a grant visudo refuses is not installed' => sub {
    my $state = fresh_state();
    $state->{visudo_refuses} = 1;

    like( exception { run_tool( $state, @create ) }, qr/visudo[ ]refused/, 'it dies' );
    ok( !exists $state->{files}{'/etc/sudoers.d/90-trog-runner-runner'}, 'with nothing in sudoers.d' );
    ok( !exists $state->{files}{'/tmp/staged'},                          'and the staged copy removed' );
};

subtest 'with an ip_db, the account and the operator both write the database of the hypervisor' => sub {
    my $conf = "$dir/hypervisors-ip-db.conf";
    File::Slurper::Temp::write_text( $conf, File::Slurper::read_text($hvconf) . "ip_db = /bogus/ippool/ips.db\n" );
    my @args  = map { $_ eq $hvconf ? $conf : $_ } @create;
    my $group = $Trog::HV::Libvirt::IP_DB_GROUP;

    my $state = fresh_state();
    $state->{users}{someadmin} = { groups => [] };
    $state->{stat} = { '/bogus/ippool' => 'someadmin:750', '/bogus/ippool/ips.db' => 'someadmin:644', '/bogus/ippool/ips.db-wal' => 'someadmin:644' };

    my ($rc) = run_tool( $state, @args );
    is( $rc, 0, 'it exits 0' );
    ok( $state->{groups}{$group}, "the group $group is made" );
    is_deeply( $state->{users}{runner}{groups},    [ 'kvm', $group ], 'the account is in it' );
    is_deeply( $state->{users}{someadmin}{groups}, [$group],          'and so is the account that provisions here, which writes the same database' );
    is( $state->{stat}{'/bogus/ippool'}, "$group:2775", 'the directory gets the group, and a file made in it gets it too' );
    is_deeply(
        [ @{ $state->{stat} }{qw{/bogus/ippool/ips.db /bogus/ippool/ips.db-wal}} ],
        [ "$group:660", "$group:660" ],
        'the database and its -wal get the group, with a mode that it can write'
    );
    ok( !exists $state->{stat}{'/bogus/ippool/ips.db-shm'}, 'and a file that is not there is not made' );

    $state->{root} = [];
    run_tool( $state, @args );
    is_deeply( $state->{root}, [], 'a second run finds nothing to do' );
};

subtest 'a -wal that goes while the step runs does not stop it' => sub {
    my $conf = "$dir/hypervisors-ip-db-gone.conf";
    File::Slurper::Temp::write_text( $conf, File::Slurper::read_text($hvconf) . "ip_db = /bogus/ippool/ips.db\n" );
    my @args = map { $_ eq $hvconf ? $conf : $_ } @create;

    my $state = fresh_state();
    $state->{users}{someadmin} = { groups                     => [] };
    $state->{stat}             = { '/bogus/ippool'            => 'someadmin:750', '/bogus/ippool/ips.db' => 'someadmin:644', '/bogus/ippool/ips.db-wal' => 'someadmin:644' };
    $state->{gone}             = { '/bogus/ippool/ips.db-wal' => 1 };

    my ($rc) = run_tool( $state, @args );
    is( $rc,                                    0,                                     'it exits 0' );
    is( $state->{stat}{'/bogus/ippool/ips.db'}, "$Trog::HV::Libvirt::IP_DB_GROUP:660", 'and the database still gets the group and the mode' );
};

subtest 'remove takes it all away, and not the disks of guests' => sub {
    my $state = fresh_state();
    run_tool( $state, @create );

    $state->{dirs}{'/bogus/vm-disks/runner'} = [ '/bogus/vm-disks/runner/baseimage-noble.img-f4d6c0a4a56d', '/bogus/vm-disks/runner/left-behind.qcow2' ];
    $state->{root} = [];
    like( exception { run_tool( $state, @remove ) }, qr/still[ ]holds[ ]\/bogus\/vm-disks\/runner\/left-behind/, 'a disk in the directory of the pool stops the removal' );
    is_deeply( $state->{root}, [], 'before it changes anything, so the account stays whole, with its grant and its slice' );
    ok( exists $state->{datasets}{'tank/vm-disks/runner'}, 'and the dataset is still there' );

    $state->{dirs}{'/bogus/vm-disks/runner'} = ['/bogus/vm-disks/runner/baseimage-noble.img-f4d6c0a4a56d'];
    my ($rc) = run_tool( $state, @remove );
    is( $rc, 0, 'one that holds only a base image goes, because that is a download and not the disk of a guest' );
    ok( !exists $state->{files}{'/etc/sudoers.d/90-trog-runner-runner'}, 'with the grant' );
    ok( !exists $state->{files}{$DROPIN},                                'the limits of the slice' );
    ok( $state->{rmdir}{'/etc/systemd/system/user-1001.slice.d'},        'and their directory, when nothing else is in it' );
    ok( !exists $state->{files}{$ACL},                                   'the bridges' );
    unlike( $state->{files}{$BRIDGES}, qr/trog-runner-runner/, 'and their line in bridge.conf' );
    ok( !$state->{caps}{$HELPER},                           'the capability of the bridge helper, which no other account needs' );
    ok( !exists $state->{files}{$APT_HOOK},                 'and its hook' );
    ok( !exists $state->{files}{$FIXED},                    'the fixed appliance of libguestfs, which no other account needs' );
    ok( !exists $state->{files}{$LINGER},                   'the lingering' );
    ok( $state->{stopped}{'user-1001.slice'},               'every process of the account, by its slice, before userdel, which refuses a user with a process' );
    ok( !exists $state->{datasets}{'tank/vm-disks/runner'}, 'the dataset' );
    ok( !exists $state->{users}{runner},                    'and the user, with the session of libvirt in its home' );

    $state->{root} = [];
    run_tool( $state, @remove );
    is_deeply( $state->{root}, [], 'and a second removal has nothing to do' );
};

subtest 'the bridge helper keeps its capability while another account needs it' => sub {
    my $state = fresh_state();
    run_tool( $state, @create );
    $state->{files}{'/etc/qemu/trog-runner-other.conf'} = 'allow virbr0';

    run_tool( $state, @remove );
    ok( !exists $state->{files}{$ACL},     'the bridges of this account go' );
    ok( $state->{caps}{$HELPER},           'and the capability stays for the other one' );
    ok( exists $state->{files}{$APT_HOOK}, 'with its hook' );
    ok( exists $state->{files}{$FIXED},    'and so does the fixed appliance of libguestfs' );
};

subtest 'bridge.conf keeps the lines of others, and is not rewritten from a failed read' => sub {
    my $state = fresh_state();
    $state->{files}{$BRIDGES} = "allow virbr0\ninclude /etc/qemu/someone-else.conf";

    run_tool( $state, @create );
    is( $state->{files}{$BRIDGES}, "allow virbr0\ninclude /etc/qemu/someone-else.conf\ninclude $ACL", 'the include goes after the lines that were there' );
    run_tool( $state, @remove );
    is( $state->{files}{$BRIDGES}, "allow virbr0\ninclude /etc/qemu/someone-else.conf", 'and the removal takes out only the include' );

    $state->{unreadable}{$BRIDGES} = 1;
    like( exception { run_tool( $state, @create ) }, qr/refusing[ ]to[ ]rewrite[ ]it[ ]blind/, 'a bridge.conf that could not be read is not rewritten' );
    is( $state->{files}{$BRIDGES}, "allow virbr0\ninclude /etc/qemu/someone-else.conf", 'and keeps every line in it' );

    delete $state->{unreadable}{$BRIDGES};
    run_tool( $state, @create );
    $state->{unreadable}{$BRIDGES} = 1;
    run_tool( $state, @remove );
    is( $state->{files}{$BRIDGES}, "allow virbr0\ninclude /etc/qemu/someone-else.conf\ninclude $ACL", 'nor by the removal' );
};

subtest 'the key of a runner replaces its old line, and comes out again' => sub {
    my $state = fresh_state();
    run_tool( $state, @create );

    my $material = 'AAAAC3NzaC1lZDI1NTE5AAAAIRunnerRunnerRunnerRunnerRunnerRunnerRunner';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $file     = '/home/runner/.ssh/authorized_keys';

    # The fake keeps a file without its last newline, as write_text gets it.
    $state->{files}{$file} .= "\nssh-ed25519 $material trog-provisioner runner vm.test.test";

    my $hv   = Trog::Hypervisors->load($hvconf)->hypervisor('hv1');
    my $line = qq{from="192.0.2.9" ssh-ed25519 $material trog-provisioner runner vm.test.test};
    with_hypervisor(
        $state,
        sub {
            my ($let_in) = $hv->runner_key_steps( 'runner', $line );
            ok( !$let_in->{done}->(), 'a line of the key without the from= of this provision is not the line' );
            $let_in->{do}->();
            ok( $let_in->{done}->(), 'and after the action it is' );
        }
    );
    my @lines = grep { index( $_, $material ) >= 0 } split m/\n/, $state->{files}{$file};
    is_deeply( \@lines, [$line], 'one line with the key, the new one, because sshd takes the first that matches' );
    like( $state->{files}{$file}, qr/operator\@test[.]test/, 'and the other keys stay' );

    with_hypervisor(
        $state,
        sub {
            for my $item ( $hv->runner_key_removal_steps( 'runner', $material ) ) { $item->{do}->(); }
        }
    );
    unlike( $state->{files}{$file}, qr/\Q$material\E/, 'the removal takes it out' );
    like( $state->{files}{$file}, qr/operator\@test[.]test/, 'and only it' );

    like( exception { $hv->runner_key_removal_steps( 'runner', 'short' ) }, qr/does[ ]not[ ]look[ ]like[ ]a[ ]key/, 'a short key, which matches half a file, is refused' );

    # A read that comes back empty from a file with keys in it.
    my $before = $state->{files}{$file};
    $state->{unreadable}{$file} = 1;
    like(
        exception {
            with_hypervisor(
                $state,
                sub {
                    for my $item ( $hv->runner_key_steps( 'runner', $line ) ) { $item->{do}->(); }
                }
            )
        },
        qr/refusing[ ]to[ ]rewrite[ ]it[ ]blind/,
        'a file that could not be read is not rewritten'
    );
    is( $state->{files}{$file}, $before, 'and keeps every key in it' );
};

done_testing();

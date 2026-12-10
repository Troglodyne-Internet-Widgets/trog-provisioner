#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-trogrunner.t - a guest that can build guests: what it is
handed, what it must never be handed, and what it does with no checkout

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use File::Path();
use File::Slurper();
use File::Slurper::Temp();
use File::Temp();
use File::Which();
use IPC::Run3();
use FindBin();
use FindBin::libs;
use Provisioner::Utils();
use YAML::XS();

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();
use Trog::Hypervisors();

# These patterns quotemeta a literal on purpose: a fixture string this test
# wrote itself, full of dots and slashes that would otherwise need escaping one
# at a time.  The policy is about production code, where a \Q...\E round
# anything but an interpolated value is usually an accident.
## no critic (RegularExpressions::PreventUselessMetacharacterEscapes)

my $DOMAIN  = 'runner.test.test';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $INSTALL = '/opt/domains';        ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

sub built {
    my (%extra) = @_;

    # The fleet of bin/new_config --hvconf, which goes to the constructor.
    my $hvconf = delete $extra{hvconf};
    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'trogrunner', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
        ( defined $hvconf ? ( hvconf => $hvconf ) : () ),
    );

    my %vars = (
        domain      => $DOMAIN,
        install_dir => $INSTALL,
        script_dir  => '/root/bin',
        admin_user  => 'someadmin',
        admin_email => 'someadmin@test.test',
        admin_keys  => ['ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAtheadminkey someadmin'],
        main_ip     => '192.0.2.50',
        resolvers   => [ '192.0.2.53', '1.1.1.1' ],
        %extra,
    );

    $recipe->generate_files( $dir, %vars );
    return ( $dir, $recipe, \%vars );
}

sub slurp { my ( $dir, $file ) = @_; return File::Slurper::read_text("$dir/$file") }

my %HYPERVISORS = (
    hv1 => {
        libvirt_uri => 'qemu+ssh://runner@hv1.test.test:2222/system',
        resolvers   => [ '192.0.2.254', '9.9.9.9' ],
        dhcp_nics   => ['virbr0'],
        static_nics => ['br0'],
        gateway_br0 => '192.0.2.254',
        prefix_br0  => 24,
        ip_pool_br0 => ['192.0.2.64/27'],
        pool_path   => '/srv/vm-disks/runner',
        pool_name   => 'runner_disks',
        partition   => '/machine/runner',
        ip_db       => '/var/lib/trog-provisioner/ips.db',
        ip_perl     => '/opt/perl5/current/bin/perl',
    },
);

# The entry of hv1 for an account, which builds in a session of its own, and so
# has no partition.
my %SESSION = ( %{ $HYPERVISORS{hv1} }, libvirt_uri => 'qemu+ssh://runner@hv1.test.test:2222/session' );
delete $SESSION{partition};

subtest 'what the runner configures its own guests with' => sub {
    my ($dir) = built(
        config  => { transfer_user => 'fetcher' },
        recipes => { 'g.test.test' => { _global => { aliases => ['www.test.test'] } } },
    );
    my $said   = YAML::XS::Load( slurp( $dir, 'trogrunner.recipes.yaml' ) );
    my $global = $said->{_base}{_global};

    is( $global->{transfer_user}, 'fetcher', 'the account that the guests fetch as' );
    is_deeply( $said->{'g.test.test'}{_global}{aliases}, ['www.test.test'], 'and a domain of the runner keeps the aliases it was written with' );

    # The runner administers what it builds as whoever administers it, which is
    # what _global already says about this guest -- so nobody has to write it
    # down twice.
    is( $global->{admin_user},  'someadmin',           'the admin comes from the guest own' );
    is( $global->{admin_email}, 'someadmin@test.test', 'and so does the address' );
};

subtest 'the account that the guests of the runner fetch as' => sub {
    my ( undef, $recipe, $vars ) = built( user => 'svc' );
    my %got = $recipe->validate(%$vars);
    is( $got{transfer_account}, 'svc', 'with nothing named, the service user, which provisions' );

    %got = $recipe->validate( %$vars, provision_user => 'agent' );
    is( $got{transfer_account}, 'agent', 'the provisioning account, when another is named' );

    %got = $recipe->validate( %$vars, provision_user => 'agent', config => { transfer_user => 'fetcher' } );
    is( $got{transfer_account}, 'fetcher', 'and the transfer_user of config over both' );

    # What the postrun runs: the script, and the account.  A recipe each,
    # because a recipe validates its options once.
    my $setup = sub (%over) {
        my ( undef, $fresh, $fresh_vars ) = built( user => 'svc', %over );
        my ($line) = grep { index( $_, 'queue_postrun_task' ) >= 0 && index( $_, 'setup_transfer_user' ) >= 0 } split /\n/, $fresh->render(%$fresh_vars);
        return $line // q{};
    };
    like( $setup->(), qr/--give-shell[ ]'svc'[ ]'svc'\z/, 'the service user, which is made with nologin, is given a shell, so that the defaults work' );
    unlike( $setup->( provision_user => 'agent' ),                                           qr/--give-shell/, 'and another provisioning account keeps the shell that it has' );
    unlike( $setup->( provision_user => 'agent', config => { transfer_user => 'fetcher' } ), qr/--give-shell/, 'and so does a named transfer account' );

    unlike( $setup->(), qr/TROG_GUEST_KEYS/, 'with no directory of guest keys named, the script keeps its own' );
    my $keys = qr{'TROG_GUEST_KEYS=/bogus/shared/guest-keys'};
    my $env  = qr{queue_postrun_task[ ]env[ ]$keys};
    like( $setup->( config => { guest_keys => '/bogus/shared/guest-keys' } ),                 qr{$env[ ]\S+/setup_transfer_user[ ]}, 'and a directory on a share is the one that it sets up' );
    like( exception { built( user => 'svc', config => { guest_keys => '/bogus/a space' } ) }, qr{/config/guest_keys},                'which a line of sshd must be able to hold' );
};

subtest 'the directory of guest keys reaches the settings of the runner' => sub {
    my ($dir) = built( config => { guest_keys => '/bogus/shared/guest-keys' } );
    my $said = YAML::XS::Load( slurp( $dir, 'trogrunner.recipes.yaml' ) );
    is( $said->{_base}{_global}{guest_keys}, '/bogus/shared/guest-keys', 'so that bin/provision on the runner writes the keys where the sshd of the share reads them' );

    ($dir) = built();
    $said = YAML::XS::Load( slurp( $dir, 'trogrunner.recipes.yaml' ) );
    ok( !exists $said->{_base}{_global}{guest_keys}, 'and with none named, the runner keeps the default of the installation' );
};

subtest 'a runner told nothing at all can still build a guest' => sub {

    # bin/new_config refuses to generate anything for a domain unless all of
    # these are set, so a default that comes out empty is a runner that cannot
    # do the one thing it exists for.  Measured on a guest: two of them did.
    my ($dir) = built();
    my $global = YAML::XS::Load( slurp( $dir, 'trogrunner.recipes.yaml' ) )->{_base}{_global};

    foreach my $required (qw{basedir admin_user admin_gecos admin_email}) {
        ok( defined $global->{$required} && $global->{$required} ne q{}, "$required is not empty" )
          or diag 'bin/new_config on the runner would refuse it: the settings of this installation are not valid';
    }

    # The keys are a file of their own, and an empty one is the same failure in
    # different clothes: a runner that builds guests nobody can log in to.
    like( slurp( $dir, 'trogrunner.admin_authorized_keys' ), qr/\Assh-/, 'and the administrator keys came down with it' );
};

subtest 'a secret in the runner recipes never becomes a password in a file' => sub {

    # bin/new_config resolves every secret: in the whole configuration before a
    # recipe is built, so a secret: written in here would arrive resolved and be
    # dumped into recipes.yaml, into data.tar.gz and into every backup taken of
    # this domain.  store: is what passes through untouched.
    my ($dir) = built(
        recipes => {
            'g.test.test' => {
                nginx => { cert_password => 'store:g.test.test/tls/password' },
                mail  => { names         => { someuser => { password => 'store:mail/someuser/password' } } },
            },
        },
    );

    my $yaml = slurp( $dir, 'trogrunner.recipes.yaml' );
    ok( index( $yaml, 'secret:g.test.test/tls/password' ) >= 0, 'store: comes back out as secret:' )  or diag $yaml;
    ok( index( $yaml, 'secret:mail/someuser/password' ) >= 0,   'however deep it was nested' )        or diag $yaml;
    ok( index( $yaml, 'store:' ) < 0,                           'and nothing is left saying store:' ) or diag $yaml;

    # What the runner gets is a reference, exactly as a hand-written
    # recipes.yaml would hold -- so nothing here is a password even though
    # Trog::Secrets would have resolved one had it been spelled the usual way.
    my $refs = grep { index( $_, 'secret:' ) >= 0 } split( m/\n/, $yaml );
    is( $refs, 2, 'both of them, and nothing else that could be a value' );
};

subtest 'a hypervisor block is written whole, and taken apart for ssh' => sub {
    my ( $dir, $recipe, $vars ) = built( hypervisors => \%HYPERVISORS, hypervisor_access => 'least' );
    my $conf = slurp( $dir, 'trogrunner.hypervisors.conf' );

    like( $conf, qr/^\[hv1\]\nlibvirt_uri[ ]=[ ]/m, 'one block per hypervisor, which names its URI first' );
    my $hv1 = Trog::Hypervisors->load("$dir/trogrunner.hypervisors.conf")->hypervisor('hv1');
    is_deeply( [ $hv1->configured_resolvers ], [ '192.0.2.254', '9.9.9.9' ], 'with the resolvers that the runner reads back' );
    is_deeply( [ $hv1->nic_bridges ],          [qw{virbr0 br0}],             'the adapters of its guests' );
    is( $hv1->nic_gateway('br0'), '192.0.2.254', 'the gateway of the static one' );
    is_deeply( $hv1->nic_pool('br0'), { cidr => ['192.0.2.64/27'] }, 'and its pool, without the addresses it did not name' );
    like( $conf, qr/^pool_path\s+=[ ]\/srv\/vm-disks\/runner$/m, 'the pool it is confined to' );
    like( $conf, qr/^pool_name\s+=[ ]runner_disks$/m,            'named as well as pathed, or libvirt ignores the path' );
    like( $conf, qr/^partition\s+=[ ]\/machine\/runner$/m,       'and the slice its guests land in' );
    is( $hv1->ip_db,   '/var/lib/trog-provisioner/ips.db', 'the address database on the hypervisor, as the runner reads it' );
    is( $hv1->ip_perl, '/opt/perl5/current/bin/perl',      'and the perl that opens it there' );

    # Provisioner::IPPool refuses this block on the runner, at its first
    # address, so it is refused here.
    my %no_db = %{ $HYPERVISORS{hv1} };
    delete $no_db{ip_db};
    like( exception { built( hypervisors => { hv1 => \%no_db } ) }, qr/hv1.*needs[ ]an[ ]ip_db/, 'a remote one with static adapters and no ip_db is refused' );
    delete @no_db{qw{static_nics gateway_br0 prefix_br0 ip_pool_br0}};
    ok( built( hypervisors => { hv1 => \%no_db } ), 'and one with no static adapter needs none' );

    # A rebuild restores the hypervisors.conf of the operator, which the
    # install above leaves alone.  t/hypervisors_conf_add.t says what the
    # script changes in it.
    my $script    = qr{/root/bin/hypervisors_conf_add};
    my $installed = qr{'\Q$INSTALL/$DOMAIN\E/etc/trog-provisioner/hypervisors[.]conf'};
    my $rendered  = qr{trogrunner[.]hypervisors[.]conf};
    like(
        $recipe->render(%$vars),
        qr{^$script[ ]$installed[ ]$rendered[ ]ip_db[ ]ip_perl$}m,
        'the keys of the address database still reach a configuration that is there'
    );

    # Read back as the runner reads it, so the key is one the runner takes.
    my ($budgeted) = built( hypervisors => { hv1 => { %{ $HYPERVISORS{hv1} }, max_memory => 131_072 } }, hypervisor_access => 'least' );
    my $runner_hv = Trog::Hypervisors->load("$budgeted/trogrunner.hypervisors.conf")->hypervisor('hv1');
    is( $runner_hv->max_memory, 131_072, 'the memory budget of the partition reaches the hypervisor of the runner' );

    # Not for the fleet file -- for ssh-keyscan.  libvirt's qemu+ssh transport
    # verifies host keys where Net::OpenSSH::More does not, so an unseeded
    # known_hosts is a hypervisor that refuses on first contact while a plain
    # ssh to the same machine works.
    my %got = $recipe->validate(%$vars);
    is( $got{hypervisors}{hv1}{ssh_host}, 'hv1.test.test', 'the host out of the URI' );
    is( $got{hypervisors}{hv1}{ssh_user}, 'runner',        'the user' );
    is( $got{hypervisors}{hv1}{ssh_port}, 2222,            'and the port, when it is not 22' );

};

subtest 'a block of the runner takes what it leaves out from the block of the fleet' => sub {
    my $fleet_conf = Trog::Hypervisors::Config->default_path;
    my $fleet      = <<~'CONF';
        [hv1]
        libvirt_uri    = qemu+ssh://root@hv1.test.test/system
        resolvers      = 192.0.2.254, 9.9.9.9
        dhcp_nics      = virbr0
        static_nics    = br0, virbr1
        gateway_br0    = 192.0.2.254
        prefix_br0     = 24
        ip_pool_br0    = 192.0.2.64/27
        ip_pool_virbr1 = 10.9.0.128/25
        prefix_virbr1  = 25
        partition      = /machine/fleet
        reserve_memory = 8192
        reserve_cpus   = 2
        ip_db          = /var/lib/trog-provisioner/ips.db
        network        = guests
        transfer_ip    = 192.0.2.9
        CONF
    File::Slurper::Temp::write_text( $fleet_conf, $fleet );

    my %runner = (
        libvirt_uri    => 'qemu+ssh://runner@hv1.test.test:2222/system',
        static_nics    => ['br0'],
        partition      => '/machine/runner',
        reserve_memory => undef,
    );
    my ($dir) = built( hypervisors => { hv1 => \%runner } );
    my $conf  = slurp( $dir, 'trogrunner.hypervisors.conf' );
    my $hv1   = Trog::Hypervisors->load("$dir/trogrunner.hypervisors.conf")->hypervisor('hv1');

    is( $hv1->uri,       $runner{libvirt_uri}, 'a key that the runner names is its own' );
    is( $hv1->partition, '/machine/runner',    'also where the fleet names another' );
    is_deeply( [ $hv1->configured_resolvers ], [ '192.0.2.254', '9.9.9.9' ], 'a required key that it leaves out comes from the fleet' );
    is( $hv1->ip_db, '/var/lib/trog-provisioner/ips.db', 'and so does the address database' );
    like( $conf, qr/^reserve_cpus\s+=[ ]2$/m, 'and the reserve of the host' );
    is_deeply( $hv1->nic_pool('br0'), { cidr => ['192.0.2.64/27'] }, 'the pool of an adapter that it uses, a list although the fleet gives one value' );
    is_deeply( [ $hv1->static_nics ], ['br0'],                       'only the adapters that the runner names' );
    unlike( $conf, qr/virbr1/,               'so the pool of an adapter that it does not use stays out' );
    unlike( $conf, qr/^reserve_memory\s+=/m, 'and a key given as ~ keeps the value of the fleet out' );
    like( $conf, qr/^network[ ]=[ ]guests$/m, 'a key of the backend reaches the runner, with nothing in the recipe that names it' );
    unlike( $conf, qr/transfer_ip/, 'but not where a guest reaches the machine that reads the fleet' );
    like( exception { built( hypervisors => { hv1 => { %runner, bogus => 1 } } ) }, qr/bogus/, 'and a key that the backend does not read is refused' );

    # A session cannot have a partition, so the one of the fleet is refused
    # by the checks of the runner, with the block named.
    my %session = ( %runner, libvirt_uri => 'qemu+ssh://runner@hv1.test.test:2222/session' );
    delete $session{partition};
    my $inherited = ( exception { built( hypervisors => { hv1 => \%session } ) } ) // q{};
    like( $inherited, qr/hypervisor[ ]'hv1'[ ]of[ ]\Q$DOMAIN\E,[ ]with[ ]what[ ]\[hv1\]/, 'a block that the runner would refuse is refused here, with where it came from' );
    like( $inherited, qr/cannot[ ]have[ ]a[ ]partition/,                                  'and why' );
    is( exception { built( hypervisors => { hv1 => { %session, partition => undef } } ) }, undef, 'and a ~ keeps the partition of the fleet out' );

    File::Slurper::Temp::write_text( $fleet_conf, $fleet =~ s/^ip_db.*\n//mr );
    my $refused = ( exception { built( hypervisors => { hv1 => \%runner } ) } ) // q{};
    like( $refused, qr/hv1.*needs[ ]an[ ]ip_db/,                                 'with neither, it is refused' );
    like( $refused, qr/trogrunner[.]hypervisors[.]hv1[ ]of[ ]\Q$DOMAIN\E[ ]nor/, 'and the refusal names the block of the runner' );
    like( $refused, qr/nor[ ]\[hv1\][ ]in[ ]\Q$fleet_conf\E/,                    'and the block of the fleet' );

    # Placement read another fleet, so the recipe reads that one, which names it.
    my $other = tempdir( CLEANUP => 1 ) . '/fleet.conf';
    File::Slurper::Temp::write_text( $other, $fleet );
    is( exception { built( hvconf => $other, hypervisors => { hv1 => \%runner } ) }, undef, 'a fleet given to the constructor fills the block, in place of the default' );
    File::Slurper::Temp::write_text( $other, $fleet =~ s/^ip_db.*\n//mr );
    like( ( exception { built( hvconf => $other, hypervisors => { hv1 => \%runner } ) } ) // q{}, qr/nor[ ]\[hv1\][ ]in[ ]\Q$other\E/, 'and a refusal names that file' );

    unlink $fleet_conf or die "unlink $fleet_conf: $!";
};

subtest 'the adapters of the guests of the runner reach its hypervisors.conf' => sub {
    my %guests = ( %SESSION, dhcp_nics => ['virbr0'], static_nics => ['virbr1'], ip_pool_virbr1 => ['10.0.0.0/25'], ip_addresses_virbr1 => ['10.0.0.200'], gateway_virbr1 => '10.0.0.1', prefix_virbr1 => 24 );
    delete @guests{qw{ip_pool_br0 gateway_br0 prefix_br0}};
    my ($dir) = built( hypervisors => { hv1 => \%guests } );

    my $hv1 = Trog::Hypervisors->load("$dir/trogrunner.hypervisors.conf")->hypervisor('hv1');
    is_deeply( [ $hv1->nic_bridges ], [qw{virbr0 virbr1}], 'read back as the runner reads it, an adapter on each bridge' );

    is_deeply( $hv1->nic_pool('virbr1'), { cidr => ['10.0.0.0/25'], addresses => ['10.0.0.200'] }, 'with the pool of each static adapter, by a key that the schema matches by its start' );
    is( $hv1->nic_gateway('virbr1'),       '10.0.0.1', 'and its gateway' );
    is( $hv1->nic_prefix_length('virbr1'), 24,         'and the prefix of its network' );

    like( exception { built( hypervisors => { hv1 => { %guests, static_nics    => [qw{virbr1 virbr1}] } } ) }, qr/static_nics/,    'a bridge named twice is refused here, not on the runner' );
    like( exception { built( hypervisors => { hv1 => { %guests, gateway_virbr1 => 'gw.test.test' } } ) },      qr/gateway_virbr1/, 'and so is a gateway that is not an address' );
};

# The ip pool of the runner does not hold the cache of the fleet, so the block
# names the cache by the address that its guests reach, and the runner gets the
# certificate of the authority of the cache, which its guests trust.
subtest 'a block with a cache gives the runner the cache and the certificate of its authority' => sub {
    my $authority = Provisioner::Cookbook->load('fetchcache')->authority();
    my ($dir) = built( hypervisors => { hv1 => { %SESSION, cache => '192.0.2.30' } } );

    my $hv1 = Trog::Hypervisors->load("$dir/trogrunner.hypervisors.conf")->hypervisor('hv1');
    is( $hv1->configured_cache,                                        '192.0.2.30',                                   'read back as the runner reads it' );
    is( slurp( $dir, 'trogrunner.fetchcache-ca.crt' ) =~ s/\n+\z/\n/r, File::Slurper::read_text( $authority->{cert} ), 'and the certificate of the authority of this installation' );
};

subtest 'the runner gets the pins of this installation, and ssh reads them' => sub {
    my $pins = "$ENV{TROG_PROVISIONER_CONFIG}/known_hosts";
    unlink $pins;

    my ($dir) = built();
    is( slurp( $dir, 'trogrunner.known_hosts' ) =~ s/\A\s+\z//r, q{}, 'no pins here gives the runner an empty file' );

    my $line = "guest.test.test,tenant.test.test ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAthepin\n";
    File::Slurper::Temp::write_text( $pins, $line );
    ($dir) = built();
    unlink $pins;
    is( slurp( $dir, 'trogrunner.known_hosts' ), $line, 'the file of this installation reaches the runner as it is' );

    my $said = q{};
    IPC::Run3::run3( [ qw{ssh -G -F}, "$dir/trogrunner.ssh_config", 'guest.test.test' ], \undef, \$said, \$said );
    my ($files) = $said =~ m{^globalknownhostsfile[ ]([^\n]*)$}m;
    is( $files, '/etc/ssh/ssh_known_hosts /etc/ssh/ssh_known_hosts2 /etc/ssh/trog-provisioner_known_hosts', 'ssh reads the pins after its own two files' ) or diag $said;
};

subtest 'a hypervisor we could not get a shell on is refused here, not on the guest' => sub {

    # Trog::HV's rule: a remote hypervisor whose transport gives no shell is
    # half usable, and the missing half is not optional.  Better said while
    # somebody is reading the output than an hour into a build.
    like(
        exception {
            built( hypervisors => { far => { libvirt_uri => 'qemu+tcp://far.test.test/system', resolvers => ['192.0.2.254'] } } );
        },
        qr/needs[ ]an[ ]ssh[ ]transport/,
        'named, with the URI it should have had'
    );
};

subtest 'no fleet is a legitimate answer, and the runner is its own hypervisor' => sub {
    my ( $dir, $recipe, $vars ) = built();

    # It means "this machine", which a runner that is its own hypervisor wants.
    # A block must name the resolvers of its guests, so this machine gets one.
    my $local = Trog::Hypervisors->load("$dir/trogrunner.hypervisors.conf")->hypervisor('local');
    ok( $local, 'the runner gets a block for its own libvirt' ) or return;
    is( $local->uri, 'qemu:///system', 'which is this machine' );
    is_deeply( [ $local->configured_resolvers ], [ '192.0.2.53', '1.1.1.1' ], 'with the resolvers of the runner, which its guests reach through its NAT' );
    is_deeply( [ $local->static_nics ],          [],                          'and no static adapter, so its guests take a lease there' );
    like( $recipe->render(%$vars), qr/hypervisors\.conf/, 'and the fragment installs it' );
};

# What it hands the perl recipe, as that recipe's target will install it: each
# cpan_install, as the words it is handed.
sub cpan_steps {
    my ( $recipe, $vars ) = @_;

    my %required = $recipe->required_recipes(%$vars);
    my %handed   = $required{perl}->(%$vars);
    my $perl     = Provisioner::Cookbook->load( 'perl', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );

    # Only what perl declares, out of the runner's configuration: bin/new_config
    # hands each recipe its own stanza and the settings it declares, never
    # another recipe's fields.
    my @lines = grep { m{/cpan_install\b} } split( m/\n/, $perl->render( $perl->takes(%$vars), %handed ) );
    return map { [m/'([^']*)'/g] } @lines;
}

subtest 'Sys::Virt is pinned, and pinned before anything resolves dependencies' => sub {
    my ( undef, $recipe, $vars ) = built( libvirt_version => '10.0.0' );
    my @steps = cpan_steps( $recipe, $vars );

    # The ordering is the whole point.  Left to a dependency list cpanm takes
    # the newest Sys::Virt, whose Makefile.PL wants a libvirt-dev far newer than
    # a noble guest has -- and says so forty minutes in, in a message about
    # pkg-config rather than about ordering.
    is_deeply( [ @{ $steps[0] }[ -2, -1 ] ], [ 'install', 'Sys::Virt@10.0.0' ], 'pinned to what was asked for, and first' );

    # authordeps before listdeps is cpan_install's to keep, inside the one step.
    my ($dzil) = grep { $steps[$_][-2] eq 'dzil' } 0 .. $#steps;
    ok( defined $dzil && $dzil > 0, 'ahead of the checkout dependencies' );
    is( $steps[$dzil][-1], "$INSTALL/$DOMAIN/trog-provisioner", 'which are the checkout it made' );
};

subtest 'an unnamed libvirt version is asked of the guest rather than guessed' => sub {
    my ( undef, $recipe, $vars ) = built();
    my @steps = cpan_steps( $recipe, $vars );

    # A recipe cannot load Trog::HV to ask a hypervisor, so a written-down
    # default would be a guess that goes stale.  The guest answers for itself,
    # when the step runs.
    is_deeply( [ @{ $steps[0] }[ -3 .. -1 ] ], [qw{pin libvirt Sys::Virt}], 'at whatever pkg-config says the guest libvirt is' );
};

subtest 'Dist::Zilla is not asked for: the perl comes with it' => sub {
    my ( undef, $recipe, $vars ) = built();

    # build_latest_perl.sh installs it alongside cpanm, since a distribution
    # that needs dzil to say what it needs cannot install dzil for itself.
    is_deeply( [ grep { $_->[-1] eq 'Dist::Zilla' } cpan_steps( $recipe, $vars ) ], [], 'nothing here installs it' );
};

subtest 'the checkout is optional, which is the case koan needs' => sub {
    my ( undef, $with, $wvars ) = built();
    like( $with->render(%$wvars), qr{git[ ]clone[ ]--branch[ ]'master'}, 'cloned by default' );
    like(
        $with->render(%$wvars),
        qr{^ln[ ]-sfn[ ]'\Q$INSTALL/$DOMAIN/trog-provisioner/completions/trog-provisioner.bash\E'[ ]/etc/bash_completion\.d/trog-provisioner$}m,    ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'and the completion is linked from it, with -n like the other link'
    );

    my ( $odir, $without, $ovars ) = built( checkout => 0, deps_from => ['/srv/code/trog-provisioner'] );
    my $fragment = $without->render(%$ovars);

    unlike( $fragment, qr/git[ ]clone/, 'and not at all when the runner manages its own' );
    my $copy = 'install -o root -g root -m 0644 trogrunner.completion.bash /etc/bash_completion.d/trog-provisioner';
    ok( ( grep { $_ eq $copy } split m/\n/, $fragment ), 'the completion is installed as a copy instead, because the code is not where this recipe knows' );
    is( slurp( $odir, 'trogrunner.completion.bash' ), File::Slurper::read_text("$FindBin::Bin/../completions/trog-provisioner.bash"), 'the copy is completions/trog-provisioner.bash' );
    ok( ( grep { $_->[-2] eq 'dzil'                  && $_->[-1] eq '/srv/code/trog-provisioner' } cpan_steps( $without, $ovars ) ), 'deps come from where it says instead' );
    ok( !( grep { $_->[-1] =~ m{/trog-provisioner\z} && $_->[-1] ne '/srv/code/trog-provisioner' } cpan_steps( $without, $ovars ) ), 'and not from a checkout that was never made' );
};

subtest 'the checkout cannot be the domain directory' => sub {

    # service_user makes that directory before the fragment runs, and git clone
    # refuses a target that is not empty -- so this would fail on the guest,
    # after the packages, in a way that reads as a git problem.
    like(
        exception { built( checkout_dir => '.' ) },
        qr/will[ ]not[ ]drop[ ]a[ ]repo[ ]into[ ]the[ ]domain[ ]directory/,    ## no critic (RegularExpressions::ProhibitComplexRegexes)
        'refused while somebody is still reading the output'
    );
};

subtest 'a path meant to be under the domain directory has to be' => sub {

    # `store: /etc/trog-provisioner/secrets.kdbx` is the obvious thing to write
    # and means something else: it renders under the domain directory anyway,
    # as //etc/..., and fails as a missing file rather than as a mistake.
    like( exception { built( store        => '/etc/trog-provisioner/secrets.kdbx' ) }, qr/cannot[ ]start[ ]with[ ]a[ ]slash/, 'an absolute store is refused' );
    like( exception { built( store        => '../../etc/secrets.kdbx' ) },             qr/climbs[ ]out[ ]of[ ]it/,            'and so is one that climbs out' );
    like( exception { built( checkout_dir => '/srv/code' ) },                          qr/cannot[ ]start[ ]with[ ]a[ ]slash/, 'the same for the checkout' );

    # Only when there is a checkout to put anywhere.  A runner that manages its
    # own repositories never uses the field.
    my ( undef, $recipe, $vars ) = built( checkout => 0, checkout_dir => '/srv/code' );
    ok( $recipe->render(%$vars), 'and not checked at all when nothing is being cloned' );
};

subtest 'the key it generates is one both readers of these agree on' => sub {
    my ( undef, $recipe ) = built();
    my %secrets = $recipe->guest_secrets( $INSTALL, $DOMAIN, hypervisor_access => 'least' );
    my ($path) = keys %secrets;

    my $key = $secrets{$path}{generate}->();
    like( $key, qr/\A-----BEGIN[ ]OPENSSH[ ]PRIVATE[ ]KEY-----\n/, 'an OpenSSH private key' );

    # Net::SSH::Perl::Key writes the whole payload on one line.  OpenSSH reads
    # that; CryptX -- which is what Provisioner::Utils uses to derive the public
    # half out of the store later -- refuses it as "Invalid input packet", and
    # RFC 7468 puts the limit at 64, so the strict reader is the correct one.
    my @body = grep { !m/^-----/ } split( m/\n/, $key );
    ok( ( scalar @body > 1 ), 'wrapped rather than written as one line' );
    is( scalar( grep { length($_) > 64 } @body ), 0, 'at no more than 64 columns, which is what RFC 7468 asks' );

    # The assertion that would have caught it: the key has to survive the round
    # trip through the store and back out as a public half.
    my $tmp = File::Temp->new( UNLINK => 1 );
    print {$tmp} "$key\n";
    $tmp->flush();
    chmod 0600, $tmp->filename;

    my $pub = eval { Provisioner::Utils::ssh_pubkey_from_private( $tmp->filename ) };
    like( $pub // "died: $@", qr/\Assh-ed25519[ ]/, 'and bin/provision can derive its public half' );
};

subtest 'the key is declared when a hypervisor is to trust it, and never salvaged' => sub {
    my ( undef, $recipe ) = built();

    my %secrets = $recipe->guest_secrets( $INSTALL, $DOMAIN, hypervisor_access => 'least' );
    my ($path) = keys %secrets;
    is( $path,                 "$INSTALL/$DOMAIN/.ssh/id_ed25519",                  'one key, where ssh will look for it' );
    is( $secrets{$path}{mode}, '0600',                                              'kept to itself, which ssh insists on' );
    is( $secrets{$path}{ref},  "secret:trogrunner/$DOMAIN-hypervisor-key/password", 'held in the store, not in the domain directory' );

    # The owner that t/guest_secrets.t expects after the build, which is the
    # account that the owner script gives the key to.
    my $owner = sub (%opts) { return ( values %{ { $recipe->guest_secrets( $INSTALL, $DOMAIN, hypervisor_access => 'least', %opts ) } } )[0]{owner} };
    is( $owner->( provision_user => 'agent', user => 'svc', admin_user => 'someadmin' ), 'agent:agent',         'the key is the account that provisions' );
    is( $owner->( user => 'svc', admin_user => 'someadmin' ),                            'svc:svc',             'which is the service user when no other is named' );
    is( $owner->( admin_user => 'someadmin' ),                                           'someadmin:someadmin', 'and the admin when the domain names no service user' );

    # With none, nothing gives the key back its mode after the data target
    # resets the domain directory, so it must not be placed at all.
    is_deeply( { $recipe->guest_secrets( $INSTALL, $DOMAIN ) }, {}, 'no key when hypervisor_access is left at none' );
    is_deeply( { $recipe->guest_secrets( $INSTALL, $DOMAIN, hypervisor_access => 'none' ) }, {}, 'nor when it says none' );

    # The reason remote_skip exists: a secret salvaged off a guest lands in the
    # domain directory and from there into every backup taken of it.
    my @skip = $recipe->remote_skip();
    ok( ( grep { $_ eq 'id_ed25519' } @skip ), 'and excluded from the salvage' );

    # The other thing that must never come off a guest into a backup of it.
    ok( ( grep { $_ eq 'secrets.kdbx' } @skip ), 'and so is the runner own store' );
};

subtest 'what the block asks for by way of hypervisor access' => sub {
    my ( undef, $recipe ) = built();

    # bin/provision and bin/destroy read this rather than restating the
    # defaults, so that there is one place saying what none means.
    is_deeply( { $recipe->grant( {} ) },                                                            {}, 'nothing, by default' );
    is_deeply( { $recipe->grant(undef) },                                                           {}, 'and nothing for a domain that does not run the recipe at all' );
    is_deeply( { $recipe->grant( { hypervisor_access => 'none', hypervisors => \%HYPERVISORS } ) }, {}, 'nor when it is switched off with hypervisors named' );

    my %grant = $recipe->grant( { hypervisor_access => 'least', hypervisors => \%HYPERVISORS } );
    is( $grant{access},   'least', 'what was asked for' );
    is( $grant{restrict}, 1,       'and the address restriction, which is on unless somebody turned it off' );
    is_deeply( [ sort keys %{ $grant{hypervisors} } ], ['hv1'], 'on the hypervisors it named' );

    my %loose = $recipe->grant( { hypervisor_access => 'full', restrict_key_to_ip => 0 } );
    is( $loose{access},   'full', 'full is carried through' );
    is( $loose{restrict}, 0,      'and an explicit 0 is not overwritten by the default' );
};

subtest 'what comes back off the guest being replaced' => sub {
    my ( undef, $recipe ) = built();

    my %files = $recipe->remote_files( $INSTALL, $DOMAIN );
    is( $files{"$INSTALL/$DOMAIN/etc/trog-provisioner/"}, 'etc/trog-provisioner/', 'the configuration directory, which is where ips.db is' );
    is( $files{"$INSTALL/$DOMAIN/trog-provisioner/"},     'trog-provisioner/',     'and the checkout, if there was one' );

    # Measured on a guest, twice.  bin/new_config fetches these with get_dir,
    # so naming the file rather than the directory is an rsync that fails --
    # and skipping every file in the directory makes the fetch come away empty,
    # which the salvage-gap check refuses to rebuild over.  Either way, every
    # second provision stopped.
    my %skipped = map { $_ => 1 } $recipe->remote_skip();
    ok( !$skipped{'recipes.yaml'}, 'the rendered configuration is not skipped' );
    ok( $skipped{'secrets.kdbx'},  'but the store is, which is what remote_skip is for' );

    # datadirs makes it before the fragment runs, so the address pool has a
    # directory it can create ips.db in that is not owned by root.
    is_deeply( [ $recipe->datadirs() ], ['etc/trog-provisioner'], 'made ahead of time and owned by the domain' );

    is_deeply( [ $recipe->restores() ], [], 'nothing needs moving afterwards: it all lands where the runner reads it' );
};

subtest 'perl is the whole of what it needs from another recipe' => sub {
    my ( undef, $recipe ) = built();

    my %required = $recipe->required_recipes();
    is_deeply( [ sort keys %required ], ['perl'], 'which is what builds the toolchain koan was missing' );

    # A recipe with no subclass for the distribution in hand inherits an empty
    # deps() and installs nothing at all, which is a failed cpanm forty minutes
    # into a build rather than an apt that said something.
    my %deps = map { $_ => 1 } $recipe->deps();
    ok( $deps{'libvirt-dev'},     'libvirt-dev, without which Sys::Virt does not build' );
    ok( $deps{'pkg-config'},      'and the thing that finds it' );
    ok( !$deps{xorriso},          'but not xorriso, which is the hypervisor job' );
    ok( $deps{'bash-completion'}, 'and bash-completion, which reads the link that the fragment makes' );
};

# A runner whose configuration directory is a share of the hypervisor has the
# configuration of the fleet there before the fragment runs, and so has one
# that was rebuilt, from the salvage.  The fragment must leave it alone.
subtest 'the fragment seeds the configuration, and leaves what is there alone' => sub {
    my $guest = tempdir( CLEANUP => 1 );
    my $bin   = tempdir( CLEANUP => 1 );

    # install with the owner and the group taken out, which only root can set.
    File::Slurper::Temp::write_text( "$bin/install", qq{#!/bin/sh\nwhile [ \$# -gt 2 ]; do case "\$1" in -o|-g|-m) shift 2;; *) shift;; esac; done\ncp "\$1" "\$2"\n} );
    chmod 0755, "$bin/install" or die "chmod: $!";

    Provisioner::Cookbook->load('fetchcache')->authority();
    my ( $dir, $recipe, $vars ) = built( install_dir => $guest, store => 'secrets.kdbx', hypervisors => { hv1 => { %SESSION, cache => '192.0.2.30' } } );
    my $conf  = "$guest/$DOMAIN/etc/trog-provisioner";
    my @seeds = grep { m{\A\[[ ]-e[ ]'[^']*/etc/trog-provisioner/} } split m/\n/, $recipe->render(%$vars);
    is( scalar @seeds, 5, 'five files are seeded: recipes.yaml, admin_authorized_keys, hypervisors.conf, the certificate of the cache and the store' );

    # From the directory of the payload, where the fragment runs.
    my $seed = sub {
        my $said = q{};
        local $ENV{PATH} = "$bin:$ENV{PATH}";
        IPC::Run3::run3( [ qw{bash -e -c}, join( "\n", 'cd "$1"', @seeds ), 'bash', $dir ], \undef, \$said, \$said );
        return ( $? >> 8, $said );
    };

    File::Path::make_path($conf);
    File::Slurper::Temp::write_text( "$guest/$DOMAIN/secrets.kdbx", "bogus store\n" );
    my ( $rc, $said ) = $seed->();
    is( $rc,                                                 0,                                                             'an empty directory is seeded' ) or diag $said;
    is( File::Slurper::read_text("$conf/recipes.yaml"),      File::Slurper::read_text("$dir/trogrunner.recipes.yaml"),      'with the rendered recipes.yaml' );
    is( File::Slurper::read_text("$conf/hypervisors.conf"),  File::Slurper::read_text("$dir/trogrunner.hypervisors.conf"),  'and hypervisors.conf' );
    is( File::Slurper::read_text("$conf/secrets.kdbx"),      "bogus store\n",                                               'and the store of the domain' );
    is( File::Slurper::read_text("$conf/fetchcache-ca.crt"), File::Slurper::read_text("$dir/trogrunner.fetchcache-ca.crt"), 'and the certificate of the cache' );

    for my $item (qw{recipes.yaml hypervisors.conf admin_authorized_keys secrets.kdbx fetchcache-ca.crt}) { File::Slurper::Temp::write_text( "$conf/$item", "the operator's $item\n" ); }
    ( $rc, $said ) = $seed->();
    is( $rc, 0, 'a directory that has the configuration is seeded too' ) or diag $said;
    is_deeply(
        [ map { File::Slurper::read_text("$conf/$_") } qw{recipes.yaml hypervisors.conf admin_authorized_keys secrets.kdbx fetchcache-ca.crt} ],
        [ map { "the operator's $_\n" } qw{recipes.yaml hypervisors.conf admin_authorized_keys secrets.kdbx fetchcache-ca.crt} ],
        'and keeps every file that it had'
    );
};

subtest 'a salvaged checkout is fast-forwarded, and keeps its work' => sub {
    my $guest    = tempdir( CLEANUP => 1 );
    my $upstream = tempdir( CLEANUP => 1 );
    my $checkout = "$guest/$DOMAIN/trog-provisioner";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    File::Path::make_path("$guest/$DOMAIN");

    local $ENV{GIT_AUTHOR_NAME}     = 'test';
    local $ENV{GIT_AUTHOR_EMAIL}    = 'test@test.test';
    local $ENV{GIT_COMMITTER_NAME}  = 'test';
    local $ENV{GIT_COMMITTER_EMAIL} = 'test@test.test';
    my $git = sub {
        my ( $dir, @args ) = @_;
        my $said = q{};
        IPC::Run3::run3( [ 'git', '-C', $dir, @args ], \undef, \$said, \$said );
        die "git @args: $said" if $?;
        chomp $said;
        return $said;
    };
    $git->( $upstream, qw{init -q -b master} );
    $git->( $upstream, qw{commit -q --allow-empty -m one} );

    my ( undef, $recipe, $vars ) = built( install_dir => $guest, repo_url => $upstream );
    ( my $fragment = $recipe->render(%$vars) ) =~ s/\\\n//g;
    my @lines = grep { m{\Aif[ ]\[[ ]-e[ ]'\Q$checkout\E/\.git'} } split m/\n/, $fragment;
    is( scalar @lines, 1, 'one line makes the checkout' );

    my $run = sub {
        my $said = q{};
        IPC::Run3::run3( [ qw{bash -e -c}, $lines[0] ], \undef, \$said, \$said );
        return ( $? >> 8, $said );
    };

    my ( $rc, $said ) = $run->();
    is( $rc,                                     0,                                       'a guest with no checkout clones one' ) or diag $said;
    is( $git->( $checkout, qw{rev-parse HEAD} ), $git->( $upstream, qw{rev-parse HEAD} ), 'at the tip of the branch' );

    $git->( $upstream, qw{commit -q --allow-empty -m two} );
    ( $rc, $said ) = $run->();
    is( $rc,                                     0,                                       'a salvaged checkout that is behind is pulled' ) or diag $said;
    is( $git->( $checkout, qw{rev-parse HEAD} ), $git->( $upstream, qw{rev-parse HEAD} ), 'up to the tip of the branch' );

    $git->( $checkout, qw{commit -q --allow-empty -m work} );
    my $work = $git->( $checkout, qw{rev-parse HEAD} );
    $git->( $upstream, qw{commit -q --allow-empty -m three} );
    ( $rc, $said ) = $run->();
    isnt( $rc, 0, 'a salvaged checkout that diverged stops the build' );
    is( $git->( $checkout, qw{rev-parse HEAD} ), $work, 'and keeps the commit that was made on the guest' );
};

subtest 'the symlink is made with -n, or the second provision fails' => sub {
    my ( undef, $recipe, $vars ) = built();
    my $fragment = $recipe->render(%$vars);

    # Without -n, ln follows the link it made last time and puts the new one
    # inside the directory, which fails as "File exists" on a re-provision and
    # nowhere else.
    like( $fragment, qr{ln[ ]-sfn[ ]'\Q$INSTALL/$DOMAIN\E/etc/trog-provisioner'[ ]/etc/trog-provisioner}, 'pointed at the domain copy' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)

    # The domain directory is a home only when the domain names a service user,
    # and this recipe does not require one -- so a dotfile there is read by
    # nobody.  perl.tt was fixed for the same assumption.
    like( $fragment, qr{/etc/profile\.d/trogrunner\.sh}, 'and the shell profile goes somewhere every login shell reads' );
};

# Runs trogrunner-owner.sh with each command that changes an owner, a mode or a
# link replaced by one that records its arguments.  Returns the exit status of
# the script, what it printed, the commands it ran, one to a line, and the
# directory of the domain.  The key is there unless $key is false.
sub run_owner_script {
    my ( $key, %extra ) = @_;

    my $install = tempdir( CLEANUP => 1 );
    my $domain  = "$install/$DOMAIN";
    File::Path::make_path("$domain/.ssh");
    File::Slurper::Temp::write_text( "$domain/.ssh/id_ed25519", "not a key\n" ) if $key;
    my ($dir) = built( install_dir => $install, user => 'svc', %extra );

    my $stubs = tempdir( CLEANUP => 1 );
    my $log   = "$stubs/asked";
    File::Slurper::Temp::write_text( $log, q{} );
    foreach my $command (qw{chown chmod install setfacl ln}) {
        File::Slurper::Temp::write_text( "$stubs/$command", qq{#!/bin/sh\necho "$command \$*" >> '$log'\n} );
    }

    # The host key is not known yet, so the script asks for it.
    File::Slurper::Temp::write_text( "$stubs/runuser", qq{#!/bin/sh\necho "runuser \$*" >> '$log'\ncase "\$*" in *' -F '*) exit 1;; esac\n} );
    File::Slurper::Temp::write_text( "$stubs/getent",  qq{#!/bin/sh\necho "\$2:x:1001:1001::/bogus/home/\$2:/bin/sh"\n} );
    chmod 0755, glob("$stubs/*");

    local $ENV{PATH} = "$stubs:/usr/bin:/bin";
    my $said;
    IPC::Run3::run3( [ 'sh', "$dir/trogrunner-owner.sh" ], \undef, \$said, \$said );
    return ( $? >> 8, $said, File::Slurper::read_text($log), $domain );
}

subtest 'the account that provisions gets the configuration and the key, and passes through the rest' => sub {
    my ( $status, $said, $asked, $domain ) = run_owner_script( 1, provision_user => 'agent', hypervisor_access => 'least', hypervisors => { hv1 => {%SESSION} } );
    is( $status, 0, 'the script succeeds' ) or diag $said;

    my @lines = split /\n/, $asked;
    my %did   = map { $_ => 1 } @lines;
    my $key   = "$domain/.ssh/id_ed25519";
    ok( $did{"chown -R agent:someadmin $domain/etc/trog-provisioner"},                                                   'the configuration is the account own, so it can write ips.db' )            or diag $asked;
    ok( $did{"setfacl -m u:agent:x $domain $domain/etc"},                                                                'it can pass through the domain directory to it' )                          or diag $asked;
    ok( $did{"chown agent:agent $key"},                                                                                  'the key is the account own' )                                              or diag $asked;
    ok( $did{"chmod 0600 $key"},                                                                                         'kept to itself, which ssh insists on' )                                    or diag $asked;
    ok( $did{"setfacl -m u:agent:x $domain/.ssh"},                                                                       'it can pass through the .ssh of the service user to the key' )             or diag $asked;
    ok( $did{"ln -sfn $key /bogus/home/agent/.ssh/id_ed25519"},                                                          'the key is linked where ssh looks for it' )                                or diag $asked;
    ok( $did{"chown -h agent:agent /bogus/home/agent/.ssh/id_ed25519"},                                                  'and the link is the account own, not root' )                               or diag $asked;
    ok( $did{"runuser -u agent -- sh -c ssh-keyscan -p '2222' 'hv1.test.test' >> '/bogus/home/agent/.ssh/known_hosts'"}, 'the host key of the hypervisor goes into the known_hosts of the account' ) or diag $asked;
    is( ( scalar grep { index( $_, 'svc' ) >= 0 } @lines ), 0, 'and nothing is given to the service user' ) or diag $asked;
};

subtest 'without a provision_user, the service user provisions, and needs no ACL' => sub {
    my ( $status, $said, $asked, $domain ) = run_owner_script( 1, hypervisor_access => 'least', hypervisors => { hv1 => {%SESSION} } );
    is( $status, 0, 'the script succeeds' ) or diag $said;

    my %did = map { $_ => 1 } split /\n/, $asked;
    ok( $did{"chown -R svc:someadmin $domain/etc/trog-provisioner"}, 'the configuration is the service user own' ) or diag $asked;
    ok( $did{"chown svc:svc $domain/.ssh/id_ed25519"},               'and so is the key' )                         or diag $asked;
    is( ( scalar grep { m{\Asetfacl} } keys %did ), 0, 'an account that owns the directory needs no ACL on it' ) or diag $asked;
};

subtest 'a runner with access and no key stops the postrun, which fails the build' => sub {
    my ( $status, $said, $asked ) = run_owner_script( 0, provision_user => 'agent', hypervisor_access => 'least', hypervisors => { hv1 => {%SESSION} } );
    isnt( $status, 0, 'the script fails' );
    like( $said, qr{no[ ]hypervisor[ ]key[ ]was[ ]placed}, 'and says which key is missing' );
    unlike( $asked, qr{\Aln[ ]}, 'and links nothing to a key that is not there' );
};

# --- What a runner needs on its hypervisors -----------------------------------
#
# The steps run on machines that a test cannot have, so each machine is a fake
# that records what it was asked.  Trog::Steps, which hands the steps their
# machines, has a test of its own.

{

    package Test::FakeLogin;    # a hypervisor as the user of a libvirt URI

    sub new ( $class, %files ) { return bless { files => {%files}, appended => [] }, $class }
    sub ssh_user ($)           { return 'runner' }
    sub describe ($)           { return 'the fake' }
    sub authorized_keys ($)    { return '/bogus/home/runner/.ssh/authorized_keys' }
    sub file_exists ( $self, $path )        { return exists $self->{files}{$path} }
    sub read_text   ( $self, $path )        { return $self->{files}{$path} }
    sub write_text  ( $self, $path, $text ) { $self->{files}{$path} = $text; return 1 }

    sub append_line ( $self, $path, $line ) {
        push @{ $self->{appended} }, $line;
        $self->{files}{$path} .= "$line\n";
        return 1;
    }

    package Test::FakeAdmin;    # a hypervisor as the account of hypervisors.conf

    sub new ($class) { return bless { asked => [] }, $class }

    sub runner_account_plan      ( $self, %args )            { push @{ $self->{asked} }, [ plan => \%args ];            return {%args} }
    sub runner_account_steps     ( $self, $plan )            { push @{ $self->{asked} }, [ account => $plan ];          return { what => 'make it' } }
    sub runner_removal_steps     ( $self, $plan )            { push @{ $self->{asked} }, [ remove => $plan ];           return { what => 'unmake it' } }
    sub runner_key_steps         ( $self, $user, $line )     { push @{ $self->{asked} }, [ key => $user, $line ];       return { what => 'let it in' } }
    sub runner_key_removal_steps ( $self, $user, $material ) { push @{ $self->{asked} }, [ unkey => $user, $material ]; return { what => 'shut it out' } }

    # The adapters of a runner with two bridges, one of them static.
    sub runner_adapters ( $self, $block, $user ) {
        push @{ $self->{asked} }, [ adapters => $block, $user ];
        return ( bridges => [qw{virbr0 virbr1}], networks => [ { name => "$user-virbr1", bridge => 'virbr1' } ] );
    }
    sub runner_network_steps         ( $self, $plan )        { push @{ $self->{asked} }, [ network => $plan ];        return { what => 'net it' } }
    sub runner_network_removal_steps ( $self, $plan, $user ) { push @{ $self->{asked} }, [ unnet   => $plan, $user ]; return { what => 'unnet it' } }
}

# The store as bin/provision hands it to a step: by reference.  The recipe's own
# generator, rather than a key made some other way here.  A made-up string would
# only prove that CryptX rejects made-up strings, and a key from ssh-keygen would
# not exercise the thing that actually goes in the store, which has a rewrap in
# it because the two do not agree by default.
sub runner_secrets {
    my ( undef, $recipe ) = built();
    my ($entry) = values %{ { $recipe->guest_secrets( $INSTALL, $DOMAIN, hypervisor_access => 'least' ) } };
    return { $entry->{ref} => $entry->{generate}->() };
}

subtest 'a runner is let in to each hypervisor that it names, as the user of its URI' => sub {
    my $dir   = tempdir( CLEANUP => 1 );
    my $class = Provisioner::Cookbook->load('trogrunner');

    my %two   = ( %HYPERVISORS, hv2 => { libvirt_uri => 'qemu+ssh://runner@hv2.test.test/system' } );
    my @steps = $class->outside_steps( $DOMAIN, hypervisor_access => 'least', restrict_key_to_ip => 0, hypervisors => \%two );
    is_deeply( [ map { $_->{machine} } @steps ], [ map { { uri => $two{$_}{libvirt_uri} } } qw{hv1 hv2} ], 'one step for each hypervisor, on its URI' );
    is_deeply( [ map { $_->{when} } @steps ],    [qw{secrets secrets}],                                    'once the key is out of the store, before the makefile starts' );

    my %context = ( domain => $DOMAIN, domain_dir => $dir, dryrun => 0, secrets => runner_secrets() );
    my $login   = Test::FakeLogin->new();
    my @actions = $steps[0]{apply}->( $login, %context );
    ok( !$actions[0]{done}->(), 'a hypervisor without the key does not have it yet' );
    $actions[0]{do}->();

    my ($line) = @{ $login->{appended} };
    like( $line, qr/\Assh-ed25519[ ]/,                               'the public half, derived rather than stored' );
    like( $line, qr/\Qtrog-provisioner runner runner.test.test\E\z/, 'and it says whose it is' );
    ok( $actions[0]{done}->(), 'and a second provision finds it there' );

    # bin/destroy reads this rather than the store, so that taking the access
    # away never stops to ask for a passphrase.
    chomp( my $written = File::Slurper::read_text("$dir/hypervisor-key.pub") );
    is( $written, $line, 'and it is written beside the domain for the revert' );

    my @undo = $steps[0]{revert}->( $login, domain => $DOMAIN, domain_dir => $dir, secrets => {} );
    $undo[0]{do}->();
    is( $login->{files}{ $login->authorized_keys }, q{}, 'the revert takes it away again, from the public half alone' );
};

subtest 'the key is held to the address of the runner' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    my $held = '192.0.2.77';
    $pool->redefine( held_by => sub { return $held } );

    # Fresh steps for each run, as Trog::Steps asks for them: the steps of one
    # run work the line out once.
    my $step    = sub { ( Provisioner::Cookbook->load('trogrunner')->outside_steps( $DOMAIN, hypervisor_access => 'least', hypervisors => \%HYPERVISORS ) )[0] };
    my $login   = Test::FakeLogin->new();
    my %context = ( domain => $DOMAIN, domain_dir => $dir, dryrun => 0, secrets => runner_secrets() );
    ( $step->()->{apply}->( $login, %context ) )[0]{do}->();
    like( $login->{appended}[0], qr/\Afrom="192[.]0[.]2[.]77"[ ]ssh-ed25519[ ]/, 'with from= and the address that it holds in the pool' );

    # A runner that takes a lease has no address that stays.
    $held = undef;
    my @warned;
    local $SIG{__WARN__} = sub { push @warned, @_ };
    $login = Test::FakeLogin->new();
    ( $step->()->{apply}->( $login, %context ) )[0]{do}->();
    like( $login->{appended}[0], qr/\Assh-ed25519[ ]/,                            'without an address, the key goes in unrestricted' );
    like( "@warned",             qr/holds[ ]no[ ]address[ ]in[ ]the[ ]ip[ ]pool/, 'and it says so' );
};

subtest 'a dry run has no store, and says what it would let in' => sub {
    my $dir = tempdir( CLEANUP => 1 );

    my $steps    = sub { ( Provisioner::Cookbook->load('trogrunner')->outside_steps( $DOMAIN, hypervisor_access => 'least', restrict_key_to_ip => 0, hypervisors => \%HYPERVISORS ) )[0] };
    my $step     = $steps->();
    my %context  = ( domain => $DOMAIN, domain_dir => $dir, dryrun => 1, secrets => {} );
    my ($action) = $step->{apply}->( Test::FakeLogin->new(), %context );
    like( $action->{what}, qr/a[ ]dry[ ]run[ ]does[ ]not[ ]open/, 'a first provision has no public half yet, and says why' );

    File::Slurper::Temp::write_text( "$dir/hypervisor-key.pub", "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBogusBogusBogusBogusBogusBogusBogus x\n" );
    my $login = Test::FakeLogin->new( '/bogus/home/runner/.ssh/authorized_keys' => "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBogusBogusBogusBogusBogusBogusBogus x\n" );
    ($action) = $steps->()->{apply}->( $login, %context );
    ok( $action->{done}->(), 'a later one asks the hypervisor about the key that the last provision left' );

    like( exception { $steps->()->{apply}->( $login, %context, dryrun => 0 ) }, qr/the[ ]store[ ]had[ ]no[ ]key/, 'and a real provision without the key from the store stops' );
};

subtest 'a runner with an account has it made, and its key put in as root' => sub {
    my $dir     = tempdir( CLEANUP => 1 );
    my %blocks  = ( hv1 => { %SESSION, account => { quota => '500G', cores => 32 } } );
    my @steps   = Provisioner::Cookbook->load('trogrunner')->outside_steps( $DOMAIN, hypervisor_access => 'least', restrict_key_to_ip => 0, hypervisors => \%blocks );
    my %context = ( domain => $DOMAIN, domain_dir => $dir, dryrun => 0, secrets => runner_secrets() );

    is_deeply( [ map { $_->{id} } @steps ],      [qw{trogrunner:networks:hv1 trogrunner:account:hv1 trogrunner:key:hv1}], 'the networks, the account, and then the key' );
    is_deeply( [ map { $_->{machine} } @steps ], [ ( { hypervisor => 'hv1' } ) x 3 ],                                     'each as the account of the block of that name in hypervisors.conf, and not as the runner' );

    my $admin = Test::FakeAdmin->new();
    for my $step (@steps) { $step->{apply}->( $admin, %context ); }
    my %asked;
    push @{ $asked{ $_->[0] } }, $_ for @{ $admin->{asked} };
    my ( $adapters, $network, $plan, $account, $key ) = map { $asked{$_}[0] } qw{adapters network plan account key};
    is( $adapters->[1],      $blocks{hv1},    'the adapters come from the block of the runner' );
    is( $adapters->[2],      'runner',        'and the user of its URI' );
    is( $network->[1]{name}, 'runner-virbr1', 'each network of a static adapter is made' );
    is_deeply(
        $plan->[1],
        { user => 'runner', pool_name => 'runner_disks', pool_path => '/srv/vm-disks/runner', quota => '500G', cores => 32, bridges => [qw{virbr0 virbr1}] },
        'the plan is the user of the URI, the pool of the entry, the limits of the account, and the bridges of the runner'
    );
    is( $account->[0], 'account', 'and the account is made from it' );
    is( $key->[1],     'runner',  'and the key goes to that user' );
    my ( $type, undef, $comment ) = split q{ }, $key->[2], 3;
    is( "$type $comment", "ssh-ed25519 trog-provisioner runner $DOMAIN", 'and it is the key of the runner' );

    $admin = Test::FakeAdmin->new();
    for my $step ( reverse @steps ) { $step->{revert}->( $admin, %context, secrets => {} ); }
    is_deeply( [ map { $_->[0] } @{ $admin->{asked} } ], [qw{unkey plan remove adapters unnet}], 'the revert takes the key away, then the account, and then the networks' );
};

subtest 'access taken away leaves only what to take back' => sub {
    my @steps = Provisioner::Cookbook->load('trogrunner')->outside_steps( $DOMAIN, hypervisors => \%HYPERVISORS );
    is( scalar @steps, 1, 'the hypervisor that a provision may have let the runner in to' );
    ok( !$steps[0]{apply} && $steps[0]{revert}, 'with a revert, and nothing to apply' );

    is_deeply( [ Provisioner::Cookbook->load('trogrunner')->outside_steps( $DOMAIN, hypervisor_access => 'least' ) ], [], 'and nothing at all for a runner that names no hypervisor' );
};

subtest 'an account that cannot be made is refused when the configuration is written' => sub {
    my %entry = %SESSION;
    my $with  = sub (%changed) { return ( hypervisor_access => 'least', hypervisors => { hv1 => { %entry, account => { quota => '1T' }, %changed } } ) };

    like( exception { built( $with->(), hypervisor_access => 'none' ) }, qr/hypervisor_access[ ]is[ ]none/, 'an account with no access to make it' );
    like( exception { built( $with->( pool_name   => q{} ) ) },                                      qr/needs[ ]pool_name[ ]and[ ]pool_path/, 'an account with no pool to hold its quota' );
    like( exception { built( $with->( libvirt_uri => 'qemu+ssh://hv1.test.test/session' ) ) },       qr/names[ ]no[ ]user/,                   'an account for nobody' );
    like( exception { built( $with->( libvirt_uri => 'qemu+ssh://runner@hv1.test.test/system' ) ) }, qr{does[ ]not[ ]end[ ]in[ ]/session},    'an account on the system URI, whose libvirt group is root in all but name' );
    like( exception { built( $with->( partition   => '/machine/runner' ) ) },                        qr/user[ ]slice[ ]of[ ]its[ ]account/,   'a partition for the guests of a session' );
    like( exception { built( $with->( account     => {} ) ) },                                       qr/not[ ]valid/,                         'and an account with no quota' );
    like( exception { built( $with->( account     => { quota => '1T', cores => 0 } ) ) },            qr/not[ ]valid/,                         'an account with no CPU at all' );
    like( exception { built( $with->( account     => { quota => '1T', cores => 0.5 } ) ) },          qr/not[ ]valid/,                         'an account with a part of a core' );
    like( exception { built( $with->( account     => { quota => 'lots' } ) ) },                      qr/not[ ]valid/,                         'a quota that zfs cannot read, refused before the build as runner_account_plan refuses it' );
    like( exception { built( $with->( account     => { quota => '1T', io_weight => 10_001 } ) ) },   qr/not[ ]valid/,                         'and an IOWeight that systemd refuses' );
    is( exception { built( $with->( account => { quota => '1T', io_weight => 10_000 } ) ) }, undef, 'but the greatest that it takes passes' );

    my %unpartitioned = %{ $HYPERVISORS{hv1} };
    delete $unpartitioned{partition};
    like( exception { built( hypervisors => { hv1 => { %unpartitioned, max_memory => 4096 } } ) }, qr/partition/, 'a memory budget with no partition to be the budget of' );
    is( exception { built( $with->( max_memory => 4096 ) ) }, undef, 'and a memory budget of the guests of a session, which are a share of their own' );

    my @warned;
    local $SIG{__WARN__} = sub { push @warned, @_ };
    built( hypervisor_access => 'least' );
    like( "@warned", qr/no[ ]hypervisor[ ]is[ ]named/, 'access with no hypervisor to give it gets a warning' );
};

subtest 'a build shows on its tmux window, beside the badge of Claude Code' => sub {
    my ( $dir, $recipe, $vars ) = built();

    # The window-status-format of both files names both badges, so either one
    # draws both, and the one that tmux reads last must not drop the other.
    my $claude = File::Slurper::read_text("$FindBin::Bin/../templates/files/claude.tmux.conf.tt");
    my @ours   = grep { m/\Asetw[ ]-g[ ]window-status(?:-current)?-format[ ]/ } split m/\n/, slurp( $dir, 'trogrunner.tmux.conf' );
    my @theirs = grep { m/\Asetw[ ]-g[ ]window-status(?:-current)?-format[ ]/ } split m/\n/, $claude;
    is( scalar @ours, 2, 'the file sets both formats of a window' );
    is_deeply( \@ours, \@theirs, 'the same as claude.conf' );
    like( $ours[0], qr/[{]E:\@claude_badge[}][#][{]E:\@provision_badge[}]/, 'and they draw both badges' );

    plan skip_all => 'no tmux here' unless File::Which::which('tmux');

    # The fragment lines that put the file in place, run twice in $dir with
    # /etc under it, so that tmux reads what the guest gets.
    my @lines = grep { index( $_, q{/etc/tmux} ) >= 0 } split m/\n/, $recipe->render(%$vars);
    foreach my $line (@lines) {
        $line =~ s{/etc/tmux[.]conf[.]d}{$dir/conf.d}g;
        $line =~ s{/etc/tmux[.]conf}{$dir/tmux.conf}g;
    }
    IPC::Run3::run3( [ '/bin/sh', '-c', join "\n", "cd '$dir'", map { "$_ || exit 1" } @lines, @lines ], \undef, \my $out, \my $err );
    is( $?, 0, 'the fragment installs the tmux configuration, twice' ) or diag $err;
    my @sources = grep { index( $_, 'source-file' ) >= 0 } split m/\n/, slurp( $dir, 'tmux.conf' );
    is( scalar @sources, 1, 'and /etc/tmux.conf sources the directory once' );
    File::Slurper::Temp::write_text( "$dir/conf.d/claude.conf", $claude );

    my @tmux = ( 'tmux', '-S', "$dir/tmux.sock", '-f', "$dir/tmux.conf" );
    my $tmux = sub {
        local $ENV{TMUX};
        delete $ENV{TMUX};
        IPC::Run3::run3( [ @tmux, @_ ], \undef, \my $said, \my $ignored );
        chomp $said;
        return $said;
    };
    $tmux->(qw{new-session -d -s test -x 120 -y 10 sleep 300});
    $tmux->(qw{new-window -t test sleep 300});
    my $drawn = sub { my ($state) = @_; $tmux->( qw{set -w -t test:0 @provision_state}, $state ); return $tmux->( qw{display -p -t test:0}, '#{E:window-status-format}' ) };

    like( $drawn->('building'), qr/colour39[]][ ]\x{e2}\x{9a}\x{99}[ ]/,       'a build that is going is a blue gear' );
    like( $drawn->('asking'),   qr/colour231,bg=colour196,bold[]][ ][?][ ]/,   'one that asks is a white ? on red' );
    like( $drawn->('ok'),       qr/colour46[]][ ]\x{e2}\x{9c}\x{93}[ ]/,       'one that ended well is a green check' );
    like( $drawn->('failed'),   qr/colour196,bold[]][ ]\x{e2}\x{9c}\x{97}[ ]/, 'and one that failed is a red cross' );
    $tmux->(qw{set -w -t test:0 @claude_state working});
    my $dot   = qr/\x{e2}\x{97}\x{8f}/;
    my $cross = qr/\x{e2}\x{9c}\x{97}/;
    like( $drawn->('failed'), qr/$dot[ ][#][[]default[]][#][[]fg=colour196,bold[]][ ]$cross/, 'beside the badge of Claude Code' );

    my @hooks = split m/\n/, $tmux->(qw{show-hooks -g session-window-changed});
    is( scalar @hooks, 2, 'both files keep their hook for a window that is looked at' ) or diag "@hooks";

    $tmux->(qw{select-window -t test:1});
    $tmux->(qw{select-window -t test:0});
    is( $tmux->(qw{show -wqv -t test:0 @provision_state}), q{}, 'and to look at the window of a build that ended marks it seen' );
    $tmux->('kill-server');
};

Test::NoWarnings::had_no_warnings();

done_testing;

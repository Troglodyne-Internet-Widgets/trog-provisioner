package Provisioner::Recipe::trogrunner;

#ABSTRACT: Make a guest that can run trog-provisioner itself.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use Path::Tiny();
use Provisioner::Cookbook();

use YAML::XS();
use Text::Xslate();
use File::Slurper();
use File::Slurper::Temp();
use Provisioner::IPPool();
use Provisioner::Utils();
use URI();
use URI::Split();
use File::Temp();
use List::Util qw{any};
use Clone      qw{clone};
use Trog::Utils();
use Trog::Patterns();
use Trog::KnownHosts();
use Trog::Hypervisors::Config();

=head1 Provisioner::Recipe::trogrunner

=head2 CONFIGURATION

    runner.test.test:
        trogrunner:
            # Everything below is optional.
            checkout: 1
            libvirt_version: "10.0.0"

            config:
                # If unset, admin_user, admin_email and admin_keys come from
                # the configuration of this guest.

            hypervisors:
                hv1:
                    # session, not system, because the account below
                    # builds in a session of its own.  See ACCOUNTS.
                    libvirt_uri: "qemu+ssh://runner@hv1.test.test/session"
                    resolvers:   ["192.0.2.254", "1.1.1.1"]

                    # The adapters of its guests, and the pool and the route
                    # of the static one.  Without a static adapter, each
                    # guest it builds has only a lease on the NAT network of
                    # its hypervisor: see ADAPTERS in Trog::HV::Libvirt.
                    dhcp_nics:        ["virbr0"]
                    static_nics:      ["virbr1"]
                    gateway_virbr1:   "10.0.0.1"
                    prefix_virbr1:    24
                    ip_addresses_virbr1: ["10.0.0.180", "10.0.0.181"]
                    ip_pool_virbr1:   ["10.0.0.192/28"]

                    # Where the hypervisor keeps the addresses of its pools.
                    # A remote one with a static adapter needs it.  See ONE
                    # DATABASE FOR EACH HYPERVISOR in Provisioner::IPPool.
                    ip_db:       "/var/lib/trog-provisioner/ips.db"
                    pool_path:   "/srv/vm-disks/runner"
                    pool_name:   "runner_disks"
                    max_memory:  65536

                    # bin/provision makes the account above, with these
                    # limits.  See ACCOUNTS.
                    account:
                        quota: 500G
                        cores: 4

            hypervisor_access: least

            # The first recipes.yaml of the runner, dumped as written.  Write
            # secrets as store:, never as secret:.  See THE CONFIGURATION and
            # SECRETS IN recipes.
            recipes:
                _base:
                    _global:
                        install_dir: /opt/hosts
                someguest.test.test:
                    nginx:
                        cert_password: "store:someguest/tls/password"

=head2 DESCRIPTION

A guest that can build guests.  It gets a perl that can load this
distribution, and the CPAN modules that the distribution declares.  It also
gets its own F</etc/trog-provisioner>, and a key that a hypervisor accepts if
you ask for one.

The machine that I<runs> the provisioner is a guest like any other.
F<bin/setup_provisioner> is about the machine that I<hosts> the guests, which
is a different machine with different problems.

The checkout is optional (C<checkout: 0>).  A runner that manages its own
repositories, such as a coding agent, already has one.  A second copy under
C<install_dir> is a second copy to keep in step.  Point C<deps_from> at the
path where it clones instead, and the dependencies still install.

A rebuild salvages the checkout, see L</remote_files>.  The recipe then runs
C<git pull --ff-only> in it as root.  A fast-forward loses no work.  If
the branch diverged, has no upstream, or a local change is in the way, the pull
fails, and so does the build.  Fix the checkout on the guest, and build again.

=head3 THE CONFIGURATION

The recipe seeds F<recipes.yaml>, F<hypervisors.conf>,
F<admin_authorized_keys> and, with C<store>, F<secrets.kdbx> in the
configuration directory of the runner.  When a block of C<hypervisors> names a
C<cache>, it also seeds F<fetchcache-ca.crt>, the certificate of the authority
of the fetch cache of this installation, and never its key.  The ip pool of the
runner does not hold the cache, so the block names it by the address that its
guests reach it at, see L<Trog::HV/configured_cache>.  It writes each one only when the file
is not there yet, and leaves a file that is there as it is.  After the first
build, the configuration belongs to the operator, who edits it in place.

So C<recipes> and C<hypervisors> say what the first build writes, and a change
to them later does not reach a runner that has the files.  Two cases have the
files before the fragment runs:

=over 4

=item * A rebuild.  The salvage keeps the configuration directory, see
L</remote_files>, and the C<data> target restores it before this fragment.

=item * A configuration directory that is a share of the hypervisor, see
L<Provisioner::Recipe::mounts>.  The C<mounts> target runs before this
fragment, so the share holds the configuration of the fleet already.

=back

That also keeps what the rendered files cannot say, such as a block of
F<hypervisors.conf> for a cloud, which names a token and no C<libvirt_uri>.

C<ip_db> and C<ip_perl> are the one exception.  A block of F<hypervisors.conf>
that has a static adapter and no C<ip_db> is refused by every address, see
L<Provisioner::IPPool/ONE DATABASE FOR EACH HYPERVISOR>.  So for each block of
the file that is there, F<scripts/hypervisors_conf_add> adds each of the two
keys that the block lacks and the rendered block of the same name has.  It
changes no key that the block has, and no other block.  A configuration
directory that is a share of the hypervisor gets the same keys, because the
path of the database is a fact of the hypervisor.  The first build of a guest
then makes the database, see L<Provisioner::IPPool/seed()>.

=head3 THE PROVISIONING ACCOUNT

The configuration directory, the secret store and the key that a hypervisor
trusts belong to one account, the one that runs F<bin/provision>.  That is the
service C<user> of the domain unless C<provision_user> names another.

Name another when the service user runs something that must not provision.
L<Provisioner::Recipe::clod> runs each C<claude> run as its C<agent_user>, an
account that cannot read the token of the bot.  The agent is what builds a
guest to test on, so it needs the key, and the bot does not:

    trogrunner:
        provision_user: clod-agent

The account then owns F<etc/trog-provisioner> and everything in it, and the
key, with mode 0600 as ssh insists.  It also gets the right to pass through
the domain directory, F<etc> and F<.ssh>, and nothing more.  A link in its own
F<~/.ssh> points at the key, and the host keys of each hypervisor go into its
F<known_hosts>.  The service user keeps its own F<.ssh>, and no longer owns
the key.

F<trogrunner-owner.sh> does this in the postrun, after every target.  A
recipe such as C<claude> makes the account in a target that can run after this
one.  The script fails when the account does not exist by then.

=head3 THE HOST KEYS OF THE GUESTS

The runner trusts the host keys of the guests of the installation that
builds it, as the operator does.  C<enrich> reads F<known_hosts> in the
configuration directory of this installation, see L<Trog::KnownHosts>, and the
fragment puts it at F</etc/ssh/trog-provisioner_known_hosts> on the runner.  A
drop-in in F</etc/ssh/ssh_config.d> names that file in
C<GlobalKnownHostsFile>, after the two files that ssh reads by default.  So
every account on the runner trusts the pins, and no file in a home changes.

The fragment replaces the file on each build, because the file is a copy of
what the store says, not configuration that the operator edits on the runner.
The guests that the runner builds itself are not in it.  Their pins are in
F<known_hosts> of the configuration directory of the runner, which its own
F<bin/new_config> writes.

=head3 THE TRANSFER ACCOUNT

Each guest that the runner builds fetches its payload from the runner over ssh,
as C<transfer_user> of C<config>, or as the provisioning account when that is
empty.  The key of the guest may run only the rsync daemon of its domain, in a
sandbox.  F<scripts/setup_transfer_user> sets that up in the postrun, after
F<trogrunner-owner.sh>.  It makes the transfer account if it is not there,
puts it in the group of the provisioning account, installs the sandbox,
and gives sshd the program that lets the keys of guests in.  See
L<Trog::Local/THE KEYS OF GUESTS>.

sshd runs the command of a key through the shell of the account, so the
transfer account needs one.  The service user of a domain is made with
F<nologin>, so when the transfer account is the service user, which it is with
the defaults, the script gives it F</bin/sh>.  Another account keeps the shell
that it has, and the script stops, and says so, when that is none.  So name a
transfer account when the provisioning account must not have a shell, as the
C<agent_user> of L<Provisioner::Recipe::clod> must not:

    trogrunner:
        provision_user: clod-agent
        config:
            transfer_user: clod-transfer

The keys of guests go into C<guest_keys> of C<config>, which the runner also
gets as C<guest_keys> in the C<_global> of its C<_base>.  Empty, as it is by
default, is the directory of L<Trog::Utils/$GUEST_KEYS>.  Name another when
guests fetch from another machine than the runner, which sees the domain
directories and that directory at the same paths, on a share.  Then the runner
writes each key there, and the sshd of the other machine reads it.
F<scripts/setup_transfer_user> gets it as C<TROG_GUEST_KEYS>, so that the
runner can serve guests too:

    trogrunner:
        config:
            guest_keys: /opt/domains/.trog-provisioner/guest-keys

=head3 TAB COMPLETION

The recipe puts F<completions/trog-provisioner.bash> into
F</etc/bash_completion.d>.  Then C<bin/new_config>, C<bin/provision> and
C<bin/destroy> complete the domain.  The script finds F<bin/domains> beside the
command that it completes, so one file serves every checkout on the guest.

With a checkout, the file is a link into it, so a pull updates it.  Without
one, the recipe does not know which path of C<deps_from> holds the code, and
that checkout can arrive after the fragment runs.  So the file is a copy from
the checkout that built the guest, and it changes only at the next provision.

On Ubuntu, bash-completion loads from F</etc/profile.d/bash_completion.sh>.
Only a login shell reads that file.  The block for it in F</etc/bash.bashrc> is
commented out, and the recipe leaves that file alone.  So the completion works
in a tmux pane and in an ssh session, which start login shells by default.  A
plain C<bash> that is not a login shell has no completion.  Run C<bash -l> there.

=head3 TMUX

A build that F<bin/provision> runs in the foreground of a tmux pane shows its
state after the name of the window, from the window option
C<@provision_state> that L<Trog::Tmux> sets: a blue gear while building, a
white C<?> on red while it asks, and a green check or a red cross when it ended
and is not yet seen.  To look at the window marks the end seen.  Asking and the
end also ring the bell, which flags the window.

F</etc/tmux.conf.d/provision.conf> draws it, and F</etc/tmux.conf> sources
every file in F</etc/tmux.conf.d>.  The file sets the same
C<window-status-format> as F<claude.conf> of L<Provisioner::Recipe::claude>,
which names both badges, so either recipe draws both.  tmux reads
F<~/.tmux.conf> after it, so a setting there wins.  The badge needs tmux 3.2 or
later.

=head3 REBOOTS

The recipe installs a reboot check that holds a reboot while perl runs
F<bin/provision>, because a reboot cuts the build off and leaves a half-built
guest.  See Reboot checks in L<Provisioner::Recipe>.

=head3 What it needs from the guest, and how long it takes

The build was measured on four vCPUs and 8GB.  Nobody tuned these numbers.
Issue #123 is about measuring the build properly.  The likely answer is more
resources and a build that does less.

A runner builds perl from source and installs the toolchain that the C<perl>
recipe puts on it.  Only then does it start on C<Sys::Virt>, C<Dist::Zilla>
and the forty-odd distributions that this recipe hands to the C<perl> recipe.
Most of the time goes to those distributions, and to their test suites when
C<cpan_notest> is off.  On four vCPUs, this does not fit in the ninety minutes
that C<Trog::Guest> allows for a makefile and its whole postrun queue.

So raise the time limit when you build one:

    TROG_SETUP_TIMEOUT=3h bin/provision runner.example.test

If you forget, nothing breaks.  C<bin/provision> stops waiting and says so.
The queue continues, because C<atd> runs F<scripts/post_install>, not anything
on this end.  You lose the result of the guest test, which is the reason you
provisioned the guest.

=head3 SECRETS IN recipes

The C<recipes> argument is the first F<recipes.yaml> of the runner, see
L</THE CONFIGURATION>.  Read this section before you write one.

C<bin/new_config> resolves every C<secret:> reference in the I<whole>
configuration before it constructs any recipe.  So it resolves a C<secret:>
inside C<recipes> too, and this recipe gets the password itself.  The password
then goes into the F<recipes.yaml> of the runner and into its C<data.tar.gz>.
From there it goes onto the guest and into every backup of the domain, where
nothing that looks for plaintext finds it.

So write C<store:> instead.  Nothing resolves it, and it arrives here as
written.  L</enrich> turns it back into C<secret:> on the way out.  The runner
gets a F<recipes.yaml> full of references, the same as one written by hand.
The runner resolves them against its own store, which C<store> supplies.

=head3 QUOTAS

A runner can build guests, and a guest uses disk, CPU and memory on the machine
of another person.  Nothing in libvirt holds it to a budget.  There is no
accounting and no limit.  On the system URI, every guest runs as
C<libvirt-qemu>, whoever defined it, so a disk quota has no UID to attach to.

What works is set in the hypervisor blocks above, and the kernel enforces it:

=over 4

=item * C<pool_path> and C<pool_name> together give the runner its own storage
pool.  Put a limit under that path, and the limit is real: a ZFS dataset with a
quota, a project quota on XFS or ext4, or a filesystem of its own.
C<bin/preflight> says which one the hypervisor can use.  Name both.  libvirt
finds a pool by name.  If the name is of a pool that already exists elsewhere,
libvirt ignores the path, and every volume goes into the existing pool.

=item * C<partition> puts every guest that the runner builds into one systemd
slice, where one cap holds all of them.  The operator sets it with C<systemctl
set-property machine-runner.slice CPUQuota=400%>, which is 4 cores.  An
C<account> has no partition, because its guests run in its user slice, and
C<cores> sets the cap of that slice: see ACCOUNTS.

Cap CPU and I/O there, not memory.  A C<MemoryMax> on a slice of virtual
machines kills one of them, and does not refuse the next.  The per-domain
equivalent is worse.  The libvirt documentation warns that
C<< <memtune><hard_limit> >> gets guests OOM-killed.  C<reserve_memory> in
F<hypervisors.conf> is what refuses a guest when memory is short, and it
already exists.  For a budget of the partition, give C<max_memory> in MB.  The
runner then refuses a guest whose memory does not fit in what the guests of the
partition already hold, running or not.  It still refuses one that does not fit
on the host after C<reserve_memory>.  The kernel holds no guest to it, so it
binds a runner that cooperates, as the next paragraph says.

With a C<partition> or an C<account>, the runner counts only its own guests.  C<max_guests>
caps how many the partition holds, and C<cpu_overcommit> is the vCPUs for each
of the cores that the slice gets.  The runner still refuses a guest when
the whole hypervisor has no vCPUs left after C<reserve_cpus>, so it cannot take
the room of the guests outside its partition.  The runner gets no other copy of
C<reserve_memory>, C<reserve_cpus> and C<cpu_overcommit> than its hypervisor
block.  So the block takes each one that it does not name from the block of
the same name in the F<hypervisors.conf> of the operator, see L</validate>.
Without a C<partition> or an C<account>, every limit counts every guest on the hypervisor, so
a C<max_guests> of a few refuses every build on a busy one.  A C<max_memory>
without either is refused.

=back

Without an C<account>, these limits bind a runner that cooperates.  Nothing
stops a runner that names a different pool or partition, because the user of
its URI is in the C<libvirt> group, which is root in all but name.

With an C<account>, the kernel holds the runner to its pool and its slice.
Its guests run as the account, in the user slice that C<cores> caps, and their
disks are files that the account owns, in the dataset that C<quota> caps.  The
account can still write to its home and to F</tmp>, as any user can, and no
quota covers those.  C<max_memory> and C<max_guests> still bind only a runner
that cooperates.  Say which of these you have before you tell anyone that the
runner has a cap.

=cut

my $ED25519_BITS = 256;

# The keys of the pool and the gateway of a static adapter.
my $NIC_KEY = qr/\A (?:ip_pool|ip_addresses|gateway|prefix) _ ./;

my $REPO = 'https://github.com/Troglodyne-Internet-Widgets/trog-provisioner.git';

my $GUEST_KEYS = qr/(?: \A \z | $Trog::Patterns::SSHD_PATH )/;

=head3 required_recipes

The C<perl> recipe, with what goes into it from CPAN as its C<cpan_deps>.  The
order is important:

=over 4

=item * B<Sys::Virt, pinned>, before anything resolves dependencies.  From a
dependency list, cpan_install takes the newest release.  Its Makefile.PL wants
a libvirt-dev that is much newer than this guest has.  The build reports this forty
minutes into the build, in a message about pkg-config, not about the order.
The pin is to C<libvirt_version> if you set one.  If not, it is to the libvirt
version that pkg-config reports on the guest when the step runs.  That is
correct when the runner and the hypervisor use the same distribution.

=item * B<The dependencies of the checkout>, and of each path in C<deps_from>,
from dzil.  Dist::Zilla itself comes with the perl, so nothing here asks for
it.

=back

The closure gets the configuration without the schema defaults.  So it puts the
defaults of this recipe under it, because C<checkout_dir> has one.  The perl
recipe validates what it gets.

Returns a map from the name of the required recipe to the sub that gives its
options, as a list of pairs.

    my %required = $recipe->required_recipes();

=cut

sub required_recipes {
    my ($self) = @_;

    # The perl recipe builds /opt/perl5/$version with cpanm, cpm, Module::Build
    # and Dist::Zilla.  Everything else here is CPAN or configuration.
    return (
        perl => sub {
            my %opts = ( Provisioner::Cookbook->defaults('trogrunner'), @_ );
            my $sys_virt =
              $opts{libvirt_version}
              ? { install => ["Sys::Virt\@$opts{libvirt_version}"] }
              : { pin     => { module => 'Sys::Virt', pkgconfig => 'libvirt' } };

            return (
                cpan_deps => [
                    $sys_virt,
                    ( $opts{checkout} ? { dzil => Path::Tiny::path( @opts{qw{install_dir domain checkout_dir}} )->stringify } : () ),
                    ( map { { dzil => $_ } } @{ $opts{deps_from} // [] } ),
                ],
            );
        },
    );
}

=head2 $recipe->is_multi_tenant()

False.  A machine has one F</etc/trog-provisioner>, and here it is a symlink
into the directory of this domain.  A second domain does not get its own
runner.  It points that link at itself, and takes the address pool in
F<ips.db> with it.

Returns Bool, always false.

    my $bool = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

sub args {
    return (
        type       => 'object',
        properties => {
            checkout => { type => 'boolean', default => 1 },

            # Relative to install_dir/domain, and never the domain directory.
            # service_user makes that first, and git clone refuses a target
            # that is not empty.
            checkout_dir => { type => 'string', default => 'trog-provisioner' },

            # HTTPS, not ssh, because a new guest has no key registered anywhere.
            repo_url    => { type => 'string', default => $REPO },
            repo_branch => { type => 'string', default => 'master' },

            # Which Sys::Virt to pin.  Empty asks the guest for the version of
            # its libvirt-dev.  See required_recipes.
            #
            # Not a number by default.  This recipe must not load Trog::HV to
            # ask a hypervisor (see Provisioner::Recipe), so a number here is a
            # guess that goes stale.
            libvirt_version => { type => 'string', default => q{} },

            # Absolute paths of checkouts that this recipe did not make, to
            # install their dzil dependencies.  The operator names them, because
            # only the operator knows where a runner clones its repositories.
            deps_from => { type => 'array', items => { type => 'string' }, default => [] },

            # What every guest the runner builds shares, which L</enrich>
            # folds into the _base of its recipes.yaml.  The defaults are on
            # the members, not on config, so a domain that sets one member
            # keeps the rest.
            config => {
                type       => 'object',
                default    => {},
                properties => {
                    basedir       => { type => 'string', default => '/opt/domains' },
                    admin_user    => { type => 'string' },
                    admin_email   => { type => 'string' },
                    admin_gecos   => { type => 'string', default => 'Administrator' },
                    admin_keys    => { type => 'array',  items   => { type => 'string' }, default => [] },
                    transfer_user => { type => 'string', default => q{} },
                    transfer_ip   => { type => 'string', default => q{} },
                    transfer_port => { type => 'string', default => q{} },
                    guest_keys    => { type => 'string', default => q{}, pattern => "$GUEST_KEYS" },
                },
            },

            # Empty means that the runner is its own hypervisor, which is what
            # libvirt does when nothing says otherwise.
            hypervisors => {
                type                 => 'object',
                default              => {},
                additionalProperties => {
                    type              => 'object',
                    required          => [qw{libvirt_uri resolvers}],
                    patternProperties => {
                        '^ip_pool_'      => { type => 'array',   items   => { type => 'string' } },
                        '^ip_addresses_' => { type => 'array',   items   => { type => 'string' } },
                        '^gateway_'      => { type => 'string',  format  => 'ipv4' },
                        '^prefix_'       => { type => 'integer', minimum => 8, maximum => 30 },
                    },
                    properties => {
                        libvirt_uri => { type => 'string' },

                        # What a guest of this hypervisor asks.  The runner
                        # writes them into the block of its hypervisors.conf,
                        # see configured_resolvers in Trog::HV.
                        resolvers  => { type => 'array', items => { type => 'string' }, minItems => 1 },
                        pool_path  => { type => 'string' },
                        pool_name  => { type => 'string' },
                        partition  => { type => 'string' },
                        domain_dir => { type => 'string' },

                        # The fetch cache of the guests of this hypervisor, by
                        # the address that they reach it at, because the ip
                        # pool of the runner does not hold it.  See
                        # configured_cache in Trog::HV.
                        cache => { type => 'string' },

                        # The address database of this hypervisor, on the
                        # hypervisor, and the perl that opens it there.  A
                        # remote one with a static pool must name ip_db, see
                        # enrich.  See ONE DATABASE FOR EACH HYPERVISOR in
                        # Provisioner::IPPool.
                        ip_db   => { type => 'string' },
                        ip_perl => { type => 'string' },

                        # The adapters of a guest, and the pool and the
                        # gateway of each static one.  See ADAPTERS in
                        # Trog::HV::Libvirt.
                        dhcp_nics      => { type => 'array', items => { type => 'string', pattern => "$Trog::Patterns::LINK_NAME" }, uniqueItems => 1 },
                        static_nics    => { type => 'array', items => { type => 'string', pattern => "$Trog::Patterns::LINK_NAME" }, uniqueItems => 1 },
                        reserve_memory => { type => 'integer' },
                        reserve_cpus   => { type => 'integer' },
                        reserve_disk   => { type => 'integer' },
                        cpu_overcommit => { type => 'integer' },
                        max_guests     => { type => 'integer' },
                        max_memory     => { type => 'integer', minimum => 1 },

                        # The account of the runner on this hypervisor, which
                        # bin/provision makes and bin/destroy takes away.  See
                        # ACCOUNTS.  The user is the one in libvirt_uri, and
                        # the pool and the slice are the keys above.
                        account => {
                            type       => 'object',
                            required   => [qw{quota}],
                            properties => {
                                quota => { type => 'string' },

                                # Of the host, which the vCPUs of guests are
                                # not.  See ACCOUNTS.
                                cores     => { type => 'integer', minimum => 1 },
                                io_weight => { type => 'integer' },
                            },
                            additionalProperties => 0,
                        },
                    },
                },
            },

            recipes => { type => 'object', default => {} },

            # A keepass database in the data directory of this domain, to
            # install as the store of the runner.  Empty is correct too, because
            # bin/preflight wants only recipes.yaml and
            # admin_authorized_keys.
            store => { type => 'string', default => q{} },

            # The account that runs bin/provision, if it is not the service
            # user.  See THE PROVISIONING ACCOUNT.
            provision_user => { type => 'string', pattern => "$Trog::Patterns::ACCOUNT_NAME" },

            hypervisor_access  => { type => 'string',  enum    => [qw{none least full}], default => 'none' },
            restrict_key_to_ip => { type => 'boolean', default => 1 },
        },
    );
}

=head3 formatters

C<yaml>, which dumps a copy of a structure with every C<store:GROUP/TITLE/FIELD>
string in it, at any depth, written back as C<secret:GROUP/TITLE/FIELD>.  See
L</SECRETS IN recipes> for the reason.

Returns the name of the formatter and the formatter, as a list of pairs.

    my %fmts = $recipe->formatters();

=cut

sub formatters {
    return (
        yaml => Text::Xslate::html_builder(
            sub ($node) {
                my $copy = clone($node);
                foreach my $slot ( map { $_->[1] } Trog::Utils::slots_in( \$copy ) ) {

                    # The same test that Trog::Secrets::needed makes of a
                    # secret: reference, a prefix at the start and nothing more.
                    next if ref $$slot || !defined $$slot || index( $$slot, 'store:' ) != 0;
                    $$slot = 'secret:' . substr( $$slot, length 'store:' );
                }
                return YAML::XS::Dump($copy);
            }
        ),
    );
}

=head3 validate

Fills each block of C<hypervisors> from the block of the same name in the
F<hypervisors.conf> of this installation, then validates as
L<Provisioner::Recipe/validate> does.  A block of the runner then names only
what differs for the runner, such as the user in C<libvirt_uri>, its pool or
its C<account>.  The fill comes before the schema, so a key that the schema
requires, such as C<resolvers>, can come from the fleet.

A block takes a key from the fleet only when it does not have the key.  Give
the key as C<~> to keep the value of the fleet out.  It takes only the keys
that the schema of a block names.  The pool, the addresses, the gateway and
the prefix of an adapter come only for an adapter in the C<static_nics> of the
block, after the fill.  A value that F<hypervisors.conf> gives once, where the
schema wants a list, becomes a list of one.

=over 4

=item opts - HASH - as for L<Provisioner::Recipe/validate>

=back

Returns a list of pairs, as L<Provisioner::Recipe/validate> returns them.

    my %vars = $recipe->validate( %config, domain => 'runner.test.test' );

=cut

sub validate {
    my ( $self, %opts ) = @_;
    my $hypervisors = $opts{hypervisors};
    return $self->SUPER::validate(%opts) unless ref $hypervisors eq 'HASH' && %$hypervisors;

    my %args   = $self->args();
    my $schema = $args{properties}{hypervisors}{additionalProperties};
    my $fleet  = Trog::Hypervisors::Config->load( Trog::Hypervisors::Config->default_path );

    my %filled;
    foreach my $name ( keys %$hypervisors ) {
        my $mine = $hypervisors->{$name};
        $filled{$name} = $mine;
        next unless ref $mine eq 'HASH';

        my %block = %$mine;
        my $from  = $fleet->block($name);
        $filled{$name} = \%block;

        my $take = sub ( $key, $type ) {
            return if exists $block{$key} || !exists $from->{$key};
            my $value = $from->{$key};
            $block{$key} = $type eq 'array' && ref $value ne 'ARRAY' ? [$value] : $value;
        };
        foreach my $key ( sort keys %{ $schema->{properties} } ) {
            $take->( $key, $schema->{properties}{$key}{type} // q{} );
        }

        foreach my $nic ( @{ $block{static_nics} // [] } ) {
            foreach my $pattern ( sort keys %{ $schema->{patternProperties} } ) {
                ( my $prefix = $pattern ) =~ s/\A\^//;
                $take->( "$prefix$nic", $schema->{patternProperties}{$pattern}{type} );
            }
        }

        # A ~ has kept the value of the fleet out, and the schema takes no null.
        delete @block{ grep { !defined $block{$_} } keys %block };
    }

    return $self->SUPER::validate( %opts, hypervisors => \%filled );
}

=head3 enrich

Fills in the identity of the runner from the identity of the guest, and folds
C<config> into the C<_global> of C<_base> in C<recipes>, which is where the
runner reads it.  A setting left empty is left out, so that the runner falls
back to its own answer for it rather than to an empty string.  The adapters,
pools and gateways are each hypervisor's, in its block of the
F<hypervisors.conf> of the runner, and C<nic_lines> holds the pool and gateway
keys of each static adapter, each as a C<key> and a C<value>, for the template.

Splits the URI of each hypervisor into the host, user and port that
C<ssh-keyscan> needs.  Dies if C<checkout_dir> or C<store> is not a relative
path under the domain directory, or if a hypervisor URI has no host or is
remote without ssh.  Also dies if a hypervisor asks for an C<account> and its
URI is not a session, or gives a C<partition> with a session URI.  See
L</ACCOUNTS>.

Returns the options, with what it filled in.

    my %enriched = $recipe->enrich(%opts);

=cut

# Dies unless $path, the value of $field, is a relative path that stays under
# the domain directory.
my sub under_the_domain ( $path, $field ) {
    die "trogrunner: $field is relative to the domain directory, so '$path' cannot start with a slash\n"
      if index( $path, '/' ) == 0;
    die "trogrunner: $field is relative to the domain directory, and '$path' climbs out of it\n"
      if any { $_ eq '..' } split( m{/}, $path );

    return 1;
}

# The transport, host, user and port of a libvirt URI, or nothing when it has
# no scheme to read.  URI does not know the driver+transport scheme of libvirt,
# and gives an object that cannot say the host, user or port, so the authority
# is parsed again under the ssh scheme, as Trog::HV does.
my sub uri_parts ($uri) {
    my ( $scheme, $authority ) = $uri ? URI::Split::uri_split($uri) : ();
    return () unless $scheme;

    my ( undef, $transport ) = split( quotemeta('+'), $scheme, 2 );
    my $server = $authority ? URI->new("ssh://$authority") : undef;
    return ( $transport // q{}, $server ? ( $server->host, $server->user, $server->port ) : () );
}

sub enrich {
    my ( $self, %opts ) = @_;

    # Unless told otherwise, the runner administers its guests as whoever
    # administers this one, on the same network.  These come from the _global
    # that built this guest.
    #
    # bin/new_config refuses to generate anything without admin_user,
    # admin_gecos and admin_email, or without keys in admin_authorized_keys.
    # A runner with any of them empty cannot build a guest.
    $opts{config}{admin_user}  //= $opts{admin_user};
    $opts{config}{admin_email} //= $opts{admin_email};

    # A list, so an unset value is an empty list, not an empty string.
    $opts{config}{admin_keys} = $opts{admin_keys}
      unless @{ $opts{config}{admin_keys} // [] };

    # The recipes on top, because a runner that names a setting of its own in
    # the file it is handed means it.
    my $config = $opts{config};
    my $said   = sub ($key) {
        my $value = $config->{$key};

        return 0 unless defined $value;
        return scalar @$value      if ref $value eq 'ARRAY';
        return scalar keys %$value if ref $value eq 'HASH';
        return $value ne q{};
    };
    my %global = map { $_ => $config->{$_} } grep { local ($_) = $_; $said->($_) } keys %$config;
    $opts{recipes}{_base}{_global} = { %global, %{ $opts{recipes}{_base}{_global} // {} } };

    $opts{provision_user} //= $opts{user};
    $opts{transfer_account} = $opts{config}{transfer_user} || $opts{provision_user};

    die "trogrunner: checkout_dir cannot be empty, and cannot be '.': git clone will not drop a repo into the domain directory, which already exists by then\n"
      if $opts{checkout} && ( !$opts{checkout_dir} || $opts{checkout_dir} eq '.' );

    # Both go into a path under the domain directory, so an absolute path
    # points somewhere else.  `store: /etc/trog-provisioner/secrets.kdbx`
    # renders as /opt/hosts/<domain>//etc/..., and fails as a missing file.
    under_the_domain( $opts{checkout_dir}, 'checkout_dir' ) if $opts{checkout};
    under_the_domain( $opts{store},        'store' )        if $opts{store};

    foreach my $name ( sort keys %{ $opts{hypervisors} } ) {
        my $block = $opts{hypervisors}{$name};
        my ( $transport, @server ) = uri_parts( $block->{libvirt_uri} );
        die "trogrunner: could not read a host out of the libvirt_uri for hypervisor '$name': $block->{libvirt_uri}\n"
          unless defined $transport;
        @{$block}{qw{ssh_host ssh_user ssh_port}} = @server;

        # The pool and the gateway of each static adapter, as the block of
        # hypervisors.conf names them, by a key that the template cannot know.
        $block->{nic_lines} = [ map { +{ key => $_, value => ref $block->{$_} ? join( ', ', @{ $block->{$_} } ) : $block->{$_} } } sort grep { m/$NIC_KEY/ } keys %$block ];

        # Trog::HV needs the filesystem of a remote hypervisor as well as its
        # libvirt, so the runner must reach it over ssh.  Find that out here,
        # not on the guest.
        die "trogrunner: hypervisor '$name' is remote, so its libvirt_uri needs an ssh transport, e.g. qemu+ssh://user\@$block->{ssh_host}/system\n"
          if $block->{ssh_host} && $transport ne 'ssh';

        # OpenAPIv3 cannot make one key need another, and Trog::HV::Libvirt
        # would refuse these only on the runner.
        my $session = $block->{libvirt_uri} =~ m{/session\z};
        die "trogrunner: hypervisor '$name' gives max_memory and no partition, and a budget of memory is that of a partition or a session.  reserve_memory already caps the host.\n"
          if $block->{max_memory} && !$block->{partition} && !$session;
        die "trogrunner: hypervisor '$name' gives a partition, and $block->{libvirt_uri} is a session, whose guests run in the user slice of its account.  If the partition is the one of [$name] in hypervisors.conf, give partition: ~ to keep it out.\n"
          if $block->{partition} && $session;

        # Provisioner::IPPool refuses the same block on the runner, at its
        # first address.  guest_pools there counts every static adapter.
        die "trogrunner: hypervisor '$name' is remote and has static adapters, so it needs an ip_db, the path of its address database on that hypervisor.  Neither trogrunner.hypervisors.$name of " . ( $opts{domain} // 'the guest' ) . " nor [$name] in " . Trog::Hypervisors::Config->default_path . " names one.\n"
          if $block->{ssh_host} && !$block->{ip_db} && @{ $block->{static_nics} // [] };

        next unless $block->{account};

        # Here, and not on the hypervisor twenty minutes into the build of the
        # runner.
        die "trogrunner: hypervisor '$name' asks for an account, and hypervisor_access is none, so nothing would make it\n"
          if $opts{hypervisor_access} eq 'none';
        die "trogrunner: hypervisor '$name' asks for an account, which needs pool_name and pool_path: the pool is where its quota is\n"
          unless $block->{pool_name} && $block->{pool_path};
        die "trogrunner: hypervisor '$name' asks for an account for the user in its libvirt_uri, and $block->{libvirt_uri} names no user\n"
          unless $block->{ssh_user};

        # The system URI would need the libvirt group, which is root in all
        # but name.  See RUNNER ACCOUNTS in Trog::HV::Libvirt.
        die "trogrunner: hypervisor '$name' asks for an account, which builds in a session of its own, and $block->{libvirt_uri} does not end in /session\n"
          unless $session;
    }

    warn "trogrunner: hypervisor_access is $opts{hypervisor_access}, and no hypervisor is named, so no hypervisor lets the runner in\n"
      if $opts{hypervisor_access} ne 'none' && !%{ $opts{hypervisors} };

    # The guests of a block with a cache trust the authority of the cache, so
    # the runner gets its certificate, and only that.
    $opts{cache_authority} =
      ( any { $_->{cache} } values %{ $opts{hypervisors} } )
      ? File::Slurper::read_text( Provisioner::Cookbook->load('fetchcache')->trusted_authority() )
      : q{};

    # The pins of the guests of this installation.  See THE HOST KEYS OF THE GUESTS.
    my $pins = Trog::KnownHosts->path();
    $opts{known_hosts} = -e $pins ? File::Slurper::read_binary($pins) : q{};

    return %opts;
}

=head2 grant(block)

What the C<trogrunner> block of a domain asks for as hypervisor access:
C<access>, C<restrict> and C<hypervisors>.

It reads the defaults from C<args()>, because a second copy of them can drift.

=over 4

=item block - HashRef - the block as written, not a validated one, because L</outside_steps> takes it so, for the reason that it gives.  Anything that is not a hash reference asks for nothing.

=back

Returns the request, as a list of key and value pairs, or an empty list when
the block asks for no access, which is the default.

    my %grant = Provisioner::Recipe::trogrunner->grant( { hypervisor_access => 'full', hypervisors => {} } );

=cut

sub grant {
    my ( $class, $block ) = @_;
    return () unless ref $block eq 'HASH';

    my %args   = $class->args();
    my $props  = $args{properties};
    my $access = $block->{hypervisor_access} // $props->{hypervisor_access}{default};

    return () if !defined $access || $access eq 'none';

    return (
        access      => $access,
        restrict    => $block->{restrict_key_to_ip} // $props->{restrict_key_to_ip}{default},
        hypervisors => ( ref $block->{hypervisors} eq 'HASH' ? $block->{hypervisors} : {} ),
    );
}

# The reference in the store of the key that a hypervisor is asked to trust.
my sub key_ref ($domain) { return "secret:trogrunner/$domain-hypervisor-key/password" }

# The public half beside the domain, which bin/destroy reads instead of the
# store.
my sub pub_file (%context) { return "$context{domain_dir}/hypervisor-key.pub" }

=head2 key_line(domain, restrict, secrets, dryrun)

The F<authorized_keys> line of the runner of C<$domain>: the public half of its
key in C<$context{secrets}>, with a C<from> option that names the address that
the domain holds in the pool when C<$restrict> is true.  The other keys of
C<%context> are the context of a step, as L<Trog::Steps> gives it.  It writes
the public half to F<hypervisor-key.pub> in C<$context{domain_dir}>.

A dry run has no store, so it reads that file instead.	It warns when
C<$restrict> is true and the domain holds no address, and leaves out the
C<from> option.

=over 4

=item domain - Str - the domain of the runner

=item restrict - Bool - whether to restrict the key to the address of the domain

=item secrets - HashRef - the secrets that the store gave, by reference

=item dryrun - Bool - whether this is a dry run, which has no store

=back

Returns Str or Undef, the line, or undef in a dry run when there is no public
half beside the domain.

Dies when the store has no key outside a dry run, or holds something that is
not a key.

    my $line = Provisioner::Recipe::trogrunner->key_line( 'test.test', 1, secrets => \%secrets, domain_dir => '/opt/domains/test.test' );

=cut

sub key_line {
    my ( $class, $domain, $restrict, %context ) = @_;

    my $private = $context{secrets}{ key_ref($domain) };
    my $pubkey;
    if ( defined $private && length $private ) {    ## no critic (ValuesAndExpressions::ProhibitDefinedBeforeLength) -- a key of "0" is still a key

        # ssh_pubkey_from_private reads a key from a file, so the key goes to a
        # temporary one that only this user can read, for as long as that takes.
        my $tmp = File::Temp->new( UNLINK => 1 );
        print {$tmp} "$private\n";
        $tmp->flush();

        my $half = eval { Provisioner::Utils::ssh_pubkey_from_private( $tmp->filename ) };
        die "Could not read the public half of $domain's hypervisor key; the store may be holding something that is not one.\n$@"
          unless $half;

        # The comment names the line, so that a reader of authorized_keys can
        # tell whose it is and remove it by hand.
        $pubkey = "$half trog-provisioner runner $domain";
        File::Slurper::Temp::write_binary( pub_file(%context), "$pubkey\n" );
    }
    elsif ( $context{dryrun} ) {
        $pubkey = eval { File::Slurper::read_text( pub_file(%context) ) } // return undef;
        chomp $pubkey;
    }
    else {
        die "$domain wants hypervisor access and the store had no key for it\n";
    }

    # from="<address>" when the domain holds one.  The address is stable,
    # because a new provision keeps the address of the domain.  Only
    # bin/destroy gives it back.
    return $pubkey unless $restrict;
    my $ip = eval { Provisioner::IPPool::held_by($domain) };
    warn "$domain holds no address in the ip pool, so its key on the hypervisors is not restricted to an address.  A lease can change.\n" unless $ip;
    return $ip ? qq{from="$ip" $pubkey} : $pubkey;
}

# The key material of the public half beside the domain, or undef when there is
# none.  Dies on one too short to be a key, because a short string matches half
# of an authorized_keys file.
my sub pub_material (%context) {
    my $pubkey = eval { File::Slurper::read_text( pub_file(%context) ) } // return undef;
    my ($material) = ( split( q{ }, $pubkey ) )[1];
    die "The public key in " . pub_file(%context) . " does not look like one; refusing to match on it\n"
      if !defined $material || length($material) <= 32;
    return $material;
}

# What a dry run says when it has no line to let in.
my sub key_unknown ( $domain, $user ) {
    return {
        what => "let the key of $domain log in as $user, once the store gives it, which a dry run does not open",
        done => sub { 0 },
        do   => sub { die "There is no key of $domain to let in\n" },
    };
}

=head3 outside_steps

What a runner needs on its hypervisors, from C<grant> above.  Nothing to make
while C<hypervisor_access> is C<none>, the default.  Otherwise, for each
hypervisor in the C<hypervisors> block, in the order of the names, one of
these:

=over 4

=item * With an C<account>, first the network of each of its C<static_nics>,
from C<runner_network_steps> of L<Trog::HV::Libvirt>: NAT, at its
C<gateway_NIC>, with the prefix of its pool, and named C<USER-BRIDGE>.  A
bridge of the host that no network of libvirt owns, such as one that bridges
the LAN, is left alone.  Then the account, from C<runner_account_steps>, which
lets the account join the bridges of this block and no other.  Then the key of
the runner in the F<authorized_keys> of the account, through
C<runner_key_steps>.  All of them run as the account of the block of the same
name in F<hypervisors.conf>, which needs sudo for everything.  So the key of
the operator never goes into the account of the runner, and the bridges of
that block are not the bridges of the runner.  See L</ACCOUNTS>.

=item * Without one, the key of the runner in the F<authorized_keys> of the
user of C<libvirt_uri>, written as that user.  That user must exist, and let
the operator in.

=back

The line of the key is the public half of the key in the store, with C<from=>
and the address that the domain holds in the pool, when C<restrict_key_to_ip>
is on.  A domain that holds no address gets a warning, and its key goes in
unrestricted.  The public half also goes beside the domain as
F<hypervisor-key.pub>.  A dry run has no store, so it reads that file.

F<bin/destroy> takes each step back, last first: the key, the account, and then
the networks.
It reads the key from F<hypervisor-key.pub>, so a teardown never stops to ask
for the password of the store.  It removes every line that has the key
material in it, not only the line that a provision wrote, because somebody can
edit the C<from=> or the comment on the hypervisor.  The key is made for one
domain and kept in the store, so no other line can have it.  The account does
not go while its pool holds the disk of a guest.  See C<runner_removal_steps>.
A network goes only when nothing else joins its bridge: not the account, which
has not gone while its pool holds a guest, not a guest of the system daemon,
and not another runner account.  See C<runner_network_removal_steps>.
The steps of a block with C<hypervisor_access> of C<none> have only the
revert, so that a teardown still takes back what a provision let in before
somebody took the access away.

Takes the block as written, because F<bin/destroy> has a configuration and no
recipe object.

=over 4

=item domain - Str - the domain of the runner

=item hypervisors - HashRef - the C<hypervisors> entry of the block, by name

=back

Returns the steps, as a list of hash references, as L<Trog::Steps> takes them.

Dies when a hypervisor of the block has no C<libvirt_uri>.  A step that it
returns can die when it runs, as L<Trog::Steps> says.

    my @steps = Provisioner::Recipe::trogrunner->outside_steps( 'test.test', %block );

=head3 ACCOUNTS

An C<account> block in a C<hypervisors> entry gives the runner an account of
its own there.  The user is the user of C<libvirt_uri>, and the pool is its
C<pool_name> and C<pool_path>.  The URI must name the session of the account,
not the system daemon:

    hypervisors:
        hv1:
            libvirt_uri: "qemu+ssh://runner@hv1.test.test/session"
            pool_name:   "runner_disks"
            pool_path:   "/srv/vm-disks/runner"
            account:
                quota:     500G      # required: of the ZFS dataset of the pool
                cores:     4         # CPU of the user slice, as CPUQuota=400%
                io_weight: 50        # IOWeight of the user slice

On the system URI, the account would need the C<libvirt> group, and with it a
domain can read any file of the host.  In its session, its guests run as the
account, and open only what the account can open.  L<Trog::HV::Libvirt/RUNNER
ACCOUNTS> has the whole of it.  A session has no C<partition>, because its
guests run in the user slice of the account, and C<cores> and C<io_weight> cap
that slice.  A guest of a session has no virtiofs share and no block device, so
a guest whose F<mounts.txt> asks for one must be built from another account.
Issue #537 is about virtiofs.

The parent of C<pool_path> must be where a ZFS dataset is mounted, because the
quota is a quota of a child dataset.

C<cores> is how much of the CPU of the host the guests of the runner get
together, in whole cores, such as 16.  It is not the C<cpus> of a
guest, which are vCPUs, and which C<cpu_overcommit> lets add up to more.
C<runner_account_plan> in L<Trog::HV::Libvirt> checks the
values when F<bin/provision> builds the runner, before its makefile starts.
F<bin/runner_account> makes the same account by hand.

=cut

sub outside_steps {
    my ( $class, $domain, %opts ) = @_;

    # Every hypervisor that the block names, with or without access, so that a
    # teardown takes back what a provision let in under an earlier
    # configuration.
    my %grant       = $class->grant( \%opts );
    my $hypervisors = ref $opts{hypervisors} eq 'HASH' ? $opts{hypervisors} : {};

    # One line for every hypervisor of a run, so the warning about the address
    # comes once.
    my $line;
    my $line_of = sub (%context) { return $line //= $class->key_line( $domain, $grant{restrict}, %context ) };

    my @steps;
    foreach my $name ( sort keys %$hypervisors ) {
        my $block = $hypervisors->{$name};
        my $uri   = $block->{libvirt_uri} or die "$domain names a hypervisor '$name' with no libvirt_uri\n";
        my ( undef, undef, $user ) = uri_parts($uri);

        if ( ref $block->{account} eq 'HASH' ) {
            my %plan = ( user => $user, %{$block}{qw{pool_name pool_path}}, %{ $block->{account} } );
            delete @plan{ grep { !defined $plan{$_} } keys %plan };
            my $adapters = sub ($hv) { return { $hv->runner_adapters( $block, $user ) } };
            push @steps, {
                id      => "trogrunner:networks:$name",
                machine => { hypervisor => $name },
                when    => 'secrets',
                apply   => sub ( $hv, % ) {
                    return map { local ($_) = $_; $hv->runner_network_steps($_) } @{ $adapters->($hv)->{networks} };
                },
                revert => sub ( $hv, % ) {
                    return map { local ($_) = $_; $hv->runner_network_removal_steps( $_, $user ) } @{ $adapters->($hv)->{networks} };
                },
              },
              {
                id      => "trogrunner:account:$name",
                machine => { hypervisor => $name },
                when    => 'secrets',
                apply   => sub ( $hv, % ) { return $hv->runner_account_steps( $hv->runner_account_plan( %plan, bridges => $adapters->($hv)->{bridges} ) ) },
                revert  => sub ( $hv, % ) { return $hv->runner_removal_steps( $hv->runner_account_plan(%plan) ) },
              },
              {
                id      => "trogrunner:key:$name",
                machine => { hypervisor => $name },
                when    => 'secrets',
                apply   => sub ( $hv, %context ) {
                    my $key = $line_of->(%context) // return key_unknown( $domain, $user );
                    return $hv->runner_key_steps( $user, $key );
                },
                revert => sub ( $hv, %context ) {
                    my $material = pub_material(%context) // return ();
                    return $hv->runner_key_removal_steps( $user, $material );
                },
              };
            next;
        }

        push @steps, {
            id      => "trogrunner:key:$name",
            machine => { uri => $uri },
            when    => 'secrets',
            apply   => sub ( $machine, %context ) {
                my $as  = $machine->ssh_user   // 'the connecting user';
                my $key = $line_of->(%context) // return key_unknown( $domain, $as );
                return {
                    what => "let the key of $domain log in as $as on $name",
                    done => sub {
                        my $ak = $machine->authorized_keys;
                        $machine->file_exists($ak) && any { $_ eq $key } split m/\n/, $machine->read_text($ak) // q{};
                    },
                    do => sub {
                        $machine->append_line( $machine->authorized_keys, $key )
                          or die "Could not authorize $domain on $name (" . $machine->describe . ")\n";
                    },
                };
            },
            revert => sub ( $machine, %context ) {
                my $material = pub_material(%context) // return ();
                my $ak       = $machine->authorized_keys;
                return {
                    what => "take the key of $domain away from " . ( $machine->ssh_user // 'the connecting user' ) . " on $name",
                    done => sub { !$machine->file_exists($ak) || index( $machine->read_text($ak) // q{}, $material ) < 0 },
                    do   => sub {
                        my $contents = $machine->read_text($ak);
                        die "Could not read $ak on $name; refusing to rewrite it blind\n" unless $contents;
                        $machine->write_text( $ak, join( q{}, map { "$_\n" } grep { index( $_, $material ) < 0 } split m/\n/, $contents ) )
                          or die "Could not write $ak on $name\n";
                    },
                };
            },
        };
    }

    # Without access there is nothing to make, and only what to take back.
    delete $_->{apply} for %grant ? () : @steps;
    return @steps;
}

sub template_files {
    return (
        'trogrunner.admin_authorized_keys.tt' => 'trogrunner.admin_authorized_keys',
        'trogrunner.recipes.yaml.tt'          => 'trogrunner.recipes.yaml',
        'trogrunner.hypervisors.conf.tt'      => 'trogrunner.hypervisors.conf',
        'trogrunner.fetchcache-ca.crt.tt'     => 'trogrunner.fetchcache-ca.crt',
        'trogrunner.known_hosts.tt'           => 'trogrunner.known_hosts',
        'trogrunner.ssh_config.tt'            => 'trogrunner.ssh_config',
        'trogrunner.profile.tt'               => 'trogrunner.profile',
        'trogrunner.owner.sh.tt'              => 'trogrunner-owner.sh',
        'trogrunner.bwrap.apparmor.tt'        => 'trogrunner.bwrap.apparmor',
        'trogrunner.completion.bash'          => 'trogrunner.completion.bash',
        'trogrunner.reboot-check.tt'          => 'trogrunner-reboot-check',
        'trogrunner.tmux.conf.tt'             => 'trogrunner.tmux.conf',
    );
}

=head3 datadirs

The configuration directory, relative to install_dir/domain.  It exists before
the fragment runs, with the same owner as the rest of the domain.  The fragment
links the F</etc/trog-provisioner> of the guest to it.

The runner creates C<ips.db> in there the first time it assigns an address.
This database records which guest holds which address.  In a directory that
root owns, the first C<bin/new_config> on the runner fails with a SQLite
error.  Because it is under C<install_dir>, the next rebuild salvages the
database.

Returns the directory, as a list.

    my @dirs = $recipe->datadirs();

=cut

sub datadirs {
    return qw{etc/trog-provisioner};
}

=head3 guest_secrets

The key that a hypervisor is asked to trust.  It is in the secret store, not in
the domain directory.

It declares the key only when C<grant> asks a hypervisor to trust it, which
is when C<hypervisor_access> is not C<none>.  With C<none>, nothing uses the
key, and F<trogrunner-owner.sh> does not give it back its owner and mode after
the data target resets every mode under the domain directory.

The key stays in the store, and is not made again on each provision.  So a
rebuild gets the same key, and the line that the hypervisor has still matches.

The key is ed25519, which keeps an F<authorized_keys> line short enough to
read, and is also why F<bin/preflight> suggests it.  The secret is the private
key as text, without the last newline.
C<new_ssh_private_key()> of L<Provisioner::Utils> makes it so that OpenSSH and CryptX
can both read it.

The owner is the account that provisions: C<provision_user>, else C<user>,
else C<admin_user>, as L</THE PROVISIONING ACCOUNT> says.  F<t/guest_secrets.t>
expects that owner after the build.  A caller that passes none of the three
gets C<root>, and must use only the paths and the references.

=over 4

=item install_dir - Str - the directory that holds the domains

=item domain - Str - the domain

=item provision_user - Str - optional: the account that provisions

=item user - Str - optional: the service user

=item admin_user - Str - optional: the admin user

=back

Returns a map from the path of the key on the guest to its declaration, as a
list of pairs, or an empty list without access.

    my %files = $recipe->guest_secrets( '/opt/domains', 'test.test', %opts );

=cut

sub guest_secrets {
    my ( $self, $install_dir, $domain, %opts ) = @_;
    return () unless $self->grant( \%opts );
    my $who = $opts{provision_user} // $opts{user} // $opts{admin_user} // 'root';

    return (
        "$install_dir/$domain/.ssh/id_ed25519" => {
            ref      => key_ref($domain),
            generate => sub { Provisioner::Utils::new_ssh_private_key( Ed25519 => $ED25519_BITS, 'trog-provisioner runner' ) },
            owner    => "$who:$who",
            mode     => '0600',
        },
    );
}

=head3 remote_files

The configuration directory and the checkout, salvaged off the guest that is
replaced.

The important file in the first is C<ips.db>.  The runner made it the first
time it assigned an address, and it is the only record of which guest holds
which address.  Without it, the next guest can get an address that something
already has.

The whole directory, not that one file, because C<bin/new_config> fetches
these with C<get_dir>.  An entry that is not a directory makes rsync fail.

Both paths are always returned, because this is a class method and cannot see
C<checkout>.  A path that is not on the guest is not an error for the salvage.

=over 4

=item install_dir - Str - the directory that holds the domains

=item domain - Str - the domain

=back

Returns a map from each path on the guest to its place in the data directory,
as a list of pairs.

    my %path_map = $recipe->remote_files( '/opt/domains', 'test.test' );

=cut

sub remote_files {
    my ( $self, $install_dir, $domain ) = @_;

    return (
        "$install_dir/$domain/etc/trog-provisioner/" => 'etc/trog-provisioner/',
        "$install_dir/$domain/trog-provisioner/"     => 'trog-provisioner/',
    );
}

=head3 remote_skip

The private key, and the secret store of the runner.  A secret salvaged off a
guest goes into the domain directory, then into C<data.tar.gz> and every
backup.  C<remote_skip> exists to prevent that.

B<Not> the configuration files.  The salvaged copy is the configuration of
the runner, which the fragment leaves as it is, see L</THE CONFIGURATION>.
And if every file in a directory is skipped, the directory comes off the guest
empty.  That looks the same as a failed fetch, and the salvage-gap check
refuses to rebuild over it.

Returns the names of the files, as a list.

    my @patterns = $recipe->remote_skip();

=cut

sub remote_skip {
    return qw{id_ed25519 secrets.kdbx};
}

sub tests {
    return qw{trogrunner.tt};
}

=head2 $recipe->fetch_hosts()

GitHub, which serves the checkout that this recipe clones.  Only the host of
the default is declared, because C<fetch_hosts> is asked of the class without
a configuration.  A C<repo_url> that points somewhere else goes directly
upstream.

Returns the host name, as a list.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    my ( $self, %opts ) = @_;
    return Provisioner::Utils::host_of( $opts{repo_url} // $REPO ) || ();
}

1;

package Trog::Guest;

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;
use parent 'Trog::Machine';

use File::Slurper();
use File::Temp();
use Net::EmptyPort();
use JSON::MaybeXS();
use Trog::Config();
use Trog::Credentials();
use Trog::Secrets();

=head1 NAME

Trog::Guest - a VM that was just built, and the waits until it is ready

=head1 SYNOPSIS

    use Trog::Guest();

    my $domain = 'vm.example.test';

    my $guest = Trog::Guest->new(
        name     => $domain,
        host     => '203.0.113.10',
        user     => 'ubuntu',
        key_path => "/opt/domains/$domain/key.rsa",
    );

    $guest->wait_for_ssh() or die "$domain never came up";
    $guest->put_file('setup.sh', "/root/setup-$domain.sh", sudo => 1, mode => '0755');
    $guest->wait_for_cloud_init();
    $guest->wait_for_makefile();

=head1 DESCRIPTION

The other end of the job from L<Trog::HV>.  A hypervisor makes the machine,
and this class waits for it.  L<Trog::Machine> owns the connection, the
commands and the file transfers, and says why none of them use sftp.

A new guest is not ready for its first few minutes, in several separate ways.
Each way needs a different check, and each check is a method here.

=head1 CLASS METHODS

=head2 new(%opts)

=over 4

=item host - Str - the address of the guest; required

=item user - Str - the account to log in as

=item key_path - Str - the private key to log in with

=item name - Str - what messages call this guest

=back

The options below are optional but for C<host>, and a connection nearly always
needs C<user> and C<key_path>.  Dies when C<host> is missing.

Returns a Trog::Guest object.

    my $guest = Trog::Guest->new( name => 'vm.test.test', host => '203.0.113.10', user => 'ubuntu' );

=cut

# How long to wait for things a guest does only once, on first boot.
our $BOOT_TIMEOUT = 300;

# Seconds between connection attempts, the default of Net::OpenSSH::More.
# Named here because wait_for_ssh divides the boot timeout by it.
our $SSH_RETRY_INTERVAL = 6;

# The whole Makefile runs inside this timeout, not only the waits.  The first
# wait is on the at queue, and the job stays there for the whole build.  The
# longest build installs perl from source and ninety-odd distributions after it.
# It takes about twenty minutes.
#
# Trog::Machine::hang_limit must allow at least this long, or it treats a guest
# that is still building as hung.  It reads its limit from each command.
our $SETUP_TIMEOUT = $ENV{TROG_SETUP_TIMEOUT} || '90m';

# The build writes the status file as make exits, so it exists when the log
# closes.  A missing file does not come later, so a longer wait only hangs.
our $STATUS_GRACE = '60s';

# How many seconds in a row the guest has nothing that could start make, before
# wait_for_makefile gives up.  A few, so that the moment between atd taking the
# job and the job starting setup.sh is not taken for nothing.
our $NEVER_GRACE = 10;

# What ssh exits with when the connection drops under a command.
our $SSH_DROPPED = 255;

# How many times wait_for_cloud_init connects again after a drop.  cloud-init
# reboots at most once, and the rest allows for a connection that opened while
# the guest shut down.
our $MAX_RECONNECTS = 3;

# The keys that key_path fetched from the store in this run, by domain, each
# with the temporary file that holds it.
my %MATERIALISED;

sub new {
    my ( $class, %opts ) = @_;

    die "A guest needs a host to connect to\n" unless $opts{host};
    return $class->SUPER::new(%opts);
}

=head1 IDENTITY

=head2 name

Returns the name that messages use for this guest, or its address when it has
no name.

    my $name = $guest->name;

=head2 describe

Returns C<name (user@host)> when the guest has a name, and C<user@host> when it
does not.  With no C<user>, the address is only the host.

    print 'Connecting to ' . $guest->describe . "\n";

=cut

sub name ($self) { return $self->{name} // $self->ssh_host }

sub describe {
    my ($self) = @_;
    my $target = $self->ssh_target;
    return defined $self->{name} ? "$self->{name} ($target)" : $target;
}

=head1 WAITING

=head2 wait_for_ssh(%opts)

=over 4

=item timeout - Int - seconds to wait, 300 by default

=back

Waits until an SSH connection to the guest opens.

Returns the guest, a Trog::Guest object.

Two things must be true.  The port must be open, I<and> the connection must
succeed.  A VM that listens but does not yet accept our key is of no use.  A
check of the port alone gives a confusing failure three steps later.

Dies when the port does not open within C<timeout>, or when the connection does
not open in about the same time.

    $guest->wait_for_ssh( timeout => 600 );

=cut

sub wait_for_ssh {
    my ( $self, %opts ) = @_;
    my $timeout = $opts{timeout} // $BOOT_TIMEOUT;

    print 'Waiting for ' . $self->ssh_host . ":22 to come live...\n";
    Net::EmptyPort::wait_port( { host => $self->ssh_host, port => 22, max_wait => $timeout } )
      or die 'SSH port on ' . $self->describe . " never came up after ${timeout}s\n";

    # The same window as the port, not the one minute of the library.  sshd
    # answers long before cloud-init writes authorized_keys, and ssh-import-id
    # fetches some of those keys from GitHub.  Until then the guest answers
    # "Permission denied".  The library does not retry a refusal by default,
    # because each retry offers every key in the agent again.  A host that
    # counts failed logins bans you for that.  Here a refusal is the normal
    # state of a machine that is still being built.
    $self->ssh(
        retry_interval        => $SSH_RETRY_INTERVAL,
        retry_max             => int( $timeout / $SSH_RETRY_INTERVAL ) || 1,
        retry_on_auth_failure => 1,
    ) or die 'Could not establish an SSH connection to ' . $self->describe . "\n";
    return $self;
}

=head2 disconnect

Closes the connection, if one is open.

Returns the guest, a Trog::Guest object.  The next call
to L<Trog::Machine/ssh> then opens a new one, with the options of that call.

Use it after the guest rebooted.  L<Net::OpenSSH::More> opens a new master
when a command fails to start, but its object keeps the old one, so the command
fails again.

    $guest->disconnect->wait_for_ssh();

=cut

sub disconnect ($self) {
    delete $self->{ssh};
    return $self;
}

=head2 wait_for_cloud_init($domain, %opts)

=over 4

=item domain - Str|Undef - the domain of the guest, its name by default

=item timeout - Str - how long C<timeout> on the guest waits, such as C<90m>

=back

Waits for cloud-init to finish, then makes sure that it told the truth.
The default C<timeout> is C<$SETUP_TIMEOUT>.

Returns 1.

The wait ends when F</var/log/cloud-init-output.log> says C<Boot configuration
complete.>  cloud-init reboots the guest after its upgrade when the upgrade asks
for that, which drops the connection.  Then this waits for ssh again, as
L</wait_for_ssh(%opts)> does, and waits again, up to C<$MAX_RECONNECTS> times.

cloud-init can say that it is complete after a run in which some modules failed.
So this then reads C<cloud-init analyze dump>, and runs again each module that
came back C<FAIL> the last time that it ran.  It first removes the semaphore of
that module, because otherwise cloud-init does not run it a second time.

Dies when the wait fails or times out, or when C<cloud-init analyze dump> does
not return a JSON array.

    $guest->wait_for_cloud_init( undef, timeout => '30m' );

=cut

sub wait_for_cloud_init {
    my ( $self, $domain, %opts ) = @_;
    my $timeout = $opts{timeout} // $SETUP_TIMEOUT;
    $domain //= $self->name;

    print "Waiting up to $timeout for Cloud-init to finish...\n";
    my $wait       = qq{sudo -n timeout $timeout bash -c 'until grep "Boot configuration complete." /var/log/cloud-init-output.log; do sleep 1; done;'};
    my $rc         = $self->run_cmd($wait);
    my $reconnects = 0;
    while ( $rc == $SSH_DROPPED && $reconnects++ < $MAX_RECONNECTS ) {
        print 'The connection to ' . $self->describe . " dropped, as it does when cloud-init reboots the guest after its upgrade.\n";
        $self->disconnect->wait_for_ssh();
        $rc = $self->run_cmd($wait);
    }
    print "Done!\n";
    die 'Cloud init reported failure on ' . $self->describe . ", investigate the machine\n" if $rc;

    my $raw    = $self->capture_sudo(qw{cloud-init analyze dump});
    my $parsed = eval { JSON::MaybeXS->new( utf8 => 1 )->decode($raw) };
    die "cloud-init analyze dump on " . $self->describe . " did not return a JSON array\n"
      unless ref $parsed eq 'ARRAY';

    # The dump holds every boot, and the module that the reboot after the upgrade
    # cut fails on the first and succeeds on the second, so its last result counts.
    my ( @order, %last );
    foreach my $event ( grep { defined $_->{result} && defined $_->{name} } @$parsed ) {
        push( @order, $event->{name} ) unless exists $last{ $event->{name} };
        $last{ $event->{name} } = $event->{result};
    }

    foreach my $name ( grep { $last{$_} eq 'FAIL' } @order ) {
        my ( undef, $mtarget ) = split( m{/}, $name );
        next unless $mtarget;
        my ( $stage, $target ) = split( m/-/, $mtarget );
        next unless $target;

        print "$target failed during $stage, re-running...\n";
        $self->run_sudo( qw{rm}, "/var/lib/cloud/instances/$domain/sem/$stage\_$target" );
        print $self->capture_sudo( qw{cloud-init single --name}, $target ) . "\n\n";
    }
    return 1;
}

=head2 wait_for_makefile($domain, %opts)

=over 4

=item domain - Str|Undef - the domain of the guest, its name by default

=item timeout - Str - how long C<timeout> on the guest waits, such as C<90m>

=back

Waits for the Makefile of the payload to run.  The default C<timeout> is
C<$SETUP_TIMEOUT>.

C<at> starts the Makefile, so there are five waits, in this order:

=over 4

=item * The at queue empties.

=item * The log, F</var/log/$domain.setup.log>, appears.  This wait gives up
when the log is not there, nothing is in the at queue, and no F<setup.sh> runs,
for C<$NEVER_GRACE> seconds in a row.  Then nothing is going to start make, and
this dies with the reason and the end of F</var/log/cloud-init-output.log>.  An
example is a guest whose packages failed to install, so that C<at> is not there
and cloud-init never queued F<setup.sh>.

=item * No process has the log open.

=item * The at queue empties again, because the Makefile can queue more jobs of
its own.

=item * The status file, F</var/log/$domain.setup.status>, appears.
F<setup.sh> writes it as make exits, so this wait is only C<$STATUS_GRACE>.

=back

Returns true when make exited zero.  Returns false when make exited non-zero,
and also when the build recorded no status.  Dies when nothing is going to start
make.  The status comes from a file because C<make | tee> reports the exit
code of tee, and never that of make.

    $guest->wait_for_makefile() or die "The build failed\n";

=cut

sub wait_for_makefile {
    my ( $self, $domain, %opts ) = @_;
    my $timeout = $opts{timeout} // $SETUP_TIMEOUT;
    $domain //= $self->name;

    my $log    = "/var/log/$domain.setup.log";
    my $status = "/var/log/$domain.setup.status";
    my $atq    = qq{sudo -n timeout $timeout bash -c 'until [ \$(atq | wc -l) = 0 ]; do sleep 1; done;'};

    print "Waiting up to $timeout for ATD queue to flush...\n";
    $self->run_cmd($atq);

    # Exit 3 when nothing is queued or running that could start make.  The
    # bracket keeps pgrep from matching this command line, which names setup.sh.
    print "Waiting up to $timeout for Makefile payload to start...\n";
    my $never = 3;
    my $start = $self->run_cmd( qq{sudo -n timeout $timeout bash -c 'idle=0; until [ -f $log ]; do } . qq{if [ "\$(atq 2>/dev/null | wc -l)" = 0 ] && ! pgrep -f "/root/setu[p][.]sh" >/dev/null; then idle=\$((idle + 1)); [ \$idle -ge $NEVER_GRACE ] && exit $never; else idle=0; fi; } . q{sleep 1; done;'} );
    if ( $start == $never ) {
        my $why =
          $self->run_cmd('command -v atq >/dev/null') == 0
          ? 'setup.sh is not queued and not running, so it was never queued or it ended before make'
          : 'at is not installed, so cloud-init could not queue setup.sh';
        my $tail = $self->capture_sudo(qw{tail -n 20 /var/log/cloud-init-output.log}) // '';
        die "The build of $domain never started on " . $self->describe . ": $why.\n" . "The end of /var/log/cloud-init-output.log:\n$tail\n";
    }

    print "Waiting up to $timeout for Makefile payload to finish...\n";
    $self->run_cmd(qq{sudo -n timeout $timeout bash -c 'while lsof | grep $log; do sleep 1; done;'});

    print "Waiting up to $timeout for any makefile queued ATD jobs to flush...\n";
    $self->run_cmd($atq);

    print "Waiting up to $STATUS_GRACE for the build to record its result...\n";
    $self->run_cmd(qq{sudo -n timeout $STATUS_GRACE bash -c 'until [ -f $status ]; do sleep 1; done;'});
    my $result = $self->capture_sudo( q{cat}, $status ) // '';
    $result =~ s/\s+//g;

    print "Last log:\n" . ( $self->capture_sudo( q{tail}, $log ) // '' ) . "\n\nDone!\n";
    return $result eq '0';
}

# The file that F<bin/provision> writes on the guest after it places the secrets
# of C<$domain>, the files that F<guest-secrets.yaml> names.  When the domain has
# any, F<setup.sh> waits for this file before it starts make, and removes it when
# it has seen it, so that the next build of the domain waits for its own.
# @param   domain  Str  the domain of the guest
# @returns Str  the path of the file on the guest
# @example my $marker = Trog::Guest->secrets_marker('vm.test.test');
sub secrets_marker {
    my ( undef, $domain ) = @_;
    return "/root/.guest-secrets-$domain";
}

=head1 THE KEY

A guest is reached with an SSH key.  The private half is the credential for
that machine, so it lives in the secret store and not in the domain directory.
Anything that can read that directory can read a file in it: a process that runs
as the same user, a stolen disk, a backup of F</opt/domains>.

This section has the two halves of that.  The provision that makes a key puts it
in the store, and everything that uses a key gets it back out.

=head2 A domain keeps the key it has

A key lasts as long as the domain does.
C<guest_keypair()> of L<Provisioner::Recipe::ubuntu> makes one only for a domain that
has none, and gives the reasons.  C<seal_key> says why it overwrites the key in
the store.

=head2 A key on disk still works

C<key_path> returns the file when there is one.  A domain with a F<key.rsa> on
disk continues to use it.  F<bin/new_config> seals that key the next time it
generates the domain.  Nothing needs a migration, and no run is necessary first.

=head2 They are the domain's, not a guest's

These are class methods that take a domain, not methods on a guest.  Two
callers have no guest.  F<bin/new_config> seals the key before the guest exists
or has an address, and F<bin/guest_key> gets only a domain.  C<new> refuses a
guest with no host, so instance methods need an invented one.

=cut

# The reference under which the store keeps the key of a domain.  See
# L</THE KEY>.
# @param   domain  Str  the domain of the guest
# @returns Str  the C<secret:> reference
# @example my $ref = Trog::Guest->ref_for_key('vm.test.test');
sub ref_for_key { my ( undef, $domain ) = @_; return "secret:guests/$domain/password" }

# The path of the secret store, or undef when the installation has none.  Ask
# this before any password prompt: with no store there is no key, and a prompt
# with nobody to answer it waits instead of failing.
my sub store_path () {
    my $store = Trog::Config->path('secrets.kdbx');
    ## no critic (ValuesAndExpressions::ProhibitFiletest_f) -- whether there is a store at all
    return defined $store && -f $store ? $store : undef;
}

# Puts the private key at C<$path> into the store, and deletes the file.  See
# L</THE KEY>.
#
# It overwrites the key in the store, and does not use
# C<remember()> of L<Trog::Secrets>, which keeps the first answer forever.  A domain
# rebuilt from nothing, or a key replaced by hand, has a key the store has not
# seen.  The store must hold that one.  A key that did not change seals to the
# same bytes.
#
# The file goes only after the store has the key.
# @param   domain  Str  the domain of the guest
# @param   path    Str  the file of the private key
# @returns Bool  1 when the store has the key, or 0, with nothing changed, when
#   the file cannot be read or is empty, or when the installation has no store
# @throws  when the password prompt or the store fails.  Then the key stays on disk.
# @example Trog::Guest->seal_key( 'vm.test.test', '/opt/domains/vm.test.test/key.rsa' );
sub seal_key {
    my ( $class, $domain, $path ) = @_;

    my $private = eval { File::Slurper::read_binary($path) };
    return 0 unless $private;

    my $store = store_path() or return 0;

    # replace, not write.  write builds a new database from only what it gets,
    # and so deletes every other secret in the store.
    Trog::Secrets->replace(
        $store,
        Trog::Credentials->store_password(),
        $class->ref_for_key($domain) => $private,
    );

    # The copy that key_path fetched earlier in this run is the old key now.
    delete $MATERIALISED{$domain};

    unlink $path;
    return 1;
}

# A path to the private key of a domain that ssh can use.
#
# C<$on_disk> is the path of a F<key.rsa> in the domain directory.  The caller
# knows that path, and this class does not.  To ask L<Trog::HV> loads
# L<Sys::Virt> into everything that connects to a guest.  Also, the location of a
# domain directory is a question for L<Trog::HV>.  If C<$on_disk> exists, it is
# the answer.  See L</A key on disk still works>.
#
# Otherwise the key comes from the store.  It goes into a temporary file that this
# process owns, and the file goes away when the process exits.  A second call for
# the same domain in one run does not fetch it again, unless C<seal_key> has put
# a new key for the domain in the store since.
#
# A first build has no key yet, and without a key the callers use the agent or
# the ssh configuration.  An installation with no store gets undef with no
# password prompt, because a password has nothing to open.
# @param   domain   Str  the domain of the guest
# @param   on_disk  Str|Undef  the path of a F<key.rsa> in the domain directory
# @returns Str|Undef  the path of the key, or undef when there is no key for the
#   domain anywhere: a domain that the store does not know, or a store that
#   cannot be read, is no error
# @throws  when the temporary file of the key cannot be closed
# @example my $key = Trog::Guest->key_path( 'vm.test.test', '/opt/domains/vm.test.test/key.rsa' );
sub key_path {
    my ( $class, $domain, $on_disk ) = @_;

    ## no critic (ValuesAndExpressions::ProhibitFiletest_f) -- asking whether the old location still holds one
    return $on_disk if defined $on_disk && -f $on_disk;

    return $MATERIALISED{$domain}{path} if $MATERIALISED{$domain};

    my $store = store_path() or return undef;

    my %got = eval {
        Trog::Secrets->lookup(
            $store,
            Trog::Credentials->store_password(),
            key => $class->ref_for_key($domain),
        );
    };
    return undef unless $got{key};

    # Keep the object in the hash.  File::Temp deletes the file when the object
    # goes out of scope, and ssh then points at a path that no longer exists.
    my $tmp = File::Temp->new( TEMPLATE => "guest-key-$domain-XXXXXX", TMPDIR => 1 );
    print {$tmp} $got{key} =~ m/\n\z/ ? $got{key} : "$got{key}\n";
    close($tmp) or die "Could not close $tmp: $!\n";

    $MATERIALISED{$domain} = { handle => $tmp, path => "$tmp" };
    return $MATERIALISED{$domain}{path};
}

=head1 SEE ALSO

L<Trog::Machine>
L<Trog::HV>
L<Trog::Secrets>

=cut

1;

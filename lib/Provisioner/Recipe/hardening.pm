package Provisioner::Recipe::hardening;

#ABSTRACT: The kernel settings, the kernel modules and the firmware daemon that every guest does without, and the accounting that every guest keeps.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe};

my $MODULE_NAME = qr/\A [\w-]+ \z/;

=head1 NAME

Provisioner::Recipe::hardening - the sysctl values, the blocked kernel
modules, the removed firmware daemon and the accounting of every guest.

=head1 CONFIGURATION

Nobody has to configure this recipe.  Every distro recipe requires it, so every
guest has it.  See C<required_recipes()> of L<Provisioner::DistroRecipe>.  To change a
value for a domain, name it:

    somedomain:
        hardening:
            sysctl:
                kernel.kptr_restrict: 1
            blocked_modules:
                - dccp

=head1 DESCRIPTION

L<Provisioner::Recipe::lynis> audits each guest, and its test KRNL-6000
compares the sysctl values of the kernel with a profile.  Its tests NETW-3200
and USB-1000 look for network protocols and for USB storage that the kernel
can load on demand.  This recipe sets what a guest of this fleet can do without.

=head2 sysctl

F</etc/sysctl.d/60-hardening.conf>, which the fragment applies at once and the
kernel reads at each boot:

=over 4

=item * C<dev.tty.ldisc_autoload=0>.  An unprivileged process cannot make the
kernel load a TTY line discipline.  Line disciplines such as C<n_hdlc> had
bugs that let a local user become root.

=item * C<fs.protected_fifos=2>.  A process cannot open a FIFO in a sticky
directory such as F</tmp> that another user owns.

=item * C<fs.suid_dumpable=0>.  A setuid program writes no core dump, which
can hold the secrets that it read as root.

=item * C<kernel.kptr_restrict=2>.  Kernel addresses read as zero, also to
root, so an exploit has to find them another way.

=item * C<net.core.bpf_jit_harden=2>.  The BPF JIT blinds the constants of
every program, so that a program cannot plant code in the JIT output.

=item * C<net.ipv4.conf.all.send_redirects=0> and
C<net.ipv4.conf.default.send_redirects=0>.  A guest sends no ICMP redirects.
The VPN server forwards packets too, but its clients reach each other through
its tunnel, so a redirect never helps them.

=item * C<net.ipv4.conf.default.accept_source_route=0>.  An interface that
comes up later refuses source-routed packets.  The kernel already refuses them
on C<all>.

=back

The profile of Lynis asks for more.  These stay as they are on purpose:

=over 4

=item * C<kernel.modules_disabled>, because at 1 no module loads until the next
boot, and a guest loads modules after boot.

=item * C<net.ipv4.conf.all.rp_filter>, because the strict value 1 drops
packets on an asymmetric route, such as the one of the VPN.  Ubuntu sets 2.

=item * C<kernel.sysrq>, because the console of the hypervisor is how an
operator reaches a guest that does not answer.

=back

=head2 Blocked modules

F</etc/modprobe.d/hardening.conf> gives each module of C<blocked_modules> an
C<install> line that runs F</bin/false>, so that neither a socket of that
protocol nor a device loads it.  A C<blacklist> line alone stops only the load
by alias.  The default list is the protocols DCCP, SCTP, RDS and TIPC, which
no guest uses, and C<usb-storage>, because nobody plugs a disk into a guest.

A module that is already loaded stays loaded until the next boot.

=head2 No fwupd

fwupd updates the firmware of the devices of a machine.  A guest has no
firmware of its own: the hypervisor emulates each device.  The image of the
distribution ships fwupd anyway.  It runs as root, a timer starts it many
times a day to fetch the metadata of the firmware, and at each start it probes
every device.  The sandbox of its unit does not let it open the empty CD-ROM
drive of the seed, so each start logs an error.

So the global fragment removes fwupd.  apt removes with it what only fwupd
needs, such as udisks2, which probes the same drive at boot.  The distribution
version of this recipe names fwupd in C<dep_conflicts>, so no other package
brings it back.

=head2 Accounting

Lynis asks for process accounting in its test ACCT-9622, and for the
collection of sysstat in ACCT-9626.  Both answer a question after the fact.
Process accounting records each process that ended: the command, the user, and
the time it took.  C<lastcomm> and C<sa> read the record in
F</var/log/account/pacct>.  sysstat samples the load of the processors, the
memory and the disks every ten minutes into F</var/log/sysstat>, and C<sar>
reads it back.  So when a guest was slow at night, there is a record of what
it was doing.

So every guest gets C<acct>, C<sysstat> and C<iotop>, which shows the reads and
writes of each process as they happen.  The global fragment enables the service
of acct and the timers of sysstat.  The collector of sysstat samples the disks
too, with C<-S DISK> from F</etc/sysstat/sysstat>.

The fragment also sets C<ENABLED="true"> in F</etc/default/sysstat>, which is
what Lynis reads.  The timer runs C<sa1> whatever the file says, but the
postinst of sysstat enables or disables the units to match it, so without the
edit the next upgrade of the package stops the collection.  The file is the
answer to the debconf question of sysstat, and the config script of the
package reads it back into debconf, so an edit of it is kept.  An answer given
to debconf at first boot does not work: the image already has sysstat, and the
package is not configured again.

=head2 C<systemd-timesyncd> polls at least every 1024 seconds

The test TIME-3185 of Lynis warns when F</run/systemd/timesync/synchronized> is
2048 seconds old or older.  2048 seconds is also the longest poll interval of
C<systemd-timesyncd> by default, so one reply that did not arrive at that
interval was enough for a warning.  F</etc/systemd/timesyncd.conf.d/50-poll-interval.conf>
sets C<PollIntervalMaxSec=1024>.  Then the stamp stays under the threshold
while the server answers, and the warning means that sync stopped.

The fragment reloads systemd and restarts C<systemd-timesyncd> where it runs,
because it reads its configuration only when it starts.  A guest with
L<Provisioner::Recipe::ntp> runs chrony, and the packager removes C<systemd-timesyncd>
there.  So the file is read by nothing, and nothing restarts.

=head1 METHODS

=head2 args()

The schema of the options: C<sysctl>, a map from each sysctl key to an integer,
with a default for each key that L</sysctl> names, and C<blocked_modules>, a
list of names of kernel modules.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    return (
        type       => 'object',
        properties => {
            sysctl => {
                type                 => 'object',
                default              => {},
                description          => 'Each sysctl key and the value that the guest gets.  A key that the recipe does not set by default is added.',
                additionalProperties => { type => 'integer' },
                properties           => {
                    'dev.tty.ldisc_autoload'                    => { type => 'integer', default => 0 },
                    'fs.protected_fifos'                        => { type => 'integer', default => 2 },
                    'fs.suid_dumpable'                          => { type => 'integer', default => 0 },
                    'kernel.kptr_restrict'                      => { type => 'integer', default => 2 },
                    'net.core.bpf_jit_harden'                   => { type => 'integer', default => 2 },
                    'net.ipv4.conf.all.send_redirects'          => { type => 'integer', default => 0 },
                    'net.ipv4.conf.default.send_redirects'      => { type => 'integer', default => 0 },
                    'net.ipv4.conf.default.accept_source_route' => { type => 'integer', default => 0 },
                },
            },
            blocked_modules => {
                type        => 'array',
                default     => [qw{dccp sctp rds tipc usb-storage}],
                uniqueItems => 1,
                items       => { type => 'string', pattern => "$MODULE_NAME" },
                description => 'The kernel modules that the guest never loads.',
            },
        },
    );
}

=head2 template_files()

The drop-ins of sysctl, of modprobe and of C<systemd-timesyncd>, which are the
same on every guest, so it takes no list of recipes.  Accounting needs no file:
see L</Accounting>.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'hardening.sysctl.conf.tt'    => 'hardening_sysctl.conf',
        'hardening.modprobe.conf.tt'  => 'hardening_modprobe.conf',
        'hardening.timesyncd.conf.tt' => 'hardening_timesyncd.conf',
    );
}

=head2 tests()

Returns a list of the test templates that run on the guest: F<hardening.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{hardening.tt};
}

1;

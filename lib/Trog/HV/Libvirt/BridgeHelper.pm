package Trog::HV::Libvirt::BridgeHelper;

#ABSTRACT: qemu-bridge-helper, its ACL in /etc/qemu/bridge.conf, and the capability it runs with

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

use File::Basename();
use List::Util();

=head1 NAME

Trog::HV::Libvirt::BridgeHelper - qemu-bridge-helper, its ACL in
/etc/qemu/bridge.conf, and the capability it runs with

=head1 SYNOPSIS

=for test_synopsis
use v5.36;
my ( $hv, $helper );

    use Trog::HV::Libvirt::BridgeHelper();

    my @steps = (
        Trog::HV::Libvirt::BridgeHelper::grant_steps( $hv, 'runner', qw{virbr0 virbr1} ),
        Trog::HV::Libvirt::BridgeHelper::capability_steps( $hv, $helper ),
    );

    my $rules   = Trog::HV::Libvirt::BridgeHelper::rules( sub ($file) { $hv->read_text($file) } );
    my @refused = Trog::HV::Libvirt::BridgeHelper::refused( $rules, qw{virbr0 virbr1} );

=head1 DESCRIPTION

Everything here is about one program of QEMU and the file that it reads.  None
of it is about addresses: which bridge a guest is on, and what address it gets
there, is the business of L<Trog::HV/static_pools> and L<Provisioner::IPPool>.
This module only decides whether an account may put a guest on a bridge at all.

L<Trog::HV::Libvirt/RUNNER ACCOUNTS> and C<check_bridge_acl()> of
L<Trog::HV::Libvirt> use this module.  F<qemu-bridge-helper.c>, in the source of QEMU, is the
helper itself.

=head2 Why there is a qemu-bridge-helper at all

A runner account builds its guests in its own session of libvirt, and not on
the system daemon, because the C<libvirt> group that the system daemon needs is
as good as root.  L<Trog::HV::Libvirt/RUNNER ACCOUNTS> has the whole argument.

A session daemon runs as the account, and the account cannot make a tap device
or add one to a bridge.  So libvirt hands that job to C<qemu-bridge-helper>.  A
guest of a session gets an interface of the type C<bridge>, and qemu runs the
helper with the name of the bridge.  The helper makes the tap device, adds it
to the bridge, and passes the descriptor back.  It needs C<CAP_NET_ADMIN> for
that, and it is the one program here that has it.

=head2 Why it needs a capability, and an apt hook

Ubuntu installs the helper without setuid and without a capability, so it can
do nothing for a user who is not root.  L</capability_steps($hv, $helper)> gives it
C<cap_net_admin>, and writes an apt hook that sets the capability again after
each upgrade of the package, because the new file has none.

The capability lets each user who can run the helper add a tap device to a
bridge that the ACL allows, and no other bridge.  So the ACL is the only thing
that decides which bridges an account reaches.

=head2 Why this edits /etc/qemu/bridge.conf by hand

The helper reads its ACL from F</etc/qemu/bridge.conf> each time that it runs.
It denies every bridge unless a line allows it.  QEMU ships no tool that
reads or writes the file, and documents none of its syntax.  The header of
F<qemu-bridge-helper.c> says so: "There is no manual page" and "The syntax of
the ACL file is not documented anywhere".  So this module has its own reader
and writer, and what they know of the syntax comes from that source:

=over 4

=item * A line is C<allow BRIDGE>, C<allow all>, C<deny BRIDGE>, C<deny all>,
C<include FILE>, a comment that starts with C<#>, or empty.

=item * The helper allows a bridge when an C<allow> line names it or C<all>,
and no C<deny> line does.  A C<deny> wins wherever it is.

=item * C<include> names one file, with no glob, so there is no F<conf.d>.

=item * In F<bridge.conf> itself, a line that the helper cannot read makes it
fail, and then no guest of any session on the host gets onto a bridge.  In a
file that it includes, the helper keeps the lines above the bad one and drops
the rest, with a message that nobody sees.

=back

So each account gets a file of its own, F</etc/qemu/trog-runner-USER.conf>,
which this module owns whole, and one C<include> line for it in
F<bridge.conf>.  That line is the only change to the file that the
distribution and the administrator own.  This module writes only plain
C<allow> and C<include> lines, and it rewrites F<bridge.conf> through
C<rewrite_lines()> of L<Trog::Machine>, which refuses to write from a read that failed.

configd, which gives a file without a F<conf.d> one, does not fit here.  It
builds the file when a service starts, and no service reads this file: qemu
runs the helper each time that it starts a guest.

=cut

=head1 PATHS

The files and the places of the helper, as package variables so that a test can
move them.

=over 4

=item C<$CONF>

F</etc/qemu/bridge.conf>, the file that the helper reads first.

=item C<@HELPERS>

Where a distribution puts the helper, in the order that L</helper($hv)> looks.

=item C<$APT_HOOK>

The apt hook of L</capability_steps($hv, $helper)>.

=back

=cut

our $CONF     = '/etc/qemu/bridge.conf';
our @HELPERS  = qw{/usr/lib/qemu/qemu-bridge-helper /usr/libexec/qemu-bridge-helper};
our $APT_HOOK = '/etc/apt/apt.conf.d/90trog-qemu-bridge-helper';

=head1 FUNCTIONS

=head2 acl_file($user)

=over 4

=item user - Str - the name of the runner account

=back

Returns Str, F</etc/qemu/trog-runner-USER.conf>, the path of the ACL of the
account C<$user>.

    my $acl = Trog::HV::Libvirt::BridgeHelper::acl_file('runner');

=cut

sub acl_file ($user) { return "/etc/qemu/trog-runner-$user.conf" }

=head2 helper($hv)

=over 4

=item hv - Trog::HV - the hypervisor

=back

Returns Str, the first of C<@HELPERS> that the hypervisor C<$hv> has, or
nothing when it has none of them.

    my $helper = Trog::HV::Libvirt::BridgeHelper::helper($hv);

=cut

sub helper ($hv) {
    foreach my $helper (@HELPERS) {
        return $helper if $hv->file_exists($helper);
    }
    return;
}

=head2 rules($read)

=over 4

=item read - CodeRef - takes a path and returns the text of the file, or undef when
it cannot read it

=back

Returns ArrayRef, what the helper reads, as an array reference of C<[$verb, $bridge]>, where the
verb is C<allow> or C<deny> and the bridge can be C<all>.  It starts with C<$CONF> and follows each C<include>.

Dies when it cannot read a file, naming it, and when the includes go on past
32 files, which a loop of includes does.  The helper ignores a file that it
cannot read.  This does not, because a check that cannot read a file cannot
say what the helper allows.

    my $rules = Trog::HV::Libvirt::BridgeHelper::rules( sub ($file) { $hv->read_text($file) } );

=cut

sub rules ($read) {
    my ( @rules, @files );
    my @to_read = ($CONF);
    while ( defined( my $file = shift @to_read ) ) {
        push @files, $file;
        die "$CONF includes more files than this reads: " . join( ', ', @files ) . "\n" if @files > 32;

        my $text = $read->($file) // die "Could not read $file\n";
        foreach my $line ( split m/\n/, $text ) {
            my ( $verb, $what ) = $line =~ m/\A \s* (allow|deny|include) \s+ (\S+)/ or next;
            if   ( $verb eq 'include' ) { push @to_read, $what }
            else                        { push @rules,   [ $verb, $what ] }
        }
    }
    return \@rules;
}

=head2 refused($rules, @bridges)

=over 4

=item rules - ArrayRef - the rules, from L</rules($read)>

=item @bridges - Str - each name of a bridge

=back

Returns a list of Str: each of C<@bridges> that C<$rules> do not let a user
join.  That is one that no C<allow> line names, by its name or by C<all>, and
one that a C<deny> line names.

    my @refused = Trog::HV::Libvirt::BridgeHelper::refused( $rules, qw{virbr0 virbr1} );

=cut

sub refused ( $rules, @bridges ) {
    my $says = sub ( $verb, $bridge ) {
        List::Util::any { $_->[0] eq $verb && ( $_->[1] eq 'all' || $_->[1] eq $bridge ) } @$rules;
    };
    return grep { local ($_) = $_; !$says->( 'allow', $_ ) || $says->( 'deny', $_ ) } @bridges;
}

=head2 grant_steps($hv, $user, @bridges)

=over 4

=item hv - Trog::HV - the hypervisor

=item user - Str - the name of the runner account

=item @bridges - Str - each name of a bridge

=back

Returns a list of HashRef: the actions, for C<run()> of L<Trog::Steps>, that let C<$user> put the guests of its
session on each of C<@bridges>, in order:

=over 4

=item 1. An C<allow> line for each bridge in L</acl_file($user)>.  A line that is
there already stays, also for a bridge that is not in C<@bridges>.  So
F<bin/guest_network> adds its bridge without taking away one that something
else allowed.

=item 2. An C<include> of that file in C<$CONF>.

=back

    my @steps = Trog::HV::Libvirt::BridgeHelper::grant_steps( $hv, 'runner', qw{virbr0} );

=cut

# The action that includes the file of $user in $CONF.
my sub include_step ( $hv, $user ) {
    my $acl     = acl_file($user);
    my $include = "include $acl";
    return {
        what => "include $acl in $CONF",
        done => sub { $hv->holds_line( $CONF, $include ) },
        do   => sub {
            $hv->rewrite_lines( $CONF, keep => sub ($line) { $line ne $include }, add => [$include] );
        },
    };
}

sub grant_steps ( $hv, $user, @bridges ) {
    my $acl = acl_file($user);

    my $missing = sub {
        my %has = map { $_ => 1 } split m/\n/, $hv->root_text($acl);
        return grep { !$has{$_} } map { "allow $_" } @bridges;
    };

    return (
        {
            what => "let $user join " . join( ' and ', @bridges ) . " in $acl",
            done => sub { !$missing->() },
            do   => sub {
                $hv->run_sudo_or_die( qw{install -d -m 0755}, File::Basename::dirname($acl) );
                $hv->rewrite_lines( $acl, keep => sub ($line) { $line ne q{} }, add => [ $missing->() ] );
            },
        },
        include_step( $hv, $user ),
    );
}

=head2 allow_only_steps($hv, $user, @bridges)

=over 4

=item hv - Trog::HV - the hypervisor

=item user - Str - the name of the runner account

=item @bridges - Str - each name of a bridge

=back

Returns a list of HashRef: the actions that let C<$user> join each of
C<@bridges> and no other bridge, in order:

=over 4

=item 1. L</acl_file($user)> with an C<allow> line for each bridge, in that order, and
no other line.  A line for another bridge goes, whoever wrote it.

=item 2. An C<include> of that file in C<$CONF>.

=back

C<runner_account_steps> in L<Trog::HV::Libvirt> uses these, because the file of
a runner with an account holds the bridges of the block of the runner, and a
bridge that the block no longer names must not stay allowed.

    my @steps = Trog::HV::Libvirt::BridgeHelper::allow_only_steps( $hv, 'runner', qw{virbr0 virbr1} );

=cut

sub allow_only_steps ( $hv, $user, @bridges ) {
    my $acl  = acl_file($user);
    my $want = join q{}, map { "allow $_\n" } @bridges;

    return (
        {
            what => "let $user join " . join( ' and ', @bridges ) . " and no other bridge, in $acl",
            done => sub {
                join( q{}, map { "$_\n" } grep { $_ ne q{} } split m/\n/, $hv->root_text($acl) ) eq $want;
            },
            do => sub {
                $hv->run_sudo_or_die( qw{install -d -m 0755}, File::Basename::dirname($acl) );
                $hv->rewrite_lines( $acl, keep => sub ($line) { 0 }, add => [ map { "allow $_" } @bridges ] );
            },
        },
        include_step( $hv, $user ),
    );
}

=head2 revoke_steps($hv, $user)

=over 4

=item hv - Trog::HV - the hypervisor

=item user - Str - the name of the runner account

=back

Returns a list of HashRef: the actions that undo L</grant_steps($hv, $user, @bridges)> and L</allow_only_steps($hv, $user, @bridges)> for C<$user>: the C<include> line goes
out of C<$CONF>, and then L</acl_file($user)> goes.  A C<$CONF> that root cannot read
looks to these like one without the line, so it stays as it was.

    my @steps = Trog::HV::Libvirt::BridgeHelper::revoke_steps( $hv, 'runner' );

=cut

sub revoke_steps ( $hv, $user ) {
    my $acl     = acl_file($user);
    my $include = "include $acl";
    return (
        {
            what => "take $acl out of $CONF",
            done => sub { !$hv->holds_line( $CONF, $include ) },
            do   => sub {
                $hv->rewrite_lines( $CONF, keep => sub ($line) { $line ne $include } );
            },
        },
        {
            what => "remove $acl",
            done => sub { !$hv->file_exists($acl) },
            do   => sub { $hv->run_sudo_or_die( qw{rm -f}, $acl ) },
        },
    );
}

=head2 capability_steps($hv, $helper)

=over 4

=item hv - Trog::HV - the hypervisor

=item helper - Str - the path of the helper, from L</helper($hv)>

=back

Returns a list of HashRef: the actions that let the helper at C<$helper> add a tap
device to a bridge: C<cap_net_admin> on it, and C<$APT_HOOK>, which sets the
capability again after each upgrade of the package.  The hook needs apt, which
a caller makes sure of first.  The second action dies when it cannot write the
hook.

    my @steps = Trog::HV::Libvirt::BridgeHelper::capability_steps( $hv, $helper );

=cut

sub capability_steps ( $hv, $helper ) {
    my $hook = join "\n", '// Written by trog-provisioner for the runner accounts on this hypervisor.  A new',
      '// qemu package puts back a qemu-bridge-helper without the capability that lets', '// an account put the guests of its session on a bridge.  See',
      '// Trog::HV::Libvirt::BridgeHelper.',                                             qq{DPkg::Post-Invoke { "if [ -e $helper ]; then setcap cap_net_admin+ep $helper; fi"; };};

    return (
        {
            what => "give $helper the capability cap_net_admin",
            done => sub { has_capability( $hv, $helper ) },
            do   => sub { $hv->run_sudo_or_die( qw{setcap cap_net_admin+ep}, $helper ) },
        },
        {
            what => "set it again after each upgrade, in $APT_HOOK",
            done => sub { $hv->root_text($APT_HOOK) eq $hook },
            do   => sub { $hv->write_text( $APT_HOOK, "$hook\n", sudo => 1, mode => '0644' ) or die "Could not write $APT_HOOK\n" },
        },
    );
}

=head2 is_last_account($hv, $user)

=over 4

=item hv - Trog::HV - the hypervisor

=item user - Str - the name of the runner account

=back

Returns Bool, true when no runner account other than C<$user> has an
L</acl_file($user)> on the hypervisor.  Something that every runner account shares
goes only with the last one.

    my $last = Trog::HV::Libvirt::BridgeHelper::is_last_account( $hv, 'runner' );

=cut

sub is_last_account ( $hv, $user ) {
    my $own = File::Basename::basename( acl_file($user) );
    my $dir = File::Basename::dirname( acl_file($user) );
    return !List::Util::any { m/\Atrog-runner-.+[.]conf\z/ && $_ ne $own } $hv->list_dir($dir);
}

=head2 capability_removal_steps($hv, $helper, $user)

=over 4

=item hv - Trog::HV - the hypervisor

=item helper - Str|Undef - the path of the helper, from L</helper($hv)>

=item user - Str - the name of the runner account

=back

Returns a list of HashRef: the actions that undo L</capability_steps($hv, $helper)> when C<$user> is the last runner
account on the hypervisor, and do nothing while L</acl_file($user)> of another one is
there, because that account still needs the helper.  Without a C<$helper> there
is no capability to take away, and only the hook goes.

    my @steps = Trog::HV::Libvirt::BridgeHelper::capability_removal_steps( $hv, $helper, 'runner' );

=cut

sub capability_removal_steps ( $hv, $helper, $user ) {
    my $last = sub { is_last_account( $hv, $user ) };

    return (
        {
            what => "remove $APT_HOOK, unless another runner account needs it",
            done => sub { !$last->() || !$hv->file_exists($APT_HOOK) },
            do   => sub { $hv->run_sudo_or_die( qw{rm -f}, $APT_HOOK ) },
        },
        (
            $helper
            ? {
                what => "take cap_net_admin away from $helper, unless another runner account needs it",
                done => sub { !$last->() || !has_capability( $hv, $helper ) },
                do   => sub { $hv->run_sudo_or_die( qw{setcap -r}, $helper ) },
              }
            : ()
        ),
    );
}

=head2 allowed_by_others($hv, $bridge, $user)

=over 4

=item hv - Trog::HV - the hypervisor

=item bridge - Str - the name of the bridge

=item user - Str - the name of the runner account

=back

Returns a list of Str: the files of the runner accounts other than C<$user>
that let their account join C<$bridge>, by name, sorted.  Empty when none does.

    my @files = Trog::HV::Libvirt::BridgeHelper::allowed_by_others( $hv, 'virbr0', 'runner' );

=cut

sub allowed_by_others ( $hv, $bridge, $user ) {
    my $own   = File::Basename::basename( acl_file($user) );
    my $dir   = File::Basename::dirname( acl_file($user) );
    my @files = sort grep {
        local ($_) = $_;
        my $file = $_;
        $file =~ m/\Atrog-runner-.+[.]conf\z/ && $file ne $own && List::Util::any { $_ eq "allow $bridge" } split m/\n/, $hv->root_text("$dir/$file");
    } $hv->list_dir($dir);
    return @files;
}

=head2 has_capability($hv, $helper)

=over 4

=item hv - Trog::HV - the hypervisor

=item helper - Str - the path of the helper, one of C<@HELPERS>

=back

Returns Bool, true when C<getcap> says that the helper at C<$helper>, one of C<@HELPERS>,
has C<cap_net_admin>.

    my $capable = Trog::HV::Libvirt::BridgeHelper::has_capability( $hv, $helper );

=cut

sub has_capability ( $hv, $helper ) {
    return index( $hv->capture_quiet( 'getcap', $helper ) // q{}, 'cap_net_admin' ) >= 0;
}

=head1 SEE ALSO

L<Trog::HV::Libvirt/RUNNER ACCOUNTS>
L<Trog::HV::Libvirt>

=cut

1;

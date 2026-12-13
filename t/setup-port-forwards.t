#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/setup-port-forwards.t - scripts/setup-port-forwards: one redirect per forward, however often ufw loads it

=cut

use Test::More;
use Capture::Tiny qw{capture_stdout};
use Test::Fatal   qw{exception};
use File::Temp    qw{tempdir};
use File::Slurper qw{read_text};
use File::Slurper::Temp();
use IPC::Run3();
use Fcntl();

use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/setup-port-forwards";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

# What ufw ships, trimmed to the lines that matter here.  There is no *nat
# table, which is why the script has to make one.
my $SHIPPED = <<'RULES';
# Don't delete these required lines, otherwise there will be errors
*filter
:ufw-before-input - [0:0]
-A ufw-before-input -i lo -j ACCEPT
COMMIT
RULES

# The before.init that ufw ships, trimmed to its case statement.
my $SHIPPED_INIT = <<'INIT';
#!/bin/sh
set -e

case "$1" in
start)
    # typically required
    ;;
stop)
    # typically required
    ;;
esac
INIT

# The live nat table, as the lines `iptables -t nat -S` prints, in a file.  The
# before.init under test runs `iptables -t nat -D ...`, so this stands in for
# iptables first on the PATH, and deletes the first matching line of that file,
# or fails as iptables does when no rule matches.
my $fakes = tempdir( CLEANUP => 1 );
my $live  = "$fakes/nat";
File::Slurper::Temp::write_text( "$fakes/iptables", <<"IPTABLES" );
#!$^X
use strict;
use warnings;
my \@args = \@ARGV;
die "fake iptables knows only -t nat -D\\n" unless "\@args[0 .. 2]" =~ m/\\A-t nat -D\\z/;
my \$rule = join ' ', '-A', \@args[ 3 .. \$#args ];
open my \$in, '<', '$live' or exit 1;
my \@lines = <\$in>;
close \$in;
my \$found;
\@lines = grep { \$found || \$_ ne "\$rule\\n" ? 1 : !( \$found = 1 ) } \@lines;
exit 1 unless \$found;
open my \$out, '>', '$live' or die \$!;
print {\$out} \@lines;
close \$out or die \$!;
exit 0;
IPTABLES
chmod 0755, "$fakes/iptables" or die "Could not make the stand-in for iptables executable: $!";
local $ENV{PATH} = "$fakes:$ENV{PATH}";

my %BUILTIN = map { $_ => 1 } qw{PREROUTING INPUT OUTPUT POSTROUTING};

# What `ufw reload` does to the live nat table with $rules: ufw-init runs
# before.init with start, and then loads the file with
# `iptables-restore --noflush`.  That flushes each user chain the input
# declares, and never a built-in one, and appends each -A.  Like
# iptables-restore, it refuses a table declared twice and a rule in, or a jump
# to, a user chain that the table has not declared above it.
sub ufw_reload {
    my ( $rules, $init ) = @_;

    File::Slurper::Temp::write_text( $live, q{} ) unless -e $live;
    IPC::Run3::run3( [ 'sh', $init, 'start' ], \undef, \my $out, \my $err );
    die "before.init start failed: $err" if $?;

    my @live = split( /\n/, read_text($live) );
    my ($nat) = $rules =~ m/^[*]nat\n(.*?)^COMMIT$/ms;
    die "more than one *nat table\n" if ( () = $rules =~ m/^[*]nat$/mg ) > 1;
    return unless defined $nat;

    my %declared;
    foreach my $line ( split( /\n/, $nat ) ) {
        if ( my ($chain) = $line =~ m/\A:(\S+)[ ]/ ) {
            $declared{$chain} = 1;
            @live = grep { !m/\A-A[ ]\Q$chain\E[ ]/ } @live unless $BUILTIN{$chain};
            next;
        }
        next unless $line =~ m/\A-A[ ]/;
        my ($chain)  = $line =~ m/\A-A[ ](\S+)/;
        my ($target) = $line =~ m/[ ]-j[ ](\S+)/;
        foreach my $named ( grep { defined && m/[[:lower:]]/ } $chain, $target ) {
            die "iptables-restore: chain $named is not declared above '$line'\n" unless $BUILTIN{$named} || $declared{$named};
        }
        push( @live, $line );
    }
    File::Slurper::Temp::write_text( $live, join( q{}, map { "$_\n" } @live ) );
    return;
}

sub rules_file {
    my $dir  = tempdir( CLEANUP => 1 );
    my $path = "$dir/before.rules";
    File::Slurper::Temp::write_text( $path,              $SHIPPED );
    File::Slurper::Temp::write_text( "$dir/before.init", $SHIPPED_INIT );
    return ( $path, "$dir/before.init" );
}

sub run_on {
    my ( $path, $init, @args ) = @_;
    no warnings 'once';
    local $Trog::Script::SetupPortForwards::FILE = $path;
    local $Trog::Script::SetupPortForwards::INIT = $init;
    my ( $said, $rc ) = capture_stdout { Trog::Script::SetupPortForwards::main(@args) };
    return ( $rc, read_text($path), $said );
}

# The rule in the live table that redirects a tcp connection on $port, walking
# PREROUTING in order and each user chain where it is jumped to.  The first
# match decides, as in the kernel.
sub redirect_for {
    my ( $port, @lines ) = @_;
    my $rules_of = sub {
        my ($chain) = @_;
        return grep { m/\A-A[ ]\Q$chain\E[ ]/ } @lines;
    };

    my @walk  = $rules_of->('PREROUTING');
    my $steps = 0;
    while ( defined( my $line = shift @walk ) ) {
        die "the walk of PREROUTING does not end; a chain jumps back into itself\n" if ++$steps > 1000;
        return $line if $line =~ m/[ ]--dport[ ]\Q$port\E[ ].*-j[ ]REDIRECT\b/;
        my ($jump) = $line =~ m/\A-A[ ]\S+[ ]-j[ ](\S+)\z/;
        unshift( @walk, $rules_of->($jump) ) if $jump && $jump =~ m/[[:lower:]]/;
    }
    return;
}

# Three loads of $rules, as by three `ufw reload`s.  The provision restarts ufw
# once, and the test of the guest reloads it once more, so three is enough to
# tell one copy from one per load.
sub reload_three_times {
    my ( $rules, $init ) = @_;
    ufw_reload( $rules, $init );
    ufw_reload( $rules, $init );
    ufw_reload( $rules, $init );
    return;
}

subtest 'a forward is redirected exactly once after any number of ufw reloads' => sub {
    unlink $live;
    my ( $path, $init ) = rules_file();
    my ( $rc, $after, $said ) = run_on( $path, $init, '443=4443' );
    is( $rc, 0, 'it succeeds' );
    like( $said, qr/^Forwarding[ ]port[ ]443[ ]to[ ]4443$/m, 'and says what it forwards' );

    is( exception { reload_three_times( $after, $init ) }, undef, 'iptables-restore accepts what it wrote, three times' );

    my @live      = split( /\n/, read_text($live) );
    my @redirects = grep { m/-j[ ]REDIRECT[ ]--to-port[ ]4443\z/ } @live;
    is( scalar(@redirects), 1, 'the redirect is in the live table once, not once per reload' ) or diag join( "\n", @live );

    my @prerouting = grep { m/\A-A[ ]PREROUTING[ ]/ } @live;
    is( scalar(@prerouting), 1, 'and PREROUTING holds one rule, whatever that rule is' ) or diag join( "\n", @live );

    like( redirect_for( 443, @live ) // q{}, qr/--to-port[ ]4443\z/, 'and a connection to 443 still reaches 4443' ) or diag join( "\n", @live );
};

subtest 'two forwards, and a second run with other ports replaces the first' => sub {
    unlink $live;
    my ( $path, $init ) = rules_file();
    run_on( $path, $init, '443=4443', '25=2500' );
    my ( undef, $after ) = run_on( $path, $init, '443=8443' );

    my $blocks = () = $after =~ m/^[#][ ]BEGIN[ ]trog-provisioner[ ]port[ ]forwards$/mg;
    is( $blocks, 1, 'before.rules holds one block' ) or diag $after;

    is( exception { reload_three_times( $after, $init ) }, undef, 'iptables-restore accepts it' );
    my @live = split( /\n/, read_text($live) );
    like( redirect_for( 443, @live ) // q{}, qr/--to-port[ ]8443\z/, '443 goes where the second run said' ) or diag join( "\n", @live );
    is( redirect_for( 25, @live ), undef, 'and 25 is no longer forwarded' )                                 or diag join( "\n", @live );

    my $init_blocks = () = read_text($init) =~ m/BEGIN[ ]trog-provisioner[ ]port[ ]forwards[ ]jump/g;
    is( $init_blocks,                                           1,      'before.init holds its block once' ) or diag read_text($init);
    is( sprintf( '%04o', Fcntl::S_IMODE( ( stat $init )[2] ) ), '0750', 'and is executable, which is when ufw runs it' );
    is( system( 'sh', '-n', $init ),                            0,      'and is still a script that sh can read' );
};

subtest 'no forwards removes the block' => sub {
    my ( $path, $init ) = rules_file();
    run_on( $path, $init, '443=4443' );
    my ( $rc, $after ) = run_on( $path, $init );
    is( $rc,              0,             'it succeeds' );
    is( $after,           $SHIPPED,      'before.rules is as ufw shipped it' );
    is( read_text($init), $SHIPPED_INIT, 'and so is before.init' );
};

subtest 'a forward that is not two port numbers is refused' => sub {
    my ( $path, $init ) = rules_file();
    like( exception { run_on( $path, $init, '443' ) },             qr/\Asetup-port-forwards:[ ]Bad[ ]arg[ ]'443'/, 'one number is refused' );
    like( exception { run_on( $path, $init, '443=4443;reboot' ) }, qr/\Asetup-port-forwards:[ ]Bad[ ]arg/,         'and so is anything after the port' );
    is( read_text($path), $SHIPPED, 'and before.rules is left alone' );
};

subtest 'a rules file that cannot be read is named' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    like(
        exception { run_on( "$dir/bogus/before.rules", "$dir/bogus/before.init", '443=4443' ) },
        qr/Cannot[ ]read[ ]\S+\/bogus\/before\.rules:[ ]/,
        'the message names the file'
    );
};

done_testing();

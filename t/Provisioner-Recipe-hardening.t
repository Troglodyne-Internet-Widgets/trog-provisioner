#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-hardening.t - every guest gets the kernel settings, an
operator can change one without losing the others, and modprobe refuses the
blocked modules

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};

use FindBin::libs;

use File::Temp();
use File::Slurper::Temp();
use IPC::Run3();

use Provisioner::Cookbook();

my %PROV = (
    template_dirs   => Provisioner::Cookbook->template_dirs('ubuntu'),
    output_dir      => '/bogus',
    distro          => 'ubuntu',
    target_packager => 'deb',
);
my $recipe   = Provisioner::Cookbook->load( 'hardening', distro => 'ubuntu' )->new(%PROV);
my $validate = sub { return $recipe->validate(@_) };

# A file of the recipe as bin/new_config renders it, from options that are
# already validated.
sub render {
    my ( $tt, %opts ) = @_;
    return $recipe->render_raw( "files/$tt", %opts );
}

subtest 'every distribution requires it' => sub {
    my %required = Provisioner::Cookbook->load('ubuntu')->new( template_dirs => [], output_dir => '/bogus' )->required_recipes();
    ok( exists $required{hardening}, 'so every guest has it, and no configuration names it' );
    is_deeply( { $required{hardening}->() }, {}, 'with nothing to configure' );
};

subtest 'args' => sub {
    my %opts = $validate->();
    is( $opts{sysctl}{'kernel.kptr_restrict'}, 2,  'a guest that names nothing gets each value' );
    is( scalar keys %{ $opts{sysctl} },        12, 'all twelve of them' ) or diag explain $opts{sysctl};
    is_deeply( $opts{blocked_modules},     [qw{dccp sctp rds tipc usb-storage}],                                                  'and the modules that no guest uses are blocked' );
    is_deeply( $opts{private_directories}, [qw{/etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cron.weekly /etc/cron.monthly}], 'and only root reads the cron directories' );

    # The defaults are on the members, so a value that an operator names
    # replaces that value and keeps the others.
    %opts = $validate->( sysctl => { 'kernel.kptr_restrict' => 1, 'kernel.dmesg_restrict' => 1 } );
    is( $opts{sysctl}{'kernel.kptr_restrict'},  1, 'an operator changes one value' );
    is( $opts{sysctl}{'kernel.dmesg_restrict'}, 1, 'and adds another' );
    is( $opts{sysctl}{'fs.suid_dumpable'},      0, 'and keeps the rest' );

    like( exception { $validate->( sysctl              => { 'fs.suid_dumpable' => 'bogus' } ) }, qr/suid_dumpable/,       'a value that is not a number is refused' );
    like( exception { $validate->( blocked_modules     => ['../bogus'] ) },                      qr/blocked_modules/,     'and so is a module name that is a path' );
    like( exception { $validate->( private_directories => ['etc/cron.d'] ) },                    qr/private_directories/, 'and a directory that is not absolute' );
    like( exception { $validate->( private_directories => ['/etc/cron.d; rm -rf /'] ) },         qr/private_directories/, 'or that the shell would read as more than a path' );
};

subtest 'the sysctl file has each value' => sub {
    my %opts = $validate->( sysctl => { 'kernel.kptr_restrict' => 1 } );
    my %file = render( 'hardening.sysctl.conf.tt', %opts ) =~ m/^([[:lower:]][\w.]+)\s=\s(\S+)$/mg;
    is_deeply( \%file, $opts{sysctl}, 'one line for each key, with the value that validation gave' );
};

subtest 'modprobe refuses each blocked module' => sub {
    my ($modprobe) = grep { -e } qw{/usr/sbin/modprobe /sbin/modprobe};
    plan skip_all => 'no modprobe here' unless $modprobe;
    my %opts = $validate->();
    my $conf = File::Temp->new( SUFFIX => '.conf' );
    File::Slurper::Temp::write_text( $conf->filename, render( 'hardening.modprobe.conf.tt', %opts ) );

    # --show-depends prints what modprobe would do, and loads nothing.
    foreach my $module ( @{ $opts{blocked_modules} } ) {
        IPC::Run3::run3( [ $modprobe, '-C', $conf->filename, '--show-depends', $module ], \undef, \my $out, \my $err );
        like( $out, qr{^install[ ]/bin/false[ ]?$}m, "modprobe would run /bin/false for $module" ) or diag "$out$err";
    }
};

subtest 'no core dumps in a session of PAM' => sub {
    my @lines = grep { m/\S/ && !m/\A\s*[#]/ } split m/\n/, render( 'hardening.limits.conf.tt', $validate->() );
    is_deeply( [ map { [split] } @lines ], [ [qw{* soft core 0}], [qw{* hard core 0}] ], 'every user gets a soft and a hard limit of 0' ) or diag explain \@lines;
};

subtest 'only root reads the private directories' => sub {
    my $fragment = $recipe->render_raw( 'hardening.global.tt', $validate->( private_directories => [qw{/etc/cron.d /etc/cron.daily}] ), packager_remove_invocation => 'apt-get remove -y' );
    my $force    = qr{--force-statoverride-add[ ]--update[ ]--add};
    my $override = qr{dpkg-statoverride[ ]$force[ ]root[ ]root[ ]0700};
    my @dirs     = $fragment =~ m{^$override[ ](\S+)$}mg;
    is_deeply( \@dirs, [qw{/etc/cron.d /etc/cron.daily}], 'dpkg gives each one the mode 0700, and keeps it' ) or diag $fragment;
    my $limits = qr{/etc/security/limits[.]d/60-hardening[.]conf};
    like( $fragment, qr{^install[ ].*[ ]hardening_limits[.]conf[ ]$limits$}m, 'and the limits go where pam_limits reads them' );
};

subtest 'fwupd stays off the guest' => sub {
    my @conflicts = $recipe->dep_conflicts();
    ok( ( grep { $_ eq 'fwupd' } @conflicts ), 'the packager keeps fwupd out' ) or diag "@conflicts";

    # The image ships it, so the pin alone does not take it out.
    my $fragment = $recipe->render_raw( 'hardening.global.tt', $validate->(), packager_remove_invocation => 'apt-get remove -y' );
    like( $fragment, qr{^apt-get[ ]remove[ ]-y[ ]--autoremove[ ]fwupd$}m, 'and the global fragment removes it' ) or diag $fragment;
};

subtest 'every guest keeps accounting' => sub {
    my %deps = map { $_ => 1 } $recipe->deps();
    foreach my $package (qw{acct sysstat iotop}) {
        ok( $deps{$package}, "the guest gets $package" );
    }

    my $fragment = $recipe->render_raw( 'hardening.global.tt', $validate->(), packager_remove_invocation => 'apt-get remove -y' );
    my ($enable) = $fragment =~ m{^(systemctl[ ]enable[ ]--now[ ].*)$}m;
    like( $enable // q{}, qr{[ ]acct[.]service\b},          'and the global fragment starts acct' ) or diag $fragment;
    like( $enable // q{}, qr{[ ]sysstat-collect[.]timer\b}, 'and the collect timer of sysstat' )    or diag $fragment;
    like( $fragment, qr{^sed[ ]-i[ ].*ENABLED="true".*[ ]/etc/default/sysstat$}m, 'and enables sysstat, so an upgrade keeps it enabled' ) or diag $fragment;
};

subtest 'timesyncd polls at least every 1024 s' => sub {
    my %files = $recipe->template_files();
    is( $files{'hardening.timesyncd.conf.tt'}, 'hardening_timesyncd.conf', 'the drop-in of timesyncd is rendered' );
    like( render( 'hardening.timesyncd.conf.tt', $validate->() ), qr/^\[Time\]\nPollIntervalMaxSec=1024$/m, 'at half the age at which lynis warns' );

    # A plain restart would start timesyncd beside chrony, or fail where the
    # packager removed it.
    my $fragment = $recipe->render_raw( 'hardening.global.tt', $validate->(), packager_remove_invocation => 'apt-get remove -y' );
    my %line     = map { $_ => 1 } split m/\n/, $fragment;
    ok( $line{'install -D -o root -g root -m 0644 hardening_timesyncd.conf /etc/systemd/timesyncd.conf.d/50-poll-interval.conf'}, 'the global fragment installs it' )           or diag $fragment;
    ok( $line{'if systemctl is-active --quiet systemd-timesyncd; then systemctl restart systemd-timesyncd; fi'},                  'and restarts timesyncd only where it runs' ) or diag $fragment;
};

# The hook runs as /etc/ufw/after.init runs it, with a fake sysctl that says
# what it was asked, and fails when told to.
subtest 'the hook of ufw applies the sysctl values again after ufw does' => sub {
    my %files = $recipe->template_files();
    is( $files{'hardening.after.init.tt'}, 'hardening_after_init', 'the hook is rendered' );
    my $fragment = $recipe->render_raw( 'hardening.global.tt', $validate->(), packager_remove_invocation => 'apt-get remove -y' );
    my %line     = map { $_ => 1 } split m/\n/, $fragment;
    ok( $line{'install -o root -g root -m 0750 hardening_after_init /etc/ufw/after.init.d/hardening-sysctl'}, 'and installed under a name with no dot, which run-parts runs' ) or diag $fragment;

    my $bin   = File::Temp->newdir();
    my $asked = "$bin/asked";
    File::Slurper::Temp::write_text( "$bin/sysctl", qq{#!/bin/sh\necho "\$*" >> '$asked'\nexit \${FAKE_EXIT:-0}\n} );
    chmod 0755, "$bin/sysctl" or die "chmod: $!";
    my $hook = File::Temp->new();
    File::Slurper::Temp::write_text( $hook->filename, render( 'hardening.after.init.tt', $validate->() ) );
    my $run = sub ( $arg, $fail = 0 ) {
        unlink $asked;
        local $ENV{PATH}      = "$bin:/usr/bin:/bin";
        local $ENV{FAKE_EXIT} = $fail;
        IPC::Run3::run3( [ 'sh', $hook->filename, $arg ], \undef, \my $out, \my $err );
        return ( $? >> 8, ( -e $asked ? File::Slurper::read_text($asked) : q{} ), $err );
    };

    my ( $status, $said ) = $run->('start');
    is_deeply( [ $status, $said ], [ 0, "-q -p /etc/sysctl.d/99-zz-hardening.conf\n" ], 'on start it applies the file of the recipe' );
    foreach my $arg (qw{stop flush-all}) {
        ( $status, $said ) = $run->($arg);
        is_deeply( [ $status, $said ], [ 0, q{} ], "and on $arg it does nothing, because the values do not depend on the rules" );
    }
    ( $status, undef, my $err ) = $run->( 'start', 1 );
    is( $status, 0, 'a sysctl that fails does not fail the firewall' );
    like( $err, qr/after[.]init:[ ]sysctl[ ]-p[ ]\S+[ ]failed/, 'and says so' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

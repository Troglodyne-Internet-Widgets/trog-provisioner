#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-cron.t - the cron recipe knows where OSSEC does the jobs
of its log watchers

=cut

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use Test::MockModule();
use File::Temp qw{tempdir};
use File::Slurper::Temp();
use IPC::Run3();

use FindBin::libs;

use_ok('Provisioner::Recipe::cron')         or BAIL_OUT('Provisioner::Recipe::cron does not load');
use_ok('Provisioner::Recipe::Ubuntu::cron') or BAIL_OUT('Provisioner::Recipe::Ubuntu::cron does not load');
require Provisioner::Recipe::ossec;
require Provisioner::Cookbook;

my $recipe = 'Provisioner::Recipe::cron'->new( output_dir => '/bogus', libdir => '.', target_packager => 'deb' );

subtest 'enrich' => sub {
    my $ossec = Test::MockModule->new('Provisioner::Recipe::ossec');
    my %asked;
    my $answer;
    $ossec->redefine( watches => sub { my ( undef, $domain ) = @_; $asked{$domain}++; return $answer } );

    my %base = ( domain => 'guest.test.test', admin_email => 'admin@test.test', modules => [] );

    $answer = 1;
    my %opts = $recipe->enrich(%base);
    is( $opts{ossec_watches}, 1, 'the watchers that OSSEC replaces stop where its manager watches the guest' );
    is_deeply( \%asked, { 'guest.test.test' => 1 }, 'and the recipe asks about this domain' );

    $answer = 0;
    %opts   = $recipe->enrich(%base);
    is( $opts{ossec_watches}, 0, 'and run where it does not' );
};

subtest 'deps' => sub {
    my $ubuntu = 'Provisioner::Recipe::Ubuntu::cron'->new( output_dir => '/bogus', libdir => '.', target_packager => 'deb' );
    my $ossec  = Test::MockModule->new('Provisioner::Recipe::ossec');
    foreach my $answer ( 1, 0 ) {
        $ossec->redefine( watches => sub { return $answer } );
        my $where = $answer ? 'where OSSEC watches the guest' : 'and where it does not';
        is_deeply( [ sort $ubuntu->deps( domain => 'guest.test.test' ) ], [qw{cronie debsums sysstat}], "$where, the guest gets the same packages" );
    }
};

# make -j runs the global fragments side by side, and dpkg does not wait for a
# lock that another apt of the build holds.  The PATH of the makefile puts the
# apt-get of scripts/serial_apt first, so the purge must find apt-get there.
subtest 'the global fragment purges what cron left through the apt-get on the PATH' => sub {
    my $ubuntu = 'Provisioner::Recipe::Ubuntu::cron'->new( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => '/bogus', distro => 'ubuntu', target_packager => 'deb' );
    my $ossec  = Test::MockModule->new('Provisioner::Recipe::ossec');
    $ossec->redefine( watches => sub { return 0 } );

    my $fragment = $ubuntu->render_global( domain => 'guest.test.test', admin_email => 'admin@test.test', admin_user => 'admin', script_dir => '/bogus/bin', modules => [] );
    my ($purge) = grep { index( $_, 'dpkg-query' ) >= 0 } Provisioner::Recipe->fragment_commands($fragment);
    ok( defined $purge, 'the fragment asks dpkg-query what cron left' ) or return diag $fragment;
    ( my $shell = $purge ) =~ s/\$\$/\$/g;    # what make hands the shell

    my $bin = tempdir( CLEANUP => 1 );
    my $log = "$bin/calls.log";
    File::Slurper::Temp::write_text( "$bin/dpkg-query", qq{#!/bin/sh\nprintf '%s' "\$FAKE_STATUS"\n} );
    foreach my $command (qw{dpkg apt-get}) {
        File::Slurper::Temp::write_text( "$bin/$command", qq{#!/bin/sh\necho $command "\$DEBIAN_FRONTEND" "\$@" >> '$log'\n} );
    }
    chmod 0755, map { "$bin/$_" } qw{dpkg-query dpkg apt-get};

    my $run = sub {
        my ($status) = @_;
        unlink $log;
        local $ENV{FAKE_STATUS} = $status;
        local $ENV{PATH}        = "$bin:$ENV{PATH}";
        IPC::Run3::run3( [ '/bin/bash', '-c', $shell ], \undef, \my $out, \my $err );
        return ( $? >> 8, -e $log ? File::Slurper::read_text($log) : q{} );
    };

    my ( $exit, $calls ) = $run->('rc ');
    is( $exit,  0,                                        'the command succeeds' );
    is( $calls, "apt-get noninteractive purge -y cron\n", 'where cron left its files, the apt-get on the PATH purges them, and dpkg is not called' ) or diag $shell;

    ( $exit, $calls ) = $run->('ii ');
    is_deeply( [ $exit, $calls ], [ 0, q{} ], 'where cron is installed, nothing is purged' );

    ( $exit, $calls ) = $run->(q{});
    is_deeply( [ $exit, $calls ], [ 0, q{} ], 'and where dpkg knows no cron, nothing is purged' );
};

had_no_warnings();
done_testing();

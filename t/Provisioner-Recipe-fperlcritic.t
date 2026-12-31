#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-fperlcritic.t - which accounts the C<fperlcritic> recipe runs a server for, and what it installs

=cut

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use Test::Fatal      qw{exception};
use Test::Deep       qw{cmp_bag};
use File::Temp       qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use File::Which();
use IPC::Run3();

use FindBin::libs;

use Provisioner::Cookbook();

my %COMMON = (
    domain      => 'fperlcritic.test.test',
    install_dir => '/bogus',
    admin_user  => 'someadmin',
);

# A fresh recipe per case, because validated() memoizes onto the object.
sub fresh {
    return Provisioner::Cookbook->load( 'fperlcritic', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
}

# Runs the fragment under make, with fakes of install and queue_postrun_task
# that log their arguments, and returns what they logged, one call to a line.
sub ran {
    my (@accounts) = @_;
    my $root = tempdir( CLEANUP => 1 );
    foreach my $fake (qw{install queue_postrun_task}) {
        File::Slurper::Temp::write_text( "$root/$fake", qq{#!/bin/sh\necho "$fake \$*" >> '$root/ran'\n} );
        chmod 0755, "$root/$fake" or die "chmod: $!";
    }

    my $fragment = fresh()->render( %COMMON, script_dir => $root, accounts => \@accounts, modules => [qw{fperlcritic}] );
    File::Slurper::Temp::write_text( "$root/Makefile", "all:\n" . join( q{}, map { "\t$_\n" } grep { m/\S/ } split /\n/, $fragment ) );
    local $ENV{PATH} = "$root:$ENV{PATH}";
    my $said;
    IPC::Run3::run3( [ qw{make -s -C}, $root ], \undef, \$said, \$said );
    is( $?, 0, 'the fragment runs under make' ) or diag $said;
    return [ map { s/\Q$root\E/BIN/gr } -e "$root/ran" ? split /\n/, File::Slurper::read_text("$root/ran") : () ];
}

subtest 'the fragment and enrich: the unit goes where every user manager finds it, and each account starts it once, in the postrun' => sub {
    cmp_bag(
        ran(qw{two one two}),
        [
            'install -D -o root -g root -m 0644 fperlcritic.service /etc/systemd/user/fperlcritic.service',
            'queue_postrun_task BIN/user_service one fperlcritic.service',
            'queue_postrun_task BIN/user_service two fperlcritic.service',
        ],
        'the postrun, because the perl target installs the server after this one; an account that two recipes name runs once'
    );
};

subtest 'args: accounts takes one account name or more, and nothing else' => sub {
    like( exception { fresh()->validate(%COMMON) }, qr/accounts/, 'a domain that names no account fails the build, because a server with no account does nothing' );
    like( exception { fresh()->validate( %COMMON, accounts => [] ) },                 qr/accounts/, 'and so does an empty list' );
    like( exception { fresh()->validate( %COMMON, accounts => ['Not An Account'] ) }, qr/accounts/, 'and a name that useradd refuses' );
    is( exception { fresh()->validate( %COMMON, accounts => ['some-admin_2'] ) }, undef, 'and one that it takes passes' );
};

subtest 'required_recipes: perl installs App::fperlcritic, at least the release this was checked against' => sub {
    my %required = fresh()->required_recipes();
    is_deeply( [ keys %required ],      ['perl'],                                                          'perl, and nothing else' );
    is_deeply( { $required{perl}->() }, { cpan_deps => [ { install => ['App::fperlcritic~>= 0.006'] } ] }, 'which installs App::fperlcritic, with Server::Starter and Net::Server::SS::PreFork as its prerequisites' );
};

subtest 'template_files: systemd takes every line of the unit' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    fresh()->generate_files( $dir, %COMMON, accounts => ['someadmin'], script_dir => '/bogus' );
  SKIP: {
        skip q{systemd-analyze is not installed}, 1 if !File::Which::which(q{systemd-analyze});
        IPC::Run3::run3( [ qw{systemd-analyze --user verify --man=no}, "$dir/fperlcritic.service" ], \undef, \my $out, \my $err );

        # An error in a line names its line number.  The paths of the perl of a
        # guest need not exist on the machine that runs this.
        unlike( $err, qr/fperlcritic[.]service:[[:digit:]]+:/, 'systemd reads the unit with no complaint about its lines' ) or diag $err;
    }
};

had_no_warnings();
done_testing();

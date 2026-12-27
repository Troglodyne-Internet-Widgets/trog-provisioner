#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-podman.t - which accounts the podman recipe sets up for rootless podman, and when

=cut

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use Test::Fatal      qw{exception};
use File::Temp       qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use IPC::Run3();

use FindBin::libs;

use Provisioner::Cookbook();

my %COMMON = (
    domain      => 'podman.test.test',
    install_dir => '/bogus',
    admin_user  => 'someadmin',
);

# A fresh recipe per case, because validated() memoizes onto the object.
sub fresh {
    return Provisioner::Cookbook->load( 'podman', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
}

# Runs the fragment under make, with a queue_postrun_task that logs its slot and
# its arguments, and returns what it logged, one task to a line.
sub queued {
    my (@users) = @_;
    my $root = tempdir( CLEANUP => 1 );
    File::Slurper::Temp::write_text( "$root/queue_postrun_task", qq{#!/bin/sh\necho "slot=\$POSTRUN_SLOT \$*" >> '$root/queued'\n} );
    chmod 0755, "$root/queue_postrun_task" or die "chmod: $!";

    my $fragment = fresh()->render( %COMMON, script_dir => $root, accounts => \@users, modules => [qw{podman}] );
    File::Slurper::Temp::write_text( "$root/Makefile", "all:\n" . join( q{}, map { "\t$_\n" } grep { m/\S/ } split /\n/, $fragment ) );
    my $said;
    IPC::Run3::run3( [ qw{make -s -C}, $root ], \undef, \$said, \$said );
    is( $?, 0, 'the fragment runs under make' ) or diag $said;
    return [ map { s/\Q$root\E/BIN/gr } -e "$root/queued" ? split /\n/, File::Slurper::read_text("$root/queued") : () ];
}

subtest 'each account runs rootless_podman once, before every other task of the postrun' => sub {
    is_deeply(
        queued(qw{two one two}),
        [ 'slot=0 BIN/rootless_podman one', 'slot=0 BIN/rootless_podman two' ],
        'slot 0, because the recipes that require podman run first, and their tasks need it; an account that two of them name runs once'
    );
    is_deeply( queued(), [], 'and a domain with no accounts queues nothing' );
};

subtest 'accounts takes account names, and nothing else' => sub {
    like( exception { fresh()->validate( %COMMON, accounts => ['Not An Account'] ) }, qr/accounts/, 'a name that useradd refuses fails the build' );
    is( exception { fresh()->validate( %COMMON, accounts => ['some-admin_2'] ) }, undef, 'and one that it takes passes' );
};

subtest 'it installs podman, and the id maps that rootless podman needs' => sub {
    is_deeply( [ sort( fresh()->deps() ) ], [qw{podman uidmap}], 'podman, and uidmap for newuidmap and newgidmap' );
};

had_no_warnings();
done_testing();

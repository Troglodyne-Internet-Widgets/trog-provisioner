#!/usr/bin/env perl

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/skills-teardown.t - the provisioning-recipes teardown: what a throwaway run leaves, and what it does not

=cut

use Test::More;
use Capture::Tiny    qw{capture};
use Test::MockModule qw{strict};
use Test::Fatal      qw{exception};
use File::Path       qw{make_path remove_tree};
use File::Temp       qw{tempdir};
use File::Slurper::Temp();

use FindBin;
use FindBin::libs;
use Trog::Test::Checkout();
Trog::Test::Checkout::only_in_checkout('The skill under .claude/');

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

require_ok("$FindBin::Bin/../.claude/skills/provisioning-recipes/scripts/teardown")
  or BAIL_OUT('the teardown script does not load');

sub scratch_marker {
    my ($present) = @_;

    # The script is required at runtime, so this is the only mention of its
    # package variable that the compiler ever sees.
    no warnings 'once';
    my $marker = $ENV{TROG_PROVISIONER_CONFIG} . '/' . $Trog::Skill::Teardown::MARKER;
    return unlink $marker unless $present;
    File::Slurper::Temp::write_text( $marker, "Built by scratch_config; safe to remove.\n" );
    return;
}

# Both streams, because half of what this script has to say about refusing to do
# something is said on stderr.
sub says {
    my ($code) = @_;
    my ( $out, $err, @returned ) = capture { $code->() };
    return ( "$out$err", @returned );
}

# One run of main, with bin/destroy and the configuration's removal stood in for:
# what it would have asked bin/destroy for, and what it said.
sub teardown {
    my (@args) = @_;

    my @asked;
    my $script = Test::MockModule->new( 'Trog::Skill::Teardown', no_auto => 1 );
    $script->redefine( destroy_guest => sub { my ( $domain, %how ) = @_; push @asked, { domain => $domain, %how }; return 0 } );
    $script->redefine( remove_config => sub { return 0 } );

    my ($said) = says( sub { Trog::Skill::Teardown::main(@args) } );
    return ( $said, @asked );
}

subtest 'the data directory goes with a throwaway guest, and only with one' => sub {
    scratch_marker(1);
    my ( undef, $asked ) = teardown('vm.test');
    ok( $asked->{purge_data}, 'a scratch configuration asks bin/destroy for --purge-data' );

    ( undef, $asked ) = teardown( '--keep-data', 'vm.test' );
    ok( !$asked->{purge_data}, 'unless --keep-data says to leave it' );

    scratch_marker(0);
    my $said;
    ( $said, $asked ) = teardown('vm.test');
    ok( !$asked->{purge_data}, 'and a real configuration never does' );
    like( $said, qr/not[ ]a[ ]scratch[ ]configuration/, 'saying why' );
};

subtest 'what bin/destroy is asked for' => sub {
    local $ENV{TROG_SCRATCH_PASS};
    my ( @ran, @input );
    my $run3 = Test::MockModule->new('IPC::Run3');
    $run3->redefine( run3 => sub { push @ran, $_[0]; push @input, $_[1]; $? = 0; return 1 } );    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the caller reads it afterwards, as it would from the real run3

    says( sub { Trog::Skill::Teardown::destroy_guest( 'vm.test', hypervisor => 'hv1', dryrun => 1, purge_data => 1 ) } );
    my @cmd = @{ $ran[0] }[ 2 .. $#{ $ran[0] } ];
    is_deeply( \@cmd, [qw{--purge --purge-data --hypervisor hv1 --dryrun vm.test}], 'the domain directory, the data directory, and what was passed through' );

    @ran = ();
    says( sub { Trog::Skill::Teardown::destroy_guest('vm.test') } );
    is_deeply( [ @{ $ran[0] }[ 2 .. $#{ $ran[0] } ] ], [qw{--purge vm.test}], 'and no --purge-data when it was not decided on, and no credentials without TROG_SCRATCH_PASS' );

    # bin/destroy needs the key in the store to take back a grant on another
    # guest.
    @ran   = ();
    @input = ();
    says( sub { Trog::Skill::Teardown::destroy_guest( 'vm.test', stdin => 1 ) } );
    is_deeply( [ @{ $ran[0] }[ 2 .. $#{ $ran[0] } ] ], [qw{--purge --credentials vm.test}], 'with --credentials, bin/destroy reads the block' );
    is( $input[0], \*STDIN, 'from the stdin of teardown' );

    local $ENV{TROG_SCRATCH_PASS} = 'throwaway';
    @ran   = ();
    @input = ();
    says( sub { Trog::Skill::Teardown::destroy_guest('vm.test') } );
    is_deeply( [ @{ $ran[0] }[ 2 .. $#{ $ran[0] } ] ], [qw{--purge --credentials vm.test}], 'and with TROG_SCRATCH_PASS' );
    is( ${ $input[0] }, "keepass: throwaway\n\n", 'which it is given as the block' );

    my ( undef, $asked ) = teardown( '--credentials', 'vm.test' );
    ok( $asked->{stdin}, 'teardown --credentials says so' );
};

subtest 'tearing one guest down keeps the configuration the others are built from' => sub {
    my $scratch = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $scratch;
    make_path("$scratch/recipes.d");
    for my $item (qw{cache.test consumer.test}) { File::Slurper::Temp::write_text( "$scratch/recipes.d/$item.yaml", "$item:\n    ntp:\n" ); }

    # Not a scratch configuration: nothing in it is touched, whatever it holds.
    my ( $said, $rc ) = says( sub { Trog::Skill::Teardown::remove_config( 'cache.test', 0 ) } );
    is( $rc, 1, 'refused without the marker' );
    ok( -e "$scratch/recipes.d/cache.test.yaml", 'and nothing removed' );

    scratch_marker(1);
    ( $said, $rc ) = says( sub { Trog::Skill::Teardown::remove_config( 'cache.test', 1 ) } );
    like( $said, qr/Would[ ]remove[ ]\N*cache\.test\.yaml\N*consumer\.test/, 'a dry run says what it would keep, and for whom' );
    ok( -e "$scratch/recipes.d/cache.test.yaml", 'and keeps it' );

    ( $said, $rc ) = says( sub { Trog::Skill::Teardown::remove_config( 'cache.test', 0 ) } );
    ok( !-e "$scratch/recipes.d/cache.test.yaml",   'the domain torn down leaves the configuration' );
    ok( -e "$scratch/recipes.d/consumer.test.yaml", 'the other stays in it' );
    like( $said, qr/still[ ]configures[ ]consumer\.test/, 'and says why the rest is kept' );

    ( $said, $rc ) = says( sub { Trog::Skill::Teardown::remove_config( 'consumer.test', 0 ) } );
    is( $rc, 0, 'the last one out' );
    ok( !-e $scratch, 'takes the configuration with it' );
};

# The data source of a scratch configuration is inside it, so removing the
# configuration with its last domain took the data that --keep-data had kept.
subtest 'data kept with --keep-data keeps the configuration that it is in' => sub {
    my $scratch = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $scratch;
    make_path( "$scratch/recipes.d", "$scratch/data/one.test", "$scratch/data/two.test" );
    File::Slurper::Temp::write_text( "$scratch/recipes.yaml", "_base:\n    _global:\n        data_source: $scratch/data\n" );
    for my $item (qw{one.test two.test}) { File::Slurper::Temp::write_text( "$scratch/recipes.d/$item.yaml", "$item:\n    ntp:\n" ); }
    for my $item (qw{one.test two.test}) { File::Slurper::Temp::write_text( "$scratch/data/$item/state",     "kept\n" ); }
    scratch_marker(1);

    # Both torn down with --keep-data: bin/destroy left their data directories.
    says( sub { Trog::Skill::Teardown::remove_config( 'one.test', 0 ) } );
    my ( $said, $rc ) = says( sub { Trog::Skill::Teardown::remove_config( 'two.test', 0 ) } );
    is( $rc, 0, 'the last domain out' );
    ok( -e "$scratch/data/two.test/state",      'leaves the data that was kept' );
    ok( !-e "$scratch/recipes.d/two.test.yaml", 'and takes the domain out of the configuration' );
    like( $said, qr/holds[ ]the[ ]data[ ]kept[ ]for[ ]one\.test,[ ]two\.test/, 'saying whose data keeps it' );

    ( $said, $rc ) = says( sub { Trog::Skill::Teardown::remove_config( 'two.test', 1 ) } );
    like( $said, qr/Would[ ]remove\N*keep[ ]the[ ]scratch[ ]config\N*one\.test/, 'a dry run says the same' );

    # Torn down again without --keep-data: bin/destroy took its data first.
    remove_tree("$scratch/data/one.test");
    says( sub { Trog::Skill::Teardown::remove_config( 'one.test', 0 ) } );
    ok( -e "$scratch/data/two.test/state", 'while any kept data is left, the configuration stays' );

    remove_tree("$scratch/data/two.test");
    ( $said, $rc ) = says( sub { Trog::Skill::Teardown::remove_config( 'two.test', 0 ) } );
    is( $rc, 0, 'and the teardown that takes the last of it' );
    ok( !-e $scratch, 'takes the configuration too' );

    my $elsewhere = tempdir( CLEANUP => 1 );
    make_path("$elsewhere/one.test");
    is_deeply( [ Trog::Skill::Teardown::kept_data( $scratch, $elsewhere ) ], [], 'a data source outside the configuration keeps nothing, because removing it loses nothing' );
    is_deeply( [ Trog::Skill::Teardown::kept_data( $scratch, undef ) ],      [], 'and neither does none' );
};

subtest 'a run with no configuration named refuses, and does not fall back to the real one' => sub {
    is( Trog::Skill::Teardown::require_config(), $ENV{TROG_PROVISIONER_CONFIG}, 'the directory that the variable names' );

    local $ENV{TROG_PROVISIONER_CONFIG};
    like( exception { Trog::Skill::Teardown::require_config() }, qr/TROG_PROVISIONER_CONFIG[ ]is[ ]not[ ]set/, 'unset' );

    local $ENV{TROG_PROVISIONER_CONFIG} = q{};
    like( exception { Trog::Skill::Teardown::require_config() }, qr/TROG_PROVISIONER_CONFIG[ ]is[ ]not[ ]set/, 'and empty' );

    my @asked;
    my $script = Test::MockModule->new( 'Trog::Skill::Teardown', no_auto => 1 );
    $script->redefine( destroy_guest => sub { push @asked, [@_]; return 0 } );
    local $ENV{TROG_PROVISIONER_CONFIG};
    like( exception { Trog::Skill::Teardown::main('vm.test') }, qr/is[ ]not[ ]set/, 'teardown refuses' );
    is_deeply( \@asked, [], 'before it asks bin/destroy for anything' );
};

subtest 'the configuration can come from --config' => sub {
    local $ENV{TROG_PROVISIONER_CONFIG};
    my $bogus = tempdir( CLEANUP => 1 ) . '/bogus';
    my @asked;
    my $script = Test::MockModule->new( 'Trog::Skill::Teardown', no_auto => 1 );
    $script->redefine( destroy_guest => sub { push @asked, [@_]; return 0 } );
    $script->redefine( remove_config => sub { return 0 } );
    $script->redefine( pod2usage     => sub { my %usage = @_; die "usage $usage{-exitval}\n" } );

    foreach my $args ( [ '--config', $bogus, 'vm.test' ], [ "--config=$bogus", 'vm.test' ], [ '--keep-config', '--config', $bogus, 'vm.test' ] ) {
        delete $ENV{TROG_PROVISIONER_CONFIG};
        @asked = ();
        my $rc;
        capture { $rc = Trog::Skill::Teardown::main(@$args) };
        is( $rc,                           0,         "teardown @$args exits 0, with no variable set" );
        is( $ENV{TROG_PROVISIONER_CONFIG}, $bogus,    'and names the configuration for itself and what it runs' );
        is( $asked[0][0],                  'vm.test', 'and tears down the domain after it' );
    }

    @asked = ();
    my $refused;
    capture {
        $refused = exception { Trog::Skill::Teardown::main(qw{--keep-confg vm.test}) }
    };
    is( $refused, "usage 2\n", 'an option that it does not know stops it with its usage' );
    is_deeply( \@asked, [], 'before it tears anything down' );
};

subtest 'the POD documents the interface' => sub {
    my $text = File::Slurper::read_text("$FindBin::Bin/../.claude/skills/provisioning-recipes/scripts/teardown");

    like( $text, qr/=item[ ]B<--keep-data>/,   'POD documents --keep-data' );
    like( $text, qr/=item[ ]B<--credentials>/, 'and --credentials' );
    like( $text, qr{bin/destroy[ ]--orphans},  'and points at the sweep, which is bin/destroy' );
};

done_testing();

#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-BuildRecord.t - the record of what built a guest, and the questions to git about it

=cut

use Test::More;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};

use FindBin;
use FindBin::libs;

use Cpanel::JSON::XS();
use File::Slurper();
use File::Temp();

use Provisioner::BuildRecord();

my $SHA    = 'a' x 40;
my $DIGEST = 'b' x 64;

# Makes the mock of Provisioner::BuildRecord a git that answers each command,
# its arguments joined by spaces, with the exit code and the output in
# %answers, and every other command with 128 and nothing.
my sub answer_git ( $mock, %answers ) {
    $mock->redefine(
        git => sub ( $checkout, @args ) {
            return @{ $answers{ join q{ }, @args } // [ 128, q{} ] };
        }
    );
    return $mock;
}

# What git says about a work tree at $SHA, on a branch, with $status as the
# output of git status.
my sub work_tree ( $branch, @status ) {
    return (
        'rev-parse --verify HEAD'     => [ 0, "$SHA\n" ],
        'rev-parse --abbrev-ref HEAD' => [ 0, "$branch\n" ],
        'status --porcelain'          => [@status],
    );
}

subtest 'checkout_state: the commit, the branch, and whether the tree is dirty' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');

    answer_git( $git, work_tree( 'master', 0, q{} ) );
    my $state = Provisioner::BuildRecord::checkout_state('/bogus');
    is( $state->{commit}, $SHA,     'the commit, without its line break' );
    is( $state->{branch}, 'master', 'and the branch' );
    ok( !$state->{dirty}, 'and a clean tree is not dirty' );

    answer_git( $git, work_tree( 'HEAD', 0, "?? lib/Provisioner/Recipe/new.pm\n" ) );
    ok( Provisioner::BuildRecord::checkout_state('/bogus')->{dirty}, 'a file that git does not know makes it dirty, as a new recipe would' );

    answer_git( $git, work_tree( 'HEAD', 128, q{} ) );
    ok( Provisioner::BuildRecord::checkout_state('/bogus')->{dirty}, 'and a status that git could not give is not taken for a clean tree' );

    answer_git($git);
    is( Provisioner::BuildRecord::checkout_state('/bogus')->{commit}, undef, 'a directory that is no work tree has no commit' );
};

subtest 'make, write_to and parse: a record goes out and comes back the same' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git( $git, work_tree( 'master', 0, " M bin/new_config\n" ) );
    my $record = Provisioner::BuildRecord::make( domain => 'web.test.test', checkout => '/bogus', digest => $DIGEST, recipes => [qw{ubuntu vm nginx}] );

    my $dir  = File::Temp::tempdir( CLEANUP => 1 );
    my $path = Provisioner::BuildRecord::write_to( $dir, $record );
    is( $path, "$dir/build.json", 'it writes build.json in the directory of the domain' );

    my $back = Provisioner::BuildRecord::parse( File::Slurper::read_binary($path) );
    is( $back->{commit},        $SHA,    'the commit' );
    is( $back->{configuration}, $DIGEST, 'the digest of the configuration' );
    is_deeply( $back->{recipes}, [qw{ubuntu vm nginx}], 'the recipes, in the order of the build' );
    ok( $back->{dirty}, 'and that the tree was dirty' );
    my $time = qr/[[:digit:]]{2} : [[:digit:]]{2} : [[:digit:]]{2}/;
    like( $back->{generated}, qr/\A [[:digit:]]{4} - [[:digit:]]{2} - [[:digit:]]{2} T $time Z \z/, 'with the time, in UTC' );
};

subtest 'parse refuses what is not a record' => sub {
    my $valid = { version => 1, domain => 'a.test', commit => undef, dirty => Cpanel::JSON::XS::false, configuration => $DIGEST, recipes => [] };
    my $json  = Cpanel::JSON::XS->new;

    like( exception { Provisioner::BuildRecord::parse('not json') }, qr/not[ ]JSON/, 'text that is not JSON' );
    like( exception { Provisioner::BuildRecord::parse( $json->encode( { %$valid, version => 2 } ) ) },          qr{/version}, 'a version that this does not read' );
    like( exception { Provisioner::BuildRecord::parse( $json->encode( { %$valid, recipes => ['rm -rf'] } ) ) }, qr{/recipes}, 'a recipe that is not a name' );
    like( exception { Provisioner::BuildRecord::parse( $json->encode( { %$valid, commit  => 'HEAD' } ) ) },     qr{/commit},  'a commit that is not one' );
    is( Provisioner::BuildRecord::parse( $json->encode($valid) )->{commit}, undef, 'and takes a record of a checkout that was no work tree' );
};

subtest 'knows_commit, changed_between and changed_after ask git' => sub {
    my $git = Test::MockModule->new('Provisioner::BuildRecord');
    answer_git(
        $git, "cat-file -e $SHA^{commit}" => [ 0, q{} ],
        "diff --name-only $SHA HEAD -- lib/x.pm templates/x.tt"          => [ 0, "templates/x.tt\n" ],
        'log --since=@1700000000 --name-only --format= HEAD -- lib/x.pm' => [ 0, "\nlib/x.pm\n\nlib/x.pm\n" ],
    );
    my @paths = qw{lib/x.pm templates/x.tt};

    ok( Provisioner::BuildRecord::knows_commit( '/bogus',  $SHA ),     'a commit that git has' );
    ok( !Provisioner::BuildRecord::knows_commit( '/bogus', 'c' x 40 ), 'and not one that it lacks' );
    is_deeply( [ Provisioner::BuildRecord::changed_between( '/bogus', $SHA, 'HEAD', @paths ) ],           ['templates/x.tt'], 'the paths that differ between two trees' );
    is_deeply( [ Provisioner::BuildRecord::changed_after( '/bogus', 1_700_000_000, 'HEAD', $paths[0] ) ], ['lib/x.pm'],       'the paths that a later commit changed, each once' );
    is_deeply( [ Provisioner::BuildRecord::changed_between( '/bogus', $SHA, 'HEAD' ) ],                   [],                 'and nothing, without asking, about no paths' );
    like( exception { Provisioner::BuildRecord::changed_between( '/bogus', $SHA, 'nowhere', $paths[0] ) }, qr/could[ ]not[ ]compare/, 'a comparison that git refuses dies' );
};

subtest 'git runs git, in the checkout' => sub {
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    my ($code) = Provisioner::BuildRecord::git( $dir, qw{rev-parse --verify HEAD} );
    isnt( $code, 0, 'a directory that is no work tree is an error, not an answer' );

    my ( $ok, $out ) = Provisioner::BuildRecord::git( "$FindBin::Bin/..", qw{rev-parse --is-inside-work-tree} );
    is( $ok,  0,        'the checkout is a work tree' );
    is( $out, "true\n", 'and git says so' );
};

done_testing();

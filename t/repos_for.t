#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

# The script is loaded when the test runs rather than when it compiles, so perl
# sees each of its package variables named once here and calls that a typo.
no warnings qw{once};

=head1 NAME

t/repos_for.t - scripts/repos_for: who it asks, what it keeps between runs, and
what it clones

=cut

use Test::More;
use Capture::Tiny       qw{capture};
use Test::MockModule    qw{strict};
use File::Temp          qw{tempdir};
use File::pushd         ();
use Cwd                 qw{getcwd};
use Cpanel::JSON::XS    ();
use File::Slurper       ();
use File::Slurper::Temp ();

use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/repos_for";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

# Clones land in the current directory and the cache under HOME, so both are
# somewhere disposable for the length of this file.
my $home = tempdir( CLEANUP => 1 );
my $work = tempdir( CLEANUP => 1 );
my $was  = getcwd();
chdir $work or BAIL_OUT("Cannot enter $work: $!");

sub row {
    my ( $entity, $name ) = @_;

    return {
        name           => $name,
        clone_url      => "https://api.test/$entity/$name.git",
        ssh_url        => "git\@api.test:$entity/$name.git",
        default_branch => 'main',
    };
}

# One run, with the API answered from a table and every command written down
# rather than run.  A clone that is not named in `fails` makes its directory the
# way a real one would, because the origin rewrite pushd()es into it.
sub repos_for {
    my (%case) = @_;

    my ( @ran, @asked );

    # no_auto: it was loaded from its path above, so there is no module to load.
    my $mock = Test::MockModule->new( 'Trog::repogetter', no_auto => 1 );
    $mock->redefine(
        repos_of => sub {
            my ( $api_url, $entity, $token ) = @_;
            push @asked, [ $api_url, $entity, $token ];
            return @{ $case{repos}{$entity} // [] };
        }
    );
    $mock->redefine(
        lineage => sub {
            my ( $api_url, $owner, $name ) = @_;
            return %{ $case{lineage}{"$owner/$name"} // {} };
        }
    );
    $mock->redefine(
        run => sub {
            my (@cmd) = @_;
            push @ran, [@cmd];
            return 0 if $case{fails} && "@cmd" =~ $case{fails};
            if ( $cmd[1] eq 'clone' ) {
                mkdir $cmd[-1];
                mkdir "$cmd[-1]/.git";
            }
            return 1;
        }
    );

    local $ENV{HOME} = $case{home} // $home;

    my $token = $case{token} // "sekrit\n";
    open( my $stdin, '<', \$token ) or die "Cannot open a handle on a string: $!";
    local *STDIN = $stdin;

    my ( $rc, $died );
    my ( $out, $err ) = capture {
        $rc   = eval { Trog::repogetter::main( @{ $case{args} } ) };
        $died = $@;
    };
    close($stdin) or die "Cannot close the token handle: $!";

    return {
        rc    => $rc,
        died  => $died,
        out   => $out,
        err   => $err,
        ran   => \@ran,
        asked => \@asked,
    };
}

sub cloned {
    my ( $result, $name ) = @_;

    return scalar grep { $_->[1] eq 'clone' && $_->[-1] eq $name } @{ $result->{ran} };
}

# The bug this file exists for.  The cache was keyed by api_url alone, so the
# first entity's answer made the second one look already known -- and the second
# was then read out of an entry holding nothing of theirs.
subtest 'a second entity on the same api_url gets its own answer' => sub {
    my $first = repos_for(
        args  => [ 'https://api.test/', 'alice' ],
        repos => { alice => [ row( 'alice', 'alpha' ) ] },
    );
    is( $first->{died}, '', 'the first entity runs' ) or diag $first->{died};
    is( $first->{rc},   0,  'and reports nothing wrong' );
    ok( cloned( $first, 'alpha' ), "alice's repository is cloned" );

    my $second = repos_for(
        args  => [ 'https://api.test/', 'bob' ],
        repos => { bob => [ row( 'bob', 'beta' ) ] },
    );
    is( scalar @{ $second->{asked} }, 1, 'the api is asked about bob' )
      or diag 'the cache answered for bob out of another entity entry';
    ok( cloned( $second, 'beta' ), "bob's repository is cloned" );
};

subtest 'an entity already in the cache is not asked again' => sub {
    my $again = repos_for(
        args  => [ 'https://api.test/', 'alice' ],
        repos => { alice => [ row( 'alice', 'alpha' ) ] },
    );
    is( scalar @{ $again->{asked} }, 0, 'the api is not asked a second time' );
    ok( !cloned( $again, 'alpha' ), 'and a checkout already there is left alone' );
};

subtest '--reset asks again' => sub {
    my $reset = repos_for(
        args  => [qw{--reset https://api.test/ alice}],
        repos => { alice => [ row( 'alice', 'alpha' ) ] },
    );
    is( scalar @{ $reset->{asked} }, 1, 'the api is asked despite the cache' );
};

subtest 'the cache is data rather than perl' => sub {
    open( my $fh, '<', "$home/.repos_for.json" ) or BAIL_OUT("no cache was written: $!");
    my $json = do { local $/; <$fh> };
    close($fh) or die "Cannot close the cache: $!";

    my $cache = eval { Cpanel::JSON::XS->new->utf8->decode($json) };
    is( ref $cache, 'HASH', 'and it parses as JSON' ) or diag $@;
    ok( exists $cache->{'https://api.test/'}{alice}, 'keyed by url and then entity' );
};

subtest 'the cache says which repositories are forks' => sub {
    my $fork_home = tempdir( CLEANUP => 1 );
    my $r         = repos_for(
        home  => $fork_home,
        args  => [qw{https://api.test/ carol}],
        repos => { carol => [ +{ %{ row( 'carol', 'own' ) }, fork => Cpanel::JSON::XS::false }, +{ %{ row( 'carol', 'forked' ) }, fork => Cpanel::JSON::XS::true } ] },
    );
    is( $r->{rc}, 0, 'it clones both' ) or diag $r->{err};

    my $cache = Trog::repogetter::read_cache("$fork_home/.repos_for.json");
    is_deeply( { map { $_ => $cache->{'https://api.test/'}{carol}{$_}{fork} } qw{own forked} }, { own => 0, forked => 1 }, 'as 1 for a fork and 0 for the rest, which the smoke of admincode reads' );
};

# What the run told git about admincode.fork in the clone $name, as the
# arguments after config.
sub marks {
    my ( $result, $name ) = @_;

    return [ map { join q{ }, @$_[ 4 .. $#$_ ] } grep { $_->[1] eq '-C' && $_->[2] eq $name && $_->[3] eq 'config' } @{ $result->{ran} } ];
}

# The remotes that the run added to the clone $name, each name with its url.
sub remotes {
    my ( $result, $name ) = @_;

    return { map { @$_[ 5, 6 ] } grep { $_->[1] eq '-C' && $_->[2] eq $name && $_->[3] eq 'remote' } @{ $result->{ran} } };
}

# A row of the list that the API gives for a fork.
sub forked {
    my ( $entity, $name ) = @_;

    return +{ %{ row( $entity, $name ) }, fork => Cpanel::JSON::XS::true };
}

# What lineage gives for a fork of $parent, in the network of $source, each an
# owner/name.
sub lineage_of {
    my ( $parent, $source ) = @_;

    return {
        parent => { full_name => $parent, ssh_url => "git\@api.test:$parent.git" },
        source => { full_name => $source, ssh_url => "git\@api.test:$source.git" },
    };
}

# The claude function of admincode cannot read the cache without jq, so the
# mark goes where git can read it.
subtest 'a clone whose origin is a fork says so in its git configuration' => sub {
    my $r = repos_for(
        home    => tempdir( CLEANUP => 1 ),
        args    => [qw{https://api.test/ papa}],
        repos   => { papa               => [ +{ %{ row( 'papa', 'papa-own' ) }, fork => Cpanel::JSON::XS::false }, forked(qw{papa papa-forked}) ] },
        lineage => { 'papa/papa-forked' => lineage_of( ('Up/papa-forked') x 2 ) },
    );
    is( $r->{rc}, 0, 'the run reports nothing wrong' ) or diag $r->{err};
    is_deeply( marks( $r, 'papa-forked' ), ['--local --bool admincode.fork true'], 'a fork is marked' );
    is_deeply( marks( $r, 'papa-own' ),    [],                                     'and a repository that is not a fork is not' );
};

subtest 'the cache keeps where each fork came from' => sub {
    my $fork_home = tempdir( CLEANUP => 1 );
    repos_for(
        home    => $fork_home,
        args    => [qw{https://api.test/ quebec}],
        repos   => { quebec         => [ forked(qw{quebec qfork}) ] },
        lineage => { 'quebec/qfork' => lineage_of(qw{mid/qfork up/qfork}) },
    );
    my $entry = Trog::repogetter::read_cache("$fork_home/.repos_for.json")->{'https://api.test/'}{quebec}{qfork};
    is( $entry->{parent}{full_name}, 'mid/qfork', 'its parent' );
    is( $entry->{source}{full_name}, 'up/qfork',  'and its source, so that the next run needs no request for them' );
};

subtest 'a clone that was there already is left alone, but for its hooks' => sub {
    mkdir $_ or die "Cannot make $_: $!" for qw{romeo romeo/.git};
    my $r = repos_for(
        home    => tempdir( CLEANUP => 1 ),
        args    => [qw{https://api.test/ sierra}],
        repos   => { sierra         => [ forked(qw{sierra romeo}) ] },
        lineage => { 'sierra/romeo' => lineage_of( ('up/romeo') x 2 ) },
    );
    is( $r->{rc}, 0, 'the run reports nothing wrong' )                                    or diag $r->{err};
    is_deeply( $r->{ran}, [], 'and runs nothing in it: no clone, no remote and no mark' ) or diag explain $r->{ran};
};

subtest 'a mark that git refuses is a warning' => sub {
    my $refused = repos_for(
        home  => tempdir( CLEANUP => 1 ),
        args  => [qw{https://api.test/ victor}],
        repos => { victor => [ forked(qw{victor whiskey}) ] },
        fails => qr{admincode[.]fork},
    );
    is( $refused->{rc}, 0, 'a mark that git refuses does not fail the run' );
    like( $refused->{err}, qr{Cannot [ ] mark [ ] whiskey [ ] as [ ] a [ ] fork}x, 'but says so' );
};

# A fork of a fork of a project that none of the entities holds: one clone of
# the furthest downstream, with a remote for each repository above it.
subtest 'a chain of forks is one clone, with origin downstream and upstream at the root' => sub {
    foreach my $order ( [qw{Tango uniform}], [qw{uniform Tango}] ) {

        # A directory of its own, or the second run finds the clone of the first.
        my $dir = File::pushd::pushd( tempdir( CLEANUP => 1 ) );    ## no critic (Variables::ProhibitUnusedVarsStricter) -- the guard goes back to the directory before when it goes out of scope
        my $r   = repos_for(
            home    => tempdir( CLEANUP => 1 ),
            args    => [ 'https://api.test/', @$order ],
            repos   => { Tango => [ forked(qw{Tango chain}) ], uniform => [ forked(qw{uniform chain}) ] },
            lineage => {
                'Tango/chain'   => lineage_of(qw{Real/chain Real/chain}),
                'uniform/chain' => lineage_of(qw{tango/chain Real/chain}),
            },
        );
        is( $r->{rc}, 0, "with @$order, the run reports nothing wrong" ) or diag $r->{err};
        my @clones = grep { $_->[1] eq 'clone' } @{ $r->{ran} };
        is_deeply( [ map { $_->[3] } @clones ], ['https://api.test/uniform/chain.git'], "with @$order, the fork furthest downstream is cloned, once" )
          or diag explain \@clones;
        is_deeply(
            remotes( $r, 'chain' ),
            { tango => 'git@api.test:Tango/chain.git', upstream => 'git@api.test:Real/chain.git' },
            "with @$order, the fork between is named for its entity, in lower case, and the root is upstream"
        );
        is_deeply( marks( $r, 'chain' ), ['--local --bool admincode.fork true'], "with @$order, and the clone is a fork" );
    }
};

subtest 'a fork of a repository that an entity holds has that repository as upstream' => sub {
    my $r = repos_for(
        home    => tempdir( CLEANUP => 1 ),
        args    => [qw{https://api.test/ xray yankee}],
        repos   => { xray             => [ +{ %{ row(qw{xray shared}) }, fork => Cpanel::JSON::XS::false } ], yankee => [ forked(qw{yankee renamed}) ] },
        lineage => { 'yankee/renamed' => lineage_of(qw{xray/shared xray/shared}) },
    );
    is( $r->{rc}, 0, 'the run reports nothing wrong' ) or diag $r->{err};
    ok( cloned( $r,  'renamed' ), 'the fork is cloned, under its own name' );
    ok( !cloned( $r, 'shared' ),  'and the repository that it came from is not cloned beside it' );
    is_deeply( remotes( $r, 'renamed' ), { upstream => 'git@api.test:xray/shared.git' }, 'but is its upstream' );
};

# Two entities can each fork one project.  Neither is downstream of the other.
subtest 'of two sibling forks, the entity named first is origin' => sub {
    my $r = repos_for(
        home    => tempdir( CLEANUP => 1 ),
        args    => [qw{https://api.test/ zulu alfa}],
        repos   => { alfa       => [ forked(qw{alfa sib}) ],     zulu       => [ forked(qw{zulu sib}) ] },
        lineage => { 'alfa/sib' => lineage_of( ('up/sib') x 2 ), 'zulu/sib' => lineage_of( ('up/sib') x 2 ) },
    );
    is( $r->{rc}, 0, 'the run reports nothing wrong' ) or diag $r->{err};
    my @clones = grep { $_->[1] eq 'clone' } @{ $r->{ran} };
    is_deeply( [ map { $_->[3] } @clones ], ['https://api.test/zulu/sib.git'],                                              'zulu, named first, is cloned' );
    is_deeply( remotes( $r, 'sib' ),        { alfa => 'git@api.test:alfa/sib.git', upstream => 'git@api.test:up/sib.git' }, 'and the other sibling is a remote' );
};

subtest 'two unrelated repositories of one name are not mixed into one clone' => sub {
    my $r = repos_for(
        home  => tempdir( CLEANUP => 1 ),
        args  => [qw{https://api.test/ bravo charlie}],
        repos => { bravo => [ row(qw{bravo twin}) ], charlie => [ row(qw{charlie twin}) ] },
    );
    is( $r->{rc}, 0, 'the run reports nothing wrong' ) or diag $r->{err};
    my @clones = grep { $_->[1] eq 'clone' } @{ $r->{ran} };
    is_deeply( [ map { $_->[3] } @clones ], ['https://api.test/bravo/twin.git'], 'the first is cloned' );
    is_deeply( remotes( $r, 'twin' ),       {},                                  'and the second is not added to it' );
    ok( index( $r->{err}, 'Skipping charlie/twin: bravo/twin is cloned to twin' ) >= 0, 'but the run says that it was left out' ) or diag $r->{err};
};

subtest 'a fork from a cache older than its lineage is a clone of its own' => sub {
    my $old = tempdir( CLEANUP => 1 );
    Trog::repogetter::write_cache( "$old/.repos_for.json", { 'https://api.test/' => { delta => { dated => { %{ row(qw{delta dated}) }, fork => 1 }, plain => row(qw{delta plain}) } } } );
    my $r = repos_for(
        home => $old,
        args => [qw{https://api.test/ delta}],
    );
    is( $r->{rc}, 0, 'the run reports nothing wrong' ) or diag $r->{err};
    ok( cloned( $r, 'dated' ), 'the cache that was there answers' );
    is_deeply( remotes( $r, 'dated' ), {}, 'with no remotes, because it does not know any' );
    is_deeply( marks( $r, 'dated' ), ['--local --bool admincode.fork true'], 'and the fork is still marked' );
    is_deeply( marks( $r, 'plain' ), [],                                     'and an entry with no fork key, from a cache older than the key, is not' );
};

subtest 'an archived repository is neither cached nor cloned' => sub {
    my $archive_home = tempdir( CLEANUP => 1 );
    my $r            = repos_for(
        home  => $archive_home,
        args  => [qw{https://api.test/ dave}],
        repos => { dave => [ +{ %{ row( 'dave', 'live' ) }, archived => Cpanel::JSON::XS::false }, +{ %{ row( 'dave', 'dead' ) }, archived => Cpanel::JSON::XS::true } ] },
    );
    is( $r->{rc}, 0, 'the run reports nothing wrong' ) or diag $r->{err};
    ok( cloned( $r,  'live' ), 'the live repository is cloned' );
    ok( !cloned( $r, 'dead' ), 'the archived one is not' );

    my $cache = Trog::repogetter::read_cache("$archive_home/.repos_for.json");
    is_deeply( [ sort keys %{ $cache->{'https://api.test/'}{dave} } ], ['live'], 'and only the live one is in the cache' );
};

subtest 'a name that is not a plain directory component is refused' => sub {
    foreach my $name (qw{../escape . .. a/b}) {
        my $nasty = repos_for(
            args  => [ 'https://api.test/', 'mallory' ],
            home  => tempdir( CLEANUP => 1 ),
            repos => { mallory => [ row( 'mallory', $name ) ] },
        );
        is( $nasty->{rc}, 1, "$name: the run reports something wrong" );
        ok( !cloned( $nasty, $name ), "$name: and nothing is cloned to it" );
        like( $nasty->{err}, qr/'\Q$name\E': [ ] not [ ] a [ ] plain [ ] directory [ ] name/x, "$name: saying which name" );
    }
};

# GitHub keeps the profile of an organization in a repository named .github.
subtest 'any other name is a directory name' => sub {
    my $named = repos_for(
        args  => [ 'https://api.test/', 'org' ],
        home  => tempdir( CLEANUP => 1 ),
        repos => { org => [ row( 'org', '.github' ), row( 'org', '..hidden' ), row( 'org', '-oops' ) ] },
    );
    is( $named->{rc}, 0, 'the run succeeds' ) or diag $named->{err};
    for my $item (qw{.github ..hidden -oops}) { ok( cloned( $named, $item ), "$item is cloned" ); }

    # A leading dash is safe only because git reads nothing after -- as an option.
    my @clones = grep { $_->[1] eq 'clone' } @{ $named->{ran} };
    ok( !grep( { $_->[2] ne '--' } @clones ), 'git gets -- before the url of every clone' ) or diag explain \@clones;
};

subtest 'an https clone that fails is retried over ssh' => sub {
    my $fallback = repos_for(
        args  => [ 'https://api.test/', 'carol' ],
        home  => tempdir( CLEANUP => 1 ),
        repos => { carol => [ row( 'carol', 'gamma' ) ] },
        fails => qr{https},
    );
    is( $fallback->{rc}, 0, 'the ssh clone carries the run' );
    ok( scalar( grep { $_->[1] eq 'clone' && index( $_->[3], 'git@' ) == 0 } @{ $fallback->{ran} } ), 'the ssh url is tried' );
};

subtest 'a token is required, and comes from stdin' => sub {
    my $empty = repos_for(
        args  => [ 'https://api.test/', 'dave' ],
        home  => tempdir( CLEANUP => 1 ),
        token => q{},
    );
    like( $empty->{died}, qr/No [ ] API [ ] token/x, 'an empty stdin is fatal' );

    my $given = repos_for(
        args  => [ 'https://api.test/', 'erin' ],
        home  => tempdir( CLEANUP => 1 ),
        repos => { erin => [ row( 'erin', 'delta' ) ] },
        token => "hunter2\n",
    );
    is( $given->{asked}[0][2], 'hunter2', 'what stdin held reaches the api, without its newline' );
};

# An entity the api answers with nothing is still an entity that was asked.
# Without that recorded, the guard above never fires for one -- so it is fetched
# again every run -- and nothing downstream can tell it from an entity that was
# skipped, which is the whole of what the guest test checks.
subtest 'an entity the api has nothing for is still recorded as asked' => sub {
    my $alone = tempdir( CLEANUP => 1 );

    my $empty = repos_for(
        args  => [ 'https://api.test/', 'frank' ],
        home  => $alone,
        repos => { frank => [] },
    );
    is( $empty->{rc},              0, 'nothing went wrong' );
    is( scalar @{ $empty->{ran} }, 0, 'and nothing was cloned' );

    open( my $fh, '<', "$alone/.repos_for.json" ) or BAIL_OUT("no cache was written: $!");
    my $json = do { local $/; <$fh> };
    close($fh) or die "Cannot close the cache: $!";

    my $cache = Cpanel::JSON::XS->new->utf8->decode($json);
    ok( exists $cache->{'https://api.test/'}{frank}, 'the entity is in the cache with nothing under it' );

    my $again = repos_for(
        args  => [ 'https://api.test/', 'frank' ],
        home  => $alone,
        repos => { frank => [] },
    );
    is( scalar @{ $again->{asked} }, 0, 'and is not asked for a second time' );
};

# Each request Pithub would send, answered from a table keyed by its path, so
# that what is asserted is the path Pithub builds and not the arguments it got.
sub asking {
    my (%answers) = @_;

    my @paths;
    my $mock = Test::MockModule->new('Pithub::Base');
    $mock->redefine(
        request => sub {
            my ( $self, %args ) = @_;
            push @paths, $args{path};
            return bless { code => 404 }, 'FakeResult' unless $answers{ $args{path} };
            return bless { %{ $answers{ $args{path} } } }, 'FakeResult';
        }
    );

    return { mock => $mock, paths => \@paths };
}

subtest 'an organization is listed under /orgs, and a user under /users' => sub {
    my $asked = asking(
        '/users/some-org'      => { code => 200, content => { type => 'Organization' } },
        '/orgs/some-org/repos' => { code => 200 },
        '/users/alice'         => { code => 200, content => { type => 'User' } },
        '/users/alice/repos'   => { code => 200 },
    );
    my $paths = $asked->{paths};

    my @rows = eval { Trog::repogetter::repos_of(qw{https://api.test/ some-org sekrit}) };
    is( scalar @rows, 1, 'the organization has its repositories' )                                     or diag $@;
    is_deeply( $paths, [qw{/users/some-org /orgs/some-org/repos}], 'which are asked for under /orgs' ) or diag explain $paths;

    @$paths = ();
    @rows   = eval { Trog::repogetter::repos_of(qw{https://api.test/ alice sekrit}) };
    is( scalar @rows, 1, 'the user has theirs' )                                                                                                                   or diag $@;
    is_deeply( $paths, [qw{/users/alice /users/alice/repos}], 'which are asked for under /users, and never under /user, which belongs to whoever owns the token' ) or diag explain $paths;
};

subtest 'an api that refuses the token stops the run and names the status' => sub {
    my $refused = sub {
        my (%answers) = @_;
        my $asked     = asking(%answers);
        my $died      = do {
            local $@;
            eval { Trog::repogetter::repos_of(qw{https://api.test/ gina sekrit}); 1 } ? q{} : $@;
        };
        return ( $died, $asked->{paths} );
    };

    my ( $died, $paths ) = $refused->( '/users/gina' => { code => 401 } );
    like( $died, qr{https://api\.test/ .* gina .* 401 [ ] Unauthorized}x, 'repos_of dies when asked who the entity is, naming the api, the entity and the status' ) or diag explain $paths;

    ( $died, $paths ) = $refused->( '/users/gina' => { code => 200, content => { type => 'User' } }, '/users/gina/repos' => { code => 401 } );
    like( $died, qr{would [ ] not [ ] list .* gina .* 401 [ ] Unauthorized}x, 'and when asked for the repositories' ) or diag explain $paths;
};

subtest 'lineage asks about the one repository, and gives its parent and source' => sub {
    my $asked = asking(
        '/repos/hotel/forked' => {
            code    => 200,
            content => {
                parent => { full_name => 'mid/forked', ssh_url => 'git@api.test:mid/forked.git', id => 1 },
                source => { full_name => 'up/forked',  ssh_url => 'git@api.test:up/forked.git',  id => 2 },
            }
        },
    );
    my %lineage = eval { Trog::repogetter::lineage(qw{https://api.test/ hotel forked sekrit}) };
    is_deeply(
        \%lineage,
        { parent => { full_name => 'mid/forked', ssh_url => 'git@api.test:mid/forked.git' }, source => { full_name => 'up/forked', ssh_url => 'git@api.test:up/forked.git' } },
        'the full name and the ssh url of each'
    ) or diag $@;
    is_deeply( $asked->{paths}, ['/repos/hotel/forked'], 'from one request' );

    my $refused = asking();
    my $died    = do {
        local $@;
        eval { Trog::repogetter::lineage(qw{https://api.test/ hotel gone sekrit}); 1 } ? q{} : $@;
    };
    like( $died, qr{would [ ] not [ ] describe [ ] hotel/gone .* 404}x, 'and dies when the api does not answer, naming the repository and the status' )
      or diag explain $refused->{paths};
};

# A clone with a directory of hooks and a .git/hooks, as git makes one, under
# the current directory.  Each file is name => content.
sub checkout {
    my ( $name, $dir, %hooks ) = @_;
    mkdir $_ or die "Cannot make $_: $!" for $name, "$name/$dir", "$name/.git", "$name/.git/hooks";
    foreach my $hook ( keys %hooks ) {
        File::Slurper::Temp::write_text( "$name/$dir/$hook", $hooks{$hook} );
        chmod 0644, "$name/$dir/$hook";
    }
    return;
}

subtest 'the hooks that a repository keeps go where git runs them' => sub {
    checkout( qw{india git-hooks}, 'pre-commit' => "#!/bin/sh\nexit 0\n", 'refresh-coverage' => "#!/bin/sh\n" );
    my @installed;
    capture { @installed = Trog::repogetter::install_hooks('india') };
    is_deeply( \@installed, [qw{pre-commit refresh-coverage}], 'each file of git-hooks is installed, a helper that a hook calls as well' );
    is( File::Slurper::read_text('india/.git/hooks/pre-commit'), "#!/bin/sh\nexit 0\n", 'as it is in the repository' );
    is( ( stat 'india/.git/hooks/pre-commit' )[2] & oct(7777),   oct(755),              'and executable, although the repository has it 0644' );

    checkout( qw{juliet githooks}, 'pre-push' => "#!/bin/sh\n" );
    capture { @installed = Trog::repogetter::install_hooks('juliet') };
    is_deeply( \@installed, ['pre-push'], 'a directory named githooks counts too' );
};

subtest 'a hook that is there already is left alone' => sub {
    checkout( qw{kilo git-hooks}, 'pre-commit' => "new\n", 'post-commit' => "new\n" );
    File::Slurper::Temp::write_text( 'kilo/.git/hooks/pre-commit', "edited by hand\n" );

    my @installed;
    capture { @installed = Trog::repogetter::install_hooks('kilo') };
    is_deeply( \@installed, ['post-commit'], 'only the hook that is missing is installed' );
    is( File::Slurper::read_text('kilo/.git/hooks/pre-commit'), "edited by hand\n", 'and the one that is there keeps its content' );
};

subtest 'nothing is installed where git would not run it' => sub {
    checkout( qw{lima hooks}, 'pre-commit' => "#!/bin/sh\n" );
    my @installed;
    capture { @installed = Trog::repogetter::install_hooks('lima') };
    is_deeply( \@installed, [], 'a directory named hooks belongs to some other program' );

    mkdir $_ or die "Cannot make $_: $!" for qw{mike mike/git-hooks};
    File::Slurper::Temp::write_text( 'mike/.git', "gitdir: /bogus\n" );
    capture { @installed = Trog::repogetter::install_hooks('mike') };
    is_deeply( \@installed, [], 'and a worktree, whose .git is a file, gets nothing' );
};

subtest 'every clone gets its hooks, a clone that was there already too' => sub {
    checkout( qw{november git-hooks}, 'pre-commit' => "#!/bin/sh\n" );
    my $run = repos_for(
        args  => [qw{--reset https://api.test/ oscar}],
        repos => { oscar => [ row(qw{oscar november}) ] },
    );
    is( $run->{rc}, 0, 'the run reports nothing wrong' ) or diag $run->{err};
    ok( !cloned( $run, 'november' ), 'the clone that was there is not cloned again' );
    my $mode = ( stat 'november/.git/hooks/pre-commit' )[2] // 0;
    is( $mode & oct(111), oct(111), 'and it has its hook, which git can run' ) or diag $run->{out};
};

chdir $was or diag "Could not return to $was: $!";

done_testing();

# What a Pithub request gives back, as far as repos_of reads it: a status, the
# decoded body, and one row when that status is a success.
package FakeResult;

use HTTP::Response ();

sub success {
    my ($self) = @_;
    return $self->{code} == 200;
}

sub response {
    my ($self) = @_;
    return HTTP::Response->new( $self->{code} );
}

sub content {
    my ($self) = @_;
    return $self->{content} // {};
}

sub auto_pagination { return 1 }

## no critic (Subroutines::ProhibitBuiltinHomonyms) -- Pithub::Result calls it next
sub next {
    my ($self) = @_;
    return $self->{given}++ ? undef : { name => 'hotel' };
}

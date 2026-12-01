#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Trog-Secrets.t - finding the notes a config leaves, and putting the answers back

=cut

use Test::More;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use Fcntl       qw{LOCK_EX};
use POSIX();

use FindBin::libs;

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use File::KeePass::KDBX();
use Trog::Secrets();

subtest 'a reference names a group, an entry and a field' => sub {
    is_deeply(
        [ Trog::Secrets->parse('secret:group/entry/password') ],
        [qw{group entry password}], 'in that order'
    );

    foreach my $bad ( qw{nope/entry/password secret:group/entry secret: secret:a//c}, undef ) {
        like( exception { Trog::Secrets->parse($bad) }, qr/Malformed[ ]secret/, "'" . ( $bad // 'undef' ) . "' is refused" );
    }
};

subtest 'needed() finds them wherever they are' => sub {
    my %found = Trog::Secrets->needed(
        {
            _base => { _global => { registrar => { key => 'secret:a/b/password', type => 'easydns' } } },
            list  => [ 'plain', { deep => 'secret:c/d/username' } ],
            plain => 'nothing here',
            empty => undef,
        }
    );

    is_deeply(
        \%found,
        {
            '_base/_global/registrar/key' => 'secret:a/b/password',
            'list/1/deep'                 => 'secret:c/d/username',
        },
        'through hashes, arrays and past everything else'
    );

    # The path is how apply() finds its way back, so an array index has to come
    # through as one.
    ok( exists $found{'list/1/deep'}, 'array indices are part of the path' );

    is_deeply( { Trog::Secrets->needed( {} ) },  {}, 'nothing in an empty config' );
    is_deeply( { Trog::Secrets->needed(undef) }, {}, 'nor in one that is not there' );
};

subtest 'create() then lookup() is a round trip' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';

    Trog::Secrets->create(
        $file, 'hunter2',
        'secret:a/b/password' => 'the password',
        'secret:a/b/username' => 'the user',
        'secret:c/d/password' => 'another',
    );
    ok( -f $file, 'a database got written' );    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)

    my %values = Trog::Secrets->lookup(
        $file, 'hunter2',
        'where/it/was' => 'secret:a/b/password',
        'and/here'     => 'secret:a/b/username',
        'over/there'   => 'secret:c/d/password',
    );

    is_deeply(
        \%values,
        {
            'where/it/was' => 'the password',
            'and/here'     => 'the user',
            'over/there'   => 'another',
        },
        'keyed by where the reference was, not by the reference'
    );
};

subtest 'replace() sets what it names and leaves the rest of the store alone' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    my $pass = 'throwaway';

    Trog::Secrets->create(
        $file, $pass,
        'secret:registrar/easydns/password' => 'REGISTRAR',
        'secret:guests/vm.test/password'    => 'the old key',
    );

    ok( Trog::Secrets->replace( $file, $pass, 'secret:guests/vm.test/password' => 'the new key' ), 'it replaces' );

    my %after = Trog::Secrets->lookup(
        $file, $pass,
        key       => 'secret:guests/vm.test/password',
        registrar => 'secret:registrar/easydns/password',
    );
    is( $after{key}, 'the new key', 'the field it named holds the new value' );

    # The whole reason this exists rather than create().  create() builds a
    # fresh database out of what it is handed, so against a real store it would
    # leave it holding one entry and nothing else.
    is( $after{registrar}, 'REGISTRAR', 'and every other secret in the database survived' );

    # A reference with nothing behind it yet is added rather than refused: a
    # guest being sealed for the first time has no entry to overwrite.
    ok( Trog::Secrets->replace( $file, $pass, 'secret:guests/new.test/password' => 'minted' ), 'a new reference is added' );
    my %fresh = Trog::Secrets->lookup( $file, $pass, k => 'secret:guests/new.test/password' );
    is( $fresh{k}, 'minted', 'and comes back out' );

    is( Trog::Secrets->replace( $file, $pass ), 0, 'nothing asked for is nothing done' );
};

subtest 'put() adds, keeps, refuses and replaces, and says which' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    Trog::Secrets->create( $file, 'pw', 'secret:seed/entry/password' => 'already here' );
    my $ref = 'secret:g/t/password';
    my $got = sub { my %f = Trog::Secrets->lookup( $file, 'pw', probe => $ref ); return $f{probe} };

    is( Trog::Secrets->put( $file, 'pw', ref => $ref, value => 'one' ),                 'added',    'a reference that was not there is added' );
    is( $got->(),                                                                       'one',      'and the store holds it' );
    is( Trog::Secrets->put( $file, 'pw', ref => $ref, value => 'one' ),                 'same',     'the same value is no change' );
    is( Trog::Secrets->put( $file, 'pw', ref => $ref, value => 'two' ),                 'refused',  'another value is refused without overwrite' );
    is( $got->(),                                                                       'one',      'and the store still holds the first' );
    is( Trog::Secrets->put( $file, 'pw', ref => $ref, value => 'two', overwrite => 1 ), 'replaced', 'and replaced with it' );
    is( $got->(),                                                                       'two',      'and the store holds the new value' );

    my %seed = Trog::Secrets->lookup( $file, 'pw', probe => 'secret:seed/entry/password' );
    is( $seed{probe}, 'already here', 'without a change to another secret' );
};

subtest 'lookup() says which part it could not find' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    Trog::Secrets->create( $file, 'hunter2', 'secret:a/b/password' => 'the password' );

    # A reference that resolved to nothing would otherwise arrive on a guest as
    # an empty password, which is worse than not provisioning.
    like( exception { Trog::Secrets->lookup( $file, 'hunter2',        p => 'secret:nope/b/password' ) }, qr/No[ ]group[ ]'nope'/,                    'a group that is not there' );
    like( exception { Trog::Secrets->lookup( $file, 'hunter2',        p => 'secret:a/nope/password' ) }, qr/No[ ]entry[ ]'nope'[ ]in[ ]group[ ]'a'/, 'an entry that is not there' );
    like( exception { Trog::Secrets->lookup( $file, 'hunter2',        p => 'secret:a/b/username' ) },    qr/has[ ]no[ ]username/,                    'a field that was never set' );
    isnt( exception { Trog::Secrets->lookup( $file, 'wrong password', p => 'secret:a/b/password' ) }, undef, 'and a password that does not open it' );
};

subtest 'found() answers what is there, and skips what is not' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    Trog::Secrets->create( $file, 'pw', 'secret:a/b/password' => 'the password' );

    my %got = Trog::Secrets->found( $file, 'pw', qw{secret:a/b/password secret:nope/b/password secret:a/nope/password secret:a/b/username} );
    is_deeply( \%got, { 'secret:a/b/password' => 'the password' }, 'a missing group, entry or field is left out' ) or diag explain \%got;

    is_deeply( [ Trog::Secrets->found( '/bogus/nothing.kdbx', 'pw' ) ], [], 'no reference opens nothing, so a store that is not there is no error' );
    isnt( exception { Trog::Secrets->found( $file, 'wrong password', 'secret:a/b/password' ) }, undef, 'and a password that does not open it dies' );
};

subtest 'apply() puts them back where the notes were' => sub {
    my $config = {
        _base => { _global => { registrar => { key => 'secret:a/b/password', type => 'easydns' } } },
        list  => [ 'plain', { deep => 'secret:c/d/username' } ],
    };

    Trog::Secrets->apply(
        $config,
        '_base/_global/registrar/key' => 'resolved',
        'list/1/deep'                 => 'also resolved',
    );

    is( $config->{_base}{_global}{registrar}{key},  'resolved',      'into a nested hash' );
    is( $config->{list}[1]{deep},                   'also resolved', 'and through an array index' );
    is( $config->{_base}{_global}{registrar}{type}, 'easydns',       'leaving its neighbors alone' );
};

our $ran = 0;
sub pwned { $ran++; return 1 }

subtest 'apply() walks the path rather than eval-ing it' => sub {

    # This used to assemble the whole assignment as a string and eval it, with
    # each path component pasted between single quotes.  A component carrying a
    # quote therefore closed it and ran whatever came next -- and the path comes
    # out of somebody's configuration file.
    # Built up piecewise: the payload carries the braces and quotes that would
    # otherwise end whatever delimiter this was written with.
    my $evil = join q{}, "a'", '};', ' main::pwned(); ', '$x->{', "'b";

    $ran = 0;
    my $config = { a => { b => 'note' } };
    is( exception { Trog::Secrets->apply( $config, "a/$evil" => 'value' ) }, undef, 'applying it does not die' );

    is( $ran, 0, 'nothing in the path was executed' );

    # It is a key, and a silly one, and that is all it is.
    is( $config->{a}{$evil}, 'value', 'it was taken for the literal key it is' );
    is( $config->{a}{b},     'note',  'and nothing else was disturbed' );
};

subtest 'apply() refuses a path that leads nowhere' => sub {
    like( exception { Trog::Secrets->apply( { a => 'not a ref' }, 'a/b/c' => 'value' ) }, qr/Could[ ]not[ ]follow[ ]'a\/b\/c'/, 'rather than autovivifying its way through' );
};

subtest 'the whole cycle, as new_config runs it' => sub {
    my $file   = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    my $config = { recipe => { key => 'secret:g/e/password', other => 'left alone' } };

    Trog::Secrets->create( $file, 'pw', 'secret:g/e/password' => 'the real thing' );

    my %needed = Trog::Secrets->needed($config);
    my %values = Trog::Secrets->lookup( $file, 'pw', %needed );
    Trog::Secrets->apply( $config, %values );

    is( $config->{recipe}{key},   'the real thing', 'the note became the password' );
    is( $config->{recipe}{other}, 'left alone',     'and nothing else moved' );
};

subtest 'held answers what remember read or made in this process, and opens nothing' => sub {
    my $dir  = File::Temp::tempdir( CLEANUP => 1 );
    my $file = "$dir/secrets.kdbx";
    Trog::Secrets->create( $file, 'throwaway', 'secret:existing/entry/password' => 'written by somebody' );

    local %Trog::Secrets::HELD;
    is( Trog::Secrets->held('secret:existing/entry/password'), undef, 'nothing before remember ran' );

    Trog::Secrets->remember( $file, 'throwaway', 'secret:existing/entry/password' => sub { 'replaced' }, 'secret:new/entry/password' => sub { 'made' } );
    is( Trog::Secrets->held('secret:existing/entry/password'), 'written by somebody', 'a value that the store held' );
    is( Trog::Secrets->held('secret:new/entry/password'),      'made',                'and a value that it made' );
    is( Trog::Secrets->held('secret:other/entry/password'),    undef,                 'and nothing for a reference that remember was not asked about' );
};

subtest 'a generator can take over the value of the reference that it replaces' => sub {
    my $file = File::Temp::tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    Trog::Secrets->create( $file, 'throwaway', 'secret:old/entry/password' => 'kept from before' );

    my %asked;
    my $take = sub ($stored) {
        %asked = ( old => $stored->('secret:old/entry/password'), missing => $stored->('secret:nosuch/entry/password'), title => $stored->('secret:old/nosuch/password') );
        return $asked{old};
    };
    my %held = Trog::Secrets->remember( $file, 'throwaway', 'secret:new/entry/password' => $take );
    is( $held{'secret:new/entry/password'}, 'kept from before', 'the new reference gets the value of the old one' );
    is_deeply( [ @asked{qw{missing title}} ], [ undef, undef ], 'and a reference that the store does not hold is undef, for a group or an entry that is not there' );

    my %read = Trog::Secrets->lookup( $file, 'throwaway', new => 'secret:new/entry/password', old => 'secret:old/entry/password' );
    is_deeply( \%read, { new => 'kept from before', old => 'kept from before' }, 'and the store keeps both, so a build of the old code still finds its value' );
};

subtest 'remember makes a secret once and keeps it' => sub {
    my $dir  = File::Temp::tempdir( CLEANUP => 1 );
    my $file = "$dir/secrets.kdbx";
    my $pass = 'throwaway';

    Trog::Secrets->create( $file, $pass, 'secret:existing/entry/password' => 'written by somebody' );

    my $calls = 0;
    my $make  = sub { $calls++; return "made-$calls" };

    my %first = Trog::Secrets->remember( $file, $pass, 'secret:matrix/vm.test-signing-key/password' => $make );
    is( $first{'secret:matrix/vm.test-signing-key/password'}, 'made-1', 'a reference that held nothing gets one made' );
    is( $calls,                                               1,        'the generator ran once' );

    # A new process, the same database: the point of the whole thing.
    my %again = Trog::Secrets->remember( $file, $pass, 'secret:matrix/vm.test-signing-key/password' => $make );
    is( $again{'secret:matrix/vm.test-signing-key/password'}, 'made-1', 'and the next run is answered with the same one' );
    is( $calls,                                               1,        'without the generator running again' );

    my %kept = Trog::Secrets->remember( $file, $pass, 'secret:existing/entry/password' => sub { 'replaced' } );
    is( $kept{'secret:existing/entry/password'}, 'written by somebody', 'what an operator wrote down is answered, never replaced' );

    # Reading it the ordinary way has to find what remember left.
    my %read = Trog::Secrets->lookup( $file, $pass, 'somewhere' => 'secret:matrix/vm.test-signing-key/password' );
    is( $read{somewhere}, 'made-1', 'and lookup() finds it like any other entry' );

    like(
        exception {
            Trog::Secrets->remember( $file, $pass, 'secret:empty/handed/password' => sub { '' } )
        },
        qr/produced[ ]nothing/,
        'a generator that makes nothing is an error rather than an empty secret'
    );

    is_deeply( { Trog::Secrets->remember( $file, $pass ) }, {}, 'nothing asked for is nothing done' );

    # The database keeps password and username and drops anything else, so a
    # reference naming another field would store nothing, be answered from
    # memory this run, and be made afresh on every run after -- which is the one
    # failure this whole mechanism exists to prevent.
    my $err = exception {
        Trog::Secrets->remember( $file, $pass, 'secret:matrix/vm.test/signing_key' => sub { 'not a field it keeps' } )
    };
    like( $err, qr/did[ ]not[ ]keep/,         'a field the database drops is an error at once' );
    like( $err, qr/password[ ]or[ ]username/, 'and it says which fields there are' );
};

# The group in a reference used to be dropped on the way to the database: the
# query key that File::KeePass documents is not the one File::KeePass::KDBX
# answers to, so every entry landed in the root group and every read matched on
# the title alone.  Two references that differ only by group are what that
# cannot express, and a migration between groups is exactly that case.
subtest 'a reference is filed under the group it names' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';

    Trog::Secrets->create( $file, 'pw', 'secret:koan/a-key/password' => 'the old one' );
    Trog::Secrets->replace( $file, 'pw', 'secret:github/a-key/password' => 'the new one' );

    my %where = entries_by_group($file);
    is_deeply( $where{koan},       ['a-key'], 'the entry is in the group its reference names' );
    is_deeply( $where{github},     ['a-key'], 'and so is the one that was written afterwards' );
    is_deeply( $where{Root} // [], [],        'with nothing left in the root group' );

    my %values = Trog::Secrets->lookup(
        $file, 'pw',
        old => 'secret:koan/a-key/password',
        new => 'secret:github/a-key/password',
    );
    is( $values{old}, 'the old one', 'and one title in two groups is two secrets' );
    is( $values{new}, 'the new one', 'each read from the group that was asked for' );
};

subtest 'two entries of one name in one group are refused by name' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    Trog::Secrets->create( $file, 'pw', 'secret:koan/a-key/password' => 'first' );

    # Through File::KeePass::KDBX, because nothing in this module will write the
    # second one.
    my $kdbx = File::KeePass::KDBX->load_db( $file, 'pw' );
    $kdbx->unlock;
    my ($group) = grep { $_->{title} eq 'koan' } @{ $kdbx->groups };
    $kdbx->add_entry( { group => $group, title => 'a-key', password => 'second' } );
    $kdbx->save_db( $file, 'pw' );

    my $err = exception { Trog::Secrets->lookup( $file, 'pw', probe => 'secret:koan/a-key/password' ) };
    like( $err, qr/holds[ ]2[ ]entries[ ]called[ ]'a-key'/, 'the refusal counts them and names the entry' );
    like( $err, qr/koan/,                                   'and the group they are in' );
    like( $err, qr/forget_secret/,                          'and what removes the one that is not wanted' );
};

subtest 'forget() takes the entry out, and leaves the group' => sub {
    my $file = tempdir( CLEANUP => 1 ) . '/secrets.kdbx';
    Trog::Secrets->create(
        $file, 'pw',
        'secret:koan/a-key/password' => 'go',
        'secret:koan/b-key/password' => 'stay',
    );

    my @gone = Trog::Secrets->forget( $file, 'pw', 'secret:koan/a-key/password' );
    is_deeply( \@gone, ['secret:koan/a-key/password'], 'it says what it removed' );

    my %where = entries_by_group($file);
    is_deeply( $where{koan}, ['b-key'], 'the entry is gone and its neighbour is not' );

    # The whole entry, not the one field: an entry with the password taken out
    # still says what the password was for.
    like(
        exception { Trog::Secrets->lookup( $file, 'pw', probe => 'secret:koan/a-key/password' ) },
        qr/No[ ]entry[ ]'a-key'/, 'and nothing of it is left to read'
    );

    is_deeply( [ Trog::Secrets->forget( $file, 'pw', 'secret:koan/a-key/password' ) ],   [], 'asking again removes nothing, and is not an error' );
    is_deeply( [ Trog::Secrets->forget( $file, 'pw', 'secret:nosuch/thing/password' ) ], [], 'nor is a group that was never there' );
};

# The groups of a store, as a hash of group title to the titles it holds.
sub entries_by_group {
    my ($file) = @_;

    my $kdbx = File::KeePass::KDBX->load_db( $file, 'pw' );
    $kdbx->unlock;

    my %by_group;
    my $walk;
    $walk = sub {
        my ($groups) = @_;
        foreach my $group ( @{ $groups // [] } ) {
            $by_group{ $group->{title} } = [ sort map { $_->{title} } @{ $group->{entries} // [] } ];
            $walk->( $group->{groups} );
        }
        return;
    };
    $walk->( $kdbx->groups );

    return %by_group;
}

subtest 'a writer waits for the lock on the store' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = Trog::Secrets->create( "$dir/secrets.kdbx", 'pw', 'secret:g/first/password' => 'one' );

    my %writers = (
        remember => sub {
            Trog::Secrets->remember( $file, 'pw', 'secret:g/second/password' => sub { 'two' } );
        },
        replace => sub { Trog::Secrets->replace( $file, 'pw', 'secret:g/first/password' => 'uno' ) },
        forget  => sub { Trog::Secrets->forget( $file, 'pw', 'secret:g/first/password' ) },
    );

    {
        # A second open file is a second holder to flock, even in this process.
        open( my $held, '>>', "$file.lock" ) or die "Could not open $file.lock: $!";    ## no critic (InputOutput::RequireBriefOpen) -- held open to the end of the block, which is the lock
        flock( $held, LOCK_EX )              or die "Could not lock $file.lock: $!";    ## no critic (PreferredModules) -- a second holder of the same lock, as Mutex::Flock takes it
        local $Trog::Secrets::LOCK_WAIT = 0.3;

        foreach my $name ( sort keys %writers ) {
            like( exception { $writers{$name}->() }, qr{still[ ]holds[ ]\Q$file\E[.]lock}, "$name gives up on a store that another writer holds, naming the lock" );
        }
        is_deeply( { Trog::Secrets->lookup( $file, 'pw', first => 'secret:g/first/password' ) }, { first => 'one' }, 'and none of them wrote' );
    }

    is( exception { $writers{replace}->() }, undef, 'a writer goes ahead once the lock is let go' );
    like(
        exception {
            Trog::Secrets->locked( $file, sub { die "inside\n" } )
        },
        qr{\Ainside},
        'the work dies with its own error'
    );
    is( exception { $writers{remember}->() }, undef, 'and the lock is let go when it does' );
};

subtest 'writers at once lose nothing to each other' => sub {
    my $dir  = tempdir( CLEANUP => 1 );
    my $file = Trog::Secrets->create( "$dir/secrets.kdbx", 'pw', 'secret:guests/seed/password' => 'seed' );

    # As provisions that run at once each seal the key of their guest.
    my @names = map { "guest$_" } 1 .. 4;
    my @pids;
    foreach my $name (@names) {
        my $pid = fork() // die "Could not fork: $!";
        if ( !$pid ) {
            my $ok = eval { Trog::Secrets->replace( $file, 'pw', "secret:guests/$name/password" => "key of $name" ); 1 };
            POSIX::_exit( $ok ? 0 : 1 );
        }
        push( @pids, $pid );
    }
    my @failed = grep { waitpid( $_, 0 ) && $? } @pids;
    is( scalar(@failed), 0, 'every writer finished' );

    my %wanted = map { $_ => "secret:guests/$_/password" } @names;
    my %held   = eval { Trog::Secrets->lookup( $file, 'pw', %wanted ) };
    is_deeply( \%held, { map { $_ => "key of $_" } @names }, 'and the store holds what each of them wrote' ) or diag $@;
};

done_testing();

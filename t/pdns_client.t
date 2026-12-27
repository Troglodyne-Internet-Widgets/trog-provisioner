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

t/pdns_client.t - scripts/pdns_client: what it asks of the API and of
C<pdns-acl>, in which order, and what it prints

=cut

use Test::More;
use Test::Fatal      qw{exception};
use Capture::Tiny    qw{capture};
use Test::MockModule qw{strict};
use List::Util();
use File::Temp();
use DBI();
use Cpanel::JSON::XS();

use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/pdns_client";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

# The files of the recursor, here and not in /etc/powerdns.
my $recursor = File::Temp::tempdir( CLEANUP => 1 );
{
    no warnings 'once';
    $Trog::PdnsClient::FORWARDS = "$recursor/forward-zones";
    $Trog::PdnsClient::ANCHORS  = "$recursor/recursor.lua";

    # The fake API transfers a zone at once, or never.
    $Trog::PdnsClient::SETTLE = 0;
}

sub lines_in {
    my ($file) = @_;
    open( my $fh, '<', $file ) or return ();
    my @lines = <$fh>;
    close $fh or die "Cannot read $file: $!\n";
    chomp @lines;
    return @lines;
}

sub write_file {
    my ( $file, @lines ) = @_;
    open( my $fh, '>', $file ) or die "Cannot write $file: $!\n";
    print {$fh} map { "$_\n" } @lines;
    close $fh or die "Cannot write $file: $!\n";
    return;
}

my $NAME = 'web.lab.test.test';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $NS   = 'ns.test.test';         ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

# The schema of pdns, from the end of this file.
my $SCHEMA = do { local $/ = undef; <DATA> };

# A new database of pdns, which the script then uses, and a handle on it for
# the test.  It holds one zone, $NAME, with an SOA and the NS of the primary,
# unless %has says zone => 0.  A new file each time, because the script keeps
# a handle for each path.
my $databases = File::Temp::tempdir( CLEANUP => 1 );
my $made      = 0;

sub database {
    my (%has) = @_;

    my $file = sprintf( '%s/zones-%d.db', $databases, ++$made );
    my $dbh  = DBI->connect( "dbi:SQLite:dbname=$file", q{}, q{}, { RaiseError => 1, PrintError => 0, AutoCommit => 1, sqlite_allow_multiple_statements => 1 } );
    $dbh->do($SCHEMA);
    if ( $has{zone} // 1 ) {
        $dbh->do( 'INSERT INTO domains (id, name, type) VALUES (1, ?, ?)',                                   undef, $NAME, $has{kind} // 'NATIVE' );
        $dbh->do( q{INSERT INTO records (domain_id, name, type, content, ttl) VALUES (1, ?, 'SOA', ?, 300)}, undef, $NAME, $has{soa}  // "$NS hostmaster.$NAME 100 300 300 1209600 10800" );
        foreach my $ns ( $NS, @{ $has{ns} // [] } ) {
            $dbh->do( q{INSERT INTO records (domain_id, name, type, content, ttl) VALUES (1, ?, 'NS', ?, 300)}, undef, $NAME, $ns );
        }
    }

    no warnings 'once';
    $Trog::PdnsClient::ZONES_DB = $file;
    return $dbh;
}

# What the rows of $sql hold, as a list of lists.
sub rows {
    my ( $dbh, $sql, @bind ) = @_;
    return $dbh->selectall_arrayref( $sql, undef, @bind );
}

# The metadata of the zone $NAME: for each kind, its contents in order.
sub metadata_of {
    my ($dbh) = @_;
    my %kinds;
    push( @{ $kinds{ $_->[0] } }, $_->[1] ) foreach @{ rows( $dbh, 'SELECT m.kind, m.content FROM domainmetadata m JOIN domains d ON d.id = m.domain_id WHERE d.name = ? ORDER BY m.kind, m.content', $NAME ) };
    return \%kinds;
}

# The names that the NS records of $NAME give, sorted.
sub ns_of {
    my ($dbh) = @_;
    return [ map { $_->[0] } @{ rows( $dbh, q{SELECT content FROM records WHERE name = ? AND type = 'NS' ORDER BY content}, $NAME ) } ];
}

# The serial of the SOA of $NAME.
sub serial_of {
    my ($dbh) = @_;
    my ($soa) = map { $_->[0] } @{ rows( $dbh, q{SELECT content FROM records WHERE name = ? AND type = 'SOA'}, $NAME ) };
    return ( split m/[ ]/, $soa )[2];
}

# Runs the script with every command answered by $answer, which gets the
# command and its input.  Returns what it ran, and what main returned or died
# with, and what it printed.
sub against {
    my ( $answer, @args ) = @_;

    my @ran;
    my $mock = Test::MockModule->new( 'Trog::PdnsClient', no_auto => 1 );
    $mock->redefine( api_key => sub { return 'the-key' } );
    $mock->redefine(
        run => sub {
            my ( $command, $input ) = @_;
            push( @ran, { command => [ @{$command} ], input => $input } );
            return $answer->( $command, $input );
        }
    );

    my ( $rc, $err );
    my ($out) = capture {
        $err = exception { $rc = Trog::PdnsClient::main(@args) };
    };
    return ( \@ran, $rc, $err, $out );
}

sub is_acl { my ($run) = @_; return $run->{command}[0] eq 'runuser' }
sub is_api { my ($run) = @_; return $run->{command}[0] eq 'curl' }

subtest 'issue replaces the zone and the token, and prints the new token' => sub {
    my ( $ran, $rc, $err, $out ) = against(
        sub {
            my ($command) = @_;
            return ( ( List::Util::any { $_ eq 'add' } @{$command} ) && ( List::Util::any { $_ eq 'token' } @{$command} ) ? 'a-new-token' : q{} ), 1;
        },
        'issue',
        $NAME,
        $NS
    );

    is( $err, undef,         'it succeeds' );
    is( $rc,  0,             'and exits 0' );
    is( $out, 'a-new-token', 'and prints the token, and nothing else' );

    my @steps = map { is_acl($_) ? join( q{ }, @{ $_->{command} }[ 6 .. 7 ] ) : is_api($_) ? $_->{command}[7] : join( q{ }, @{ $_->{command} } ) } @{$ran};
    is_deeply(
        \@steps,
        [ 'token remove', 'DELETE', 'POST', 'token add', 'grant add', 'rec_control reload-zones', 'rec_control reload-lua-config' ],
        'the old token and zone go first, then the zone, the token and its second grant, and the recursor reads its files again'
    );
    ok( ( grep { $_ eq "$NAME=127.0.0.1:2500" } lines_in("$recursor/forward-zones") ),        'the recursor forwards the zone here' );
    ok( ( grep { index( $_, qq{addNTA("$NAME"} ) == 0 } lines_in("$recursor/recursor.lua") ), 'with a negative trust anchor' );

    my ($post) = grep { is_api($_) && $_->{command}[7] eq 'POST' } @{$ran};
    like( join( q{ }, @{ $post->{command} } ), qr{"name":[ ]"\Q$NAME\E[.]".*"nameservers":[ ]\["\Q$NS\E[.]"\]}, 'the zone is the name, with the nameserver it was given' );
    is( $post->{input}, "X-API-Key: the-key\n", 'and the key goes to curl on its standard input' );
    unlike( join( q{ }, map { @{ $_->{command} } } @{$ran} ), qr/the-key/, 'and on no command line' );

    my ($grant) = grep { is_acl($_) && $_->{command}[6] eq 'grant' } @{$ran};
    like( join( q{ }, @{ $grant->{command} } ), qr{--name[ ][*][.]\Q$NAME\E[.][ ]--write}, 'the second grant writes the names below it' );
};

subtest 'a step that fails stops it before it prints a token' => sub {
    my ( $ran, undef, $err, $out ) = against(
        sub {
            my ($command) = @_;
            my $post = $command->[0] eq 'curl' && List::Util::any { $_ eq 'POST' } @{$command};
            return ( 'refused', $post ? 0 : 1 );
        },
        'issue', $NAME,
        $NS
    );

    like( $err, qr/Could[ ]not[ ]make[ ]the[ ]zone[ ]\Q$NAME\E:[ ]refused/, 'a zone that PowerDNS refused is named, with what it said' );
    is( $out, q{}, 'and nothing is printed, which bin/provision reads as no token' );
    ok( !( List::Util::any { is_acl($_) && $_->{command}[7] eq 'add' } @{$ran} ), 'and no token is made for a zone that is not there' );
};

subtest 'release deletes both, and minds neither being gone' => sub {
    write_file( "$recursor/forward-zones", "$NAME=127.0.0.1:2500",          "other.test=192.0.2.9" );
    write_file( "$recursor/recursor.lua",  qq{addNTA("$NAME", "a reason")}, qq{addNTA("other.test", "forwarded")} );

    my ( $ran, $rc, $err ) = against( sub { return ( 'not there', 0 ) }, 'release', $NAME );
    is( $err,           undef, 'it succeeds where the token and the zone are gone already' );
    is( $rc,            0,     'and exits 0, where the recursor does not answer either' );
    is( scalar @{$ran}, 3,     'after it asked for both to go, and asked the recursor to read its files' );
    is_deeply( [ lines_in("$recursor/forward-zones") ], ['other.test=192.0.2.9'],                'the forward of the zone goes, and another stays' );
    is_deeply( [ lines_in("$recursor/recursor.lua") ],  [qq{addNTA("other.test", "forwarded")}], 'and so does its trust anchor' );
};

subtest 'a forward that the recursor does not take stops issue before it prints a token' => sub {
    my ( undef, undef, $err, $out ) = against(
        sub {
            my ($command) = @_;
            return ( 'no recursor', $command->[0] eq 'rec_control' ? 0 : 1 );
        },
        'issue', $NAME,
        $NS
    );
    like( $err, qr/The[ ]recursor[ ]did[ ]not[ ]reload-zones:[ ]no[ ]recursor/, 'it says what the recursor said' );
    is( $out, q{}, 'and prints no token' );
};

subtest 'forwards forwards each zone in the database, once, and asks the recursor nothing' => sub {
    write_file( "$recursor/forward-zones", qw{own.test=127.0.0.1:2500 elsewhere.test=192.0.2.9 gone.test=127.0.0.1:2500} );
    write_file( "$recursor/recursor.lua", q{addNTA("own.test", "the zone of the domain")}, q{addNTA("gone.test", "a zone that the catalog deleted")} );

    my $dbh = database( zone => 0 );
    foreach my $name ( qw{own.test Client.other.test. catalog.invalid}, 'not a name' ) {
        $dbh->do( q{INSERT INTO domains (name, type) VALUES (?, 'NATIVE')}, undef, $name );
    }

    my ( $ran, $rc, $err ) = against( sub { return ( q{}, 1 ) }, 'forwards' );
    is( $err, undef, 'it succeeds' );
    is( $rc,  0,     'and exits 0' );
    is_deeply( $ran, [], 'and runs nothing, so it reloads nothing, because the build starts the recursor after it' );

    my @forwards = lines_in("$recursor/forward-zones");
    is_deeply(
        [ sort @forwards ],
        [ sort qw{client.other.test=127.0.0.1:2500 elsewhere.test=192.0.2.9 own.test=127.0.0.1:2500} ],
        'each zone once, in the form that DNS compares, and not the catalog, and a forward elsewhere stays, and the forward of a zone that is gone goes'
    );
    my @anchors = lines_in("$recursor/recursor.lua");
    is( scalar( grep { index( $_, 'addNTA("own.test"' ) == 0 } @anchors ),          1, 'a zone with a trust anchor has one still' );
    is( scalar( grep { index( $_, 'addNTA("client.other.test"' ) == 0 } @anchors ), 1, 'and a zone without one gets one' );
    is( scalar( grep { index( $_, 'addNTA("gone.test"' ) == 0 } @anchors ),         0, 'and the trust anchor of the zone that is gone goes' );

    {
        no warnings 'once';
        local $Trog::PdnsClient::ZONES_DB = "$databases/bogus/zones.db";
        ( undef, undef, $err ) = against( sub { return ( q{}, 1 ) }, 'forwards' );
    }
    like( $err, qr/Could[ ]not[ ]read[ ]the[ ]zones/, 'a database that cannot be read stops it' );
    ok( !-e "$databases/bogus/zones.db", 'and none is made in its place' );
};

subtest 'the files it writes are 644, whatever the umask and whatever was there' => sub {
    my $file = "$recursor/forward-zones";
    write_file( $file,       'own.test=127.0.0.1:2500' );
    write_file( "$file.new", 'left by a run that failed' );
    chmod oct 600, $file, "$file.new";

    my $umask = umask oct 77;
    Trog::PdnsClient::set_forwarded( $NAME, 1 );
    my $after = umask $umask;

    is( sprintf( '%o', ( stat $file )[2] & oct 7777 ), '644', 'the recursor can read the file, which it does not own' );
    is( sprintf( '%o', $after ),                       '77',  'and the umask of the process is as it was' );
    is_deeply( [ lines_in($file) ], [ 'own.test=127.0.0.1:2500', "$NAME=127.0.0.1:2500" ], 'and the file holds what it held and the forward' );
};

my $ZONE   = 'customer.test';        ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $CLIENT = 'web.customer.test';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

# A guest that holds $ZONE, and makes any token that it is asked for.
my $holds_zone = sub {
    my ($command) = @_;
    my $adds_token = ( List::Util::any { $_ eq 'token' } @{$command} ) && ( List::Util::any { $_ eq 'add' } @{$command} );
    return ( $adds_token ? 'a-zone-token' : q{} ), 1;
};

subtest 'grant gives a client a token for its own names in a zone, and leaves the zone alone' => sub {
    my ( $ran, undef, $err, $out ) = against( $holds_zone, 'grant', $ZONE, $CLIENT, $CLIENT, "www.$CLIENT" );

    is( $err, undef,          'it succeeds' ) or diag $err;
    is( $out, 'a-zone-token', 'and prints the token, and nothing else' );

    my @api = grep { is_api($_) } @{$ran};
    is( scalar @api,                                    1, 'the API is asked one thing' );
    is( ( grep { $_ eq 'GET' } @{ $api[0]{command} } ), 1, 'whether the zone is there, and nothing is made or deleted' );

    my @acl   = map { join( q{ }, @{ $_->{command} } ) } grep { is_acl($_) } @{$ran};
    my $label = qr/\Q$ZONE\E[ ]for[ ]\Q$CLIENT\E/;
    like( $acl[0], qr/token[ ]remove[ ]$label/, 'the old token of the client goes first' );
    my $in_zone = qr/--zone[ ]\Q$ZONE\E[.][ ]/;
    like( $acl[1], qr/token[ ]add[ ]$label[ ]$in_zone/,                          'then a token in the zone' );
    like( $acl[1], qr/--name[ ]\Q$CLIENT\E[.][ ]--type[ ]A[ ]--type[ ]CNAME[ ]/, 'for the A and CNAME of the first name' );
    like( $acl[1], qr/[ ]--write\z/,                                             'to write' );
    my @grants = grep { m/grant[ ]add/ } @acl;
    is( scalar @grants, 5, 'and a grant for each of the rest' );
    my $challenge = qr/--name[ ]_acme-challenge[.]\Q$CLIENT\E[.][ ]/;
    like( $grants[0], qr/$challenge--type[ ]TXT[ ]--write\z/,                          'the challenge of each name gets TXT alone' );
    like( $grants[1], qr/--name[ ]www[.]\Q$CLIENT\E[.][ ]--type[ ]A[ ]--type[ ]CNAME/, 'and so on for the next name' );
    my $own   = qr/--name[ ]\Q$CLIENT\E[.][ ]/;
    my $below = qr/--name[ ][*][.]\Q$CLIENT\E[.][ ]/;
    like( $grants[3], qr/$own--type[ ]TXT[ ]--type[ ]MX[ ]--write\z/,    'the client gets the TXT and MX records at its name, which the registrar publishes there' );
    like( $grants[4], qr/$below--type[ ]TXT[ ]--type[ ]SRV[ ]--write\z/, 'and the TXT and SRV records below it' );
    my @names = sort map { m/--name[ ](\S+)/ ? $1 : () } @acl;
    is_deeply( \@names, [ sort "*.$CLIENT.", "$CLIENT.", "$CLIENT.", "_acme-challenge.$CLIENT.", "_acme-challenge.www.$CLIENT.", "www.$CLIENT." ], 'and no grant reaches a name outside the client' );
};

subtest 'grant refuses a name or a client outside the zone, and a zone that this guest does not hold' => sub {
    my ( $ran, $rc, $err ) = against( $holds_zone, 'grant', $ZONE, $CLIENT, 'www.other.test' );
    like( $err, qr/Not[ ]in[ ]the[ ]zone[ ]\Q$ZONE\E:[ ]www[.]other[.]test/, 'a name outside it is refused' );
    is( scalar @{$ran}, 0, 'before anything is asked' );

    ( $ran, $rc, $err ) = against( $holds_zone, 'grant', $ZONE, 'web.other.test', "www.$ZONE" );
    like( $err, qr/Not[ ]in[ ]the[ ]zone[ ]\Q$ZONE\E:[ ]web[.]other[.]test/, 'and so is a client outside it, whose records the token would write' );

    ( $ran, $rc, $err ) = against( sub { return ( 'not found', 0 ) }, 'grant', $ZONE, $CLIENT, "www.$ZONE" );
    like( $err, qr/holds[ ]no[ ]zone[ ]\Q$ZONE\E/, 'and so is a zone that the API does not have' );
    is( scalar grep( { is_acl($_) } @{$ran} ), 0, 'before any token is touched' );
};

subtest 'delegate gives a client a token for the NS records of its zone and the glue of its nameservers, and nothing else' => sub {
    my $sub = "lab.$CLIENT";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my ( $ran, undef, $err, $out ) = against( $holds_zone, 'delegate', $ZONE, $sub, "ns1.$sub" );

    is( $err,                                  undef,          'it succeeds' ) or diag $err;
    is( $out,                                  'a-zone-token', 'and prints the token, and nothing else' );
    is( scalar( grep { is_api($_) } @{$ran} ), 1,              'the API is asked only whether the zone is there' );

    my @acl   = map { join( q{ }, @{ $_->{command} } ) } grep { is_acl($_) } @{$ran};
    my $label = qr/\Q$ZONE\E[ ]for[ ]\Q$sub\E/;
    like( $acl[0], qr/token[ ]remove[ ]$label/, 'the old token of the client goes first' );
    my $in_zone = qr/$label[ ]--zone[ ]\Q$ZONE\E[.][ ]--name[ ]/;
    like( $acl[1], qr/token[ ]add[ ]$in_zone\Q$sub\E[.][ ]--type[ ]NS[ ]--write\z/,        'then a token for the NS records at the client alone' );
    like( $acl[2], qr/grant[ ]add[ ]${in_zone}ns1[.]\Q$sub\E[.][ ]--type[ ]A[ ]--write\z/, 'and the A record of its nameserver, the glue' );
    is( scalar @acl, 3, 'and nothing more' );

    ( $ran, undef, $err ) = against( $holds_zone, 'delegate', $ZONE, $sub );
    is( $err, undef, 'a delegation with no glue gets a token for its NS records too' ) or diag $err;

    ( $ran, undef, $err ) = against( $holds_zone, 'delegate', $ZONE, $ZONE );
    like( $err, qr/Not[ ]below[ ]the[ ]zone[ ]\Q$ZONE\E:[ ]\Q$ZONE\E/, 'the zone itself is no client, because its NS records are its own' );
    ( $ran, undef, $err ) = against( $holds_zone, 'delegate', $ZONE, $sub, "www.$CLIENT" );
    like( $err, qr/Not[ ]in[ ]the[ ]zone[ ]of[ ]\Q$sub\E:[ ]www[.]\Q$CLIENT\E/, 'and glue outside the zone of the client is refused' );
    is( scalar @{$ran}, 0, 'before anything is asked' );
    ( $ran, undef, $err ) = against( sub { return ( 'not found', 0 ) }, 'delegate', $ZONE, $sub );
    like( $err, qr/holds[ ]no[ ]zone[ ]\Q$ZONE\E/, 'and so is a zone that the API does not have' );
};

subtest 'own gives this guest a token for the zone of one of its domains, and leaves the zone alone' => sub {
    my ( $ran, undef, $err, $out ) = against( $holds_zone, 'own', $ZONE );

    is( $err, undef,          'it succeeds' ) or diag $err;
    is( $out, 'a-zone-token', 'and prints the token, and nothing else' );

    my @api = grep { is_api($_) } @{$ran};
    is( scalar @api,                                    1, 'the API is asked one thing' );
    is( ( grep { $_ eq 'GET' } @{ $api[0]{command} } ), 1, 'whether the zone is there, and nothing is made or deleted' );

    my @acl   = map { join( q{ }, @{ $_->{command} } ) } grep { is_acl($_) } @{$ran};
    my $label = qr/\Q$ZONE\E[ ]for[ ]\Q$ZONE\E/;
    my $zone  = qr/--zone[ ]\Q$ZONE\E[.]/;
    my $apex  = qr/--name[ ]\Q$ZONE\E[.][ ]--write/;
    my $below = qr/--name[ ][*][.]\Q$ZONE\E[.][ ]--write/;
    like( $acl[0], qr/token[ ]remove[ ]$label\z/,               'the token of a build before goes first' );
    like( $acl[1], qr/token[ ]add[ ]$label[ ]$zone[ ]$apex\z/,  'then a token that writes the zone' );
    like( $acl[2], qr/grant[ ]add[ ]$label[ ]$zone[ ]$below\z/, 'and every name below it' );
    is( scalar @acl, 3, 'and nothing else' );

    ( $ran, undef, $err ) = against( sub { return ( 'not found', 0 ) }, 'own', $ZONE );
    like( $err, qr/holds[ ]no[ ]zone[ ]\Q$ZONE\E/, 'a zone that the API does not have is refused' );
    is( scalar grep( { is_acl($_) } @{$ran} ), 0, 'before any token is touched' );
};

subtest 'revoke deletes the token of the client in the zone, and minds it being gone' => sub {
    my ( $ran, $rc, $err ) = against( sub { return ( 'no such token', 0 ) }, 'revoke', $ZONE, $CLIENT );
    is( $err, undef, 'it succeeds' );
    is( $rc,  0,     'and exits 0' );
    like( join( q{ }, @{ $ran->[0]{command} } ), qr/token[ ]remove[ ]\Q$ZONE\E[ ]for[ ]\Q$CLIENT\E/, 'with the label of the pair' );
    is( scalar grep( { is_api($_) } @{$ran} ), 0, 'and the zone stays' );
};

subtest 'allow lets a client reach the vhost from one address, and disallow takes it back' => sub {
    local $Trog::PdnsClient::CLIENTS = File::Temp::tempdir( CLEANUP => 1 ) . '/clients';
    my $file = "$Trog::PdnsClient::CLIENTS/$CLIENT.conf";

    my ( $ran, $rc, $err, $out ) = against( sub { return ( q{}, 1 ) }, 'allow', $CLIENT, '192.0.2.21' );
    is( $err, undef, 'it succeeds' ) or diag $err;
    is( $out, q{},   'and prints nothing, so the token that follows it is all that bin/provision reads' );
    is_deeply( [ lines_in($file) ],                                  ['allow 192.0.2.21;'],      'the file of the client allows its address, and nothing else' );
    is_deeply( [ map { join( q{ }, @{ $_->{command} } ) } @{$ran} ], ['systemctl reload nginx'], 'and nginx reads it' );

    against( sub { return ( q{}, 1 ) }, 'allow', $CLIENT, '2001:db8::21' );
    is_deeply( [ lines_in($file) ], ['allow 2001:db8::21;'], 'a new address replaces the old one' );

    ( undef, undef, $err, $out ) = against( sub { return ( 'nginx is not running', 0 ) }, 'allow', $CLIENT, '192.0.2.22' );
    like( $err, qr/nginx[ ]did[ ]not[ ]reload:[ ]nginx[ ]is[ ]not[ ]running/, 'an nginx that does not reload stops it, so that the token after it is not made' );

    ( $ran, $rc, $err ) = against( sub { return ( q{}, 1 ) }, 'disallow', $CLIENT );
    is( $err, undef, 'disallow succeeds' );
    is( $rc,  0,     'and exits 0' );
    ok( !-e $file, 'and the file of the client is gone' );
    is_deeply( [ map { join( q{ }, @{ $_->{command} } ) } @{$ran} ], ['systemctl reload nginx'], 'and nginx reads its files again' );

    ( $ran, $rc, $err ) = against( sub { return ( q{}, 1 ) }, 'disallow', $CLIENT );
    is( $rc,            0, 'a file that is gone already is no error' );
    is( scalar @{$ran}, 0, 'and nginx is not asked' );

    against( sub { return ( q{}, 1 ) }, 'allow', $CLIENT, '192.0.2.21' );
    my $warned;
    {
        local $SIG{__WARN__} = sub { $warned .= $_[0] };
        ( undef, $rc, $err ) = against( sub { return ( 'nginx is not running', 0 ) }, 'disallow', $CLIENT );
    }
    is( $rc, 0, 'an nginx that does not reload does not stop a destroy' );
    ok( !-e $file, 'because the file is gone, and nginx reads the files when it starts' );
    like( $warned, qr/nginx[ ]did[ ]not[ ]reload/, 'and it says so' );
};

subtest 'allow takes a client and one address, and nothing that nginx would read as more' => sub {
    local $Trog::PdnsClient::CLIENTS = File::Temp::tempdir( CLEANUP => 1 );
    foreach my $bad ( qw{192.0.2.0/24 192.0.2.256 all 192.0.2.1;deny ::g}, "192.0.2.1\n", q{} ) {
        my ( $ran, undef, $err ) = against( sub { return ( q{}, 1 ) }, 'allow', $CLIENT, $bad );
        like( $err, qr/usage/, ( $bad =~ s/\n/\\n/gr ) . ' is refused' );
        is( scalar @{$ran}, 0, 'before anything runs' );
    }
    like( ( against( sub { return ( q{}, 1 ) }, qw{allow web;reboot 192.0.2.1} ) )[2], qr/usage/, 'and so is a client that is not a name' );
    like( ( against( sub { return ( q{}, 1 ) }, 'allow', $CLIENT ) )[2], qr/usage/, 'and a client with no address' );
    ok( !glob("$Trog::PdnsClient::CLIENTS/*"), 'and no file is written for any of them' );
};

subtest 'run keeps what a command says to itself' => sub {

    # bin/provision reads the output of the script over ssh on a pty, which
    # joins standard error to it, and takes the whole of it as the token.
    my ( $output, $ok, $stdout, $stderr );
    ( $stdout, $stderr ) = capture { ( $output, $ok ) = Trog::PdnsClient::run( [ 'sh', '-c', 'cat; echo said; echo complained >&2' ], "given\n" ) };
    ok( $ok, 'a command that worked succeeded' );
    is( $output,           "given\nsaid\ncomplained\n", 'its output holds its input, what it said, and what it complained of' );
    is( $stdout . $stderr, q{},                         'and none of that reaches the output of the script' );

    ( undef, $ok ) = Trog::PdnsClient::run( [ 'sh', '-c', 'exit 3' ] );
    ok( !$ok, 'and a command that failed did not succeed' );
};

# The files of a primary and of a secondary, here and not in the spool.
my $spool = File::Temp::tempdir( CLEANUP => 1 );
{
    no warnings 'once';
    $Trog::PdnsClient::SECONDARIES = "$spool/secondaries";
    $Trog::PdnsClient::TSIG_DIR    = "$spool/tsig";
}

my $SECONDARY = 'ns2.test.test';
my $ADDRESS   = '192.0.2.53';
my $SECRET    = 'c2VjcmV0LW9mLXRoZS10ZXN0LWtleS1vZi10aGlzLXRlc3Q=';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

# Answers openssl with $SECRET, and every other command with success.
sub answers {
    my ($command) = @_;
    return ( "$SECRET\n", 1 ) if $command->[0] eq 'openssl';
    return ( q{},         1 );
}

subtest 'secondary makes every zone a primary zone of the secondary, and leaves its key in a file' => sub {
    unlink "$spool/secondaries";
    my $dbh = database();
    my ( $ran, $rc, $err, $out ) = against( \&answers, 'secondary', $SECONDARY, $ADDRESS );

    is( $err, undef, 'it succeeds' ) or diag $err;
    is( $rc,  0,     'and exits 0' );
    is( $out, q{},   'and prints nothing, because the key goes to a file' );
    is_deeply( [ lines_in("$spool/secondaries") ],         ["$SECONDARY $ADDRESS"], 'it records the name and the address of the secondary' );
    is_deeply( [ lines_in("$spool/tsig/$SECONDARY.key") ], [$SECRET],               'and leaves the secret of the key where bin/provision takes it' );
    is( ( stat "$spool/tsig/$SECONDARY.key" )[2] & oct 77, 0, 'where only its owner can read it' );

    is_deeply( rows( $dbh, 'SELECT name, algorithm, secret FROM tsigkeys' ), [ [ $SECONDARY, 'hmac-sha256', $SECRET ] ], 'the key goes into the database' );
    unlike( join( q{ }, map { @{ $_->{command} } } @{$ran} ), qr/\Q$SECRET\E/, 'and the secret is on no command line' );
    is_deeply( rows( $dbh, 'SELECT type FROM domains WHERE id = 1' ), [ ['MASTER'] ], 'the zone becomes a primary zone, which pdns notifies' );
    is_deeply(
        metadata_of($dbh),
        { 'ALSO-NOTIFY' => [$ADDRESS], 'TSIG-ALLOW-AXFR' => [$SECONDARY], 'SOA-EDIT-API' => ['INCREASE'] },
        'it is notified to the address of the secondary, which may transfer it only with the key, and a change through the API moves its serial'
    );
    is_deeply( ns_of($dbh), [ sort $NS, $SECONDARY ], 'the secondary joins the NS set, because it answers for the zone as well' );
    is( serial_of($dbh), 101, 'and the serial goes up by one with it' );

    is_deeply( rows( $dbh, 'SELECT name, type, catalog FROM domains ORDER BY id' ), [ [ $NAME, 'MASTER', 'catalog.invalid' ], [ 'catalog.invalid', 'PRODUCER', undef ] ], 'the zone is a member of the catalog, which pdns produces' );
    is_deeply(
        rows( $dbh, q{SELECT r.type, r.content FROM records r JOIN domains d ON d.id = r.domain_id WHERE d.name = 'catalog.invalid' AND r.name = d.name ORDER BY r.type} ),
        [ [ 'NS', 'invalid.' ], [ 'SOA', 'invalid. hostmaster.invalid. 1 3600 600 604800 1800' ] ],
        'the catalog has an SOA with a serial below the epoch, which pdns raises, and an NS'
    );
    is_deeply(
        rows( $dbh, q{SELECT m.kind, m.content FROM domainmetadata m JOIN domains d ON d.id = m.domain_id WHERE d.name = 'catalog.invalid' ORDER BY m.kind} ),
        [ [ 'ALSO-NOTIFY', $ADDRESS ], [ 'TSIG-ALLOW-AXFR', $SECONDARY ] ],
        'and the secondary is notified of it and transfers it as any zone'
    );

    my @notified = grep { is_api($_) && $_->{command}[7] eq 'PUT' } @{$ran};
    is( scalar @notified, 1, 'one NOTIFY goes out, for the one zone' );
    like( $notified[0]{command}[-1], qr{/zones/\Q$NAME\E[.]/notify\z}, 'for that zone' );
};

subtest 'serve leaves the NS set and the serial alone where the secondary is in it, however often it runs' => sub {
    my $dbh = database( ns => [$SECONDARY] );
    my ( undef, undef, $err ) = against( \&answers, 'serve' );
    is( $err, undef, 'it succeeds' ) or diag $err;
    ( undef, undef, $err ) = against( \&answers, 'serve' );
    is( $err, undef, 'and again' ) or diag $err;

    is_deeply( ns_of($dbh), [ sort $NS, $SECONDARY ], 'no second NS record of the secondary' );
    is( serial_of($dbh), 100, 'and no new serial' );
    is_deeply( metadata_of($dbh)->{'ALSO-NOTIFY'}, [$ADDRESS], 'and one setting of each kind' );
    is_deeply(
        rows( $dbh, q{SELECT COUNT(DISTINCT d.id), COUNT(r.id) FROM domains d JOIN records r ON r.domain_id = d.id WHERE d.name = 'catalog.invalid'} ),
        [ [ 1, 2 ] ],
        'and one catalog, with its two records'
    );
};

subtest 'serve with no secondaries only takes their settings away' => sub {
    my $dbh = database( ns => [$SECONDARY] );
    against( \&answers, 'serve' );
    unlink "$spool/secondaries";
    my ( undef, undef, $err ) = against( \&answers, 'serve' );

    is( $err, undef, 'it succeeds' ) or diag $err;
    is_deeply( metadata_of($dbh), { 'SOA-EDIT-API' => ['INCREASE'] }, 'the settings of a secondary go, and the rule of the serial stays' );
    is( serial_of($dbh), 100, 'and the zone is as it was' );
    is_deeply( rows( $dbh, 'SELECT name, catalog FROM domains' ),                        [ [ $NAME, undef ] ], 'and the catalog goes, and the zone leaves it' );
    is_deeply( rows( $dbh, 'SELECT COUNT(*) FROM records WHERE domain_id <> 1' ),        [ [0] ],              'with its records' );
    is_deeply( rows( $dbh, 'SELECT COUNT(*) FROM domainmetadata WHERE domain_id <> 1' ), [ [0] ],              'and its settings' );
    is( ( against( \&answers, 'notify' ) )[1], 0, 'notify has nothing to do' );
};

subtest 'serve takes away the transfer by address that an older serve gave' => sub {
    write_file( "$spool/secondaries", "$SECONDARY $ADDRESS" );
    my $dbh = database( ns => [$SECONDARY] );
    $dbh->do( q{INSERT INTO domainmetadata (domain_id, kind, content) VALUES (1, 'ALLOW-AXFR-FROM', ?)}, undef, $ADDRESS );
    my ( undef, undef, $err ) = against( \&answers, 'serve' );

    is( $err,                                   undef, 'it succeeds' ) or diag $err;
    is( metadata_of($dbh)->{'ALLOW-AXFR-FROM'}, undef, 'and no address may transfer the zone without the key' );
};

subtest 'a change that fails changes nothing' => sub {
    write_file( "$spool/secondaries", "$SECONDARY $ADDRESS" );
    my $dbh = database( soa => 'not an SOA' );
    my ( undef, undef, $err ) = against( \&answers, 'serve' );

    like( $err, qr/\ACould[ ]not[ ]give[ ]the[ ]zones/,    'an SOA that it cannot raise stops it' );
    like( $err, qr/not[ ]one[ ]that[ ]this[ ]can[ ]raise/, 'and it says why' );
    is_deeply( rows( $dbh, 'SELECT type FROM domains WHERE id = 1' ), [ ['NATIVE'] ],       'and the zone is not a primary zone' );
    is_deeply( metadata_of($dbh),                                     {},                   'and has no settings' );
    is_deeply( ns_of($dbh),                                           [$NS],                'and no NS record of the secondary' );
    is_deeply( rows( $dbh, 'SELECT name, catalog FROM domains' ),     [ [ $NAME, undef ] ], 'and there is no catalog' );
};

subtest 'unsecondary takes the secondary out of the NS set, and its key' => sub {
    write_file( "$spool/secondaries", "$SECONDARY $ADDRESS", 'other.test.test 192.0.2.54' );
    my $dbh = database( ns => [$SECONDARY] );
    foreach my $name ( $SECONDARY, 'other.test.test' ) {
        $dbh->do( 'INSERT INTO tsigkeys (name, algorithm, secret) VALUES (?, ?, ?)', undef, $name, 'hmac-sha256', $SECRET );
    }
    my ( undef, undef, $err ) = against( \&answers, 'unsecondary', $SECONDARY );

    is( $err, undef, 'it succeeds' ) or diag $err;
    is_deeply( [ lines_in("$spool/secondaries") ],        ['other.test.test 192.0.2.54'],  'the other secondary stays' );
    is_deeply( rows( $dbh, 'SELECT name FROM tsigkeys' ), [ ['other.test.test'] ],         'its key goes, and the key of the other stays' );
    is_deeply( ns_of($dbh),                               [ sort $NS, 'other.test.test' ], 'and its NS record goes, and the other secondary has one' );
    cmp_ok( serial_of($dbh), '>', 100, 'and the serial goes up' );
    is_deeply( metadata_of($dbh)->{'TSIG-ALLOW-AXFR'}, ['other.test.test'], 'and only the other may transfer the zone' );
};

# A fake API of a secondary that holds %{$zones}, by name with the final dot,
# each as the API gives it.  PUT and POST change %{$zones}, as pdns would, and a
# transfer gives a zone a serial, unless the zone is stuck.
sub fake_api {
    my ($zones) = @_;

    my $json = Cpanel::JSON::XS->new->canonical;
    return sub {
        my ($command) = @_;
        return answers($command) unless $command->[0] eq 'curl';

        my $method     = $command->[7];
        my ($body)     = map { $command->[ $_ + 1 ] } grep { $command->[$_] eq '--data' } 0 .. $#{$command};
        my ($resource) = split m/[?]/, request_path($command);
        my ( undef, $name, $action ) = split m{/}, $resource;

        return ( $json->encode( [ map { { name => $_, catalog => $zones->{$_}{catalog} // q{} } } sort keys %{$zones} ] ), 1 ) if $method eq 'GET' && !defined $name;
        if ( $method eq 'POST' ) {
            my $zone = $json->decode($body);
            $zones->{ $zone->{name} } = $zone;
            return ( q{}, 1 );
        }

        my $zone = $zones->{$name};
        return ( 'Not Found',          0 ) unless $zone;
        return ( $json->encode($zone), 1 ) if $method eq 'GET';
        if ( defined $action ) {
            $zone->{serial} = 1 unless $zone->{stuck};
            return ( q{}, 1 );
        }
        $zones->{$name} = { %{$zone}, %{ $json->decode($body) } };
        return ( q{}, 1 );
    };
}

# The path of a request to the API, below the server.
sub request_path {
    my ($command) = @_;
    my $url       = $command->[-1];
    my $at        = index( $url, '/servers/localhost/' );
    return $at < 0 ? $url : substr( $url, $at + length '/servers/localhost/' );
}

# The requests that a run made of the API, as "METHOD path".
sub requests {
    my ($ran) = @_;
    return map { "$_->{command}[7] " . request_path( $_->{command} ) } grep { is_api($_) } @{$ran};
}

# The transfers that a run asked pdns for, as "PUT path".
sub transfers {
    my ($ran) = @_;
    return grep { index( $_, '/axfr-retrieve' ) >= 0 } requests($ran);
}

subtest 'follow loads the key, and consumes the catalog of the primary through the API' => sub {
    write_file( "$spool/tsig/$SECONDARY.key", $SECRET );
    my $dbh = database( zone => 0 );
    my %zones;
    my ( $ran, $rc, $err ) = against( fake_api( \%zones ), 'follow', $ADDRESS, $SECONDARY );
    is( $err, undef, 'it succeeds' ) or diag $err;
    is( $rc,  0,     'and exits 0' );

    is_deeply( rows( $dbh, 'SELECT name, algorithm, secret FROM tsigkeys' ), [ [ $SECONDARY, 'hmac-sha256', $SECRET ] ], 'the key is the one that the primary issued' );
    unlike( join( q{ }, map { @{ $_->{command} } } @{$ran} ), qr/\Q$SECRET\E/, 'and the secret is on no command line' );
    is_deeply(
        \%zones,
        { 'catalog.invalid.' => { name => 'catalog.invalid.', kind => 'Consumer', masters => [$ADDRESS], slave_tsig_key_ids => ["$SECONDARY."], serial => 1 } },
        'the catalog of the primary is a consumer zone here, which pdns transfers from the primary with the key'
    );
    is_deeply( [ transfers($ran) ],                          ['PUT zones/catalog.invalid./axfr-retrieve'], 'at once, so that the members are here before the build asks for names in them' );
    is_deeply( rows( $dbh, 'SELECT COUNT(*) FROM domains' ), [ [0] ],                                      'and the database gets no zone from follow itself' );

    ( $ran, undef, $err ) = against( fake_api( \%zones ), 'follow', '192.0.2.54', $SECONDARY );
    is( $err, undef, 'it succeeds again' ) or diag $err;
    is_deeply( [ grep { m/\APOST/ } requests($ran) ], [],             'and changes the consumer that it made, rather than making another' );
    is_deeply( $zones{'catalog.invalid.'}{masters},   ['192.0.2.54'], 'to the address of the primary that it is given' );

    $zones{'catalog.invalid.'} = { %{ $zones{'catalog.invalid.'} }, serial => 0, stuck => 1 };
    like( ( against( fake_api( \%zones ), 'follow', $ADDRESS, $SECONDARY ) )[2], qr/did[ ]not[ ]transfer[ ]catalog[.]invalid/, 'a catalog that never arrives stops it' );

    unlink "$spool/tsig/$SECONDARY.key";
    like( ( against( fake_api( \%zones ), 'follow', $ADDRESS, $SECONDARY ) )[2], qr/holds[ ]no[ ]TSIG[ ]key/, 'and without the key it stops' );
};

subtest 'follow gives the key to each member that has none, and has pdns transfer it again' => sub {
    write_file( "$spool/tsig/$SECONDARY.key", $SECRET );
    database( zone => 0 );
    my %zones = (
        'catalog.invalid.'     => { name => 'catalog.invalid.', kind => 'Consumer', masters => [$ADDRESS], slave_tsig_key_ids => ["$SECONDARY."], serial => 1 },
        "$NAME."               => { name => "$NAME.",               kind => 'Slave', catalog => 'catalog.invalid.', slave_tsig_key_ids => [] },
        'keyed.test.test.'     => { name => 'keyed.test.test.',     kind => 'Slave', catalog => 'catalog.invalid.', slave_tsig_key_ids => ["$SECONDARY."], serial => 1 },
        'elsewhere.test.test.' => { name => 'elsewhere.test.test.', kind => 'Slave', slave_tsig_key_ids => [] },
    );

    my ( $ran, $rc, $err ) = against( fake_api( \%zones ), 'follow', $ADDRESS, $SECONDARY );
    is( $err, undef, 'it succeeds' ) or diag $err;
    is( $rc,  0,     'and exits 0' );
    is_deeply( $zones{"$NAME."}{slave_tsig_key_ids},               ["$SECONDARY."],                    'the member gets the key' );
    is_deeply( $zones{'elsewhere.test.test.'}{slave_tsig_key_ids}, [],                                 'and a zone in no catalog does not' );
    is_deeply( [ transfers($ran) ],                                ["PUT zones/$NAME./axfr-retrieve"], 'one transfer is asked for, of the member that had no key' );

    ($ran) = against( fake_api( \%zones ), 'follow', $ADDRESS, $SECONDARY );
    is_deeply( [ transfers($ran) ], [], 'and none when it runs again, as the timer runs it' );

    $zones{'late.test.test.'} = { name => 'late.test.test.', kind => 'Slave', catalog => 'catalog.invalid.', slave_tsig_key_ids => [], stuck => 1 };
    ( undef, $rc, $err ) = against( fake_api( \%zones ), 'follow', $ADDRESS, $SECONDARY );
    is( $err, undef, 'a member that does not arrive in time leaves it to pdns, which tries again by itself' ) or diag $err;
    is( $rc,  0,     'and exits 0' );

    ( undef, $rc, $err ) = against( sub { my ($command) = @_; return $command->[0] eq 'curl' ? ( 'refused', 0 ) : answers($command) }, 'follow', $ADDRESS, $SECONDARY );
    like( $err, qr/consumer[ ]zone/, 'and an API that refuses stops it, and says what it could not do' );
};

subtest 'issue makes a primary zone that names each secondary' => sub {
    write_file( "$spool/secondaries", "$SECONDARY $ADDRESS" );
    my $dbh    = database();
    my ($ran)  = against( sub { return ( 'a-token', 1 ) }, 'issue', $NAME, $NS );
    my ($post) = grep { is_api($_) && $_->{command}[7] eq 'POST' } @{$ran};
    ok( index( join( q{ }, @{ $post->{command} } ), qq{"kind": "Master", "nameservers": ["$NS.", "$SECONDARY."]} ) >= 0, 'the zone is a primary zone, with both nameservers' );
    is_deeply( metadata_of($dbh)->{'ALSO-NOTIFY'}, [$ADDRESS], 'and it is served to the secondary' );
    unlink "$spool/secondaries";
};

subtest 'an address is refused where it is not one' => sub {
    like( ( against( sub { return ( q{}, 1 ) }, 'secondary', $SECONDARY, '192.0.2.1;reboot' ) )[2], qr/usage/, 'secondary takes an address' );
    like( ( against( sub { return ( q{}, 1 ) }, 'secondary', $SECONDARY, '192.0.2.256' ) )[2],      qr/usage/, 'and no octet above 255' );
    like( ( against( sub { return ( q{}, 1 ) }, 'follow',    $SECONDARY, $ADDRESS ) )[2],           qr/usage/, 'follow takes the address first' );
    is( Trog::PdnsClient::address('2001:db8::53'), 1, 'and an IPv6 address is one' );
    is( Trog::PdnsClient::address('dead:beef'),    0, 'but hexadecimal digits with a colon are not' );
};

subtest 'it takes nothing but names of the DNS' => sub {
    like( ( against( sub { return ( q{}, 1 ) }, 'issue', 'web;reboot', $NS ) )[2], qr/usage/, 'a name that is not one is refused' );
    like( ( against( sub { return ( q{}, 1 ) }, 'issue', $NAME ) )[2],             qr/usage/, 'and issue needs the nameserver' );
    like( ( against( sub { return ( q{}, 1 ) }, 'remove', $NAME ) )[2],            qr/usage/, 'and there is no other command' );
    like( ( against( sub { return ( q{}, 1 ) }, 'grant', $ZONE, $CLIENT ) )[2],    qr/usage/, 'and grant needs a name' );
};

subtest 'dns_name: a name of the DNS in lower case, with no empty label and no hyphen as the first or last character of a label' => sub {
    foreach my $good (qw{web.test.test a-b.test x1.y2.test}) {
        is( Trog::PdnsClient::dns_name($good), 1, "$good is a name" );
    }
    foreach my $bad ( qw{-a.test a-.test a..test a.-.test a.test. A.test test a_b.test}, "a.test\n", q{}, undef ) {
        is( Trog::PdnsClient::dns_name($bad), 0, ( $bad // 'undef' ) =~ s/\n/\\n/gr . ' is not' );
    }
};

done_testing();

# The schema of pdns 5, modules/gsqlite3backend/schema.sqlite3.sql in its
# source, which the build loads from /usr/share/pdns-backend-sqlite3/schema.
__DATA__
PRAGMA foreign_keys = 1;

CREATE TABLE domains (
  id                    INTEGER PRIMARY KEY,
  name                  VARCHAR(255) NOT NULL COLLATE NOCASE,
  master                VARCHAR(128) DEFAULT NULL,
  last_check            INTEGER DEFAULT NULL,
  type                  VARCHAR(8) NOT NULL,
  notified_serial       INTEGER DEFAULT NULL,
  account               VARCHAR(40) DEFAULT NULL,
  options               VARCHAR(65535) DEFAULT NULL,
  catalog               VARCHAR(255) DEFAULT NULL
);

CREATE UNIQUE INDEX name_index ON domains(name);
CREATE INDEX catalog_idx ON domains(catalog);


CREATE TABLE records (
  id                    INTEGER PRIMARY KEY,
  domain_id             INTEGER DEFAULT NULL,
  name                  VARCHAR(255) DEFAULT NULL,
  type                  VARCHAR(10) DEFAULT NULL,
  content               VARCHAR(65535) DEFAULT NULL,
  ttl                   INTEGER DEFAULT NULL,
  prio                  INTEGER DEFAULT NULL,
  disabled              BOOLEAN DEFAULT 0,
  ordername             VARCHAR(255),
  auth                  BOOL DEFAULT 1,
  FOREIGN KEY(domain_id) REFERENCES domains(id) ON DELETE CASCADE ON UPDATE CASCADE
);

CREATE INDEX records_lookup_idx ON records(name, type);
CREATE INDEX records_lookup_id_idx ON records(domain_id, name, type);
CREATE INDEX records_order_idx ON records(domain_id, ordername);


CREATE TABLE supermasters (
  ip                    VARCHAR(64) NOT NULL,
  nameserver            VARCHAR(255) NOT NULL COLLATE NOCASE,
  account               VARCHAR(40) NOT NULL
);

CREATE UNIQUE INDEX ip_nameserver_pk ON supermasters(ip, nameserver);


CREATE TABLE comments (
  id                    INTEGER PRIMARY KEY,
  domain_id             INTEGER NOT NULL,
  name                  VARCHAR(255) NOT NULL,
  type                  VARCHAR(10) NOT NULL,
  modified_at           INT NOT NULL,
  account               VARCHAR(40) DEFAULT NULL,
  comment               VARCHAR(65535) NOT NULL,
  FOREIGN KEY(domain_id) REFERENCES domains(id) ON DELETE CASCADE ON UPDATE CASCADE
);

CREATE INDEX comments_idx ON comments(domain_id, name, type);
CREATE INDEX comments_order_idx ON comments (domain_id, modified_at);


CREATE TABLE domainmetadata (
 id                     INTEGER PRIMARY KEY,
 domain_id              INT NOT NULL,
 kind                   VARCHAR(32) COLLATE NOCASE,
 content                TEXT,
 FOREIGN KEY(domain_id) REFERENCES domains(id) ON DELETE CASCADE ON UPDATE CASCADE
);

CREATE INDEX domainmetaidindex ON domainmetadata(domain_id);


CREATE TABLE cryptokeys (
 id                     INTEGER PRIMARY KEY,
 domain_id              INT NOT NULL,
 flags                  INT NOT NULL,
 active                 BOOL,
 published              BOOL DEFAULT 1,
 content                TEXT,
 FOREIGN KEY(domain_id) REFERENCES domains(id) ON DELETE CASCADE ON UPDATE CASCADE
);

CREATE INDEX domainidindex ON cryptokeys(domain_id);


CREATE TABLE tsigkeys (
 id                     INTEGER PRIMARY KEY,
 name                   VARCHAR(255) COLLATE NOCASE,
 algorithm              VARCHAR(50) COLLATE NOCASE,
 secret                 VARCHAR(255)
);

CREATE UNIQUE INDEX namealgoindex ON tsigkeys(name, algorithm);

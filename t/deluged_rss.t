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

t/deluged_rss.t - scripts/deluged_rss: which items of a feed it adds, what it
remembers, and what it asks of the daemon

=cut

use Test::More;
use Capture::Tiny    qw{capture};
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use Cpanel::JSON::XS();
use Digest::SHA();
use Encode();

use FindBin;
use FindBin::libs;

my $script = "$FindBin::Bin/../scripts/deluged_rss";
require_ok($script) or BAIL_OUT("$script does not load; there is nothing to test");

my $FEED_URL = 'https://feeds.test.test/rss?passkey=bogus0passkey';

# The shape of a feed that names its torrents in link and guid, and has no
# enclosure, newest first.
sub link_feed {
    my (@names) = @_;
    my $items = join( q{}, map { "<item><title>$_</title><link>https://files.test.test/torrents/$_</link><guid>https://files.test.test/torrents/$_</guid><description/><pubDate>Tue, 01 Dec 2026 00:00:00 +0000</pubDate></item>" } @names );
    return qq{<?xml version="1.0"?><rss version="2.0"><channel><title>bogus</title>$items</channel></rss>};
}

# A bencoded dictionary with an info key, which is all that add checks.  The
# info-hash is the SHA-1 of the bencoded value of that key, as it is written.
my $INFO    = 'd4:name5:bogus6:lengthi1ee';
my $TORRENT = "d8:announce29:https://tracker.test.test/ann4:info${INFO}e";

subtest 'info_hash finds the info-hash of a torrent file, or nothing' => sub {
    my $hash = \&Trog::DelugedRss::info_hash;
    is( $hash->($TORRENT),                                                   Digest::SHA::sha1_hex($INFO),                                              'the SHA-1 of the info dictionary, as the file spells it' );
    is( $hash->("d4:info${INFO}8:announce3:urle"),                           Digest::SHA::sha1_hex($INFO),                                              'wherever it is among the keys' );
    is( $hash->("d4:infod5:filesld6:lengthi-3e4:pathl1:a1:beee4:name1:xee"), Digest::SHA::sha1_hex('d5:filesld6:lengthi-3e4:pathl1:a1:beee4:name1:xe'), 'with lists and dictionaries nested in it' );
    is( $hash->('d8:announce3:urle'),                                        undef,                                                                     'nothing when there is no info' );
    is( $hash->("d4:info${INFO}"),                                           undef,                                                                     'nor when the outer dictionary does not end' );
    is( $hash->('d4:infod4:name99:shorte'),                                  undef,                                                                     'nor when a string is longer than what is left' );
    is( $hash->('<html>log in</html>'),                                      undef,                                                                     'nor for something that is not bencoded' );
    is( $hash->('d4:infoi1e'),                                               undef,                                                                     'nor for an info that is not a dictionary' );
    is( $hash->("${TORRENT}junk"),                                           undef,                                                                     'nor when something follows the outer dictionary' );
    is( $hash->("d4:info${INFO}4:info${INFO}e"),                             undef,                                                                     'nor when info is there twice' );
    is( $hash->('d4:infod6:lengthi1e4:name1:xee'),                           Digest::SHA::sha1_hex('d6:lengthi1e4:name1:xe'),                           'and of the bytes as written when the keys of info are out of order' );
};

# Most of these come from t/01-bdecode.t of Bencode on CPAN.  Where Bencode
# rejects data after the first value, bencode_end says where that value ends.
subtest 'bencode_end finds where a bencoded value ends, or that it is not one' => sub {
    my @cases = (
        [ 'i4e',                                           3,     'an integer' ],
        [ 'i0e',                                           3,     'zero' ],
        [ 'i-10e',                                         5,     'a negative integer' ],
        [ '0:',                                            2,     'an empty string' ],
        [ '10:1234567890',                                 13,    'a string' ],
        [ "2:\n\r",                                        4,     'a string of control characters' ],
        [ 'le',                                            2,     'an empty list' ],
        [ 'l0:0:0:e',                                      8,     'a list of strings' ],
        [ 'll5:Alice3:Bobeli2ei3eee',                      24,    'nested lists' ],
        [ 'de',                                            2,     'an empty dictionary' ],
        [ 'd8:spam.mp3d6:author5:Alice6:lengthi100000eee', 45,    'nested dictionaries' ],
        [ 'd1:b0:1:a0:e',                                  12,    'keys out of order, unlike Bencode' ],
        [ '0:0:',                                          2,     'the first of two strings' ],
        [ 'i6easd',                                        3,     'an integer before garbage' ],
        [ 'defoobar',                                      2,     'a dictionary before garbage' ],
        [ q{},                                             undef, 'nothing' ],
        [ 'i',                                             undef, 'an integer cut off' ],
        [ 'ie',                                            undef, 'an empty integer' ],
        [ 'i341foo382e',                                   undef, 'an integer with letters in it' ],
        [ 'i-0e',                                          undef, 'negative zero' ],
        [ 'i03e',                                          undef, 'an integer with a leading zero' ],
        [ 'i-03e',                                         undef, 'a negative integer with a leading zero' ],
        [ 'li1:ae',                                        undef, 'an integer that runs into an e of a string' ],
        [ '1:',                                            undef, 'a string longer than the data' ],
        [ '02:xy',                                         undef, 'a string length with a leading zero' ],
        [ '00:',                                           undef, 'an empty string length with a leading zero' ],
        [ 'l-3:e',                                         undef, 'a negative string length' ],
        [ '35208734823ljdahflajhdf',                       undef, 'garbage that starts with digits' ],
        [ 'l0:',                                           undef, 'a list that does not end' ],
        [ 'e',                                             undef, 'an end with nothing open' ],
        [ 'd3:fooe',                                       undef, 'a key with no value' ],
        [ 'di1e0:e',                                       undef, 'a key that is an integer' ],
        [ 'dle0:e',                                        undef, 'a key that is a list' ],
        [ 'd1:a0:1:a0:e',                                  undef, 'a key there twice' ],
        [ 'd1:ad1:a0:ee',                                  12,    'but the same key in two dictionaries' ],
    );
    for my $case (@cases) {
        my ( $text, $end, $what ) = @$case;
        is( Trog::DelugedRss::bencode_end( $text, 0 ), $end, $what );
    }
    my $deep = 100_000;
    is( Trog::DelugedRss::bencode_end( ( 'l' x $deep ) . ( 'e' x $deep ), 0 ), 2 * $deep, 'lists nested deeper than a recursive parser takes' );
};

subtest 'added_by gives what a feed added, by info-hash' => sub {
    my %state = (
        seen => {
            k1 => { title => 'old',   at => 1 },
            k2 => { title => 'new',   at => 2, feed => 'isos',  hash => 'aa' },
            k3 => { title => 'other', at => 3, feed => 'other', hash => 'bb' },
        }
    );
    is_deeply( Trog::DelugedRss::added_by( \%state, 'isos' ), { aa => $state{seen}{k2} }, 'only the items of that feed, and not one from a state file written before the info-hash was kept' );
    is_deeply( Trog::DelugedRss::added_by( {},      'isos' ), {},                         'and nothing from an empty state' );
};

subtest 'magnet_hash reads the info-hash of a magnet link, or nothing' => sub {
    my $hash = \&Trog::DelugedRss::magnet_hash;
    my $hex  = '0123456789ABCDEF0123456789abcdef01234567';
    is( $hash->("magnet:?xt=urn:btih:$hex&dn=x"),                        lc $hex, 'a hex info-hash, in lower case as deluged names it' );
    is( $hash->("magnet:?dn=x&xt=urn:btih:$hex"),                        lc $hex, 'wherever it is in the query' );
    is( $hash->('magnet:?xt=urn:btih:CEBSNZ4G3PXDXKZXMIUCCXXE7AEFA5DD'), undef,   'nothing for a base32 hash, which nothing here decodes' );
    is( $hash->('magnet:?xt=urn:btih:bogus'),                            undef,   'nor for one that is not a hash' );
};

subtest 'items reads RSS and Atom' => sub {
    my @rss = Trog::DelugedRss::items( link_feed('one.iso.torrent') );
    is_deeply(
        \@rss,
        [ { title => 'one.iso.torrent', guid => 'https://files.test.test/torrents/one.iso.torrent', link => 'https://files.test.test/torrents/one.iso.torrent', enclosure => undef } ],
        'an RSS item gives its title, guid and link, and no enclosure'
    );

    my $enclosed = q{<rss><channel><item><title> two </title><link>https://www.test.test/page?a=1&amp;b=2</link><enclosure url="https://files.test.test/dl?id=2&amp;k=x" type="application/x-bittorrent" length="1"/></item></channel></rss>};
    my ($two) = Trog::DelugedRss::items($enclosed);
    is( $two->{title},     'two',                                 'the title is trimmed' );
    is( $two->{enclosure}, 'https://files.test.test/dl?id=2&k=x', 'and the entities of the enclosure are decoded' );
    is( $two->{link},      'https://www.test.test/page?a=1&b=2',  'and those of the link' );
    is( $two->{guid},      undef,                                 'and a missing guid is undef' );

    my $atom = q{<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>three</title><id>urn:bogus:3</id><link href="https://www.test.test/3"/><link rel="enclosure" href="https://files.test.test/3.torrent"/></entry></feed>};
    is_deeply(
        [ Trog::DelugedRss::items($atom) ],
        [ { title => 'three', guid => 'urn:bogus:3', link => 'https://www.test.test/3', enclosure => 'https://files.test.test/3.torrent' } ],
        'an Atom entry gives its id as the guid, and its links apart'
    );

    is_deeply( [ Trog::DelugedRss::items('<rss><channel></channel></rss>') ], [], 'an empty feed has no items' );
};

subtest 'torrent_url finds the torrent of an item, or nothing' => sub {
    my $url = \&Trog::DelugedRss::torrent_url;
    is( $url->( { enclosure => 'https://files.test.test/dl?id=2', link => 'https://www.test.test/page' } ), 'https://files.test.test/dl?id=2',                 'an enclosure wins, whatever its path' );
    is( $url->( { link => 'https://files.test.test/a.torrent' } ),                                          'https://files.test.test/a.torrent',               'a link whose path ends in .torrent' );
    is( $url->( { link => 'https://files.test.test/a.TORRENT?passkey=bogus' } ),                            'https://files.test.test/a.TORRENT?passkey=bogus', 'with a query after it' );
    is( $url->( { link => 'magnet:?xt=urn:btih:bogus' } ),                                                  'magnet:?xt=urn:btih:bogus',                       'a magnet link' );
    is( $url->( { link => 'https://www.test.test/page', guid => 'https://files.test.test/g.torrent' } ),    'https://files.test.test/g.torrent',               'the guid when the link is a page' );
    is( $url->( { link => 'https://www.test.test/page', guid => 'urn:bogus' } ),                            undef,                                             'nothing when neither is a torrent' );
    is( $url->( { link => 'https://www.test.test/torrent?x=a.torrent' } ),                                  undef,                                             'nor when only the query ends in .torrent' );
    is( $url->( { enclosure => 'file:///bogus/a.torrent' } ),                                               undef,                                             'nor for an enclosure that is not http or magnet' );
};

subtest 'wanted takes what matches and was not added before' => sub {
    my @items = Trog::DelugedRss::items( link_feed(qw{one.iso.torrent two.img.torrent one.iso.torrent three.iso.torrent}) );
    push( @items, { title => 'page only', link => 'https://www.test.test/page' } );

    my @all = Trog::DelugedRss::wanted( \@items, undef, {} );
    is_deeply( [ map { $_->{title} } @all ], [qw{one.iso.torrent two.img.torrent three.iso.torrent}], 'with no match, every item that has a torrent, once each' );
    is( $all[0]{key}, Trog::DelugedRss::fingerprint('https://files.test.test/torrents/one.iso.torrent'), 'keyed on the fingerprint of the guid' );

    my @isos = Trog::DelugedRss::wanted( \@items, '\.iso\.torrent\z', {} );
    is_deeply( [ map { $_->{title} } @isos ], [qw{one.iso.torrent three.iso.torrent}], 'a match keeps only the titles that it matches' );

    my %seen = ( $all[0]{key} => { title => 'one.iso.torrent' } );
    is_deeply( [ map { $_->{title} } Trog::DelugedRss::wanted( \@items, '\.iso\.', \%seen ) ], ['three.iso.torrent'], 'and an item in the seen-list is not wanted again' );

    my ($no_guid) = Trog::DelugedRss::wanted( [ { title => 'x', link => 'magnet:?xt=urn:btih:bogus' } ], undef, {} );
    is( $no_guid->{key}, Trog::DelugedRss::fingerprint('magnet:?xt=urn:btih:bogus'), 'an item with no guid is keyed on its torrent' );
};

subtest 'verdict reads what deluge-console said' => sub {
    my $verdict = \&Trog::DelugedRss::verdict;
    is( $verdict->( "Attempting to add torrent: /bogus/x.torrent\nTorrent added!\n",          1 ), 'added',                                                                'an add' );
    is( $verdict->( "Torrent was not added: Torrent already in session (0123abcd).\n",        1 ), 'present',                                                              'a torrent that the daemon has' );
    is( $verdict->( "Failed to connect to 127.0.0.1:58846 with reason: Connection refused\n", 0 ), 'Failed to connect to 127.0.0.1:58846 with reason: Connection refused', 'a failure says why' );
    is( $verdict->( "Torrent added!\n",                                                       0 ), 'Torrent added!',                                                       'and an add that exited non-zero is not an add' );
    is( $verdict->( q{},                                                                      0 ), 'deluged-console failed and said nothing',                              'nor is silence' );
};

# A fake daemon and a fake web, each recording what it was asked.
my ( %web, @asked, @console );
my $http = Test::MockModule->new('HTTP::Tiny');
$http->redefine(
    get => sub {
        my ( undef, $url, $args ) = @_;
        push( @asked, { url => $url, headers => { %{ $args->{headers} // {} } } } );
        return $web{$url} // { success => 0, status => 404, reason => 'Not Found', content => q{} };
    }
);
my %daemon;
my $rss = Test::MockModule->new( 'Trog::DelugedRss', no_auto => 1 );
$rss->redefine(
    console => sub {
        my (@args) = @_;
        my $what = $args[1] =~ m/\Amagnet:/ ? $args[1] : do { local ( @ARGV, $/ ) = $args[1]; <> };
        push( @console, [ @args[ 0, 1 ] ] );
        return ( "Torrent was not added: Torrent already in session (bogus).\n", 1 ) if $daemon{$what}++;
        return ( "Torrent added!\n",                                             1 );
    }
);

subtest 'add hands the daemon a torrent, and refuses what is not one' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    %web = (
        'https://files.test.test/good.torrent'  => { success => 1, status => 200, content => $TORRENT },
        'https://files.test.test/login.torrent' => { success => 1, status => 200, content => '<html>log in</html>' },
        'https://files.test.test/cut.torrent'   => { success => 1, status => 200, content => substr( $TORRENT, 0, -1 ) },
    );
    @console = ();
    my ( $said, $hash ) = Trog::DelugedRss::add( HTTP::Tiny->new, 'https://files.test.test/good.torrent', $dir );
    is( $said, 'added',                      'a torrent file is added' );
    is( $hash, Digest::SHA::sha1_hex($INFO), 'and add gives its info-hash' );
    like( $console[0][1], qr{\A\Q$dir\E/\w+[.]torrent\z}, 'from a temporary file in the state directory' );
    ok( !-e $console[0][1], 'which is gone afterwards' );

    is( ( Trog::DelugedRss::add( HTTP::Tiny->new, 'https://files.test.test/login.torrent', $dir ) )[0], 'what came back is not a torrent file',          'a page is not a torrent' );
    is( ( Trog::DelugedRss::add( HTTP::Tiny->new, 'https://files.test.test/cut.torrent',   $dir ) )[0], 'what came back is not a torrent file',          'nor is a torrent file cut off before its end' );
    is( ( Trog::DelugedRss::add( HTTP::Tiny->new, 'https://files.test.test/gone.torrent',  $dir ) )[0], 'could not download the torrent: 404 Not Found', 'a 404 says so' );
    is( scalar @console, 1, 'and none of them reached the daemon' );

    ( $said, $hash ) = Trog::DelugedRss::add( HTTP::Tiny->new, 'magnet:?xt=urn:btih:bogus&dn=x', $dir );
    is( $said, 'added', 'a magnet link goes as it is' );
    is( $hash, undef,   'with no info-hash when its link has none' );
    is_deeply( $console[-1], [ 'add', 'magnet:?xt=urn:btih:bogus&dn=x' ], 'to deluge-console add' );
    like( ( Trog::DelugedRss::add( HTTP::Tiny->new, 'magnet:?xt=urn:btih:bogus;rm x', $dir ) )[0], qr/\Aa[ ]magnet[ ]link[ ]with/, 'but not one that the console would split' );
};

subtest 'main adds each new item once, remembers it, and asks for the feed conditionally' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $Trog::DelugedRss::STATE = "$dir/state.json";
    my $config = "$dir/rss.json";
    open( my $fh, '>', $config ) or die "Cannot write $config: $!";
    print {$fh} Cpanel::JSON::XS->new->encode( { feeds => [ { url => $FEED_URL, match => '\.iso\.torrent\z' } ] } );
    close $fh or die "Cannot write $config: $!";

    %daemon  = ();
    @asked   = ();
    @console = ();
    %web     = (
        $FEED_URL => { success => 1, status => 200, content => link_feed(qw{a.iso.torrent b.img.torrent c.iso.torrent}), headers => { etag => '"v1"', 'last-modified' => 'Tue, 01 Dec 2026 00:00:00 GMT' } },
        map { ( "https://files.test.test/torrents/$_.iso.torrent" => { success => 1, status => 200, content => "d4:infod4:name1:${_}ee" } ) } qw{a c},
    );

    my ( $out, $err, $rc ) = capture { Trog::DelugedRss::main($config) };
    is( $rc,             0,                                                            'a run that added everything exits 0' ) or diag $err;
    is( $out,            "feed 1: added a.iso.torrent\nfeed 1: added c.iso.torrent\n", 'and logs each torrent that it added, under the name of the feed' );
    is( scalar @console, 2,                                                            'only the matching items reached the daemon' );

    my $state = Cpanel::JSON::XS->new->decode(
        do { local ( @ARGV, $/ ) = $Trog::DelugedRss::STATE; <> }
    );
    is( scalar keys %{ $state->{seen} }, 2, 'the state remembers both' );
    my @hashes = sort( Digest::SHA::sha1_hex('d4:name1:ae'), Digest::SHA::sha1_hex('d4:name1:ce') );
    is_deeply(
        [ sort map { "$_->{feed} $_->{hash}" } values %{ $state->{seen} } ],
        [ map { "feed 1 $_" } @hashes ],
        'each under the name of its feed, with the info-hash by which deluged knows it'
    );
    is_deeply( [ sort keys %{ Trog::DelugedRss::added_by( $state, 'feed 1' ) } ], \@hashes, 'and added_by gives both by their info-hash' );
    is_deeply( Trog::DelugedRss::added_by( $state, 'isos' ),                      {},       'and nothing for another feed' );
    my $raw = do { local ( @ARGV, $/ ) = $Trog::DelugedRss::STATE; <> };
    unlike( $raw, qr/passkey/, 'and holds no URL of a feed' );

    ( $out, $err, $rc ) = capture { Trog::DelugedRss::main($config) };
    is( $rc,             0,   'a second run exits 0' );
    is( $out,            q{}, 'and adds nothing' );
    is( scalar @console, 2,   'and asks the daemon nothing' );
    is_deeply( $asked[-1]{headers}, { 'If-None-Match' => '"v1"', 'If-Modified-Since' => 'Tue, 01 Dec 2026 00:00:00 GMT' }, 'and asks for the feed with its validators' );

    $web{$FEED_URL} = { success => 0, status => 304, reason => 'Not Modified', content => q{} };
    ( $out, $err, $rc ) = capture { Trog::DelugedRss::main($config) };
    is( $rc, 0, 'a 304 is no failure' ) or diag $err;
};

subtest 'a failure is retried, and keeps the feed from being skipped by a 304' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $Trog::DelugedRss::STATE = "$dir/state.json";
    my $config = "$dir/rss.json";
    open( my $fh, '>', $config ) or die "Cannot write $config: $!";
    print {$fh} Cpanel::JSON::XS->new->encode( { feeds => [ { url => $FEED_URL, name => 'isos' } ] } );
    close $fh or die "Cannot write $config: $!";

    %daemon = ( "d4:infod4:name1:aee" => 1 );
    @asked  = ();
    %web    = (
        $FEED_URL                                        => { success => 1, status => 200, content => link_feed(qw{a.iso.torrent b.iso.torrent}), headers => { etag => '"v2"' } },
        'https://files.test.test/torrents/a.iso.torrent' => { success => 1, status => 200, content => 'd4:infod4:name1:aee' },
    );

    my ( $out, $err, $rc ) = capture { Trog::DelugedRss::main($config) };
    is( $rc,  1,                                           'a run with a failure exits 1' );
    is( $out, "isos: deluged has a.iso.torrent already\n", 'a torrent that the daemon has counts as added' );
    my $state = Cpanel::JSON::XS->new->decode(
        do { local ( @ARGV, $/ ) = $Trog::DelugedRss::STATE; <> }
    );
    is_deeply( Trog::DelugedRss::added_by( $state, 'isos' ), {}, 'but not as added by the feed, because somebody else put it in the session' );
    is( $err, "isos: could not add b.iso.torrent: could not download the torrent: 404 Not Found\n", 'and the failure names the item and why, and not the URL' );

    capture { Trog::DelugedRss::main($config) };
    is_deeply( $asked[-2]{headers}, {}, 'the next run fetches the feed whole, so the failed item is tried again' );
    ok( !grep( { $_->{url} =~ m{/a[.]iso} } @asked[ 2 .. $#asked ] ), 'and the item already added is not fetched again' );

    $web{$FEED_URL} = { success => 0, status => 599, reason => 'Internal Exception', content => "Could not connect to 'feeds.test.test:443': Connection refused\n" };
    ( $out, $err, $rc ) = capture { Trog::DelugedRss::main($config) };
    is( $rc,  1,                                                                                                      'a feed that cannot be fetched is a failure' );
    is( $err, "isos: could not fetch the feed: 599 Could not connect to 'feeds.test.test:443': Connection refused\n", 'that says that no answer came back' );
};

subtest 'feeds of the configuration run in order, each under its own name' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $Trog::DelugedRss::STATE = "$dir/state.json";
    my $config = "$dir/rss.json";
    my $other  = 'https://other.test.test/feed';
    open( my $fh, '>', $config ) or die "Cannot write $config: $!";
    print {$fh} Cpanel::JSON::XS->new->encode( { feeds => [ { url => $FEED_URL, name => 'first' }, { url => $other } ] } );
    close $fh or die "Cannot write $config: $!";

    %daemon = ();
    %web    = (
        $FEED_URL => { success => 1, status => 200, content => link_feed() },
        $other    => { success => 1, status => 200, content => '<rss><channel><item><title>m</title><link>magnet:?xt=urn:btih:bogus2</link></item></channel></rss>' },
    );
    my ( $out, $err ) = capture { Trog::DelugedRss::main($config) };
    is( $out, "feed 2: added m\n", 'a feed with no name is named by its place in the list' ) or diag $err;
};

subtest 'a title beyond ASCII is logged and remembered as UTF-8' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    local $Trog::DelugedRss::STATE = "$dir/state.json";
    my $config = "$dir/rss.json";
    open( my $fh, '>', $config ) or die "Cannot write $config: $!";
    print {$fh} Cpanel::JSON::XS->new->encode( { feeds => [ { url => $FEED_URL } ] } );
    close $fh or die "Cannot write $config: $!";

    # Bytes, as HTTP::Tiny gives them: an e with an acute accent in UTF-8, and
    # a right single quote as an entity.
    %daemon = ();
    my $title = "caf\N{LATIN SMALL LETTER E WITH ACUTE}\N{RIGHT SINGLE QUOTATION MARK}s";
    my $cafe  = Encode::encode( 'UTF-8', "caf\N{LATIN SMALL LETTER E WITH ACUTE}" );
    %web = ( $FEED_URL => { success => 1, status => 200, content => "<rss><channel><item><title>$cafe&#8217;s</title><link>magnet:?xt=urn:btih:bogus3</link></item></channel></rss>" } );
    my ( $out, $err, $rc ) = capture { Trog::DelugedRss::main($config) };
    is( $rc,  0,                                                           'it does not die on a wide character' ) or diag $err;
    is( $out, 'feed 1: added ' . Encode::encode( 'UTF-8', $title ) . "\n", 'and logs the title in UTF-8, encoded once' );

    my $state = Cpanel::JSON::XS->new->utf8->decode(
        do { local ( @ARGV, $/ ) = $Trog::DelugedRss::STATE; <> }
    );
    is( ( values %{ $state->{seen} } )[0]{title}, $title, 'and remembers it as the same characters' );
};

done_testing();

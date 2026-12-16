#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-fetchcache.t - the fetch cache: which hosts it answers to,
how long it keeps what, and the certificate it answers with

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use IO::Socket::SSL::Utils();
use List::Util();
use Net::SSLeay();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: the authority is made
# there, and what these assert on should not depend on the machine.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();
use Provisioner::Recipe::fetchcache();

# These patterns quotemeta a literal on purpose: a fixture string this test
# wrote itself, full of dots and slashes that would otherwise need escaping one
# at a time.  The policy is about production code, where a \Q...\E round
# anything but an interpolated value is usually an accident.
## no critic (RegularExpressions::PreventUselessMetacharacterEscapes)

my $DOMAIN = 'fetchcache.test.test';

# The class, held in a variable: named in full, its lowercase last part reads to
# perlcritic as a function.
my $FETCHCACHE = 'Provisioner::Recipe::fetchcache';

sub generated {
    my (%extra) = @_;

    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'fetchcache', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
    );

    my %vars = (
        domain      => $DOMAIN,
        main_ip     => '192.0.2.9',
        install_dir => '/opt/domains',
        script_dir  => '/root/bin',
        %extra,
    );

    my @written = $recipe->generate_files( $dir, %vars );
    return ( File::Slurper::read_text("$dir/fetchcache.nginx.conf"), $recipe, $dir, \@written );
}

# The hosts it answers to, out of its server_name.
sub allowed {
    my ($vhost) = @_;
    my ($names) = $vhost =~ m/^\s+server_name[ ]([^;]+);$/m;
    return [ sort split( q{ }, $names // q{} ) ];
}

# What one of a certificate's extensions says, as openssl prints it.
sub extension {
    my ( $cert, $name ) = @_;
    my ($ext) = grep { $_->{sn} eq $name } @{ IO::Socket::SSL::Utils::CERT_asHash($cert)->{ext} // [] };
    return $ext ? $ext->{data} : 'none';
}

# A regex alternation of host names, as the vhost writes one, back into names.
sub alternatives {
    my ($re) = @_;
    return [ sort map { s/\\//gr } split( /(?<!\\)[|]/, $re // q{} ) ];
}

# What the @follow location of one kind does with the Location of a redirect.
# nginx is not on the machine that runs this, so this runs the set, if and
# return lines of the rendered location, in order, as nginx does, and stops at
# the return or the proxy_pass.  Returns the code of the return, or the URL
# that the proxy_pass fetches.
sub follow {
    my ( $vhost, $asked, $location, $kind ) = @_;
    $kind //= 'default';

    my ($block) = $vhost =~ m/^[ ]{4}location[ ]\@follow_\Q$kind\E[ ]\{\n(.*?)^[ ]{4}\}$/ms;
    die "no \@follow_$kind in the vhost\n" unless defined $block;

    my %var = ( host => $asked, fetchcache_via => $asked, upstream_http_location => $location );
    my @capture;
    my $expand = sub ($str) {
        $str =~ s/\$(\d)/$capture[$1 - 1] \/\/ q{}/ge;
        $str =~ s/\$([[:lower:]_]+)/$var{$1} \/\/ q{}/ge;
        return $str;
    };
    my $value = sub ($str) {
        my ($inner) = $str =~ m/\A"(.*)"\z/;
        return $expand->( $inner // $str );
    };
    my $holds = sub ($cond) {
        if ( my ( $name, $op, $re ) = $cond =~ m/\A\$(\w+)[ ](~\*?)[ ]"(.*)"\z/ ) {
            my $flags = $op eq '~*' ? 'i' : q{};
            my @got   = ( $var{$name} // q{} ) =~ m/(?^$flags:$re)/;
            return 0 unless @got;
            @capture = @{^CAPTURE};
            return 1;
        }
        if ( my ($empty) = $cond =~ m/\A\$(\w+)[ ]=[ ]""\z/ ) { return ( $var{$empty}               // q{} ) eq q{} }
        if ( $cond               =~ m/\A\$\w+\z/ )            { return ( $var{ substr( $cond, 1 ) } // q{} ) ne q{} }
        die "a condition this does not read: $cond\n";
    };

    my $skip = 0;
    foreach my $line ( split /\n/, $block ) {
        $line =~ s/\A\s+//;
        if ( $line eq '}' ) { $skip = 0; next }
        next if $skip;
        if ( my ($cond) = $line =~ m/\Aif[ ]\((.*)\)[ ]\{\z/ ) { $skip = !$holds->($cond); next }
        if ( my ( $name, $val ) = $line =~ m/\Aset[ ]\$(\w+)[ ](.*);\z/ ) { $var{$name} = $value->($val); next }
        if ( my ($code)     = $line =~ m/\Areturn[ ](\d+);\z/ )     { return $code }
        if ( my ($upstream) = $line =~ m/\Aproxy_pass[ ](\S+);\z/ ) { return $value->($upstream) }
    }
    die "the \@follow_$kind location neither returns nor fetches\n";
}

subtest 'the upstreams: every host a recipe downloads from, and whatever an operator adds' => sub {
    my ($defaults) = generated();
    my @declared = Provisioner::Cookbook->fetch_hosts;
    is_deeply( allowed($defaults), \@declared, 'every host any recipe names in fetch_hosts, by default' );

    # The default is on each host rather than on the map, so an operator adding
    # one does not replace the lot -- the ufw rate_limits trap.
    #
    # A .test name for the one added: this was nodejs.org until nvm declared it,
    # and the fixture then appeared twice in the expected list.  The stand-in has
    # to be a host no recipe can ever name.
    my ($added) = generated( upstreams => { 'upstream.test' => 1 } );
    is_deeply( allowed($added), [ sort( @declared, 'upstream.test' ) ], 'naming another adds it to them' );

    my ($removed) = generated( upstreams => { 'github.com' => 0 } );
    is_deeply( allowed($removed), [ grep { $_ ne 'github.com' } @declared ], 'and naming one false takes it away' );

    # On most guests this is the only server on 443, and so the default one for
    # any name at all.
    my ($guard) = $defaults =~ m/^map[ ]\$host[ ]\$fetchcache_allowed[ ]\{\n\s+"~\^\(\?:(\N*?)\)\$"[ ]1;$/m;    ## no critic (RegularExpressions::ProhibitComplexRegexes)
    is_deeply( alternatives($guard), \@declared, 'a request for any other host is told apart' );
    like( $defaults, qr/if[ ]\(\$fetchcache_allowed[ ]=[ ]0\)[ ]\{\n\s+return[ ]421;/, 'and refused' );
};

subtest 'a host only a domain configuration names is one the cache answers for' => sub {

    # The gap this closes: bin/new_config asks each recipe with the domain's
    # configuration, so a guest points its configured upstream at the cache --
    # but the cache built its server_name and its certificate from the class
    # list, which has never seen a repo_url.  The probe then failed and the host
    # quietly went upstream, uncached, with nothing said.
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "_base:\n  _global:\n    distro: ubuntu\n" );
    File::Slurper::Temp::write_text(
        "$dir/recipes.d/elsewhere.test.yaml",
        "elsewhere.test:\n  trogrunner:\n    repo_url: \"https://git.elsewhere.test/o/r.git\"\n"
    );

    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    my ( $vhost, undef, $out ) = generated();

    ok( ( grep { $_ eq 'git.elsewhere.test' } @{ allowed($vhost) } ), 'it is in the server_name' );

    my $leaf = IO::Socket::SSL::Utils::PEM_file2cert("$out/fetchcache.crt");
    like( extension( $leaf, 'subjectAltName' ), qr/DNS:git[.]elsewhere[.]test/, 'and in the certificate it answers with' );
};

subtest 'what the vhost will not accept' => sub {

    # They are written into it as a regex, and into a certificate.
    like( exception { generated( upstreams => { 'evil.test/x|.*' => 1 } ) }, qr/plain[ ]host[ ]names/, 'a host that is not a plain DNS name' );

    my %none = map { $_ => 0 } @{ allowed( ( generated() )[0] ) };
    like( exception { generated( upstreams => \%none ) }, qr/no[ ]upstreams[ ]turned[ ]on/, 'no hosts at all, which would fetch nothing' );
};

subtest 'each kind of URL gets its own freshness, and its own redirect handling' => sub {
    my ($vhost) = generated( fresh_apt_index => '3m', fresh_index => '5m', fresh_immutable => '30d', fresh_default => '2h' );

    foreach my $class ( [ aptindex => '3m' ], [ index => '5m' ], [ immutable => '30d' ], [ default => '2h' ] ) {
        my ( $name, $fresh ) = @$class;

        # The location for the kind, then its @follow, each keeping only a 200
        # for as long as that kind is fresh.
        like(
            $vhost,
            qr{location[ ]=[ ]/\.fetchcache/$name[ ]\{\n\s+internal;\n\s+proxy_cache_valid[ ]200[ ]\Q$fresh\E;\n(?:\s+proxy_cache_use_stale[ ]off;\n)?\s+error_page[ ]301[ ]302[ ]303[ ]307[ ]308[ ]=[ ]\@follow_$name;\n\s+proxy_pass[ ]https://\$host\$request_uri;},    ## no critic (RegularExpressions::ProhibitComplexRegexes)
            "$name: fresh for $fresh, fetched as the guest asked for it, redirects followed"
        );
        like( $vhost, qr/location[ ]\@follow_$name[ ]\{.*?proxy_cache_valid[ ]200[ ]\Q$fresh\E;.*?proxy_pass[ ]\$fetchcache_location;/, "$name: and a followed redirect is kept as long" );                                                                                ## no critic (RegularExpressions::ProhibitComplexRegexes)
    }

    # nginx takes the first regex in a map that matches.
    my ($map) = $vhost =~ m/^map[ ]"\$host\$request_uri"[ ]\$fetchcache_class[ ]\{\n(.*?)^\}/m;                                                                                                                                                                            ## no critic (RegularExpressions::ProhibitComplexRegexes)
    my @order = ( $map // q{} ) =~ m/^\s+"~[^\n]*"[ ](\w+);$/mg;
    is_deeply( \@order, [qw{pass aptindex index immutable}], 'what is never kept first, then the most specific first' );

    # An apt index is the one kind that must not be served stale: InRelease
    # names the hashes of the Packages beside it, and half of that pair from a
    # different moment stops apt outright rather than being an old download.
    # Nothing else wants this -- the cache exists to serve stale.
    foreach my $name (qw{aptindex index immutable default}) {
        my ($block) = $vhost =~ m/location[ ]=[ ]\/\.fetchcache\/$name[ ]\{(.*?)\n[ ][ ][ ][ ]\}/;    ## no critic (RegularExpressions::ProhibitComplexRegexes)
        my $off = index( $block // q{}, 'proxy_cache_use_stale off;' ) >= 0 ? 1 : 0;
        is( $off, ( $name eq 'aptindex' ? 1 : 0 ), "$name: stale is " . ( $name eq 'aptindex' ? 'refused' : 'allowed' ) );
    }
    like( $vhost,      qr/^\s+proxy_cache_use_stale[ ]error[ ]timeout/m, 'and the server still serves stale for everything else' );
    like( $map // q{}, qr/^\s+default[ ]default;$/m,                     'and anything else is the default kind' );

    like( $vhost, qr{location[ ]/[ ]\{.*?rewrite[ ]\^[ ]/\.fetchcache/\$fetchcache_class[ ]last;}, 'every request goes out through the location for its kind' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)
};

subtest 'what is never kept goes upstream as it came' => sub {
    my ($vhost) = generated();

    like( $vhost, qr{if[ ]\(\$request_method[ ]!~[ ]"\^\(\?:GET\|HEAD\)\$"\)[ ]\{\n\s+rewrite[ ]\^[ ]/\.fetchcache/pass[ ]last;}, 'nothing but GET and HEAD is kept' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)

    my ($pass) = $vhost =~ m{(location[ ]=[ ]/\.fetchcache/pass[ ]\{.*?\n[ ][ ][ ][ ]\})};
    ok( defined $pass, 'and what is not has a location of its own' ) or return;

    like( $pass, qr/^\s+internal;$/m,                         'one nobody can ask for by name' );
    like( $pass, qr/^\s+proxy_cache[ ]off;$/m,                'where nothing is kept' );
    like( $pass, qr/^\s+proxy_set_header[ ]Host[ ]\$host;$/m, 'which goes to the host it was for' );
    unlike( $pass, qr/proxy_set_header[ ](?:Authorization|Cookie)/, 'with whatever credentials it came with' );
    like( $pass, qr/^\s+proxy_intercept_errors[ ]off;$/m,  'and hands back its redirects rather than following them' );
    like( $pass, qr/^\s+proxy_request_buffering[ ]off;$/m, 'streaming what it is sent, a git push included' );
};

subtest 'a followed redirect is kept under the URL the guest asked for, and goes nowhere else' => sub {
    my ($vhost) = generated();

    like( $vhost, qr/^\s+proxy_cache_key[ ]\$host\$request_uri;$/m, 'the key is the host and the request, which no rewrite or internal redirect changes' );
    like( $vhost, qr/^\s+recursive_error_pages[ ]on;$/m,            'a second hop is followed too' );

};

subtest 'a redirect is followed wherever upstream sends it, except into the installation' => sub {
    my $dir = tempdir( CLEANUP => 1 );
    mkdir "$dir/recipes.d";
    File::Slurper::Temp::write_text( "$dir/recipes.yaml", "_base:\n  _global:\n    distro: ubuntu\n" );
    File::Slurper::Temp::write_text(
        "$dir/recipes.d/ours.test.yaml",
        "ours.test:\n  trogrunner:\n    repo_url: \"https://git.ours.test/o/r.git\"\n"
    );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    my ($vhost) = generated();

    my @cases = (

        # Measured: archive.mariadb.org sends every download to a mirror of its
        # own, which no recipe named, and the cache answered 502.
        [ 'https://mirror.elsewhere.test/m/Release' => 'https://mirror.elsewhere.test/m/Release', 'to a host that no recipe names' ],
        [ 'https://mirror.elsewhere.test:443/m'     => 'https://mirror.elsewhere.test:443/m',     'on the port of https, said out loud' ],
        [ 'https://mirror.elsewhere.test?x=1'       => 'https://mirror.elsewhere.test?x=1',       'with a query and no path' ],
        [ 'https://notours.test/m'                  => 'https://notours.test/m',                  'under a name that only ends like a domain of the installation' ],
        [ 'https://git.ours.test/o/r.git'           => 'https://git.ours.test/o/r.git',           'in the installation, where that name is an upstream' ],

        # Measured: cpan.metacpan.org/src/5.0/, which perlbrew lists what perls
        # there are from, redirects to www.cpan.org, which adds the slash back
        # with an http:// Location.  Refusing that was a guest with no perl.
        [ 'http://mirror.elsewhere.test/m' => 'https://mirror.elsewhere.test/m', 'over https when it says http' ],
        [ '//mirror.elsewhere.test/m'      => 'https://mirror.elsewhere.test/m', 'over https when it names no scheme' ],
        [ '/m/Release'                     => 'https://asked.test/m/Release',    'on the host asked for when it names no host' ],

        [ 'https://192.0.2.1/m'                  => 502, 'not to an address' ],
        [ 'https://[::1]/m'                      => 502, 'nor an IPv6 one' ],
        [ 'https://mirror.elsewhere.test:8443/m' => 502, 'nor to another port' ],
        [ 'https://u@mirror.elsewhere.test/m'    => 502, 'nor with a userinfo, which hides the host' ],
        [ 'https://ours.test/m'                  => 502, 'nor to a domain of the installation' ],
        [ 'https://internal.ours.test/m'         => 502, 'nor to a name under one' ],
        [ 'https://Internal.OURS.test./m'        => 502, 'in any case, and with the root dot' ],
    );
    foreach my $case (@cases) {
        my ( $location, $want, $name ) = @$case;
        is( follow( $vhost, 'asked.test', $location ), $want, "$name: $location" );
    }

    # A hop on: a relative redirect is on the host that the last hop went to.
    my $via = $vhost =~ m/^\s+set[ ]\$fetchcache_via[ ]\$fetchcache_next;$/m;
    ok( $via, 'and after a hop, a relative one is on the host that the hop went to' );

    my ($empty) = do {
        local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
        generated();
    };
    is( follow( $empty, 'asked.test', 'https://mirror.elsewhere.test/m' ), 'https://mirror.elsewhere.test/m', 'with no domain configured, any host' );
    is( follow( $empty, 'asked.test', 'https://192.0.2.1/m' ),             502,                               'but still no address' );

    foreach my $kind ( map { $_->{name} } $FETCHCACHE->classes() ) {
        is( follow( $vhost, 'asked.test', 'https://internal.ours.test/m', $kind ), 502, "the $kind kind refuses the installation too" );
    }
};

subtest 'upstream is trusted as little as possible' => sub {
    my ($vhost) = generated();

    like( $vhost, qr/^\s+proxy_ssl_verify[ ]on;$/m,                                 'its certificate is verified' );
    like( $vhost, qr/^\s+proxy_ssl_server_name[ ]on;$/m,                            'for the name that was asked for' );
    like( $vhost, qr/^\s+proxy_set_header[ ]Authorization[ ]"";$/m,                 'no credentials go to it for anything kept' );
    like( $vhost, qr/^\s+proxy_set_header[ ]Cookie[ ]"";$/m,                        'nor cookies' );
    like( $vhost, qr/^\s+proxy_ignore_headers[ ][^;]*\bCache-Control\b/m,           'and its caching headers do not decide what is kept' );
    like( $vhost, qr/^\s+proxy_cache_use_stale[ ][^;]*\berror\b[^;]*\bhttp_503\b/m, 'what it had is served when upstream fails' );
    like( $vhost, qr/^\s+resolver[ ]127\.0\.0\.2[ ]ipv6=off;$/m,                    'looked up through unbound on the guest, and nothing else' );

    # The fleet's list of resolvers, which nginx would rotate through, so that a
    # lookup that fails there gives a 502 although the cache has a copy.
    my ($fleet) = generated( resolvers => [qw{192.0.2.254 8.8.8.8}] );
    unlike( $fleet, qr/192\.0\.2\.254/, 'whatever resolvers the installation has' );

    my ($beside_pdns) = generated( modules => [qw{fetchcache pdns}] );
    like( $beside_pdns, qr/^\s+resolver[ ]127\.0\.0\.1[ ]ipv6=off;$/m, 'or through the recursor of pdns, where the guest runs it' );

    # github.com sends five kilobytes of headers, which the default buffer turned
    # into a 502 before the redirect in them was read.
    like( $vhost, qr/^\s+proxy_buffer_size[ ]16k;$/m, 'with room for GitHub headers' );
};

subtest 'a copy is removed for want of room, never for its age' => sub {
    my ($vhost) = generated();
    my ($path)  = $vhost =~ m/^(proxy_cache_path[ ][^;]*);$/m;
    ok( defined $path, 'there is a store' ) or return;

    # The copy nobody has asked for in a year is the pinned version upstream may
    # no longer have, so age alone must not take it.
    like( $path, qr/[ ]inactive=100y\b/, 'kept however long since anybody asked for it' );
    like( $path, qr/[ ]max_size=20g\b/,  'until the store is full' );
    like( $path, qr/[ ]min_free=5g\b/,   'or the disk under it nearly is' );

    my ($off) = generated( min_free_gb => 0 );
    unlike( $off, qr/min_free=/, 'and min_free can be turned off' );
};

subtest 'on 443 and 80 under the names of the hosts, so it shares a guest with a package mirror' => sub {
    my ( $vhost, undef, undef, $written ) = generated();

    like( $vhost, qr/^\s+listen[ ]443[ ]ssl;$/m,        'it listens on 443, with TLS' );
    like( $vhost, qr/^\s+listen[ ]\[::\]:443[ ]ssl;$/m, 'on IPv6 too' );

    # Measured on a guest: cpanm fetches CPAN over plain http, and pointed here
    # by name it reached another server on 80 and unpacked a 404.
    like( $vhost, qr/^\s+listen[ ]80;$/m,        'and on 80, for what asks over plain http' );
    like( $vhost, qr/^\s+listen[ ]\[::\]:80;$/m, 'on IPv6 too' );
    is( scalar( () = $vhost =~ m/^server[ ]\{$/mg ), 1, 'with the same locations for both, being one server' );

    like( $vhost, qr{^\s+location[ ]=[ ]/fetchcache-status[ ]\{$}m, 'saying it is there, to whatever asks by one of those names' );
    is_deeply( [ sort @$written ], [qw{fetchcache.crt fetchcache.key fetchcache.nginx.conf}], 'the vhost, a certificate, and its key' );

    my ($v4) = generated( ipv6 => 0 );
    unlike( $v4, qr/listen[ ]\[::\]/, 'and IPv4 alone when told to' );

    # An aptmirror answers on 80 to the guest name and its address.  nginx
    # routes a port between servers by name, and ignores a second server for a
    # name the first already has -- so what lets the two share a guest is that
    # they share no name, and that only one of them sets the backlog.
    my $mirror = tempdir( CLEANUP => 1 );
    Provisioner::Cookbook->load( 'aptmirror', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $mirror,
        distro        => 'ubuntu',
    )->generate_files( $mirror, domain => $DOMAIN, main_ip => '192.0.2.9', install_dir => '/opt/domains', script_dir => '/root/bin', releases => ['noble'] );
    my $theirs = File::Slurper::read_text("$mirror/aptmirror.nginx.conf");

    my ($their_names) = $theirs =~ m/^\s+server_name[ ]([^;]+);$/m;
    my %ours = map { $_ => 1 } @{ allowed($vhost) };
    is_deeply( [ grep { $ours{$_} } split( q{ }, $their_names // q{} ) ], [], 'it and the mirror answer to no name in common' );
    like( $theirs, qr/listen[ ]80[ ]backlog=/, 'and the backlog on 80 is the mirror\'s alone' );
};

subtest 'the certificate names every host it answers to, and the authority signed it' => sub {
    my ( $vhost, undef, $dir ) = generated( upstreams => { 'upstream.test' => 1 } );
    my $authority = $FETCHCACHE->authority();

    my @chain = File::Slurper::read_text("$dir/fetchcache.crt") =~ m/(-----BEGIN[ ]CERTIFICATE-----\n.*?-----END[ ]CERTIFICATE-----\n)/g;    ## no critic (RegularExpressions::ProhibitComplexRegexes)
    is( scalar @chain, 2,                                              'a certificate with one more after it, as nginx wants a chain' );
    is( $chain[1],     File::Slurper::read_text( $authority->{cert} ), 'which is the authority' );

    my $leaf   = IO::Socket::SSL::Utils::PEM_string2cert( $chain[0] );
    my $issuer = IO::Socket::SSL::Utils::PEM_file2cert( $authority->{cert} );
    my $info   = IO::Socket::SSL::Utils::CERT_asHash($leaf);

    is_deeply( [ sort map { $_->[1] } grep { $_->[0] eq 'DNS' } @{ $info->{subjectAltNames} } ], allowed($vhost), 'naming every host it answers to, the one an operator added included' );
    is( Net::SSLeay::X509_verify( $leaf, Net::SSLeay::X509_get_pubkey($issuer) ), 1, 'signed by the authority' );
    is( extension( $leaf, 'basicConstraints' ), 'CA:FALSE',                      'and able to sign nothing itself' );
    is( extension( $leaf, 'extendedKeyUsage' ), 'TLS Web Server Authentication', 'being for a server alone' );

    ## no critic (ProhibitLeadingZeros) -- a file mode
    is( ( stat("$dir/fetchcache.key") )[2] & 0777, 0600, 'its key readable by nobody else' );
    ## use critic

    for my $item ( $leaf, $issuer ) { IO::Socket::SSL::Utils::CERT_free($item); }
};

subtest 'the authority is made once, kept in the configuration directory, and its key kept close' => sub {
    my $first = $FETCHCACHE->authority();
    my $cert  = File::Slurper::read_text( $first->{cert} );

    like( $first->{cert}, qr{\A\Q$ENV{TROG_PROVISIONER_CONFIG}\E/fetchcache-ca\.crt\z}, 'beside the rest of the configuration' );
    is( File::Slurper::read_text( $FETCHCACHE->authority()->{cert} ), $cert, 'asked again, it is the same authority' );

    my $ca = IO::Socket::SSL::Utils::PEM_file2cert( $first->{cert} );
    is( extension( $ca, 'basicConstraints' ), 'CA:TRUE', 'and one that can sign' );
    IO::Socket::SSL::Utils::CERT_free($ca);

    ## no critic (ProhibitLeadingZeros) -- a file mode
    is( ( stat( $first->{key} ) )[2] & 0777, 0600, 'with a key readable by nobody else' );
    ## use critic
};

# Another installation whose guests use the cache, such as a runner, holds the
# certificate and not the key.  authority() there makes a new pair over the
# certificate, which did not sign the certificate of the cache.
subtest 'trusted_authority reads the certificate alone, and makes nothing' => sub {
    my $paths = $FETCHCACHE->authority();
    my %held  = map { $_ => File::Slurper::read_text( $paths->{$_} ) } qw{cert key};

    unlink $paths->{key} or die "unlink: $!";
    is( $FETCHCACHE->trusted_authority(),           $paths->{cert}, 'with only the certificate there, it is the certificate' );
    is( File::Slurper::read_text( $paths->{cert} ), $held{cert},    'the one that signed the cache, not a new one' );

    unlink $paths->{cert} or die "unlink: $!";
    my $error = exception { $FETCHCACHE->trusted_authority() };
    like( $error, qr/There[ ]is[ ]no[ ]\S+fetchcache-ca\.crt/, 'with none, it dies' );
    like( $error, qr/Only[ ]the[ ]certificate/,                'and says to copy the certificate only' );

    for my $item (qw{cert key}) { File::Slurper::Temp::write_text( $paths->{$item}, $held{$item} ); }
    chmod oct('0600'), $paths->{key} or die "chmod: $!";
};

# An installation that holds the certificate alone trusts the authority of
# another, and a new pair there would not be the one that signed the cache.
subtest 'authority refuses to replace a certificate that has no key beside it' => sub {
    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
    my $config = $ENV{TROG_PROVISIONER_CONFIG};
    File::Slurper::Temp::write_text( "$config/fetchcache-ca.crt", "the authority of the fleet\n" );

    my $error = exception { $FETCHCACHE->authority() };
    like( $error, qr/\S+fetchcache-ca\.key/, 'it dies, and names the key that is missing' );
    is( File::Slurper::read_text("$config/fetchcache-ca.crt"), "the authority of the fleet\n", 'and leaves the certificate as it was' );
    is_deeply( [ map { s{\A.*/}{}r } glob("$config/*") ], ['fetchcache-ca.crt'], 'and writes no key' );
};

# The key is written first, so a run that stopped between the two files leaves
# a key alone.  That is half a pair that nothing trusts yet.
subtest 'authority makes a new pair over a key that has no certificate' => sub {
    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
    my $config = $ENV{TROG_PROVISIONER_CONFIG};
    File::Slurper::Temp::write_text( "$config/fetchcache-ca.key", "half a pair\n" );

    my $paths = $FETCHCACHE->authority();
    isnt( File::Slurper::read_text( $paths->{key} ), "half a pair\n", 'the key is a new one' );
    like( File::Slurper::read_text( $paths->{cert} ), qr/BEGIN[ ]CERTIFICATE/, 'and its certificate is beside it' );
};

# The patterns are PCRE nginx evaluates; these ones read the same in perl, so what
# each URL is taken for can be asked here rather than on a guest.
subtest 'which kind each URL recipes fetch is taken for' => sub {
    my @CLASSES = $FETCHCACHE->classes();

    my $sha = '2082d13bb195f3203d41a308b89417426a7deca1';
    foreach my $case (
        [ 'www.cpan.org/modules/02packages.details.txt.gz'                           => 'index' ],
        [ 'fastapi.metacpan.org/v1/download_url/Sys::Virt'                           => 'index' ],
        [ 'api.github.com/repos/deuxfleurs-org/garage/tags'                          => 'index' ],
        [ 'github.com/o/r/releases/latest/download/x.tgz'                            => 'index' ],
        [ 'www.cpan.org/authors/id/D/DA/DANBERR/Sys-Virt-v10.0.0.tar.gz'             => 'immutable' ],
        [ 'github.com/o/r/releases/download/v1.0/x.tgz'                              => 'immutable' ],
        [ "github.com/o/r/archive/$sha.tar.gz"                                       => 'immutable' ],
        [ 'github.com/o/r/archive/refs/tags/v1.0.tar.gz'                             => 'immutable' ],
        [ "codeload.github.com/prabirshrestha/async.vim/tar.gz/$sha"                 => 'immutable' ],
        [ 'garagehq.deuxfleurs.fr/_releases/v1.0.1/x86_64-unknown-linux-musl/garage' => 'immutable' ],
        [ 'download.imagemagick.org/archive/releases/ImageMagick-7.1.1-47.tar.xz'    => 'immutable' ],

        # These move, and a year of the first copy would be a year of the wrong
        # file.
        [ 'www.cpan.org/authors/id/D/DA/DANBERR/CHECKSUMS'         => 'default' ],
        [ 'github.com/o/r/archive/refs/heads/master.tar.gz'        => 'default' ],
        [ 'codeload.github.com/o/r/tar.gz/refs/heads/master'       => 'default' ],
        [ 'raw.githubusercontent.com/nvm-sh/nvm/master/install.sh' => 'default' ],

        # And this says where each branch is now, so is never kept at all.
        [ 'github.com/Troglodyne-Internet-Widgets/tCMS.git/info/refs?service=git-upload-pack' => 'pass' ],
        [ 'github.com/o/r/info/refs?service=git-receive-pack'                                 => 'pass' ],
    ) {
        my ( $url, $want ) = @$case;

        # The passthrough, else the first class that takes it, as nginx does.
        my $class = List::Util::first { !defined $_->{pattern} || $url =~ m{^(?:$_->{pattern})} } @CLASSES;
        my $kind  = $url =~ m{^(?:$Provisioner::Recipe::fetchcache::PASSTHROUGH)} ? 'pass' : $class ? $class->{name} : 'none';
        is( $kind, $want, "$url is $want" );
    }
};

subtest 'the classes are the union of what the recipes declare' => sub {

    # Most specific first, and index before immutable: nginx takes the first
    # map entry that matches, so a release tarball under a releases/latest URL
    # has to meet the index pattern before the immutable one sees it.
    is_deeply(
        [ map { $_->{name} } @Provisioner::Recipe::fetchcache::CLASS_ORDER ],
        [qw{aptindex index immutable}],
        'the classes are tried most specific first'
    );

    # The patterns used to live here, which meant a recipe gaining an upstream
    # was a reason to edit the cache.  They belong to the recipes now, so what
    # has to be asserted is that they still reach the vhost: a recipe declaring
    # one that never arrives would silently get the default freshness.
    my %pattern = map { $_->{name} => $_->{pattern} // q{} } $FETCHCACHE->classes();

    foreach my $name ( Provisioner::Cookbook->names ) {
        foreach my $declared ( Provisioner::Cookbook->load($name)->cache_classes ) {
            ok(
                index( $pattern{ $declared->{class} } // q{}, $declared->{pattern} ) >= 0,
                "$name's $declared->{class} pattern reaches the cache"
            );
        }
    }

    my ($vhost) = generated();
    like( $vhost, qr{\Qauthors/id/\E}, 'and the union is what the vhost is written from' );

    # default is the cache's own, and takes whatever the others did not.
    is( $pattern{default}, q{}, 'default matches on nothing, being the fallback' );
};

subtest 'nothing depends on it, and it salvages nothing' => sub {
    my ( undef, $recipe ) = generated();

    is_deeply( [ sort keys %{ { $recipe->required_recipes() } } ],                                                      [qw{nginx unbound}], 'it needs nginx, and unbound to look its upstreams up with' );
    is_deeply( [ sort keys %{ { $recipe->required_recipes( domain => $DOMAIN, modules => [qw{fetchcache pdns}] ) } } ], ['nginx'],           'and not unbound where pdns answers' );

    is_deeply( [ $recipe->remote_files( '/opt/domains', $DOMAIN ) ], [], 'what it keeps is not salvaged off the guest, being re-fetchable' );
    is_deeply( [ $recipe->restores() ],                              [], 'nor put back onto a rebuilt one' );
    is_deeply( [ $recipe->datadirs() ],                              [], 'and it owns nothing under install_dir' );

    foreach my $name ( Provisioner::Cookbook->names() ) {
        my %theirs = eval { Provisioner::Cookbook->load($name)->required_recipes() };
        ok( !exists $theirs{fetchcache}, "$name does not drag a cache host into its dependency graph" );
    }
};

Test::NoWarnings::had_no_warnings();

done_testing;

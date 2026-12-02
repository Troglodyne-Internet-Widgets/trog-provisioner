#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-deluged.t - where deluged saves, what it owns, what the
vhost serves, and which feeds it reads

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use Cpanel::JSON::XS();

use FindBin::libs;

use Provisioner::Cookbook();

my %G = (
    domain      => 'seed.test.test',
    install_dir => '/opt/domains',
    script_dir  => '/root/bin',
    admin_user  => 'someadmin',
);

# A fresh object for each configuration, because validate is memoized on it.
sub recipe {
    my ($dir) = @_;
    return Provisioner::Cookbook->load( 'deluged', distro => 'ubuntu' )->new(
        template_dirs   => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir      => $dir // tempdir( CLEANUP => 1 ),
        distro          => 'ubuntu',
        target_packager => 'deb',
    );
}

# Each file that the recipe generates, by name.
sub generated {
    my (%opts) = @_;
    my $dir    = tempdir( CLEANUP => 1 );
    my $r      = recipe($dir);
    $r->generate_files( $dir, %G, %opts );
    my %files = reverse $r->template_files();
    return {
        map {
            $_ => do { local ( @ARGV, $/ ) = "$dir/$_"; <> }
        } keys %files
    };
}

# The commands of the fragment, one to a line.
sub fragment {
    my (%opts) = @_;
    return [ split m/\n/, recipe()->render( %G, %opts ) ];
}

subtest 'download_location says where deluged saves, and where it waits for a mount' => sub {
    my $default = generated();
    ok( index( $default->{'deluged_core.conf'}, '"download_location": "/opt/domains/seed.test.test/torrents"' ) >= 0, 'the torrents of the domain by default' );
    like( $default->{'deluged_mounts.conf'}, qr{^RequiresMountsFor=/opt/domains/seed[.]test[.]test/torrents$}m, 'and deluged waits for the mounts of that path' );

    my $moved = generated( download_location => '/srv/bogus/torrents' );
    like( $moved->{'deluged_core.conf'},   qr{"download_location":[ ]"/srv/bogus/torrents"}, 'the path that the operator sets, as the old machine had it' );
    like( $moved->{'deluged_mounts.conf'}, qr{^RequiresMountsFor=/srv/bogus/torrents$}m,     'and the mount that deluged waits for' );
    ok( Cpanel::JSON::XS->new->decode( ( split m/\n/, $moved->{'deluged_core.conf'} )[-1] ), 'core.conf is still JSON' );

    my $fragment = join( "\n", @{ fragment() } );
    ok( index( $fragment, 'systemctl daemon-reload' ) < index( $fragment, 'queue_postrun_task systemctl start deluged' ), 'systemd reads the drop-in before deluged starts' );

    foreach my $bad ( 'srv/relative', '/srv/with space', '/srv/q"uote', '/srv/a&b', '/srv/semi;colon' ) {
        like( exception { recipe()->validate( %G, download_location => $bad ) }, qr/download_location/, "'$bad' is refused, because it cannot go unquoted into the files that name it" );
    }
};

subtest 'own_download_location decides whether the download location is given to deluged' => sub {
    my $queue = '/root/bin/queue_postrun_task';
    my @owned = grep { m{/opt/domains/seed[.]test[.]test/torrents\z} } @{ fragment() };
    is_deeply(
        \@owned,
        [ "$queue mkdir -p /opt/domains/seed.test.test/torrents", "$queue chown debian-deluged:www-data /opt/domains/seed.test.test/torrents", "$queue chmod 0750 /opt/domains/seed.test.test/torrents" ],
        'by default it is made and given to debian-deluged, readable by nginx, after every target, so after a mount'
    );

    my @share = grep { m{/srv/bogus/torrents} } @{ fragment( download_location => '/srv/bogus/torrents', own_download_location => 0 ) };
    is_deeply( \@share, ["$queue mkdir -p /srv/bogus/torrents"], 'on a share that ignores ownership, it is only made, and never given a chown or a chmod' );

    my $fragment = join( "\n", @{ fragment() } );
    ok( index( $fragment, "$queue mkdir -p" ) < index( $fragment, "$queue systemctl start deluged" ), 'and before deluged starts' );
};

subtest 'web_proxy and web_interface keep the web UI off the public vhost' => sub {
    my %default = recipe()->required_recipes();
    my %vhosts  = $default{nginxproxy}->();
    is_deeply(
        $vhosts{vhosts}{443},
        { ssl => 1, ipv6 => 1, proxy_uri => 'http://127.0.0.1:8112', public_dir => 'torrents' },
        'by default, the vhost proxies to the web UI and serves torrents, as before'
    );
    is_deeply( [ recipe()->listens() ], [ 8112, '127.0.0.1:58846' ], 'and deluge-web is claimed on every address' );
    ok( !grep( { m/deluge-web[.]service[.]d/ } @{ fragment() } ), 'and keeps the unit of its package' );

    my %private = recipe()->required_recipes( web_proxy => 0 );
    %vhosts = $private{nginxproxy}->();
    is_deeply( $vhosts{vhosts}{443}, { ssl => 1, ipv6 => 1, public_dir => 'torrents' }, 'with web_proxy false, the vhost serves torrents and proxies nothing' );

    my $dir   = tempdir( CLEANUP => 1 );
    my $proxy = Provisioner::Cookbook->load( 'nginxproxy', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
    );
    $proxy->generate_files( $dir, %G, %vhosts );
    my $vhost = do { local ( @ARGV, $/ ) = "$dir/nginx.domain.conf"; <> };
    unlike( $vhost, qr/proxy_pass/, 'nginxproxy renders it with no proxy' );
    like( $vhost, qr{location[ ]/[ ]\{\s*return[ ]404;}, 'and answers 404 at /' );

    is_deeply( [ recipe()->listens( web_interface => '127.0.0.1', web_port => 8200 ) ], [ '127.0.0.1:8200', '127.0.0.1:58846' ], 'web_interface claims deluge-web on that address' );
    is_deeply( [ recipe()->listens( web_interface => '::1' ) ],                         [ '[::1]:8112',     '127.0.0.1:58846' ], 'in brackets for IPv6' );

    my $files = generated( web_interface => '127.0.0.1', web_port => 8200 );
    like( $files->{'deluged_web.conf'}, qr/^ExecStart=$/m, 'the drop-in of deluge-web clears the command of the package' );
    my ($command) = grep { m/\AExecStart=\S/ } split m/\n/, $files->{'deluged_web.conf'};
    ok( ( $command // q{} ) =~ m/[ ]--interface[ ]127[.]0[.]0[.]1[ ]--port[ ]8200\z/,           'and listens on that address, on web_port' );
    ok( grep( { m{deluge-web[.]service[.]d/} } @{ fragment( web_interface => '127.0.0.1' ) } ), 'which the fragment installs' );

    like( exception { recipe()->validate( %G, web_interface => 'localhost' ) }, qr/web_interface/, 'a web_interface that is not an address is refused' );
};

subtest 'the feeds' => sub {
    my $none = generated();
    is_deeply( Cpanel::JSON::XS->new->decode( $none->{'deluged_rss.json'} ), { feeds => [] }, 'no feed by default' );
    ok( !grep( { m/deluged-rss[.]timer/ } @{ fragment() } ),                                                                          'and no timer' );
    ok( grep( { $_ eq 'install -o root -g root -m 0755 /root/bin/deluged_console /usr/local/bin/deluged-console' } @{ fragment() } ), 'but deluged-console is installed for anything that talks to the daemon' );

    my @feeds = ( { url => 'https://feeds.test.test/rss?passkey=bogus&x=1', match => '\.iso\.torrent\z', name => 'isos' }, { url => 'https://other.test.test/atom' } );
    my $files = generated( rss => { feeds => \@feeds, interval => 30 } );
    is_deeply( Cpanel::JSON::XS->new->decode( $files->{'deluged_rss.json'} ), { feeds => \@feeds }, 'each feed reaches deluged-rss, with a URL that holds an & and a regex intact' );
    like( $files->{'deluged_rss.timer'},                                   qr/^OnUnitActiveSec=30min$/m, 'the timer runs every interval' );
    like( $files->{'deluged_rss.service'},                                 qr/^User=debian-deluged$/m,   'as debian-deluged' );
    like( generated( rss => { feeds => \@feeds } )->{'deluged_rss.timer'}, qr/^OnUnitActiveSec=60min$/m, 'hourly by default, because a feed is a short window that moves' );

    my @commands = @{ fragment( rss => { feeds => \@feeds } ) };
    ok( grep( { $_ eq 'install -o root -g debian-deluged -m 0640 deluged_rss.json /etc/deluged-rss.json' } @commands ), 'only debian-deluged reads the list, because a URL can hold a passkey' );
    ok( grep( { m/queue_postrun_task[ ]systemctl[ ]start[ ]deluged-rss[.]timer/ } @commands ),                          'and the timer starts after the build' );

    like( exception { recipe()->validate( %G, rss => { feeds => [ { url   => 'https://feeds.test.test/rss', match => 'a(' } ] } ) }, qr/match/, 'a match that is not a regex is refused' );
    like( exception { recipe()->validate( %G, rss => { feeds => [ { match => 'x' } ] } ) },                                          qr/url/,   'and a feed without a URL' );
    like( exception { recipe()->validate( %G, rss => { interval => 1, feeds => [] } ) }, qr/interval/, 'and an interval that would hammer the feed' );
};

subtest 'feeds from another recipe and from the operator are both read' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    my $load     = $cookbook->original('load');
    $cookbook->redefine( load => sub { my ( $class, $name, @rest ) = @_; return $name eq 't_feeder' ? 'Provisioner::Recipe::t_feeder' : $load->( $class, $name, @rest ) } );

    my %domain_conf = (
        t_feeder => {},
        deluged  => { rss => { interval => 120, feeds => [ { url => 'https://mine.test.test/rss', name => 'mine' }, { url => 'https://feeder.test.test/rss' } ] } },
    );
    Provisioner::Cookbook->resolve_dependencies(
        modules       => [qw{t_feeder deluged}],
        domain_conf   => \%domain_conf,
        global_config => {%G},
        distro        => 'ubuntu',
        provisioner   => { template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => tempdir( CLEANUP => 1 ), distro => 'ubuntu' },
        domain        => $G{domain},
    );

    my $files = generated( %{ $domain_conf{deluged} } );
    my @urls  = sort map { $_->{url} } @{ Cpanel::JSON::XS->new->decode( $files->{'deluged_rss.json'} )->{feeds} };
    is_deeply( \@urls, [ 'https://feeder.test.test/rss', 'https://mine.test.test/rss' ], 'the feed of the recipe joins those of the operator, and one that both give runs once' );
    like( $files->{'deluged_rss.timer'}, qr/^OnUnitActiveSec=30min$/m, 'and the shorter interval of the two applies' );
};

subtest 'resolve_conflict settles the interval and nothing else' => sub {
    is( recipe()->resolve_conflict( [qw{rss interval}], 60, 30 ), 30, 'the shorter interval' );
    is( recipe()->resolve_conflict( [qw{rss interval}], 15, 30 ), 15, 'whichever side has it' );
    like( exception { recipe()->resolve_conflict( ['web_port'], 8112, 8200 ) }, qr/web_port/, 'and any other conflict dies, naming the field' );
};

subtest 'a rebuild keeps what the feeds added' => sub {
    my %remote = recipe()->remote_files( @G{qw{install_dir domain}} );
    is( $remote{'/var/lib/deluged/rss/'}, 'deluged/rss/', 'the seen-list is salvaged' );
    my %restores = recipe()->restores(%G);
    is( $restores{'/var/lib/deluged/rss'}{from}, '/opt/domains/seed.test.test/deluged/rss', 'and put back before the daemon starts' );
};

subtest 'the fragment configures deluged only after it stops the start at boot' => sub {
    my %restores = recipe()->restores(%G);
    ok( !exists $restores{'/var/lib/deluged/config/state'}, 'the data target leaves the torrent state alone, because deluged has written to it by then' );

    my @lines = @{ fragment( rss => { feeds => [ { url => 'https://feed.test.test/rss' } ] } ) };
    my %want  = (
        stop    => 'systemctl stop deluge-web deluged; /bin/true',
        core    => 'mv deluged_core.conf /var/lib/deluged/config/core.conf',
        restore => "$G{script_dir}/restore_state '$G{install_dir}/$G{domain}/deluged/state' /var/lib/deluged/config/state",
        start   => "$G{script_dir}/queue_postrun_task systemctl start deluged",
        feeds   => "$G{script_dir}/queue_postrun_task systemctl start --no-block deluged-rss.service",
    );
    my %at;
    foreach my $step ( keys %want ) {
        ( $at{$step} ) = grep { $lines[$_] eq $want{$step} } 0 .. $#lines;
    }
    is( scalar( grep { defined } values %at ), 5, 'the fragment stops, configures, restores and starts' ) or diag explain \%at;
    ok( $at{stop} < $at{core},     'deluged stops before core.conf is installed, so it starts with that one' );
    ok( $at{stop} < $at{restore},  'and before the state is restored' );
    ok( $at{restore} < $at{start}, 'which happens before deluged starts again' );
    ok( $at{start} < $at{feeds},   'and the feeds first run once deluged is up, not five minutes after boot' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

# A recipe that hands deluged a feed, as distrowatch will.
package Provisioner::Recipe::t_feeder;

use parent -norequire, qw{Provisioner::Recipe};

sub recipe_name { return 't_feeder' }

sub required_recipes {
    return ( deluged => sub { return ( rss => { interval => 30, feeds => [ { url => 'https://feeder.test.test/rss' } ] } ) } );
}

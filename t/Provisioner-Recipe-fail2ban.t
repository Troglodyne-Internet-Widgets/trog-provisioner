#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-fail2ban.t - the jails that recipes declare, and the one
file that fail2ban makes of them

=cut

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Test::More;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};

use FindBin::libs;

use Provisioner::Cookbook();
use Provisioner::Recipe();

my %PROV = (
    template_dirs   => Provisioner::Cookbook->template_dirs('ubuntu'),
    output_dir      => tempdir( CLEANUP => 1 ),
    distro          => 'ubuntu',
    target_packager => 'deb',
);
my %G = (
    domain      => 'jail.test.test',
    install_dir => '/opt/domains',
    script_dir  => '/root/bin',
    admin_user  => 'admin',
);

sub recipe {
    my ($name) = @_;
    return Provisioner::Cookbook->load( $name, distro => 'ubuntu' )->new(%PROV);
}

subtest 'a recipe that declares jails depends on fail2ban for them' => sub {
    my %req = Provisioner::Recipe::required_recipes( recipe('nginx'), %G );
    ok( $req{fail2ban}, 'nginx requires fail2ban' ) or return;
    is_deeply(
        { $req{fail2ban}->() },
        { jails => { 'nginx-http-auth' => { backend => 'auto' }, 'nginx-botsearch' => { backend => 'auto' }, 'nginx-secret-probe' => { recipe('nginx')->jails(%G) }->{'nginx-secret-probe'} } },
        'and hands it the jails that fail2ban ships for nginx, reading its log file, and the jail for probes of secrets'
    );

    my %mail = Provisioner::Recipe::required_recipes( recipe('mail'), %G );
    is_deeply( [ sort keys %{ { $mail{fail2ban}->() }->{jails} } ], [qw{dovecot postfix}], 'mail hands it postfix and dovecot' );

    my %ntp = Provisioner::Recipe::required_recipes( recipe('ntp'), %G );
    ok( !$ntp{fail2ban}, 'and a recipe with no jails does not require it' );
};

subtest 'the jail of tpsgi is its own, and named for the domain' => sub {
    my %jails = recipe('tpsgi')->jails(%G);
    my $jail  = $jails{'tpsgi-jail.test.test'};
    ok( $jail, 'named for the domain, so that two domains on one guest do not collide' ) or return;
    is( $jail->{filter},  '',                                          'with no filter file to look for' );
    is( $jail->{logpath}, '/opt/domains/jail.test.test/log/tpsgi.log', 'reading the log of the domain' );
    is( $jail->{backend}, 'auto',                                      'as a file, not the journal' );
    like( $jail->{failregex},   qr/<HOST>/,               'with a failregex that names the host' );
    like( $jail->{failregex},   qr/Failed[ ]login/,       'of a failed login' );
    like( $jail->{failregex},   qr/TOTP[ ]auth[ ]failed/, 'and of a failed TOTP code' );
    like( $jail->{datepattern}, qr/\A%%Y/,                'and a datepattern with its percent signs doubled for fail2ban' );
};

subtest 'each recipe that takes a login from the public declares a jail for it' => sub {
    my %want = (
        roundcube => { 'roundcube-auth' => 'systemd[journalflags=1]' },
        gogs      => { 'gogs-login'     => 'auto' },
        grafana   => { 'grafana-login'  => 'auto' },
        matrix    => { 'matrix-login'   => 'auto' },
        garage    => { 'garage-auth'    => 'systemd' },
        openvpn   => { 'openvpn-tls'    => 'systemd' },
        deluged   => {},
    );
    for my $name ( sort keys %want ) {
        my %jails = recipe($name)->jails(%G);
        is_deeply( { map { $_ => $jails{$_}{backend} } keys %jails }, $want{$name}, "$name: its jails, and the backend each reads" );
    }

    my %garage = recipe('garage')->jails( %G, api_port => 4900 );
    is( $garage{'garage-auth'}{port}, '4900,3903', 'garage bans on the ports it is configured with' );
    my %vpn = recipe('openvpn')->jails( %G, port => 11194, proto => 'tcp' );
    is_deeply( [ @{ $vpn{'openvpn-tls'} }{qw{port protocol}} ], [ 11194, 'tcp' ], 'and openvpn on its port and protocol' );
    is( $vpn{'openvpn-tls'}{journalmatch}, '_SYSTEMD_UNIT=openvpn-server@server.service', 'from the journal of the unit that openvpn.tt enables' );
};

# Lines that each service wrote on a guest, as fail2ban hands them to a
# failregex: with the timestamp that the datepattern found cut out of a file.
# A journal entry keeps its text whole.
my @LINES = (
    [ tpsgi => 'tpsgi-jail.test.test', 1, '192.0.2.104',    q{ [INFO]: RequestId INIT From ::ffff:192.0.2.104 |nobody| Failed login for user someadmin} ],
    [ tpsgi => 'tpsgi-jail.test.test', 0, undef,            q{[Worker 1957831] {Request 3c8d2e5b-83ed-48e9-a3e9-539fd77d9294} [someadmin]  : 0.0.0.0 Opening Log /home/someadmin/Code/tPSGI/log/tpsgi.log at debug level} ],
    [ gogs  => 'gogs-login',           1, '192.168.122.57', q{192.168.122.57 - - [] "POST /user/login HTTP/1.1" 200 7562 "-" "curl/8.5.0"} ],
    [ gogs  => 'gogs-login',           0, undef,            q{192.168.122.57 - - [] "GET /user/login HTTP/1.1" 200 7451 "-" "curl/8.5.0"} ],
    [
        grafana => 'grafana-login', 1, '192.168.122.57',
        q{logger=context userId=0 orgId=0 uname= t= level=info msg="Request Completed" method=POST path=/login status=401 remote_addr=192.168.122.57 time_ms=25 duration=25.531434ms size=94 referer= handler=/login status_source=server errorReason=Unauthorized errorMessageID=password-auth.failed error="failed to authenticate identity: [password-auth.invalid] invalid password"}
    ],
    [ matrix  => 'matrix-login', 1, '192.168.122.50',  q{ - synapse.access.http.8008 - 643 - INFO - POST-3 - 192.168.122.50 - 8008 - {None} Processed request: 0.003sec/0.001sec ru=(0.001sec, 0.000sec) db=(0.000sec/0.000sec/1) 64B 403 "POST /_matrix/client/v3/login HTTP/1.1" "curl/8.5.0" [0 dbevts]} ],
    [ matrix  => 'matrix-login', 1, '192.168.122.50',  q{ - synapse.access.http.8008 - 643 - INFO - POST-6 - 192.168.122.50 - 8008 - {None} Processed request: 0.501sec/0.001sec ru=(0.000sec, 0.000sec) db=(0.000sec/0.000sec/0) 80B 429 "POST /_matrix/client/v3/login HTTP/1.1" "curl/8.5.0" [0 dbevts]} ],
    [ matrix  => 'matrix-login', 0, undef,             q{ - synapse.access.http.8008 - 643 - INFO - GET-0 - 127.0.0.1 - 8008 - {None} Processed request: 0.002sec/0.000sec ru=(0.001sec, 0.000sec) db=(0.000sec/0.000sec/0) 1482B 200 "GET /_matrix/client/versions HTTP/1.1" "curl/8.5.0" [0 dbevts]} ],
    [ garage  => 'garage-auth',  1, '192.168.122.57',  q{2026-09-19T16:19:53.523536Z  INFO garage_api_common::generic_server: error 403 Forbidden, Forbidden: No such key: GKbogus0000000000000000000 in response to 192.168.122.57:53962 (key GKbogus0000000000000000000) GET /} ],
    [ garage  => 'garage-auth',  1, '192.168.122.57',  q{2026-09-19T16:19:53.546327Z  INFO garage_api_common::generic_server: error 403 Forbidden, Forbidden: Invalid bearer token in response to 192.168.122.57:58782 GET /v2/GetClusterStatus} ],
    [ openvpn => 'openvpn-tls',  1, '192.168.122.186', q{TLS Error: cannot locate HMAC in incoming packet from [AF_INET]192.168.122.186:51342} ],
    [ openvpn => 'openvpn-tls',  1, '192.168.122.50',  q{TLS Error: incoming packet authentication failed from [AF_INET]192.168.122.50:36431} ],
    [ openvpn => 'openvpn-tls',  0, undef,             q{Authenticate/Decrypt packet error: packet HMAC authentication failed} ],

    # The access log of nginx, from the probes that scanners sent the fleet.
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /.env HTTP/1.1" 404 162 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /api/.env.production HTTP/1.1" 404 162 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /.git/config HTTP/1.1" 403 162 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /torrents/some%20dir/.aws/credentials HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /phpinfo.php HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /_profiler/phpinfo HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /wp-config.php.bak HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /config.json HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /firebase-config.json HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /google-service-account.json HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /logs/error.log HTTP/1.1" 429 178 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET /@fs/etc/passwd?raw HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 1, '192.0.2.9', q{192.0.2.9 - - [] "GET http://web.test.test/.env HTTP/1.1" 400 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /robots.txt HTTP/1.1" 404 162 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /favicon.ico HTTP/1.1" 404 162 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /llms.txt HTTP/1.1" 404 162 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /no/such/page.html HTTP/1.1" 404 162 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /.well-known/acme-challenge/abc HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /config.json HTTP/1.1" 200 1024 "-" "Mozilla/5.0"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /torrents/a.b.torrent HTTP/1.1" 404 162 "-" "-"} ],
    [ nginx => 'nginx-secret-probe', 0, undef,       q{192.0.2.9 - - [] "GET /.env HTTP/1.1" 301 162 "-" "-"} ],
);

subtest 'each failregex matches the line its service writes for a failed login, and no other' => sub {
    for my $case (@LINES) {
        my ( $name, $jail, $fails, $host, $line ) = @$case;
        my %jails = recipe($name)->jails(%G);
        my $re    = $jails{$jail}{failregex} =~ s/<HOST>/(?:::ffff:)?(?<host>[0-9a-f.:]+)/r;
        my $got   = $line                    =~ qr/(?^:$re)/;
        my $seen  = $+{host};
        if ($fails) {
            ok( $got, "$jail: matches $line" ) or next;
            is( $seen, $host, "$jail: and bans $host" );
        }
        else {
            ok( !$got, "$jail: passes over $line" );
        }
    }
};

subtest 'the jails of every recipe on the guest reach fail2ban' => sub {
    my %domain_conf = ( nginx => {}, tpsgi => { routers => ['app.psgi'] } );
    Provisioner::Cookbook->resolve_dependencies(
        modules       => [qw{nginx tpsgi}],
        domain_conf   => \%domain_conf,
        global_config => {%G},
        distro        => 'ubuntu',
        provisioner   => \%PROV,
        domain        => $G{domain},
    );
    is_deeply( [ sort keys %{ $domain_conf{fail2ban}{jails} // {} } ], [qw{nginx-botsearch nginx-http-auth nginx-secret-probe tpsgi-jail.test.test}], 'merged into one set' );
};

subtest 'one file, with a section for each jail' => sub {
    my %jails = ( recipe('tpsgi')->jails(%G), postfix => {} );
    my $file  = recipe('fail2ban')->render_file( 'files/fail2ban.jail.tt', %G, jails => \%jails );

    like( $file, qr/^\[postfix\]\nenabled[ ]=[ ]true\n\n/m,                'a shipped jail is only its name, enabled' );
    like( $file, qr/^\[tpsgi-jail[.]test[.]test\]\nenabled[ ]=[ ]true\n/m, 'a jail of our own is enabled too' );
    like( $file, qr/^filter[ ]=[ ]$/m,                                     'with an empty filter' );
    like( $file, qr/^failregex[ ]=[ ].*From[ ]<HOST>[ ]/m,                 'and its failregex as written, not HTML-escaped' );
    unlike( $file, qr/&lt;/, 'nothing in it is escaped' );
};

subtest 'a jail that is not a section of an INI file is refused' => sub {
    like( exception { recipe('fail2ban')->render_file( 'files/fail2ban.jail.tt', %G, jails => { 'no]good' => {} } ) },               qr{/jails:[ ]Properties[ ]not[ ]allowed}, 'a bracket in the name' );
    like( exception { recipe('fail2ban')->render_file( 'files/fail2ban.jail.tt', %G, jails => { ok        => { nested => {} } } ) }, qr{/jails/ok/nested:},                    'or an option that is not a string' );
};

subtest 'a domain with a limit of requests gets a jail for it, read from the zone of the domain alone' => sub {
    my %none = recipe('nginx')->jails(%G);
    ok( !exists $none{'nginx-limit-req-jail.test.test'}, 'none without a limit of requests' );

    my %jails = recipe('nginx')->jails( %G, limits => { requests => 10 }, modules => [qw{tcms nginxproxy nginx}] );
    my $jail  = $jails{'nginx-limit-req-jail.test.test'};
    ok( $jail, 'named for the domain' ) or return;
    is( $jail->{filter},   'nginx-limit-req[ngx_limit_req_zones="req_jail\\.test\\.test"]', 'with the filter that fail2ban ships, for the zone of the domain, its dots escaped' );
    is( $jail->{logpath},  '/var/log/nginx/error.log',                                      'reading the error log' );
    is( $jail->{maxretry}, 10,                                                              'banning a client of an application after 10 refusals' );
    is( $jail->{findtime}, 600,                                                             'within 10 minutes' );
    ok( !exists $jail->{bantime}, 'for the bantime that every jail has' );

    %jails = recipe('nginx')->jails( %G, limits => { requests => 10 }, modules => [qw{nginxdirindex nginx}] );
    is( $jails{'nginx-limit-req-jail.test.test'}{maxretry}, 200, 'and a client of files to download after 200' );

    %jails = recipe('nginx')->jails( %G, limits => { requests => 10, ban => { maxretry => 50, findtime => 60 } }, modules => [qw{nginxdirindex nginx}] );
    is_deeply( [ @{ $jails{'nginx-limit-req-jail.test.test'} }{qw{maxretry findtime}} ], [ 50, 60 ], 'or after what limits.ban says' );

    %jails = recipe('nginx')->jails( %G, limits => { requests => 10, ban => { enabled => 0 } } );
    ok( !$jails{'nginx-limit-req-jail.test.test'}, 'and none when limits.ban turns it off' );

    my $schema = { recipe('nginx')->args }->{properties}{limits}{properties}{ban}{properties};
    is_deeply( [ map { $schema->{$_}{default} } qw{enabled findtime} ], [ 1, 600 ], 'the schema says the defaults that the jail uses' );
};

subtest 'the probe of a secret bans for a day, after 3 within 10 minutes' => sub {
    my $jail = { recipe('nginx')->jails(%G) }->{'nginx-secret-probe'};
    is_deeply( [ @$jail{qw{logpath maxretry findtime bantime filter}} ], [ '/var/log/nginx/access.log', 3, 600, 86_400, q{} ], 'reading the access log, with a filter of its own' );
    unlike( $jail->{failregex}, qr/\[:[[:lower:]]+:\]/, 'and no POSIX class, which the re of python does not know' );
};

my sub fail2ban_vars (%opts) {
    my %vars = recipe('fail2ban')->validated( %G, %opts );
    return \%vars;
}

subtest 'no jail bans an address of ours' => sub {
    open( my $fh, '>', "$ENV{TROG_PROVISIONER_CONFIG}/recipes.yaml" ) or die "Cannot write recipes.yaml: $!\n";
    print {$fh} "vpn.test.test:\n    openvpn:\n        subnet: 10.9.0.0\n        netmask: 255.255.255.0\n";
    close($fh) or die "Cannot close recipes.yaml: $!\n";
    Provisioner::Cookbook->forget;

    my $vars = fail2ban_vars(
        transfer_ips => [ '192.0.2.1', '198.51.100.1' ],
        transfer_ip  => '192.0.2.1',
        tld_ip       => '192.168.122.1',
        ip_pool      => { cidr => '192.0.2.64/27', bins => { vpnclients => { cidr => '10.9.0.128/25', via => 'vpn.test.test' }, lab => { addresses => '203.0.113.7' } } },
        ignoreip     => ['198.51.100.0/24'],
    );

    # A bag: fail2ban reads ignoreip in any order.
    is_deeply(
        [ sort @{ $vars->{ignore_networks} } ],
        [ sort qw{127.0.0.1/8 ::1 192.0.2.1 198.51.100.1 192.168.122.1 192.0.2.64/27 203.0.113.7/32 10.9.0.128/25 10.9.0.0/24 198.51.100.0/24} ],
        'loopback, each address we reach the guest from, the bridge of the hypervisor, every network of the pool, the VPN subnet behind a bin, and what the operator adds'
    );

    is_deeply( [ sort @{ fail2ban_vars( transfer_ip => '192.0.2.1' )->{ignore_networks} } ], [ sort qw{127.0.0.1/8 ::1 192.0.2.1} ], 'the transfer address when there is no list of them' );

    my $file = recipe('fail2ban')->render_file( 'files/fail2ban.defaults.tt', %G, transfer_ip => '192.0.2.1' );
    like( $file, qr/^\[DEFAULT\]\nbanaction[ ]=[ ]ufw\n/m,                         'every jail bans through ufw' );
    like( $file, qr/^ignoreip[ ]=[ ]127[.]0[.]0[.]1\/8[ ]::1[ ]192[.]0[.]2[.]1$/m, 'and ignores our addresses' );
    like( $file, qr/^bantime[.]increment[ ]=[ ]true$/m,                            'bans a repeat offender for longer' );
    like( $file, qr/^bantime[.]factor[ ]=[ ]1$/m,                                  'doubling each time' );
    like( $file, qr/^bantime[.]maxtime[ ]=[ ]604800$/m,                            'up to a week' );
    unlike( $file, qr/^(?:bantime|maxretry|findtime)[ ]/m, 'and leaves the bantime and maxretry of each jail alone' );
    like( $file, qr/^\[sshd\]\nmode[ ]=[ ]aggressive$/m, 'the sshd jail counts the probes that end before a login' );

    my $server = recipe('fail2ban')->render_file( 'files/fail2ban.server.tt', %G, escalation => { forget_after => 5_184_000 } );
    like( $server, qr/^\[Definition\]\ndbpurgeage[ ]=[ ]5184000$/m, 'fail2ban remembers a ban as long as escalation says' );

    is_deeply(
        { recipe('fail2ban')->machine_wide( ignoreip => [qw{b a}] ) },
        { ignoreip => 'a,b', escalation => 'factor=1,forget_after=2592000,maxtime=604800' },
        'and a tenant must leave those as its host has them'
    );
};

done_testing();

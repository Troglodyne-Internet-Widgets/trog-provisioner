#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-pdns.t - the zone this recipe builds: which names in it are
absolute, and which are deliberately not

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal();
use Test::MockModule();
use IPC::Run3();
use File::Temp qw{tempdir};

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();
use Trog::Secrets();

use Crypt::PK::RSA();
use Net::DNS::ZoneFile();
use Provisioner::Recipe::pdns();

# These patterns quotemeta a literal on purpose: a fixture domain full of dots
# that would otherwise need escaping one at a time.
## no critic (RegularExpressions::PreventUselessMetacharacterEscapes)

my $DOMAIN = 'zone.test';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

# What bin/new_config hands the zone template.  Aliases arrive fully qualified:
# new_config appends www and mail to the domain itself, and whatever a domain
# names in its _global is spelled out in full as well.
my %VARS = (
    domain      => $DOMAIN,
    admin_email => 'someadmin@zone.test',
    ipmap       => { $DOMAIN => '192.0.2.50' },
    aliases     => { $DOMAIN => [ "www.$DOMAIN", "mail.$DOMAIN" ] },
    modules     => [],
    install_dir => '/opt/domains',
    admin_user  => 'someadmin',
);

sub zone {
    my (%over) = @_;

    my $recipe = Provisioner::Cookbook->load( 'pdns', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );

    return $recipe->render_file( 'files/pdns.zone.tt', %VARS, %over, api_key => 'a-key' );
}

subtest 'a name given in full is emitted absolute' => sub {
    my $zone = zone();

    # The zonefile opens with $ORIGIN <domain>., so a name without a trailing
    # dot has the origin put on it again.  An alias is already the whole name,
    # so relative made www.zone.test answer as www.zone.test.zone.test -- and
    # nothing resolved www.zone.test at all.  Measured on a guest.
    like( $zone, qr/^\Qwww.$DOMAIN\E\.\s+IN\s+CNAME\s+\@/m,  'an alias CNAME ends in a dot' );
    like( $zone, qr/^\Qmail.$DOMAIN\E\.\s+IN\s+CNAME\s+\@/m, 'each of them' );

    # The MX target had the same fault, while every SRV target beside it was
    # already absolute.  Asked of a zone that serves mail, which is the only
    # kind that has an MX to get wrong.
    my $mail = zone( modules => ['mail'] );
    like( $mail, qr/IN\s+MX\s+10\s+\Qmail.$DOMAIN\E\./, 'the MX target ends in a dot' );

    # One assertion for the whole class, so a third instance is caught without
    # anybody having to think of it: nothing in either zone carries the origin
    # twice.
    unlike( $zone, qr/\Q$DOMAIN.$DOMAIN\E/, 'and no name in the zone has the origin on it twice' )
      or diag $zone;
    unlike( $mail, qr/\Q$DOMAIN.$DOMAIN\E/, 'nor in the mail records beside them' )
      or diag $mail;
};

subtest 'a label that belongs to the zone stays relative' => sub {
    my $zone = zone();

    # The opposite mistake.  These are labels rather than names, so a trailing
    # dot would make each of them a name at the root instead.
    like( $zone, qr/^ns1\s+IN\s+A\s/m, 'ns1 is a label' );

    # A record of a recipe is written with its whole name, and its target is
    # absolute.  Asked of a zone that serves mail: the SRVs are written only
    # where something answers on the name they point at.
    my $imaps = qr/^\Q_imaps._tcp.$DOMAIN\E\.\s+IN\s+SRV/m;
    like( zone( modules => ['mail'] ), qr/$imaps\s+0\s+0\s+993\s+\Qmail.$DOMAIN\E\./m, 'an SRV name and its target are absolute' );
};

subtest 'a record points only at a name the guest actually has' => sub {

    # The MX, the five SRVs and the autoconfig TXT all name a host the mail
    # recipe declares, so on a domain running no mail they would point at a name
    # with no record at all.
    my $without = zone();

    unlike( $without, qr/IN\s+MX\s/,  'no MX where nothing serves mail' ) or diag $without;
    unlike( $without, qr/IN\s+SRV\s/, 'nor the mail SRVs' )               or diag $without;
    unlike( $without, qr/mailconf=/,  'nor an autoconfig URL for a name nothing answers on' );
    unlike( $without, qr/_domainkey/, 'nor DKIM placeholders' );

    my $with = zone( modules => ['mail'] );

    like( $with, qr/IN\s+MX\s+10\s+\Qmail.$DOMAIN\E\./,      'and the MX is there where mail is served' );
    like( $with, qr/^\Q_imaps._tcp.$DOMAIN\E\.\s+IN\s+SRV/m, 'with the SRVs beside it' );
    like( $with, qr/mailconf=/,                              'and the autoconfig record' );
};

subtest 'a TXT record longer than one string is split, and reads back whole' => sub {
    my $made = Crypt::PK::RSA->new;
    $made->generate_key( 256, 65537 );
    local %Trog::Secrets::HELD = ( Provisioner::Cookbook->load('mail')->dkim_key_ref($DOMAIN) => $made->export_key_pem('private') );

    my $text   = zone( modules => ['mail'] );
    my @rr     = Net::DNS::ZoneFile->parse( \$text );
    my ($dkim) = grep { local ($_) = $_; $_->type eq 'TXT' && lc( $_->owner ) eq "default._domainkey.$DOMAIN" } @rr;
    ok( $dkim, 'a DNS parser finds the DKIM record in the zone' ) or diag $text;

    my @strings = $dkim ? $dkim->txtdata : ();
    cmp_ok( scalar @strings, '>', 1, 'in more than one string' );
    is( scalar( grep { length > 255 } @strings ), 0, 'none of them over 255 characters' );
    my ($wanted) = map { $_->{content} } grep { $_->{name} eq "default._domainkey.$DOMAIN" } Provisioner::Cookbook->load('mail')->dkim_records($DOMAIN);
    is( join( q{}, @strings ), $wanted, 'and together they are the record of mail' );
};

subtest 'the apex is the origin, not a name of its own' => sub {
    my $zone = zone();

    like( $zone, qr/^\$ORIGIN\s+\Q$DOMAIN\E\./m,               'the zone declares its origin' );
    like( $zone, qr/^\@\s+IN\s+A\s+192\.0\.2\.50/m,            'and the address is on the apex' );
    like( $zone, qr/^\@\s+300\s+IN\s+NS\s+\Qns1.$DOMAIN\E\./m, 'with an absolute nameserver' );
};

subtest 'a domain with no address gets no A record with no address in it' => sub {

    # pdns loads such a zone and then cannot answer for any name in it.
    my $with = zone( modules => ['mail'] );
    like( $with, qr/^\Qmail.$DOMAIN\E\.\s+IN\s+A\s+192\.0\.2\.50$/m, 'with an address, mail.DOMAIN is an A record at it' );

    my $without = zone( modules => ['mail'], ipmap => {} );
    unlike( $without, qr/\bIN\s+A[ \t]*$/m, 'without one, no A record is written empty' ) or diag $without;
    is( scalar( grep { local ($_) = $_; $_->type eq 'A' } Net::DNS::ZoneFile->parse( \$without ) ), 0, 'and a DNS parser finds no A record at all' );
};

subtest 'the submission SRV records name the ports postfix listens on' => sub {

    # Asked of a zone that serves mail, since the mail records are written only
    # where something answers on the name they point at.
    my $zone = zone( modules => ['mail'] );

    # RFC 6186 spells it _submission._tcp, and RFC 8314 _submissions._tcp for
    # submission over TLS.  mail.postfix.master.tt runs them on 587 and 465.
    my ($record) = $zone =~ m/^(\Q_submission._tcp.$DOMAIN\E[.]\s\N*)$/m;
    ok( defined $record, 'on _submission._tcp' ) or diag $zone;
    like( $record // q{}, qr/SRV\s+0\s+0\s+587\s+\Qmail.$DOMAIN\E\./, 'at port 587 on the mail host' );

    my ($tls) = $zone =~ m/^(\Q_submissions._tcp.$DOMAIN\E[.]\s\N*)$/m;
    ok( defined $tls, 'and on _submissions._tcp' ) or diag $zone;
    like( $tls // q{}, qr/SRV\s+0\s+0\s+465\s+\Qmail.$DOMAIN\E\./, 'at port 465 on the mail host' );
};

subtest 'the API config names the socket the recipe binds' => sub {
    local $Provisioner::Recipe::pdns::API_SOCKET = '/bogus/api.sock';
    my $recipe = Provisioner::Cookbook->load( 'pdns', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );

    like( $recipe->render_file( 'files/pdns.api.tt', %VARS, api_key => 'a-key' ), qr{/bogus/api[.]sock}, 'from $API_SOCKET' );
};

# The proxy through which the guests that name this one reach it.
subtest 'the API proxy' => sub {
    my $recipe = Provisioner::Cookbook->load( 'pdns', distro => 'ubuntu' );
    my $fresh  = sub { return $recipe->new( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => tempdir( CLEANUP => 1 ), distro => 'ubuntu' ) };
    my %held   = ( %VARS, api_key => 'the-server-key', script_dir => '/bogus/bin', main_ip => '192.0.2.50' );

    is_deeply( [ $fresh->()->served_names(%held) ], ["dnsapi.$DOMAIN"], 'it serves dnsapi' );

    my %required = ( Provisioner::Recipe::required_recipes( $fresh->(), %held ), $fresh->()->required_recipes(%held) );
    is_deeply( { $required{nginx}->() },       { sites     => ["dnsapi.$DOMAIN"] },                                              'nginx gives it the name dnsapi' );
    is_deeply( { $required{letsencrypt}->() }, { hostnames => ["dnsapi.$DOMAIN"] },                                              'which gets a certificate' );
    is_deeply( { $required{registrar}->() },   { hostnames => ["dnsapi.$DOMAIN"] },                                              'and a record, which the registrar publishes into the zone that this recipe holds' );
    is_deeply( { $required{perl}->() },        { cpan_deps => [ { install => [ 'Starman', 'PowerDNS::API::ACL~>= 0.002' ] } ] }, 'and perl installs the proxy and the server that runs it' );

    my %opts = $fresh->()->validate( %held, transfer_ips => [qw{192.0.2.1 192.0.2.2}], ipmap => { $DOMAIN => '192.0.2.10', 'web.test.test' => '192.0.2.11', 'also.test.test' => '192.0.2.10' }, api_allow => ['198.51.100.0/24'] );
    is_deeply( $opts{api_allowed}, [qw{127.0.0.1 ::1 192.0.2.1 192.0.2.2 192.0.2.10 192.0.2.11 198.51.100.0/24}], 'the guest, this machine, every guest of the installation once, and what api_allow names' );

    my %pooled = $fresh->()->validate( %held, ip_pool => { cidr => '192.0.2.64/26', addresses => '192.0.2.200 192.0.2.10' }, ipmap => { $DOMAIN => '192.0.2.10' } );
    is_deeply( $pooled{api_allowed}, [qw{127.0.0.1 ::1 192.0.2.64/26 192.0.2.200 192.0.2.10}], 'and the whole pool, so that a guest built after this one gets in' );

    my %binned = $fresh->()->validate( %held, ip_pool => { cidr => '192.0.2.64/26', bins => { vpnclients => { cidr => '10.8.0.128/25' } } }, ipmap => { $DOMAIN => '192.0.2.10' } );
    is_deeply( $binned{api_allowed}, [qw{127.0.0.1 ::1 192.0.2.64/26 192.0.2.10}], 'but only the bin of the guests, because a VPN client publishes no records' );

    my $vhost = $fresh->()->render_file( 'files/pdns.acl.nginx.tt', %held, ipmap => { $DOMAIN => '192.0.2.10' } );
    my @rules = $vhost =~ m/^\s*((?:allow|deny)\s+\S+);$/mg;
    is_deeply( \@rules, [ 'allow 127.0.0.1', 'allow ::1', 'allow 192.0.2.10', 'deny all' ], 'the vhost allows those and denies the rest' );
    like( $vhost, qr{^\s*server_name[ ]dnsapi[.]\Q$DOMAIN\E;$}m, 'at the name dnsapi' );
    unlike( $vhost, qr{location[ ]/acme/}, 'and passes no ACME to a guest that runs no CA' );

    my $with_ca  = $fresh->()->render_file( 'files/pdns.acl.nginx.tt', %held, modules => [qw{pdns acmeca}] );
    my $location = qr!location[ ]/acme/[ ][{]!;
    my $upstream = qr!proxy_pass[ ]https://127[.]0[.]0[.]1:9000;!;
    like( $with_ca, qr/$location\s*$upstream/, 'while it passes /acme/ to the CA of a guest that runs one, for the guests under this one' );

    like( $fresh->()->render_file( 'files/pdns.acl.psgi.tt',   %held ), qr{open\([ ]my[ ]\$fh,[ ]'<',[ ]'\Q$Provisioner::Recipe::pdns::API_KEY_FILE\E'[ ]\)}, 'the proxy reads the key of the server from its file' );
    like( $fresh->()->render_file( 'files/pdns.acl.dropin.tt', %held ), qr{^UMask=0002$}m,                                                                    'and pdns makes its socket writable by its group, where the proxy runs' );

    like( $fresh->()->render_file( 'files/pdns.global.tt', %held ), qr/^local-address=127[.]0[.]0[.]1,[ ]192[.]0[.]2[.]50:53$/m, 'the server answers on the address of the guest, which the zone above names' );
    like( $fresh->()->render_file( 'files/pdns.global.tt', %held, main_ip => undef ), qr/^local-address=127[.]0[.]0[.]1$/m, 'and on loopback alone where the hypervisor gives the address later' );

    # Once for the guest, so that a domain layered onto it does not replace the
    # proxy of the guest.  The global targets run before those of the domains,
    # whose fragment restarts pdns.
    my $global = $fresh->()->render_file( 'ubuntu/pdns.global.tt', %held );
    like( $global,                                            qr{^install[ ].*pdns-acl[.]dropin[.]conf[ ]}m, 'the global fragment installs the drop-in' );
    like( $global,                                            qr{^install[ ].*pdns-acl[.]psgi[ ]}m,          'and the proxy' );
    like( $fresh->()->render_file( 'ubuntu/pdns.tt', %held ), qr{^systemctl[ ]restart[ ]pdns$}m,             'which the fragment of the domain restarts pdns after' );
};

# A relay gives a name that nobody registered there no TLS handshake, so the
# guests that name this one as their authority reach dnsapi only when it is a
# public name.
subtest 'behind a relay, dnsapi is a public name, also when the relay is the guest itself' => sub {
    my $recipe = Provisioner::Cookbook->load( 'pdns', distro => 'ubuntu' );
    my %config;
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration => sub { return { $DOMAIN => {%config} } } );
    my $asked = sub {
        my %required = $recipe->new( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => tempdir( CLEANUP => 1 ), distro => 'ubuntu' )->required_recipes(%VARS);
        return { $required{nginx}->() };
    };
    my $public = { sites => ["dnsapi.$DOMAIN"], public_names => { "dnsapi.$DOMAIN" => { vhost => "dnsapi.$DOMAIN" } } };

    %config = ( nginx => { relay => 'relay.test.test' }, pdns => {} );
    is_deeply( $asked->(), $public, 'a relay on another guest passes dnsapi through' );
    %config = ( nginxrelay => undef, pdns => {} );
    is_deeply( $asked->(), $public, 'and so does the relay on this guest' );
    %config = ( nginx => {}, pdns => {} );
    is_deeply( $asked->(), { sites => ["dnsapi.$DOMAIN"] }, 'and without a relay, dnsapi is only a vhost' );
};

# One server for the guest, and one key, which stays with pdns and the proxy.
# lexicon on the guest presents a token for the zone of its domain, so a domain
# layered onto a guest cannot write the zone of the guest.
subtest 'each domain on the guest writes its zone with a token of its own' => sub {
    my $recipe = Provisioner::Cookbook->load( 'pdns', distro => 'ubuntu' );
    my $fresh  = sub { return $recipe->new( template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => tempdir( CLEANUP => 1 ), distro => 'ubuntu' ) };
    my $proxy  = $Provisioner::Recipe::pdns::PROXY_SOCKET;

    my %host   = $fresh->()->socket_credentials( domain => 'host.test.test' );
    my %tenant = $fresh->()->socket_credentials( domain => 'tenant.test.test' );
    is( $host{key_file},   $recipe->token_path('host.test.test'),   'lexicon reads the token of the domain' );
    is( $tenant{key_file}, $recipe->token_path('tenant.test.test'), 'and a domain layered onto the guest reads its own' );
    is( $host{key},        q{},                                     'and the payload holds no key' );
    my ($server) = grep { $_->{key} eq 'PDNS_SERVER' } @{ $tenant{extra} };
    is( $server->{value}, $proxy, 'which it presents to the proxy, on its socket' );

    my $task     = qq{"umask 077 && mkdir -p \$\$(dirname /etc/lexicon/tenant.test.test.token) && /bogus/bin/pdns_client own tenant.test.test > /etc/lexicon/tenant.test.test.token.new && mv /etc/lexicon/tenant.test.test.token.new /etc/lexicon/tenant.test.test.token"};
    my $fragment = $fresh->()->render_file( 'ubuntu/pdns.tt', %VARS, domain => 'tenant.test.test', script_dir => '/bogus/bin' );
    ok( ( grep { $_ eq "POSTRUN_SLOT=0 /bogus/bin/queue_postrun_task $task" } split( m/\n/, $fragment ) ), 'the fragment of the domain makes the token in the postrun, for its zone alone' ) or diag $fragment;

    my $file     = $Provisioner::Recipe::pdns::API_KEY_FILE;
    my $global   = $fresh->()->render_file( 'ubuntu/pdns.global.tt', %VARS, domain => 'host.test.test', script_dir => '/bogus/bin' );
    my @installs = grep { index( $_, 'grep -q . pdns-api-key && install ' ) == 0 && index( $_, " pdns-api-key $file || " ) > 0 } split( m/\n/, $global );
    is( scalar @installs, 1, 'the global fragment installs the api_key that an operator set' ) or diag $global;
    like( $global, qr{\Qtest -s $file || { umask 027 && openssl rand -hex 32 > $file; }\E}, 'or makes one on the guest, once' );
    my $line = qq{KEY=\$\$(cat $file) && test -n "\$\$KEY" && printf 'api-key=%s\\n' "\$\$KEY" >> /etc/powerdns/pdns.d/api.conf};
    ok( ( grep { $_ eq $line } split( m/\n/, $global ) ), 'and the server runs with it, and refuses an empty one' ) or diag $global;

    is( $fresh->()->render_file( 'files/pdns.api_key.tt', %VARS, api_key => 'an-operator-key' ), "an-operator-key\n", 'the key of an operator is rendered for the global fragment' );
    is( $fresh->()->render_file( 'files/pdns.api_key.tt', %VARS ), "\n", 'and nothing when nobody set one' );
};

subtest 'what a guest that names this one as its authority gets' => sub {
    my $recipe = Provisioner::Cookbook->load('pdns');
    my $name   = "web.lab.$DOMAIN";

    my %credentials = $recipe->client_credentials( $DOMAIN, $name );
    is( $credentials{type},     'powerdns',                 'the powerdns provider of lexicon' );
    is( $credentials{key_file}, "/etc/lexicon/$name.token", 'with its token in a file' );
    is( $credentials{opts},     '--resolve-zone-name',      'asking the DNS which zone holds its name' );
    is( $credentials{zone},     $name,                      'which is its own name, also for the names under it' );
    is_deeply( $credentials{extra}, [ { key => 'PDNS_SERVER', value => "https://dnsapi.$DOMAIN" } ], 'at the proxy of the authority' );

    my %grant  = ( recipe => 'pdns', guest => $DOMAIN, client => $name );
    my %secret = $recipe->issue_grant( \%grant );
    my $token  = $secret{ $credentials{key_file} };
    ok( $token, 'the token is the file that the credentials name' ) or return;
    is( $token->{issue}{guest}, $DOMAIN, 'issued by the authority' );
    ok( !$token->{ref}, 'and not kept in the store' );

    my %revocation = $recipe->revoke_grant( \%grant );
    is( $token->{issue}{command}, "/root/bin/pdns_client issue $name $DOMAIN", 'which runs pdns_client there, for the name, with the authority as its nameserver' );
    is( $revocation{command},     "/root/bin/pdns_client release $name",       'and bin/destroy runs it to remove them' );

    like( Test::Fatal::exception { $recipe->issue_grant( { %grant, client => 'web;reboot' } ) },      qr/not[ ]one/, 'a name that is not a domain never reaches the shell of root' );
    like( Test::Fatal::exception { $recipe->issue_grant( { %grant, client => 'Web.Example.Net' } ) }, qr/not[ ]one/, 'nor one in capitals, which the zone and the token would not match' );
    like( Test::Fatal::exception { $recipe->revoke_grant( { %grant, guest => 'ns.nosuchtld' } ) }, qr/not[ ]one/, 'nor a domain under a TLD that does not exist' );
    is( $recipe->checked_names( 'web.lab.zone.test', 'ns.example.net' ), 1, 'and a reserved TLD is a TLD here' );
};

subtest 'a zone that an account names this guest the authority of is built here, with its SOA and NS records' => sub {
    my $mock     = Test::MockModule->new('Provisioner::Cookbook');
    my $accounts = {
        ours   => { authority => "\U$DOMAIN.",        zones => [qw{Customer.test other.test}] },
        theirs => { authority => 'ns.elsewhere.test', zones => ['not-ours.test'] },
        hosted => { type      => 'easydns',           zones => ['hosted.test'] },
    };
    $mock->redefine( domain_config => sub { return { registrar => { accounts => $accounts } } } );

    my $recipe = sub {
        return Provisioner::Cookbook->load( 'pdns', distro => 'ubuntu' )->new(
            template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
            output_dir    => tempdir( CLEANUP => 1 ),
            distro        => 'ubuntu',
        );
    };
    my %opts = ( %VARS, api_key => 'a-key' );

    is_deeply( { $recipe->()->validate(%opts) }->{held_zones}, [qw{customer.test other.test}], 'the zones of the accounts that name it, and of no other' );

    my $script = $recipe->()->render_file( 'files/pdns.held_zones.tt', %opts );
    like( $script, qr{^\$ORIGIN[ ]customer[.]test[.]$}m,             'each zone gets a zone file' );
    like( $script, qr{^\@\s+IN\s+SOA\s+ns1[.]\Q$DOMAIN\E[.][ ]}m,    'whose SOA names this guest' );
    like( $script, qr{^\@[ ]300[ ]IN[ ]NS[ ]ns1[.]\Q$DOMAIN\E[.]$}m, 'and so does an NS record' );
    my $asks = qr{sqlite3[ ]\S+zones[.]db[ ]"SELECT[ ].*};
    $asks = qr{${asks}name='customer[.]test'"};
    like( $script, qr{^$asks[ ][|][ ]grep[ ]-q[ ][.][ ][|][|][ ]}m, 'loaded only where the database does not hold it yet' );

    my $err;
    IPC::Run3::run3( [ qw{bash -n -c}, $script ], \undef, \undef, \$err );
    is( $? >> 8, 0, 'and bash reads the script' ) or diag $err;

    $mock->redefine( host_of => sub { return $DOMAIN } );
    is_deeply( { $recipe->()->validate( %opts, domain => "web.$DOMAIN", ipmap => { "web.$DOMAIN" => '192.0.2.50' } ) }->{held_zones}, [], 'and a domain layered onto this guest builds none of them again' );
};

subtest 'a secondary takes the zones of its primary, with a key that the primary issues' => sub {
    my $primary   = "ns1.$DOMAIN";
    my $secondary = "ns2.$DOMAIN";
    my $recipe    = Provisioner::Cookbook->load('pdns');
    my $pool      = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( assignments => sub { return { $secondary => '192.0.2.54' } } );

    is_deeply( [ $recipe->grants( $primary, %VARS ) ], [], 'a primary holds no grant of its own' );
    my ($grant) = $recipe->grants( $secondary, secondary_of => $primary );
    is_deeply( $grant,                           { recipe  => 'pdns', guest => $primary, client => $secondary, secondary => 1 }, 'a secondary holds one from its primary' );
    is_deeply( { $recipe->grant_terms($grant) }, { address => '192.0.2.54' },                                                    'at the address that the address database records for it' );

    my %files = $recipe->issue_grant( $grant, address => '192.0.2.54' );
    my $key   = $files{ $recipe->tsig_key_path($secondary) };
    ok( $key, 'the grant is the TSIG key of the secondary' ) or return;
    is( $key->{issue}{command},                       "/root/bin/pdns_client secondary $secondary 192.0.2.54", 'which pdns_client makes on the primary' );
    is( $key->{issue}{file},                          $recipe->tsig_key_path($secondary),                      'and leaves in a file there, not on its output' );
    is( $key->{mode},                                 '0600',                                                  'which only root reads on the secondary' );
    is( { $recipe->revoke_grant($grant) }->{command}, "/root/bin/pdns_client unsecondary $secondary",          'and bin/destroy takes the zones back' );
    like( Test::Fatal::exception { $recipe->issue_grant( $grant, address => '192.0.2.54;reboot' ) }, qr/not[ ]an[ ]address/, 'an address that is not one never reaches the shell of root' );

    $pool->redefine( assignments   => sub { return {} } );
    $pool->redefine( guest_address => sub { return } );
    like( Test::Fatal::exception { $recipe->grant_terms($grant) }, qr/has[ ]none[ ]yet/, 'and a secondary with no address is refused' );

    my $fresh = sub {
        return Provisioner::Cookbook->load( 'pdns', distro => 'ubuntu' )->new(
            template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
            output_dir    => tempdir( CLEANUP => 1 ),
            distro        => 'ubuntu',
        );
    };
    my %opts     = ( %VARS, api_key => 'a-key', domain => $secondary, secondary_of => $primary, script_dir => '/root/bin', ipmap => { $primary => '192.0.2.53', $secondary => '192.0.2.54' } );
    my %enriched = $fresh->()->validate(%opts);
    is( $enriched{primary_address}, '192.0.2.53', 'it takes zones from the address of its primary' );
    is_deeply( $enriched{held_zones}, [], 'and holds no zone for an account' );
    like( Test::Fatal::exception { $fresh->()->validate( %opts, ipmap => {} ) }, qr/no[ ]address/, 'and a primary with no address is refused' );

    my $fragment = $fresh->()->render(%opts);
    ok( ( grep { $_ eq "/root/bin/pdns_client follow 192.0.2.53 $secondary" } split m/\n/, $fragment ), 'the build makes the primary its autoprimary' );
    unlike( $fragment, qr/zone2sql/,             'and builds no zone' );
    unlike( $fragment, qr/pdns_client[ ]own/,    'and makes no token for a zone that it does not write' );
    unlike( $fragment, qr/pdns_client[ ]notify/, 'and notifies nobody' );
    like( $fresh->()->render_file( 'files/pdns.global.tt', %opts ), qr/^secondary=yes\nautosecondary=yes$/m, 'pdns takes zones from an autoprimary' );

    # t/recipes.t compiles the guest test of a primary.  This is the other half.
    my $test = $fresh->()->render_file( 'tests/pdns.tt', %opts );
    my $err;
    IPC::Run3::run3( [ $^X, '-c', '-' ], \$test, \undef, \$err );
    is( $? >> 8, 0, 'and the guest test of a secondary compiles' ) or diag $err;

    my $primary_fragment = $fresh->()->render( %VARS, api_key => 'a-key', script_dir => '/root/bin' );
    like( $primary_fragment,                                        qr{^/root/bin/pdns_client[ ]serve$}m,                      'a primary gives each zone to its secondaries when it builds' );
    like( $primary_fragment,                                        qr{queue_postrun_task[ ]/root/bin/pdns_client[ ]notify$}m, 'and notifies them once pdns is up' );
    like( $fresh->()->render_file( 'files/pdns.global.tt', %VARS ), qr/^primary=yes$/m,                                        'pdns notifies the secondaries of a primary zone' );

    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    $conf->redefine( domains       => sub { return ( $primary, $secondary, "other.$DOMAIN" ) } );
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $domain eq $secondary ? { pdns => { secondary_of => "\U$primary" } } : {} } );
    is_deeply( [ $recipe->secondaries_of($primary) ], [$secondary], 'secondaries_of finds the secondary, however it spells its primary' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

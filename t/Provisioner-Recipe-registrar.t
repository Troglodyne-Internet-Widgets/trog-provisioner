#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-registrar.t - which server holds the zone of a domain, how
lexicon reaches it, and what is published there

=cut

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use Test::MockModule();
use File::Temp qw{tempdir};
use File::Slurper();
use File::Slurper::Temp();
use Cpanel::JSON::XS();
use Capture::Tiny qw{capture_stdout};
use IPC::Run3();
use List::Util qw{any uniq};

use FindBin::libs;

use Provisioner::Cookbook();
use Provisioner::IPPool();

# Loaded at compile time so its API_SOCKET is a declared global rather than a
# name this file mentions once: `warnings FATAL => 'all'` turns that `once`
# warning into a compile error, and the file never runs at all.
use Provisioner::Recipe::pdns();

# A fresh recipe per case: validated() memoises onto the object, so a second
# render through the same one answers with the first one's options.
sub fresh {
    my ($name) = @_;

    return Provisioner::Cookbook->load( $name, distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
}

my $DOMAIN = 'dns.test.test';

subtest 'what pdns tells lexicon' => sub {
    my $pdns  = fresh('pdns');
    my %creds = $pdns->socket_credentials( domain => $DOMAIN );

    is( $creds{type},     'powerdns',                 'the provider lexicon knows it by' );
    is( $creds{key_file}, $pdns->token_path($DOMAIN), 'authenticating with the token of the zone, from its file' );
    is( $creds{key},      q{},                        'which is not in the payload' );
    is( $creds{opts},     '--resolve-zone-name',      'and resolving the zone rather than composing it' );

    # The socket is named once, by the recipe that runs the proxy.
    my ($server) = grep { $_->{key} eq 'PDNS_SERVER' } @{ $creds{extra} // [] };
    ok( $server, 'the API endpoint is handed over as a provider option' ) or return;
    is( $server->{value}, $Provisioner::Recipe::pdns::PROXY_SOCKET, 'naming the socket of the proxy' );
};

subtest 'the shortcut is rendered from that, and names what lexicon reads' => sub {

    # Through the lexicon recipe, which is what installs the shortcut: it asks
    # the registrar who holds this zone and renders whatever that answers.  An
    # api_key that an operator set reaches the guest through the store, so the
    # shortcut still reads the file.
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    $conf->redefine( domain_config => sub { return { pdns => { api_key => 'an-api-key' } } } );
    $conf->redefine( host_of       => sub { return } );

    my $out = fresh('lexicon')->render_file( 'files/lexicon.shortcut.sh.tt', domain => $DOMAIN );

    # lexicon builds an environment variable from provider plus option, so
    # --pdns-server is LEXICON_POWERDNS_PDNS_SERVER.  Its legacy fallback only
    # strips _AUTH_, so the shorter spelling resolved to nothing and this
    # shortcut asked the default endpoint of a server that has none.
    my $socket = qq{export LEXICON_POWERDNS_PDNS_SERVER="$Provisioner::Recipe::pdns::PROXY_SOCKET"};
    ok( ( grep { $_ eq $socket } split( m/\n/, $out ) ), 'the socket, under the name lexicon resolves' ) or diag $out;
    unlike( $out, qr{^export[ ]LEXICON_POWERDNS_SERVER=}m, 'and not the one it ignores' );

    my $token  = Provisioner::Cookbook->load('pdns')->token_path($DOMAIN);
    my $export = qq{export LEXICON_POWERDNS_AUTH_TOKEN="\$(cat $token)"};
    ok( ( grep { $_ eq $export } split( m/\n/, $out ) ), 'the token of the zone, from its file' ) or diag $out;
    unlike( $out, qr{an-api-key},    'and never the key itself' );
    unlike( $out, qr{AUTH_USERNAME}, 'and no empty username, since this provider takes none' );

    like( $out, qr{^lexicon[ ]--resolve-zone-name[ ]powerdns[ ]}m, 'invoked with the flag the provider needs' );
};

# Makes $conf, a mock of Provisioner::Cookbook, answer with two guests: $name
# names $authority as the authority of its registrar, and $authority runs pdns
# and holds its own zone.
sub authority_conf {
    my ( $conf, $name, $authority, %over ) = @_;

    $conf->redefine(
        domain_config => sub {
            my ( undef, $domain ) = @_;
            return { pdns => {}, registrar => { authority => $authority }, %{ $over{authority_conf} // {} } } if $domain eq $authority;
            return { registrar => { type => 'easydns', key => 'a-registrar-key', authority => $authority } } if $domain eq $name;
            return {};
        }
    );
    $conf->redefine( host_of => sub { return } );
    return;
}

subtest 'a domain that names an authority reaches it with a token of its own' => sub {
    my $name = 'web.lab.example.net';
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    authority_conf( $conf, $name, 'ns.example.net' );

    my $registrar = Provisioner::Cookbook->load('registrar');
    is( $registrar->delegated_to($name),            'ns.example.net', 'its authority is the guest that its registrar names' );
    is( $registrar->delegated_to('ns.example.net'), undef,            'and a guest that names none has none' );

    my %creds = $registrar->lexicon_credentials( type => 'easydns', key => 'a-registrar-key', domain => $name );
    is( $creds{type},     'powerdns',                 'the pdns guest, whatever the registrar of the domain is' );
    is( $creds{key_file}, "/etc/lexicon/$name.token", 'with the token in a file' );
    is( $creds{key},      q{},                        'and not in the payload' );

    my %secrets = fresh('registrar')->granted_secrets($name);
    is_deeply( [ keys %secrets ], ["/etc/lexicon/$name.token"], 'which bin/provision puts on the guest' );
    is( $secrets{"/etc/lexicon/$name.token"}{issue}{guest}, 'ns.example.net', 'from the authority, which issues it' );
    is_deeply( { fresh('registrar')->granted_secrets('web.example.net') }, {}, 'and a domain that names no authority needs none' );

    my $out        = fresh('lexicon')->render_file( 'files/lexicon.shortcut.sh.tt', domain => $name, install_dir => '/bogus', admin_user => 'someadmin' );
    my $token_line = qq{export LEXICON_POWERDNS_AUTH_TOKEN="\$(cat /etc/lexicon/$name.token)"};                                                              ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $out, qr{^\Q$token_line\E$}m, 'the shortcut reads the token from the file' );
    my $server_line = 'export LEXICON_POWERDNS_PDNS_SERVER="https://dnsapi.ns.example.net"';                                                                 ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $out, qr{^\Q$server_line\E$}m, 'at the proxy of that guest' );

    my $hook = fresh('letsencrypt')->render_file( 'files/ssl.dehydrated.hook.tt', domain => $name, install_dir => '/bogus', admin_user => 'someadmin' );
    like( $hook, qr{^\Q$token_line\E$}m, 'and so does the hook that answers a challenge' );

    like( exception { $registrar->lexicon_credentials( domain => 'web.example.net' ) }, qr/no[ ]type/, 'a domain that names no authority needs the type of its registrar' );
};

subtest 'what a guest that names an authority sets up' => sub {
    my $name = 'web.lab.example.net';                                                                                                                        ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    authority_conf( $conf, $name, 'ns.example.net' );
    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => { 'ns.example.net' => '192.0.2.53' } );

    my %opts = fresh('registrar')->validate( %common, authority => 'ns.example.net', type => 'easydns' );
    is( $opts{authority_address}, '192.0.2.53',             'it asks the authority at its address' );
    is( $opts{routing_domains},   "~$name ~ns.example.net", 'for its own zone, and for the zone of the authority, which the authority holds' );
    is( $opts{upstream}{type},    'easydns',                'the NS record of its zone goes to its registrar' );
    is( $opts{parent},            'lab.example.net',        'through a shortcut that names the zone above' );
    ok( !$opts{fleet_anchor}, 'and an authority under a public name needs no anchor' );

    my $fragment = fresh('registrar')->render( %common, authority => 'ns.example.net', type => 'easydns' );
    my $delegate = "publish_dns_records --delegate --shortcut /opt/lexicon/upstream/$name $name ns.example.net";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    is_deeply( { fresh('registrar')->resolver_files( %common, authority => 'ns.example.net', type => 'easydns' ) }, { 'registrar-resolved.conf' => 'trog-authority.conf' }, 'the resolver target routes those names to the authority' );
    like( $fragment, qr{^POSTRUN_SLOT=0[ ]\S+queue_postrun_task[ ]\S+\Q$delegate\E$}m, 'and delegates its zone to the authority first in the postrun, before the fetcher of letsencrypt' );
    ok( index( $fragment, '--delegate' ) < index( $fragment, "$name.json $name " ), 'before it publishes its records there' );
    unlike( $fragment, qr/--addressed[ ]ns1/, 'and publishes no ns1, because the authority is its nameserver' );

    my $resolved = fresh('registrar')->render_file( 'files/registrar.resolved.tt', %common, authority => 'ns.example.net', type => 'easydns' );
    like( $resolved, qr/^DNS=192[.]0[.]2[.]53$/m,                     'the drop-in names the authority' );
    like( $resolved, qr/^Domains=~\Q$name\E[ ]~ns[.]example[.]net$/m, 'for those zones alone' );

    # An authority whose own name a public registrar holds refuses a query for
    # it, so the guest asks a public resolver for that name instead.
    authority_conf( $conf, $name, 'ns.example.net', authority_conf => { registrar => { type => 'easydns' } } );
    my %public = fresh('registrar')->validate( %common, authority => 'ns.example.net', type => 'easydns' );
    is( $public{routing_domains}, "~$name", 'and the zone of an authority that leaves its own name to a registrar is not routed to it' );

    like( exception { fresh('registrar')->validate( %common, domain => 'example.net', authority => 'ns.example.net', type => 'easydns' ) }, qr/fewer[ ]than[ ]three[ ]labels/, 'a registered domain cannot name an authority' );
    like( exception { fresh('registrar')->validate( %common, ipmap  => {},            authority => 'ns.example.net', type => 'easydns' ) }, qr/no[ ]address/,                  'nor can a domain whose authority has no address' );
};

subtest 'an authority whose only address is the one that its cloud gave is reached there' => sub {
    my $name = 'web.lab.test.test';
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    authority_conf( $conf, $name, 'ns.test.test' );

    # A fleet of only a cloud, so no database has an address of a pool, and an
    # address database in a directory of its own.
    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
    my $fleet = Test::MockModule->new('Trog::Hypervisors');
    $fleet->redefine( load => sub { return bless {}, 'Test::CloudFleet' } );

    # What bin/new_config of the authority records.
    Provisioner::IPPool::record_given_address( 'ns.test.test', '203.0.113.53' );

    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => Provisioner::IPPool::assignments() );
    my %opts   = fresh('registrar')->validate( %common, authority => 'ns.test.test' );
    is( $opts{authority_address}, '203.0.113.53', 'the guest asks the authority at the address that its cloud gave it' );

    my $resolved = fresh('registrar')->render_file( 'files/registrar.resolved.tt', %common, authority => 'ns.test.test' );
    like( $resolved, qr/^DNS=203[.]0[.]113[.]53$/m, 'and the drop-in names that address' );
};

{

    package Test::CloudFleet;
    sub configured ($)      { return 1 }
    sub names ($)           { return ('cloud1') }
    sub hypervisor ( $, $ ) { return bless {}, 'Test::CloudHV' }

    package Test::CloudHV;
    sub manages_addresses ($) { return 1 }
}

subtest 'a guest that holds its own zone is delegated as one under another guest is' => sub {
    my $name = 'web.lab.example.net';                            ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $domain eq $name ? { pdns => {} } : {} } );
    $conf->redefine( host_of       => sub { return } );
    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => { $name => '192.0.2.6' }, authority => $name, type => 'easydns' );

    my %opts = fresh('registrar')->validate(%common);
    is( $opts{upstream}{type}, 'easydns',         'the NS record of its zone goes to its registrar' );
    is( $opts{parent},         'lab.example.net', 'through a shortcut that names the zone above' );
    ok( !exists $opts{authority}, 'and it routes nothing to an authority, because it is its own' );
    is_deeply( { fresh('registrar')->resolver_files(%common) }, {}, 'and gives the resolver target no drop-in' );

    my $fragment = fresh('registrar')->render(%common);
    my $delegate = "publish_dns_records --delegate --shortcut /opt/lexicon/upstream/$name $name ns1.$name 192.0.2.6";           ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $fragment, qr{^POSTRUN_SLOT=0[ ]\S+queue_postrun_task[ ]\S+\Q$delegate\E$}m, 'the zone above names its ns1 first in the postrun, with the address of ns1 as glue, because ns1 is inside the zone' );
    my $records = "publish_dns_records --records /etc/provisioner/records/$name.json --addressed ns1.$name $name 192.0.2.6";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $fragment, qr{\Q$records\E$}m, 'its own records include ns1, at the address of the domain' );
    ok( index( $fragment, '--delegate' ) < index( $fragment, $records ), 'and go up after the delegation' );

    # A guest behind NAT publishes another address, and every record that a
    # resolver follows to its nameserver must give that one.
    my $natted = fresh('registrar')->render( %common, address => '198.51.100.6' );
    like( $natted, qr{\Q$name\E[ ]ns1[.]\Q$name\E[ ]198[.]51[.]100[.]6$}m, 'the glue is the address that its A record publishes' );
    my $own_ns1 = "--addressed ns1.$name $name 198.51.100.6";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $natted, qr{\Q$own_ns1\E$}m, 'and so is the record of ns1 in its own zone' );

    my %untyped = %common;
    delete $untyped{type};
    like( exception { fresh('registrar')->validate(%untyped) }, qr/no[ ]type/, 'without the registrar of the zone above, it is refused' );
    like(
        exception { fresh('registrar')->validate( %common, domain => 'example.net', authority => 'example.net', ipmap => { 'example.net' => '192.0.2.6' } ) },
        qr/fewer[ ]than[ ]three[ ]labels/,
        'as a registered domain is, which needs glue at the registry'
    );
    like( exception { fresh('registrar')->validate( %common, main_ip => undef ) }, qr/inside[ ]its[ ]zone/, 'and so is one with no address for its ns1' );

    # An authority whose name is inside the zone that it holds needs glue too.
    my $inside = "ns.$name";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    authority_conf( $conf, $name, $inside );
    like(
        fresh('registrar')->render( %common, authority => $inside, ipmap => { $inside => '192.0.2.53' } ),
        qr{\Q$name\E[ ]\Q$inside\E[ ]192[.]0[.]2[.]53$}m,
        'an authority inside the zone gets its address as glue'
    );
};

subtest 'the zone above names each secondary of the authority as well' => sub {
    my $name      = 'web.lab.example.net';
    my $secondary = 'ns2.example.net';                                ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $inside    = "ns2.$name";                                      ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $conf      = Test::MockModule->new('Provisioner::Cookbook');
    my $pool      = Test::MockModule->new('Provisioner::IPPool');
    my %secondaries;
    authority_conf( $conf, $name, 'ns.example.net' );
    my $authority = Provisioner::Cookbook->can('domain_config');
    $conf->redefine( domain_config => sub { my ( $class, $domain ) = @_; return $secondaries{$domain} ? { pdns => { secondary_of => 'ns.example.net' } } : $authority->(@_) } );
    $conf->redefine( domains       => sub { return ( $name, 'ns.example.net', sort keys %secondaries ) } );
    $pool->redefine( assignments   => sub { return { 'ns.example.net' => '192.0.2.53', $inside => '192.0.2.54' } } );
    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', authority => 'ns.example.net', type => 'easydns' );

    %secondaries = ( $secondary => 1 );
    my $fragment = fresh('registrar')->render( %common, ipmap => { 'ns.example.net' => '192.0.2.53', $secondary => '192.0.2.54' } );
    my $delegate = "publish_dns_records --delegate --shortcut /opt/lexicon/upstream/$name $name";                                      ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( $fragment, qr{\Q$delegate\E[ ]ns[.]example[.]net$}m, 'the authority is a nameserver of the zone' );
    like( $fragment, qr{\Q$delegate\E[ ]\Q$secondary\E$}m,     'and so is its secondary, with no glue, because its name is outside the zone' );
    my $undelegate = "/root/bin/publish_dns_records --undelegate --shortcut /opt/lexicon/upstream/$name $name";
    is( fresh('registrar')->undelegation($name)->{command}, "$undelegate ns.example.net ; $undelegate $secondary", 'and bin/destroy takes back both' );

    %secondaries = ( $inside => 1 );
    like( fresh('registrar')->render( %common, ipmap => { 'ns.example.net' => '192.0.2.53', $inside => '192.0.2.54' } ), qr{\Q$delegate\E[ ]\Q$inside\E[ ]192[.]0[.]2[.]54$}m, 'a secondary inside the zone gets its address as glue' );
    like( exception { fresh('registrar')->validate( %common, ipmap => { 'ns.example.net' => '192.0.2.53' } ) },          qr/secondary[ ]\Q$inside\E[ ].*no[ ]address/,         'and without one it is refused' );

    %secondaries = ( $secondary => 1 );
    like( exception { fresh('registrar')->validate( %common, authority => $secondary, ipmap => { $secondary => '192.0.2.54' } ) }, qr/is[ ]a[ ]secondary[ ]of[ ]ns[.]example[.]net/, 'and a secondary is no authority, because its zones are written on its primary' );
};

subtest 'what bin/destroy runs to take a delegation back out of the zone above' => sub {
    my $name = 'web.lab.example.net';                            ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    my %ipmap;
    $pool->redefine( assignments => sub { return {%ipmap} } );

    authority_conf( $conf, $name, 'NS.example.net.' );
    my $undelegation = fresh('registrar')->undelegation($name);
    is( $undelegation->{guest}, $name, 'on the guest of the domain, which holds the shortcut of the zone above' );
    my $undelegate = "/root/bin/publish_dns_records --undelegate --shortcut /opt/lexicon/upstream/$name $name ns.example.net";    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    is( $undelegation->{command}, $undelegate, 'the NS that names the authority, and no glue, because the authority is outside the zone' );
    like( $undelegation->{stays}, qr/\Q$undelegate\E/, 'and what stays when the guest is not up says what to run' );

    # A guest that holds its own zone: ns1 is inside it, so glue was written.
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $domain eq $name ? { pdns => {}, registrar => { authority => $name } } : {} } );
    %ipmap = ( $name => '192.0.2.6' );
    is(
        fresh('registrar')->undelegation($name)->{command},
        "/root/bin/publish_dns_records --undelegate --shortcut /opt/lexicon/upstream/$name $name ns1.$name 192.0.2.6",
        'the NS of its ns1, and the glue at the address of the guest'
    );
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $domain eq $name ? { pdns => {}, registrar => { authority => $name, address => '198.51.100.6' } } : {} } );
    like( fresh('registrar')->undelegation($name)->{command}, qr/[ ]ns1[.]\Q$name\E[ ]198[.]51[.]100[.]6\z/, 'at the address that its A record publishes, where that is another' );
    %ipmap = ();
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $domain eq $name ? { pdns => {}, registrar => { authority => $name } } : {} } );
    like( fresh('registrar')->undelegation($name)->{command}, qr/[ ]ns1[.]\Q$name\E\z/, 'and only the NS where the address is not known, because no other glue is ours to delete' );

    # What enrich writes no delegation for, this takes none back.
    authority_conf( $conf, 'web.lab.test', 'ns.test' );
    is( fresh('registrar')->undelegation('web.lab.test'), undef, 'a domain under a reserved TLD has no zone above to write to' );
    authority_conf( $conf, 'example.net', 'ns.example.org' );
    is( fresh('registrar')->undelegation('example.net'), undef, 'nor a registered domain, which cannot name an authority' );
    $conf->redefine( domain_config => sub { return { registrar => { type => 'easydns' } } } );
    is( fresh('registrar')->undelegation($name), undef, 'nor a domain whose registrar holds its zone' );
};

subtest 'the zones that an authority holds for other domains of the installation' => sub {
    my $conf   = Test::MockModule->new('Provisioner::Cookbook');
    my %config = (
        'ns.test.test'      => { pdns      => {}, registrar => { authority => 'ns.test.test' } },
        'web.lab.test.test' => { registrar => { authority => 'NS.test.test.' } },
        'mail.lab.test'     => { registrar => { authority => 'ns.test.test' } },
        'other.lab.test'    => { registrar => { authority => 'ns.other.test' } },
        'plain.test.test'   => { registrar => { type      => 'easydns' } },
    );
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $config{$domain} // {} } );
    $conf->redefine( host_of       => sub { return } );
    $conf->redefine( domains       => sub { my @domains = sort keys %config; return @domains } );
    $conf->redefine( configuration => sub { return \%config } );

    my $registrar = Provisioner::Cookbook->load('registrar');
    is_deeply(
        [ $registrar->relies_on( 'web.lab.test.test', \%config, %{ $config{'web.lab.test.test'}{registrar} } ) ],
        [ { guest => 'ns.test.test', setting => 'registrar.authority', weak => 0, uses => [qw{address service zone}], why => 'names ns.test.test as the authority of its registrar, which holds its zone' } ],
        'a domain relies on its authority for its zone, the API and its address, strongly, in the form that DNS compares'
    );
    is_deeply( [ $registrar->relies_on( 'ns.test.test',    \%config, %{ $config{'ns.test.test'}{registrar} } ) ],    [], 'an authority that holds its own zone relies on no other guest for it' );
    is_deeply( [ $registrar->relies_on( 'plain.test.test', \%config, %{ $config{'plain.test.test'}{registrar} } ) ], [], 'nor does a domain whose registrar holds its zone' );

    my $held = sub ($guest) {
        return [
            uniq map { $_->{domain} } grep {
                any { $_ eq 'zone' }
                  @{ $_->{uses} }
            } Provisioner::Cookbook->relying_on( $guest, \%config )
        ];
    };
    is_deeply( $held->('ns.test.test'),    [qw{mail.lab.test web.lab.test.test}], 'so the zones that an authority holds are the domains that name it, and not the authority itself' );
    is_deeply( $held->('NS.test.test.'),   [qw{mail.lab.test web.lab.test.test}], 'in the form that DNS compares' );
    is_deeply( $held->('plain.test.test'), [],                                    'and a guest that is no authority holds none' );

    my $pdns = Provisioner::Cookbook->load('pdns');
    is_deeply(
        [ map { "$_->{guest} $_->{weak} @{ $_->{uses} }" } $pdns->relies_on( 'ns.test.test', \%config ) ],
        [ 'mail.lab.test 1 address', 'web.lab.test.test 1 address' ],
        'the authority relies, weakly, on the address of each domain whose zone it holds, which may call its API'
    );
    like( ( $pdns->relies_on( 'ns.test.test', \%config ) )[0]{why}, qr/from[ ]the[ ]address[ ]that[ ]mail[.]lab[.]test[ ]had[ ]when/, 'and says why' );
};

subtest 'the authority is built first, as any guest that a setting names is' => sub {
    my %conf = ( 'ns.test.test' => { pdns => {} }, 'web.lab.test.test' => { registrar => { authority => 'ns.test.test' } } );

    is_deeply(
        [ Provisioner::Cookbook->named_guests( 'web.lab.test.test', \%conf ) ],
        [ { guest => q{ns.test.test}, setting => q{registrar.authority}, by => q{web.lab.test.test}, weak => 0, uses => [qw{address service zone}], why => q{names ns.test.test as the authority of its registrar, which holds its zone} } ],
        q{the setting names the authority, and the guest needs it to build}
    );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'web.lab.test.test', \%conf ) ], ['ns.test.test'], 'so bin/provision builds the authority first' );
};

# The authority of an account holds the zones that the account lists, and a
# domain in one of them writes its records there with a token of that guest.
# No reserved TLD here, because the guest of a domain under one holds its zone.
my %ACCOUNT_CONF = (
    _base                  => { registrar => { accounts => { ours => { authority => 'NS.ours.example.', zones => ['customer.example'] } } } },
    'ns.ours.example'      => { pdns      => {}, registrar => { type => 'easydns' } },
    'web.sub.ours.example' => { registrar => { authority => 'ns.ours.example' } },
    'www.customer.example' => { registrar => {} },
    'mail.other.example'   => { registrar => { type => 'easydns' } },
);
my $ACCOUNT_WHY = 'writes its records in the zone customer.example, which an account of its registrar names ns.ours.example the authority of';

subtest 'a domain in a zone of an account relies on the authority of the account' => sub {
    local @Provisioner::Utils::RESERVED_TLDS = qw{invalid};
    my $registrar = Provisioner::Cookbook->load('registrar');
    my $opts      = sub ($domain) { return %{ Provisioner::Cookbook->domain_config( $domain, \%ACCOUNT_CONF )->{registrar} } };

    is_deeply(
        [ $registrar->relies_on( 'www.customer.example', \%ACCOUNT_CONF, $opts->('www.customer.example') ) ],
        [ { guest => 'ns.ours.example', weak => 0, uses => [qw{address service zone}], why => $ACCOUNT_WHY } ],
        'strongly, for the zone, the API, and the address that its resolver asks'
    );
    is_deeply(
        [ $registrar->relies_on( 'web.sub.ours.example', \%ACCOUNT_CONF, $opts->('web.sub.ours.example') ) ],
        [ { guest => 'ns.ours.example', setting => 'registrar.authority', weak => 0, uses => [qw{address service zone}], why => 'names ns.ours.example as the authority of its registrar, which holds its zone' } ],
        'a domain with an authority of its own keeps that one reliance'
    );
    is_deeply( [ $registrar->relies_on( 'mail.other.example', \%ACCOUNT_CONF, $opts->('mail.other.example') ) ], [], 'a domain in no zone of the account does not rely on its authority, though it sees the account' );
    is_deeply( [ $registrar->relies_on( 'ns.ours.example',    \%ACCOUNT_CONF, $opts->('ns.ours.example') ) ],    [], 'nor does the authority itself' );

    my %own = ( %ACCOUNT_CONF, 'www.customer.example' => { registrar => { authority => 'web.sub.ours.example' } } );
    is_deeply(
        [ map { "$_->{guest} @{ $_->{uses} // [] }" } $registrar->relies_on( 'www.customer.example', \%own, %{ Provisioner::Cookbook->domain_config( 'www.customer.example', \%own )->{registrar} } ) ],
        [ 'ns.ours.example address service zone', 'web.sub.ours.example address service zone' ],
        'and an authority of the domain itself wins over the account, as its credentials do, but the zone above it is still the zone of the account'
    );

    is_deeply(
        [ map { "$_->{domain} @{ $_->{uses} }" } Provisioner::Cookbook->relying_on( 'ns.ours.example', \%ACCOUNT_CONF ) ],
        [ 'web.sub.ours.example address service zone', 'www.customer.example address service zone' ],
        'so the authority holds a zone for both'
    );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'www.customer.example', \%ACCOUNT_CONF ) ], ['ns.ours.example'], 'and bin/provision builds the authority first' );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'mail.other.example',   \%ACCOUNT_CONF ) ], [],                  'and not before a domain that does not write there' );

    is_deeply(
        [ map { "$_->{guest} $_->{weak} @{ $_->{uses} }" } Provisioner::Cookbook->load('pdns')->relies_on( 'ns.ours.example', \%ACCOUNT_CONF ) ],
        [ 'web.sub.ours.example 1 address', 'www.customer.example 1 address' ],
        'the authority relies, weakly, on the address of each, which calls its API'
    );
};

subtest 'accounts that account_zones refuses warn once, and stop no reading of the reliances' => sub {
    local @Provisioner::Utils::RESERVED_TLDS = qw{invalid};
    my %bad = ( %ACCOUNT_CONF, _base => { registrar => { accounts => { ours => { authority => 'ns.ours.example', zones => ['customer.example'] }, theirs => { type => 'easydns', zones => ['customer.example'] } } } } );

    my @warned;
    local $SIG{__WARN__} = sub { push( @warned, @_ ) };
    my @relying;
    is( exception { @relying = Provisioner::Cookbook->relying_on( 'ns.ours.example', \%bad ) }, undef, 'relying_on does not die' );
    is_deeply( [ map { $_->{domain} } @relying ], ['web.sub.ours.example'], 'and still finds the domain whose own authority it is' );
    is( exception { Provisioner::Cookbook->load('pdns')->relies_on( 'ns.ours.example', \%bad ) }, undef, 'nor does relies_on of the authority' );
    is( scalar(@warned),                                                                          1,     'it warns once' ) or diag explain \@warned;
    my $what = qr/no[ ]authority[ ]of[ ]an[ ]account/;
    my $why  = qr/both[ ]list[ ]the[ ]zone[ ]customer[.]example/;
    like( $warned[0] // q{}, qr/$what .* $why/s, 'with the reason' );
};

subtest 'a zone that has the name of a domain does not name its guest' => sub {

    # The guest of the apex names the edge, the edge names the vpn, and the vpn
    # lists the zone of the apex for its account.  Read as a reference, the
    # zone closed a loop of strong settings that no order could build.
    my %account = ( registrar => { accounts => { ours => { type => 'easydns', zones => ['apex.test'] } } } );
    my %conf    = (
        'apex.test'      => { mail          => { relay  => { host => 'edge.apex.test' } } },
        'edge.apex.test' => { openvpnclient => { server => 'vpn.apex.test' } },
        'vpn.apex.test'  => {%account},
    );

    is_deeply( [ Provisioner::Cookbook->named_guests( 'vpn.apex.test', \%conf ) ], [],                                    'the zone of an account is not a guest that the vpn needs' );
    is_deeply( [ Provisioner::Cookbook->upstream_domains( 'apex.test', \%conf ) ], [ 'vpn.apex.test', 'edge.apex.test' ], 'so the apex builds after the guests that it needs, and no loop stops it' );
};

subtest 'a domain whose authority is under a reserved TLD trusts the authority of its API' => sub {
    my $name = 'web.lab.zone.test';
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    authority_conf( $conf, $name, 'ns.zone.test' );

    # An installation that configures guests under the authority, and not the
    # authority itself, holds the certificate without its key.
    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
    my $config = $ENV{TROG_PROVISIONER_CONFIG};
    File::Slurper::Temp::write_text( "$config/fetchcache-ca.crt", "the authority\n" );

    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => { 'ns.zone.test' => '192.0.2.53' }, authority => 'ns.zone.test' );
    my $out    = tempdir( CLEANUP => 1 );
    my @wrote  = fresh('registrar')->generate_files( $out, %common );

    ok( ( grep { $_ eq 'registrar-anchor.crt' } @wrote ), 'the payload carries the authority' );
    is( File::Slurper::read_text("$out/registrar-anchor.crt"), "the authority\n", 'which is the fleet authority' );
    is( File::Slurper::read_text("$config/fetchcache-ca.crt"), "the authority\n", 'and the installation keeps the certificate that it had' );
    is_deeply( [ map { s{\A.*/}{}r } glob("$config/*") ], ['fetchcache-ca.crt'], 'and makes no authority of its own beside it' );
    my $install = 'install -o root -g root -m 0644 registrar-anchor.crt /usr/local/share/ca-certificates/trog-acmeca.crt';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    like( fresh('registrar')->render(%common), qr{^\Q$install\E$}m, 'and the fragment installs it where acmeca installs the same one' );
    unlike( fresh('registrar')->render(%common), qr{--delegate}, 'and under a reserved TLD there is no zone above to delegate from' );
};

subtest 'a domain whose authority is configured here trusts the CA that the authority runs' => sub {
    my $name = 'web.lab.zone.test';
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    authority_conf( $conf, $name, 'ns.zone.test' );
    $conf->redefine( domains => sub { return ( 'ns.zone.test', $name ) } );

    # A scratch configuration: the certificate of the cache of the fleet, and
    # the authority among its own domains, so acmeca issues to it from a root
    # of its own.
    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
    my $config = $ENV{TROG_PROVISIONER_CONFIG};
    File::Slurper::Temp::write_text( "$config/fetchcache-ca.crt", "the authority of the fleet\n" );

    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => { 'ns.zone.test' => '192.0.2.53' }, authority => 'ns.zone.test' );
    my $out    = tempdir( CLEANUP => 1 );
    fresh('registrar')->generate_files( $out, %common );

    ok( -e "$config/acmeca-ca.crt", 'the root of acmeca is made, whether or not the authority was generated first' );
    is( File::Slurper::read_text("$out/registrar-anchor.crt"), File::Slurper::read_text("$config/acmeca-ca.crt"), 'and is what the guest trusts' );
    is( File::Slurper::read_text("$config/fetchcache-ca.crt"), "the authority of the fleet\n",                    'and the certificate of the fleet is left as it was' );
};

subtest 'a domain under a reserved TLD is refused where the installation has no fleet authority' => sub {
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    authority_conf( $conf, 'web.lab.zone.test', 'ns.zone.test' );

    local $ENV{TROG_PROVISIONER_CONFIG} = tempdir( CLEANUP => 1 );
    my $config = $ENV{TROG_PROVISIONER_CONFIG};

    my %common = ( domain => 'web.lab.zone.test', install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => { 'ns.zone.test' => '192.0.2.53' }, authority => 'ns.zone.test' );
    my $error  = exception { fresh('registrar')->generate_files( tempdir( CLEANUP => 1 ), %common ) };

    like( $error, qr/There[ ]is[ ]no[ ]\S+fetchcache-ca\.crt/, 'it says which certificate is missing' );
    is_deeply( [ glob("$config/*") ], [], 'and makes no authority, which signed nothing that the guest talks to' );
};

subtest 'which server holds the zone' => sub {
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    my %configured;
    my %host;
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $configured{$domain} // {} } );
    $conf->redefine( host_of       => sub { my ( undef, $domain ) = @_; return $host{$domain} } );

    my $registrar = Provisioner::Cookbook->load('registrar');
    my $holder    = sub { return $registrar->authority_of(shift) // 'the registrar' };

    # No public registrar holds a zone under a TLD RFC 2606 reserves.
    is( $holder->('a.test'),        'a.test',        'a reserved name is held by the guest itself' );
    is( $holder->('a.example.net'), 'the registrar', 'and a public one by the registrar of type' );

    # A pdns guest can be the authority of other guests while a registrar holds
    # its own name.
    $configured{'ns.example.net'} = { pdns => {}, registrar => { type => 'easydns' } };
    is( $holder->('ns.example.net'), 'the registrar', 'a guest that runs pdns leaves its own name to the registrar' );
    ok( !$registrar->serves_itself('ns.example.net'), 'and does not serve itself' );

    $configured{'b.example.net'} = { pdns => {}, registrar => { type => 'easydns', authority => 'b.example.net' } };
    is( $holder->('b.example.net'), 'b.example.net', 'while one that names itself holds its own zone, whatever registrar it inherits' );

    $configured{'web.c.test'} = { registrar => { authority => 'NS.C.test.' } };
    is( $holder->('web.c.test'), 'ns.c.test', 'an authority holds the zone of a guest that names it, however it is spelled' );

    $configured{'web.d.example.net'} = { pdns => {}, registrar => { authority => 'ns.d.example.net' } };
    is( $holder->('web.d.example.net'), 'ns.d.example.net', 'also of a guest that runs a pdns of its own for other guests' );

    $configured{'e.example.net'} = { registrar => { authority => 'e.example.net' } };
    is( $holder->('e.example.net'), 'e.example.net', 'and a guest can name itself' );
    ok( $registrar->serves_itself('e.example.net'), 'which then serves itself' );
    is( $registrar->delegated_to('e.example.net'), undef, 'and is delegated to nobody' );

    # A domain layered onto another is served by what that guest runs.
    $host{'tenant.example.net'} = 'b.example.net';
    is( $holder->('tenant.example.net'), 'b.example.net', 'a tenant is held by its host, which holds its own zone' );
    ok( $registrar->serves_itself('tenant.example.net'), 'which counts as serving itself' );

    $host{'tenant.c.test'} = 'web.c.test';
    is( $holder->('tenant.c.test'), 'ns.c.test', 'and by the authority that its host names' );
};

subtest 'a guest that serves itself must run a server, as an authority elsewhere must' => sub {
    my %configured = ( 'web.lab.test' => { registrar => { authority => 'ns.test' } } );
    my %host;
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    $conf->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $configured{$domain} // {} } );
    $conf->redefine( host_of       => sub { my ( undef, $domain ) = @_; return $host{$domain} } );

    my %common = ( install_dir => '/opt/domains', admin_user => 'someadmin' );

    # Measured on a scratch guest: a pdns of its own made its recursor answer
    # for its zone, nostubresolver bypassed the route to the authority, and the
    # name of the API of the authority did not resolve.
    foreach my $domain ( $DOMAIN, 'web.lab.test' ) {
        my %required = fresh('registrar')->required_recipes( %common, domain => $domain );
        ok( !exists $required{pdns},   "$domain gets no pdns from its registrar" );
        ok( exists $required{lexicon}, 'but gets lexicon, which publishes the records' );
    }

    my %enrich = ( %common, domain => $DOMAIN, ipmap => { 'ns.test' => '192.0.2.53' } );
    is(
        exception { fresh('registrar')->enrich(%enrich) },
        "$DOMAIN is the authority of its registrar, but runs no pdns.  Add pdns to $DOMAIN.\n",
        'a reserved name that runs no pdns is refused, and told to add it'
    );
    is(
        exception { fresh('registrar')->enrich( %enrich, domain => 'web.lab.test' ) },
        "web.lab.test names ns.test as the authority of its registrar, but ns.test runs no pdns in this installation.\n",
        'as is a guest whose authority runs none'
    );

    $configured{$DOMAIN} = { pdns => {} };
    is( exception { fresh('registrar')->enrich(%enrich) }, undef, 'and one that runs pdns is not' );

    # A tenant holds its zone on the machine of its host.
    $host{'tenant.test'} = $DOMAIN;
    is( exception { fresh('registrar')->enrich( %enrich, domain => 'tenant.test' ) }, undef, 'nor is a tenant whose host runs pdns' );
    delete $configured{$DOMAIN};
    is(
        exception { fresh('registrar')->enrich( %enrich, domain => 'tenant.test' ) },
        "tenant.test is on $DOMAIN, which is the authority of its registrar, but $DOMAIN runs no pdns.  Add pdns to $DOMAIN.\n",
        'and a tenant whose host runs none is told to add it to the host'
    );

    # lexicon walks the zone through the system resolver for --resolve-zone-name,
    # and step-ca validates dns-01 through it too.  On the stub the guest cannot
    # resolve its own zone.
    my %server = fresh('pdns')->required_recipes( %common, domain => $DOMAIN );
    ok( exists $server{nostubresolver}, 'and the server brings a resolver that can see the zone' );
};

subtest 'a domain that no server holds is refused' => sub {
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    $conf->redefine( domain_config => sub { return {} } );
    $conf->redefine( host_of       => sub { return } );

    like(
        exception { Provisioner::Cookbook->load('registrar')->credentials_for( domain => 'a.example.net' ) },
        qr/no[ ]type[ ]for[ ]a[.]example[.]net/,
        'naming the domain, rather than rendering a hook that cannot run'
    );
    like(
        exception { fresh('registrar')->validate( domain => 'a.example.net', install_dir => '/bogus', admin_user => 'someadmin' ) },
        qr/no[ ]type/,
        'and the registrar itself refuses to build it'
    );
};

subtest 'a domain that nothing holds can be built at a terminal, with its zone left to the operator' => sub {
    my $configured = {};
    my $conf       = Test::MockModule->new('Provisioner::Cookbook');
    $conf->redefine( domain_config => sub { return $configured } );
    $conf->redefine( host_of       => sub { return } );
    my @recorded;
    $conf->redefine( record_setting => sub { my ( undef, @args ) = @_; @recorded = @args; $configured = { registrar => { unmanaged => 1 } }; return '/bogus/recipes.d/a.example.net.yaml' } );

    my $utils = Test::MockModule->new('Trog::Utils');
    my ( $asked, $answer );
    $utils->redefine( prompt => sub { $asked = shift; return $answer } );

    my $registrar = Provisioner::Cookbook->load('registrar');
    my $unmanaged = sub {
        my ( undef, $got ) = capture_stdout { $registrar->unmanaged('a.example.net') };
        return $got;
    };

    $utils->redefine( interactive => sub { 0 } );
    like( exception { $unmanaged->() }, qr/set[ ]unmanaged[ ]in[ ]the[ ]registrar[ ]block/, 'with nobody to ask, the refusal says how to build it anyway' );
    is( $asked, undef, 'and asks nothing' );

    $utils->redefine( interactive => sub { 1 } );
    $answer = 'n';
    like( exception { $unmanaged->() }, qr/a[.]example[.]net[ ]was[ ]not[ ]built/,         'at a terminal, it asks, and a no stops the build' );
    like( $asked,                       qr/Build[ ]a[.]example[.]net[ ]with[ ]its[ ]zone/, 'naming the domain in the question' );
    is_deeply( \@recorded, [], 'and writes nothing' );

    $answer = 'y';
    is( $unmanaged->(), 1, 'a yes builds it unmanaged' );
    is_deeply( \@recorded, [qw{a.example.net registrar unmanaged 1}], 'and writes that into the file of the domain' );

    $asked = undef;
    is( $unmanaged->(), 1,     'so the next caller gets the same answer' );
    is( $asked,         undef, 'without a second question' );
};

subtest 'a domain that something holds is not asked about' => sub {
    my $configured;
    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    $conf->redefine( domain_config => sub { return $configured } );
    $conf->redefine( host_of       => sub { return } );

    my $utils = Test::MockModule->new('Trog::Utils');
    $utils->redefine( interactive => sub { 1 } );
    $utils->redefine( prompt      => sub { die "asked\n" } );

    my $registrar = Provisioner::Cookbook->load('registrar');
    my %held_by   = (
        'a provider'   => { registrar => { type      => 'easydns' } },
        'an account'   => { registrar => { accounts  => { ours => { type => 'easydns', zones => ['example.net'] } } } },
        'an authority' => { registrar => { authority => 'ns.example.net' } },
        'its own pdns' => { registrar => { authority => 'a.example.net' }, pdns => {} },
    );
    foreach my $by ( sort keys %held_by ) {
        $configured = $held_by{$by};
        is( $registrar->unmanaged('a.example.net'), 0, "where $by holds the zone" );
    }
};

subtest 'each recipe that is handed the names declares them' => sub {
    foreach my $recipe (qw{registrar letsencrypt}) {
        my %schema = Provisioner::Cookbook->load($recipe)->schema;
        is( $schema{properties}{hostnames}{type}, 'array', "$recipe has the hostnames option" );
    }

    # The schema refuses a key that nothing declares, so a recipe that
    # is handed no names must not declare them.
    my %nginx = Provisioner::Cookbook->load('nginx')->schema;
    ok( !exists $nginx{properties}{hostnames}, 'and a recipe that is handed none does not' );
};

# What the registrar publishes.  The configuration is mocked, because the
# configuration says which server holds the zone.
sub publishing {
    my ( $name, $configured, %opts ) = @_;

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { return $configured } );
    $cookbook->redefine( host_of       => sub { return } );

    my $recipe = fresh($name);
    my %common = ( install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/root/bin', %{ $configured->{$name} // {} } );
    return ( { $recipe->validate( %common, %opts ) }, fresh($name)->render( %common, %opts ) );
}

my $PUBLIC    = 'pub.example.net';                                                                                                         ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $REGISTRAR = { registrar => { type => 'easydns' } };
my %ON_PUBLIC = ( domain => $PUBLIC, main_ip => '192.0.2.50', aliases => { $PUBLIC => ["alt.$PUBLIC"] }, hostnames => ["www.$PUBLIC"] );

subtest 'the registrar publishes the records of the domain' => sub {
    my ( $opts, $fragment ) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC );

    is( $opts->{publish_records}, 1, 'into the zone that a registrar holds' );
    my $queued = qr/queue_postrun_task[ ]\S+publish_dns_records[ ]/;
    like( $fragment, qr/${queued}--records[ ]\S+[ ]\Q$PUBLIC\E[ ]192[.]0[.]2[.]50[ ]/, 'in the postrun, with the address the guest was built with' );
    like( $fragment, qr/[ ]alt[.]\Q$PUBLIC\E[ ]www[.]\Q$PUBLIC\E$/m,                   'and each name: the configured aliases and the names that recipes handed over, sorted' );
    unlike( $fragment, qr/--addressed[ ]ns1/, 'and no nameserver, because the registrar has its own' );

    # Through the shortcut, which points at the pdns of the guest, and not at
    # the registrar that the guest inherits.
    my ($own) = publishing( 'registrar', { %$REGISTRAR, pdns => { api_key => 'k' } }, %ON_PUBLIC );
    is( $own->{publish_records}, 1, 'and into the zone that the pdns of the guest holds' );
    ok( !exists $own->{authority}, 'which is no authority of its own, so nothing is delegated' );

    my ($reserved) = publishing( 'registrar', { pdns => {} }, %ON_PUBLIC, domain => $DOMAIN, aliases => {}, hostnames => [] );
    is( $reserved->{publish_records}, 1, 'and for a name under a reserved TLD, which only the guest can serve' );
};

subtest 'the internal name is an A record at the address of the guest, and not of the relay' => sub {
    my $relay = '192.0.2.99';                                                             ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my %given = ( %ON_PUBLIC, address => $relay, internal_name => "internal.$PUBLIC" );
    my ( $opts, $fragment ) = publishing( 'registrar', $REGISTRAR, %given );

    my ($record) = grep { $_->{name} eq "internal.$PUBLIC" } @{ $opts->{zone_records} };
    is_deeply( $record, { type => 'A', name => "internal.$PUBLIC", content => '192.0.2.50', match => q{} }, 'the record holds main_ip, though the public names hold the address of the relay' );
    like( $fragment, qr/\Q$PUBLIC\E[ ]\Q$relay\E[ ]/,              'while the public names go to the relay' );
    like( $fragment, qr{publish_dns_records[ ]--records[ ]\S+[ ]}, 'and the record reaches the publisher in the file of records' );

    my $a_records = sub {
        my ($published) = @_;
        return [ grep { $_->{type} eq 'A' } @{ $published->{zone_records} } ];
    };
    my ($none) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC );
    is_deeply( $a_records->($none), [], 'a guest that is given no internal name publishes none' );

    my ($noaddress) = publishing( 'registrar', $REGISTRAR, %given, main_ip => undef );
    is_deeply( $a_records->($noaddress), [], 'and there is no internal name to publish before the guest has an address' );

    my ( $unmanaged, $by_hand ) = publishing( 'registrar', { registrar => { unmanaged => 1 } }, %given );
    ok( $unmanaged->{unmanaged}, 'where nothing writes the zone' );
    my $make = qr/make[ ]this[ ]record[ ]by[ ]hand:/;
    like( $by_hand, qr/$make[ ]internal[.]\Q$PUBLIC\E[ ]A[ ]192[.]0[.]2[.]50/, 'the run says which record the operator has to make' );
    unlike( $by_hand, qr/publish_dns_records/, 'and publishes nothing' );

    my $err = exception { publishing( 'registrar', $REGISTRAR, %given, internal_name => 'guest.customer.test' ) };
    like( $err, qr/internal_name .* guest[.]customer[.]test/sx, 'a name outside the zone of the domain is refused, because the domain writes only its own names' );
};

subtest 'the address of the A record' => sub {
    my ($allocated) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, main_ip => undef );
    is( $allocated->{publish_records}, 0, 'nothing is published where the hypervisor allocates the address' );

    my ( undef, $fragment ) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, address => '203.0.113.7' );
    like( $fragment, qr/\Q$PUBLIC\E[ ]203[.]0[.]113[.]7[ ]/, 'an address that the domain names replaces the one it was built with' );
    unlike( $fragment, qr/192[.]0[.]2[.]50/, 'which is not published' );

    my ($named) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, main_ip => undef, address => '203.0.113.7' );
    is( $named->{publish_records}, 1, 'and a guest whose address the hypervisor allocates publishes one that the domain names' );

    ok( exception { publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, address => "gateway.$PUBLIC" ) }, 'an address that is not IPv4 is refused' );
};

my %ACCOUNTS = (
    customer => { type => 'route53', user => 'zone-user',  key   => 'zone-key', zones => ['customer.test'] },
    deep     => { type => 'easydns', key  => 'deep-key',   zones => ['deep.customer.test'] },
    unused   => { type => 'easydns', key  => 'unused-key', zones => ['unused.test'] },
);

subtest 'the target of an MX holds the address, and is no alias' => sub {
    my %mail = ( %ON_PUBLIC, hostnames => [ "www.$PUBLIC", "mail.$PUBLIC", "autodiscover.$PUBLIC" ], modules => [qw{registrar mail}] );
    my ( $opts, $fragment ) = publishing( 'registrar', $REGISTRAR, %mail );

    is_deeply( $opts->{address_names},  [ "autodiscover.$PUBLIC", "mail.$PUBLIC" ], 'the names that SRV and MX records of mail target' );
    is_deeply( $opts->{domain_aliases}, [ "alt.$PUBLIC",          "www.$PUBLIC" ],  'and neither is among the aliases' );
    my $addressed = join q{[ ]}, map { "--addressed[ ]\Q$_.$PUBLIC\E" } qw{autodiscover mail};
    my $records   = qr/\Q$PUBLIC\E[ ]192[.]0[.]2[.]50[ ]alt[.]/;
    like( $fragment, qr/publish_dns_records[ ]--records[ ]\S+[ ]$addressed[ ]$records/, 'so the publisher gives it an A record at the address of the domain' );

    my ($plain) = publishing( 'registrar', $REGISTRAR, %mail, modules => ['registrar'] );
    is_deeply( $plain->{address_names}, [], 'a guest that runs no mail has no such name' );
    ok( ( grep { $_ eq "mail.$PUBLIC" } @{ $plain->{domain_aliases} } ), 'and the same name, handed over by another recipe, stays an alias' );
};

subtest 'the records of mail go to the publisher in a file of their own' => sub {
    my %mail = ( %ON_PUBLIC, hostnames => ["mail.$PUBLIC"], modules => [qw{registrar mail}] );
    my ( $opts, $fragment ) = publishing( 'registrar', $REGISTRAR, %mail );

    my %by = map { ( "$_->{type} $_->{name}" . ( $_->{type} eq 'TXT' ? " $_->{match}" : q{} ) => $_ ) } @{ $opts->{zone_records} };
    is( $by{"MX $PUBLIC"}{content},                    "10 mail.$PUBLIC.",      'the MX names the mail server, with its priority' );
    is( $by{"TXT $PUBLIC v=spf1"}{content},            'v=spf1 +a +mx -all',    'the SPF policy is a record of mail, matched by its start' );
    is( $by{"SRV _submissions._tcp.$PUBLIC"}{content}, "0 0 465 mail.$PUBLIC.", 'and each port of a mail client has its SRV' );

    my $installed = qr{/etc/provisioner/records/\Q$PUBLIC\E[.]json};
    like( $fragment, qr{^install[ ].*registrar-records[.]json[ ]$installed$}m, 'the fragment installs the file' );
    like( $fragment, qr{publish_dns_records[ ]--records[ ]$installed[ ]},      'and hands it to the publisher' );

    my $out      = tempdir( CLEANUP => 1 );
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { return $REGISTRAR } );
    $cookbook->redefine( host_of       => sub { return } );
    my @written = fresh('registrar')->generate_files( $out, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/root/bin', %{ $REGISTRAR->{registrar} }, %mail );
    ok( ( grep { $_ eq 'registrar-records.json' } @written ), 'generate_files says that it wrote the file' );
    my $written = Cpanel::JSON::XS::decode_json( File::Slurper::read_binary("$out/registrar-records.json") );
    is_deeply( $written, $opts->{zone_records}, 'which holds the records, as the publisher reads them' );

    my ($plain) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, modules => ['registrar'] );
    is_deeply( [ map { "$_->{type} $_->{name}" } @{ $plain->{zone_records} } ], ["TXT $PUBLIC"], 'a guest that runs no mail has none of them but its SPF record' );
};

subtest 'every guest publishes an SPF record at its name, for the mail that it sends as root' => sub {
    my $spf = sub {
        my ($opts) = @_;
        return [ grep { $_->{type} eq 'TXT' && index( $_->{content}, 'v=spf1' ) == 0 } @{ $opts->{zone_records} } ];
    };

    my ( $plain, $fragment ) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, modules => ['registrar'] );
    is_deeply( $spf->($plain), [ { type => 'TXT', name => $PUBLIC, content => 'v=spf1 a -all', match => 'v=spf1' } ], 'it passes the address of the A record, and replaces any SPF record there' );
    my $file = qr{/etc/provisioner/records/\Q$PUBLIC\E[.]json};
    like( $fragment, qr{publish_dns_records[ ]--records[ ]$file[ ]}, 'and goes to the publisher in the file of records' );

    my $elsewhere = 'v=spf1 a include:_spf.mail.test.test ~all';
    my ($custom) = publishing( 'registrar', { registrar => { type => 'easydns', spf => $elsewhere } }, %ON_PUBLIC, modules => ['registrar'] );
    is_deeply( [ map { $_->{content} } @{ $spf->($custom) } ], [$elsewhere], 'a domain whose mail also comes from elsewhere names its own record in place of it' );

    my ($mail) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, hostnames => ["mail.$PUBLIC"], modules => [qw{registrar mail}] );
    is_deeply( [ map { $_->{content} } @{ $spf->($mail) } ], ['v=spf1 +a +mx -all'], 'a recipe that publishes its own SPF record owns the policy, and the domain gets no second one' );

    my ($unaddressed) = publishing( 'registrar', $REGISTRAR, %ON_PUBLIC, main_ip => undef, modules => ['registrar'] );
    is_deeply( $spf->($unaddressed), [], 'there is no record before the domain has an address for its A record' );

    my ( undef, $by_hand ) = publishing( 'registrar', { registrar => { unmanaged => 1 } }, %ON_PUBLIC, modules => ['registrar'] );
    my $make = qr/make[ ]this[ ]record[ ]by[ ]hand:/;
    like( $by_hand, qr/$make[ ]\Q$PUBLIC\E[ ]TXT[ ]"v=spf1[ ]a[ ]-all"/, 'where nothing writes the zone, the run says which record to make' );

    foreach my $bad ( 'include:_spf.mail.test.test ~all', q{v=spf1 a -all'; touch /bogus; '}, 'v=spf1  a -all' ) {
        ok( exception { publishing( 'registrar', { registrar => { type => 'easydns', spf => $bad } }, %ON_PUBLIC ) }, "the record $bad is refused" );
    }
};

# The guest test of the records, run against a fake shortcut that lists what
# the provider holds.  lexicon lists a record of easyDNS as its host, a dot and
# the zone, and easyDNS keeps the apex as an empty host or as "@".
sub guest_test_against {
    my ( $opts, @rows ) = @_;

    my $dir = tempdir( CLEANUP => 1 );
    foreach my $type (qw{A CNAME MX SRV TXT}) {
        File::Slurper::Temp::write_binary( "$dir/rows-$type.json", Cpanel::JSON::XS::encode_json( [ grep { $_->{type} eq $type } @rows ] ) );
    }
    File::Slurper::Temp::write_text( "$dir/$PUBLIC", qq{#!/bin/sh\nexec cat "$dir/rows-\$2.json"\n} );
    chmod 0700, "$dir/$PUBLIC" or die "chmod: $!";

    my $test = fresh('registrar')->render_raw( 'tests/registrar.tt', %$opts );
    $test =~ s{/opt/lexicon/}{$dir/}g;
    File::Slurper::Temp::write_text( "$dir/registrar.t", $test );
    my $tap;
    IPC::Run3::run3( [ $^X, "$dir/registrar.t" ], \undef, \$tap, \undef );
    return $tap;
}

subtest 'the guest test finds a record at the apex, however the provider spells the apex' => sub {
    my %mail = ( %ON_PUBLIC, hostnames => [ "www.$PUBLIC", "mail.$PUBLIC", "autodiscover.$PUBLIC" ], modules => [qw{registrar mail}] );
    my ($opts) = publishing( 'registrar', $REGISTRAR, %mail );

    my $row = sub {
        my ( $apex, $type, $name, $content ) = @_;
        return { type => $type, name => ( $name eq $PUBLIC ? "$apex$PUBLIC" : $name ), content => $content, id => "$type $name $content" };
    };
    my @names = (
        ( map { [ 'A',     $_, $opts->{address} ] } $PUBLIC, @{ $opts->{address_names} } ),
        ( map { [ 'CNAME', $_, $PUBLIC ] } @{ $opts->{domain_aliases} } ),
        ( map { [ @{$_}{qw(type name content)} ] } @{ $opts->{zone_records} } ),
    );

    foreach my $apex ( q{.}, '@.' ) {
        my $tap = guest_test_against( $opts, map { local ($_) = $_; $row->( $apex, @$_ ) } @names );
        unlike( $tap, qr/^\s*not[ ]ok/m, "every check passes, with the apex listed as ${apex}DOMAIN" ) or diag $tap;
        like( $tap, qr/^\s*ok[ ]\d+[ ]-[ ]MX[ ]\Q$PUBLIC\E[ ]holds[ ]10[ ]mail/m, 'the MX of the apex among them' );
    }

    # As the zone was after a build that could not find the apex in the list:
    # its own records beside those of an older server.
    my @older  = ( $row->( '@.', 'A', $PUBLIC, '198.51.100.9' ), $row->( '@.', 'TXT', $PUBLIC, 'v=spf1 +mx ~all' ) );
    my $tap    = guest_test_against( $opts, @older, map { local ($_) = $_; $row->( q{.}, @$_ ) } @names );
    my $failed = qr/^\s*not[ ]ok[ ]\d+[ ]-[ ]and[ ]no[ ]other[ ]/m;
    like( $tap, qr/${failed}address/,                           'a second address of the domain fails' );
    like( $tap, qr/${failed}TXT[ ]at[ ]\Q$PUBLIC\E[ ].*v=spf1/, 'and so does a second SPF' );
};

subtest 'each zone that an account lists gets the credentials of that account' => sub {
    my $registrar = Provisioner::Cookbook->load('registrar');
    my %zones     = $registrar->account_zones( accounts => \%ACCOUNTS );

    is_deeply( [ sort keys %zones ],    [qw{customer.test deep.customer.test unused.test}],            'every zone of every account' );
    is_deeply( $zones{'customer.test'}, { type => 'route53', user => 'zone-user', key => 'zone-key' }, 'with the type, user and key of its account' );

    my $twice = exception { $registrar->account_zones( accounts => { %ACCOUNTS, again => { type => 'easydns', zones => ['customer.test'] } } ) };
    like( $twice, qr/accounts[ ]again[ ]and[ ]customer[ ]/, 'a zone that two accounts list is refused, by both names' );
    like( $twice, qr/the[ ]zone[ ]customer[.]test/,         'and the name of the zone' );
};

subtest 'a domain in a zone of an account writes its own zone with that account' => sub {
    my $registrar = Provisioner::Cookbook->load('registrar');
    my %conf      = ( accounts    => \%ACCOUNTS );
    my %top       = ( %conf, type => 'easydns', key => 'top-key' );
    my $key       = sub { my ( $sub, %opts ) = @_; return { $registrar->$sub(%opts) }->{key} };

    is_deeply(
        { $registrar->domain_credentials( %conf, domain => 'web.customer.test' ) },
        { type => 'route53', user => 'zone-user', key => 'zone-key', opts => q{}, extra => [] },
        'a domain under a zone of an account gets that account, with no type of its own'
    );
    is( $key->( domain_credentials => %conf, domain => 'customer.test' ),        'zone-key', 'and so does the apex of the zone' );
    is( $key->( domain_credentials => %conf, domain => 'a.deep.customer.test' ), 'deep-key', 'where two zones hold it, the longer one does' );
    is( $key->( domain_credentials => %top,  domain => 'web.customer.test' ),    'zone-key', 'the account comes before the type of the registrar' );
    is( $key->( domain_credentials => %top,  domain => 'web.xcustomer.test' ),   'top-key',  'which a domain in no listed zone uses' );
    like( exception { $registrar->domain_credentials( %conf, domain => 'web.xcustomer.test' ) }, qr/List[ ]its[ ]zone[ ]under[ ]an[ ]account/, 'and with neither, the refusal says how to give it one' );

    is( $key->( parent_credentials => %conf, domain => 'lab.deep.customer.test' ), 'deep-key', 'the zone above a delegated domain is the zone of the account that holds it' );
    is( $key->( parent_credentials => %top,  domain => 'deep.customer.test' ),     'zone-key', 'and not a zone that is the domain itself' );

    # Outside a reserved TLD, where a guest with no authority holds no zone of its own.
    my %public = ( %ACCOUNTS, ours => { type => 'easydns', key => 'ours-key', zones => ['example.net'] } );
    my %opts   = fresh('registrar')->validate( domain => $PUBLIC, accounts => \%public, install_dir => '/bogus', admin_user => 'someadmin' );
    is( $opts{domain}, $PUBLIC, 'the registrar builds a domain that has only accounts' );
};

subtest 'an unmanaged domain publishes nothing' => sub {
    my ( $opts, $fragment ) = publishing( 'registrar', { registrar => { unmanaged => 1, accounts => \%ACCOUNTS } }, %ON_PUBLIC, modules => [qw{registrar mail}] );

    is( $opts->{unmanaged}, 1, 'it builds with no provider for its own zone' );
    unlike( $fragment, qr/queue_postrun_task[ ]\S+publish_dns_records[ ]/, 'and nothing is queued for its zone' );
    ok(
        !grep( { $_ eq 'registrar-records.json' } fresh('registrar')->generate_files( tempdir( CLEANUP => 1 ), %ON_PUBLIC, domain => $PUBLIC, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/root/bin', unmanaged => 1, modules => [qw{registrar mail}] ) ),
        'nor are its records written for a publisher'
    );

    my $conf = Test::MockModule->new('Provisioner::Cookbook');
    authority_conf( $conf, 'web.lab.example.net', 'ns.example.net' );
    like(
        exception { fresh('registrar')->validate( domain => 'web.lab.example.net', install_dir => '/bogus', admin_user => 'someadmin', ipmap => { 'ns.example.net' => '192.0.2.53' }, authority => 'ns.example.net', unmanaged => 1 ) },
        qr/but[ ]ns[.]example[.]net[ ]holds[ ]its[ ]zone/,
        'and unmanaged is refused where a server of the installation writes the zone'
    );
};

subtest 'a domain in a zone that an authority holds writes its own names there, through its own wrapper' => sub {
    my $zone   = 'customer.example.org';
    my $name   = "web.$zone";
    my %served = ( domain => $name, aliases => { $name => [ "alt.$name", 'elsewhere.test.test' ] }, hostnames => ["www.$name"] );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { return { registrar => { accounts => { ours => { authority => 'NS.example.net', zones => [ uc $zone ] } } } } } );
    $cookbook->redefine( host_of       => sub { return } );
    $cookbook->redefine( globals       => sub { return { internal_name => "internal.$name" } } );

    my %creds = fresh('registrar')->credentials_for( domain => $name );
    is( $creds{type},     'powerdns',                 'its own wrapper writes through the pdns of the authority' );
    is( $creds{key_file}, "/etc/lexicon/$name.token", 'with a token of the domain, which no other domain of the guest shares' );
    is( $creds{zone},     $zone,                      'in the zone that the authority holds' );
    is_deeply( $creds{extra}, [ { key => 'PDNS_SERVER', value => 'https://dnsapi.ns.example.net' } ], 'at the API proxy of the authority' );

    my @grants = fresh('registrar')->grants( $name, %served );
    is_deeply( \@grants, [ { recipe => 'pdns', guest => 'ns.example.net', client => $name, zones => [$zone] } ], 'the authority grants it the zone that holds it' );
    my @names = ( "alt.$name", "internal.$name", $name, "www.$name" );
    is_deeply( { fresh('registrar')->grant_terms( $grants[0], %served ) }, { names => { $zone => \@names } }, 'for the domain, its internal name, and each name that it serves in that zone' );

    # The pdns guest allows the client from its address before it issues the
    # token.  See "The API proxy" in Provisioner::Recipe::pdns.
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( guest_address => sub ($domain) { return ( $domain, $domain eq $name ? '192.0.2.21' : undef ) } );
    is_deeply( { fresh('registrar')->grant_terms( $grants[0], %served ) }, { address => '192.0.2.21', names => { $zone => \@names } }, 'and the address of its guest, which the vhost of the API allows' );
    is_deeply( { fresh('registrar')->grant_terms( { %{ $grants[0] }, zones => undef }, %served ) }, { address => '192.0.2.21' }, 'also for a grant of the zone of the domain itself, which has no names' );
    is_deeply( { fresh('registrar')->grant_terms( { %{ $grants[0] }, client => 'nowhere.test.test' }, %served ) }->{address}, undef, 'and no address for a guest that the pool gave none' );

    my %secrets = fresh('registrar')->granted_secrets( $name, %served );
    is_deeply( [ keys %secrets ], ["/etc/lexicon/$name.token"], 'the token goes where its wrapper reads it' );
    is( $secrets{"/etc/lexicon/$name.token"}{issue}{command}, "/root/bin/pdns_client allow $name 192.0.2.21 && /root/bin/pdns_client grant $zone $name @names", 'and the authority allows its address, then issues it for those names' );
};

subtest 'a zone of an account wins over the default of a reserved TLD, and the domain reaches its authority' => sub {
    my $zone      = 'customer.test';                                             ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $name      = "web.$zone";                                                 ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $authority = 'ns.zone.test';                                              ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my %accounts  = ( ours => { authority => $authority, zones => [$zone] } );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( domain_config => sub { my ( undef, $domain ) = @_; return { ( $domain eq $authority ? ( pdns => {} ) : () ), registrar => { accounts => \%accounts } } } );
    $cookbook->redefine( host_of       => sub { return } );
    $cookbook->redefine( globals       => sub { return { internal_name => "internal.$name" } } );

    my $registrar = fresh('registrar');
    is( $registrar->authority_of($name),      undef,      'no server holds the zone of the domain itself, though it is under a reserved TLD' );
    is( $registrar->delegated_to($name),      undef,      'so it is delegated to none' );
    is( $registrar->serves_itself($name),     0,          'and does not hold its own zone' );
    is( $registrar->authority_of($authority), $authority, 'while the authority, in no zone of an account, holds its own' );
    is( $registrar->unmanaged($name),         0,          'the zone of the domain is written' );

    my %creds = $registrar->credentials_for( domain => $name );
    is( $creds{key_file}, "/etc/lexicon/$name.token", 'with a token of the domain' );
    is( $creds{zone},     $zone,                      'in the zone of the account' );
    is_deeply( [ $registrar->grants($name) ],                                                          [ { recipe => 'pdns', guest => $authority, client => $name, zones => [$zone] } ], 'which the authority grants it' );
    is_deeply( [ map { "$_->{guest} @{ $_->{uses} }" } $registrar->account_reliance( $name, undef ) ], ["$authority address service zone"],                                              'and the domain relies on the authority' );

    my $shortcut = fresh('lexicon')->render_file( 'files/lexicon.shortcut.sh.tt', domain => $name, install_dir => '/bogus', admin_user => 'someadmin' );
    my $lexicon  = qr{^lexicon[ ]--resolve-zone-name[ ]powerdns[ ]}m;
    like( $shortcut, qr{$lexicon\$COMMAND[ ]\Q$zone\E[ ]}m, 'the shortcut writes into the zone of the account, and not one that lexicon guesses from the name' );

    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => { $authority => '192.0.2.53' }, accounts => \%accounts );
    my %opts   = fresh('registrar')->validate(%common);
    is( $opts{authority},         $authority,                  'the guest knows the authority' );
    is( $opts{authority_address}, '192.0.2.53',                'and asks it at its address' );
    is( $opts{routing_domains},   "~$name ~$zone ~$authority", 'for the zone of the account, and the zone of the authority, where the API is' );
    is( $opts{fleet_anchor},      1,                           'and trusts the CA of an authority under a reserved TLD' );
    ok( !$opts{upstream}, 'and delegates nothing, because the zone of the account is not its own' );
    is_deeply( { fresh('registrar')->resolver_files(%common) }, { 'registrar-resolved.conf' => 'trog-authority.conf' }, 'the resolver target installs the drop-in' );
    like( fresh('registrar')->render_file( 'files/registrar.resolved.tt', %common ), qr/^Domains=~\Q$name\E[ ]~\Q$zone\E[ ]~\Q$authority\E$/m, 'which routes those zones to the authority, and the domain, which its link names as well' );

    like( exception { fresh('registrar')->validate( %common, ipmap => {} ) }, qr/no[ ]address[ ]to[ ]ask[ ]it[ ]at/, 'an authority with no address is refused' );
    my %twice = ( %accounts, theirs => { type => 'easydns', zones => [$zone] } );
    like( exception { fresh('registrar')->validate( %common, accounts => \%twice ) }, qr/both[ ]list[ ]the[ ]zone/, 'and so are accounts that list one zone twice, which stop a build' );

    $cookbook->redefine( domain_config => sub { my ( undef, $domain ) = @_; return { ( $domain eq $authority ? ( pdns => { secondary_of => 'primary.zone.test' } ) : () ), registrar => { accounts => \%accounts } } } );
    like( exception { fresh('registrar')->validate(%common) }, qr/is[ ]a[ ]secondary[ ]of[ ]primary[.]zone[.]test/, 'and so is an authority that is a secondary, whose zones are written on its primary' );
};

subtest 'a domain delegated in a zone of an account writes its NS records with a token that the authority of the account issues' => sub {
    my $zone      = 'customer.example.net';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $name      = "lab.$zone";               ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $authority = 'ns.zone.test';
    my %accounts  = ( ours  => { authority => $authority, zones => [$zone] } );
    my %own       = ( $name => $name );

    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine(
        domain_config => sub {
            my ( undef, $domain ) = @_;
            my $pdns = $domain eq $authority || ( $own{$domain} // q{} ) eq $domain;
            return { ( $pdns ? ( pdns => {} ) : () ), registrar => { accounts => \%accounts, ( $own{$domain} ? ( authority => $own{$domain} ) : () ) } };
        }
    );
    $cookbook->redefine( host_of => sub { return } );
    $cookbook->redefine( domains => sub { return ( $authority, sort keys %own ) } );

    my $registrar = fresh('registrar');
    is_deeply( [ $registrar->upstream_authority($name) ],      [ $authority, $zone ], 'a domain that holds its own zone under a zone of an account writes its delegation on the authority of the account' );
    is_deeply( [ $registrar->upstream_authority($authority) ], [],                    'and the authority, under a reserved TLD, delegates nothing' );

    my $grant = { recipe => 'pdns', guest => $authority, client => $name, zones => [$zone], delegation => 1 };
    is_deeply( [ $registrar->grants($name) ], [$grant], 'the authority grants it a token for the delegation, and nothing for its own zone, which it holds' );
    my %terms = $registrar->grant_terms($grant);
    is_deeply( \%terms, { names => { $zone => ["ns1.$name"] } }, 'for its ns1 as well, which is inside its zone and needs glue' );

    my $pdns    = Provisioner::Cookbook->load('pdns');
    my $token   = "/etc/lexicon/$name.upstream.token";
    my %secrets = $pdns->issue_grant( $grant, %terms );
    is_deeply( [ keys %secrets ], [$token], 'the token goes where the shortcut of the zone above reads it, apart from the token of its own zone' );
    my $delegate = qr{/pdns_client[ ]delegate[ ]\Q$zone\E[ ]};
    like( $secrets{$token}{issue}{command}, qr{$delegate\Q$name\E[ ]ns1[.]\Q$name\E\z}, 'and the authority issues it for the NS records of the domain and the glue of ns1 alone' );
    is( $secrets{$token}{issue}{guest}, $authority, 'on the authority' );
    like( { $pdns->revoke_grant($grant) }->{command}, qr{/pdns_client[ ]revoke[ ]\Q$zone\E[ ]\Q$name\E\z}, 'and bin/destroy revokes it there' );

    # The domain calls the API of the authority with that token, so the vhost
    # there must allow its address.  See "The API proxy" in
    # Provisioner::Recipe::pdns.
    my $pool = Test::MockModule->new('Provisioner::IPPool');
    $pool->redefine( guest_address => sub ($domain) { return ( $domain, $domain eq $name ? '192.0.2.6' : undef ) } );
    my %allowed = $registrar->grant_terms($grant);
    is( $allowed{address}, '192.0.2.6', 'the terms of the delegation have the address of its guest too' );
    my $address = qr{192[.]0[.]2[.]6};
    my $allow   = qr{\A\S*/pdns_client[ ]allow[ ]\Q$name\E[ ]$address[ ]&&[ ]};
    like( { $pdns->issue_grant( $grant, %allowed ) }->{$token}{issue}{command}, qr{$allow\S*$delegate},'and the vhost of the authority allows it before the authority issues the token' );
    like( { $pdns->revoke_grant($grant) }->{command}, qr{\A\S*/pdns_client[ ]disallow[ ]\Q$name\E[ ];}, 'and bin/destroy takes the address back first' );
    $pool->unmock('guest_address');

    my %common = ( domain => $name, install_dir => '/bogus', admin_user => 'someadmin', script_dir => '/bogus/bin', main_ip => '192.0.2.6', ipmap => { $name => '192.0.2.6', $authority => '192.0.2.53' }, accounts => \%accounts, authority => $name );
    my %opts   = fresh('registrar')->validate(%common);
    is( $opts{upstream}{key_file},        $token,                      'the shortcut of the zone above reads that token' );
    is( $opts{upstream}{zone},            $zone,                       'and writes the zone of the account' );
    is( $opts{upstream}{extra}[0]{value}, "https://dnsapi.$authority", 'through the API of the authority' );
    is( $opts{upstream_authority},        $authority,                  'the guest knows the authority of the zone above' );
    is( $opts{fleet_anchor},              1,                           'and trusts the CA of an authority under a reserved TLD' );
    ok( !exists $opts{routing_domains}, 'and its own recursor, not a drop-in, asks the authority for the zone above' );

    is_deeply(
        [ map { "$_->{guest} @{ $_->{uses} }" } $registrar->relies_on( $name, undef, authority => $name ) ],
        ["$authority address service zone"],
        'the domain relies on the authority, which is built first, and refuses to go while the delegation is there'
    );
    is_deeply( [ map { "$_->{guest} $_->{weak} @{ $_->{uses} }" } $pdns->relies_on( $authority, undef ) ], ["$name 1 address"], 'and the authority lets it call the API from its address' );

    # A domain whose zone the authority holds as well asks it for both.
    my $web = "web.$zone";
    $own{$web} = $authority;
    is_deeply( [ $registrar->grants($web) ], [ { recipe => 'pdns', guest => $authority, client => $web }, { %$grant, client => $web } ], 'a domain whose zone the authority holds gets the token of its zone and the token of its delegation' );
    my %held = fresh('registrar')->validate( %common, domain => $web, authority => $authority );
    is( $held{routing_domains}, "~$web ~$authority ~$zone", 'and its drop-in routes the zone above to the authority as well' );

    # A drop-in names one server.
    $own{$web} = 'ns.other.test';
    $cookbook->redefine( domain_config => sub { my ( undef, $domain ) = @_; return { ( $domain eq 'ns.other.test' || $domain eq $authority ? ( pdns => {} ) : () ), registrar => { accounts => \%accounts, ( $own{$domain} ? ( authority => $own{$domain} ) : () ) } } } );
    like(
        exception { fresh('registrar')->validate( %common, domain => $web, authority => 'ns.other.test', ipmap => { %{ $common{ipmap} }, 'ns.other.test' => '192.0.2.54' } ) },
        qr/asks[ ]one[ ]authority[ ]for[ ]both/,
        'a domain whose zone another guest holds is refused, because its resolver cannot ask two'
    );
};

Test::NoWarnings::had_no_warnings();

done_testing;

#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-mailsender.t - how a guest sends its own mail: straight
out, through a mail relay, or by the mail server that it runs

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal      qw{exception};
use Test::MockModule qw{strict};
use File::Temp       qw{tempdir};
use File::Slurper();
use Crypt::PK::RSA();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

my $DOMAIN = 'web.test.test';                                                                        ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
my $TENANT = 'tenant.test.test';
my $RELAY  = 'relay.test.test';

# The configuration of each domain, and the machine of each, as the cookbook
# answers for them.
my %CONFIG = ( $RELAY  => { mailrelay => {} }, $DOMAIN => {}, $TENANT => {} );
my %HOST   = ( $TENANT => $DOMAIN );

my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
$cookbook->redefine( domain_config => sub { my ( undef, $domain ) = @_; return $CONFIG{$domain} // {} } );
$cookbook->redefine( machine_of    => sub { my ( undef, $domain ) = @_; return $HOST{$domain}   // $domain } );
my $pool = Test::MockModule->new('Provisioner::IPPool');
$pool->redefine( reachable_address => sub { return '192.0.2.25' } );

my $recipe = Provisioner::Cookbook->load( 'mailsender', distro => 'ubuntu' );

sub generated {
    my (%extra) = @_;

    my $dir  = tempdir( CLEANUP => 1 );
    my $self = $recipe->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
    );
    my %vars = ( domain => $DOMAIN, install_dir => '/bogus', script_dir => '/root/bin', admin_user => 'someadmin', modules => ['mailsender'], %extra );
    $self->generate_files( $dir, %vars );
    return (
        main     => File::Slurper::read_text("$dir/mailsender.main.cf"),
        ufw      => File::Slurper::read_text("$dir/mailsender_ufw.conf"),
        opendkim => File::Slurper::read_text("$dir/mailsender.opendkim.conf"),
        fragment => $self->render_global(%vars),
        test     => $self->render_raw( 'tests/mailsender.tt', $self->validated(%vars) ),
    );
}

subtest 'without a relay, the guest delivers straight to the MX of each recipient' => sub {
    my %got = generated();
    unlike( $got{main}, qr/^relayhost/m, 'postfix has no relay host' );
    like( $got{main}, qr/^myhostname[ ]=[ ]\Q$DOMAIN\E$/m,            'and sends as the name of the machine' );
    like( $got{main}, qr/^inet_interfaces[ ]=[ ]loopback-only$/m,     'and takes mail from the guest itself only' );
    like( $got{main}, qr/^alias_maps[ ]=[ ]hash:\/etc\/aliases$/m,    'and applies the aliases, which send the mail of root to the contact' );
    like( $got{main}, qr/^smtpd_banner[ ]=[ ]\$myhostname[ ]ESMTP$/m, 'and greets with the host name and no software' );
    like( $got{main}, qr/^disable_vrfy_command[ ]=[ ]yes$/m,          'and does not say which addresses exist' );
    like( $got{ufw},  qr{^ports=25/tcp$}m,                            'the firewall lets the guest out on 25' );
    my $main_cf = qr{/etc/postfix/main[.]cf};
    like( $got{fragment}, qr{^install[ ].*mailsender[.]main[.]cf[ ]$main_cf$}m, 'the fragment installs main.cf' );
    like( $got{fragment}, qr{^rm[ ]-f[ ]/etc/postfix/sasl_passwd[ ]}m,          'and removes a login that an earlier build left' );

    foreach my $profile ( 'mailsender', 'Postfix', 'Postfix SMTPS', 'Postfix Submission' ) {
        like( $got{fragment}, qr{^install[ ].*[ ]/dev/null[ ]'/etc/ufw/ingress[.]d/\Q$profile\E'$}m, "the fragment lets nothing in on $profile, as one word to the shell" );
    }
    is( [ $recipe->grants( $DOMAIN, relay => {} ) ]->@*, 0, 'and the guest holds no grant' );
};

subtest 'with a relay, the guest logs in to it and sends every message there' => sub {
    my %got = generated( relay => { host => $RELAY } );
    like( $got{main}, qr/^relayhost[ ]=[ ]\[192[.]0[.]2[.]25\]:2587$/m, 'postfix sends to the relay, at its address and port' );
    like( $got{main}, qr/^smtp_tls_security_level[ ]=[ ]encrypt$/m,     'only over TLS' );
    my $logins = qr{hash:/etc/postfix/sasl_passwd};
    like( $got{main}, qr/^smtp_sasl_password_maps[ ]=[ ]$logins$/m, 'with the login of the machine' );
    like( $got{ufw},  qr{^ports=2587/tcp$}m,                        'the firewall lets the guest out to the port of the relay' );

    my $format   = qr{printf[ ]'\\133%s\]:%s[ ]%s:%s\\n'};
    my $values   = qr{'192[.]0[.]2[.]25'[ ]'2587'[ ]'\Q$DOMAIN\E'};
    my $password = qr{"\$\$\(cat[ ]'/etc/postfix/mailrelay/\Q$DOMAIN\E[.]password'\)"};
    like( $got{fragment}, qr{$format[ ]$values[ ]$password[ ]>[ ]/etc/postfix/sasl_passwd$}m, 'the fragment writes the password that the relay issued into the table of logins' );

    is_deeply( [ $recipe->grants( $DOMAIN, relay => { host => $RELAY } ) ],        [ { recipe => 'mailrelay', guest => $RELAY, client => $DOMAIN } ], 'the relay issues the machine a login' );
    is_deeply( { $recipe->grant_terms( { client => $DOMAIN, guest => $RELAY } ) }, {},                                                                'with no address for mail in, because the guest takes none' );
    like( $got{test}, qr/->auth\(/, 'and the guest test logs in to the relay' );
};

subtest 'the SPF record of the name passes the relay' => sub {
    is_deeply( { $recipe->required_recipes( domain => $DOMAIN, relay => { host => $RELAY } ) }, {}, 'a guest that publishes no records does not gain a registrar' );

    my %required = $recipe->required_recipes( domain => $DOMAIN, relay => { host => $RELAY }, modules => [qw{mailsender registrar}] );
    is_deeply( { $required{registrar}->() }, { spf => "v=spf1 a:$RELAY -all" }, 'the registrar gets an SPF record that names the relay' );

    $CONFIG{$DOMAIN} = { registrar => {} };
    ok( exists { $recipe->required_recipes( domain => $DOMAIN, relay => { host => $RELAY } ) }->{registrar}, 'and so does a guest whose configuration names the registrar' );
    $CONFIG{$DOMAIN} = { registrar => { spf => 'v=spf1 a include:_spf.test.test -all' } };
    is_deeply( { $recipe->required_recipes( domain => $DOMAIN, relay => { host => $RELAY } ) }, {}, 'unless the domain sets its own' );
    $CONFIG{$DOMAIN} = {};
    is_deeply( { $recipe->required_recipes( domain => $DOMAIN ) }, {}, 'and a guest that sends straight out keeps the default' );
};

subtest 'a domain that shares a guest sends through the postfix of its machine' => sub {
    is( [ $recipe->grants( $TENANT, relay => { host => $RELAY } ) ]->@*, 0, 'it holds no login, because the machine sends its mail' );
    is_deeply( { $recipe->required_recipes( domain => $TENANT, relay => { host => $RELAY } ) }, {},                  'and hands the registrar nothing' );
    is_deeply( { $recipe->machine_wide( relay => { host => $RELAY } ) },                        { relay => $RELAY }, 'and must name the relay of its machine' );
};

subtest 'opendkim signs the mail of the machine, with a key from the secret store' => sub {
    my %got = generated();
    like( $got{main},     qr{^non_smtpd_milters[ ]=[ ]local:opendkim/opendkim[.]sock$}m,     'postfix gives the mail of the guest to opendkim' );
    like( $got{main},     qr{^smtpd_milters[ ]=[ ]local:opendkim/opendkim[.]sock$}m,         'and what reaches it on the loopback addresses' );
    like( $got{main},     qr/^milter_default_action[ ]=[ ]tempfail$/m,                       'and holds a message while opendkim does not answer' );
    like( $got{opendkim}, qr/^Domain\s+\Q$DOMAIN\E$/m,                                       'opendkim signs as the name of the machine' );
    like( $got{opendkim}, qr{^KeyFile\s+/etc/opendkim/keys/\Q$DOMAIN\E/default[.]private$}m, 'with the key that the store gives the guest' );
    my $conf = qr{/etc/opendkim[.]conf};
    like( $got{fragment}, qr{^install[ ].*mailsender[.]opendkim[.]conf[ ]$conf$}m,  'the fragment installs its configuration' );
    like( $got{fragment}, qr{^install[ ].*sendmail_wrapper[ ]/usr/sbin/sendmail$}m, 'and the wrapper that encodes a long line before opendkim signs it' );

    my %secrets = $recipe->guest_secrets( '/bogus', $DOMAIN );
    my $path    = "/etc/opendkim/keys/$DOMAIN/default.private";
    is_deeply( [ keys %secrets ], [$path], 'the store places the key of the machine' );
    is( $secrets{$path}{ref}, "secret:mail/$DOMAIN-dkim-key/password", 'as mail keeps the key of a mail domain' );

    my $key = Crypt::PK::RSA->new;
    $key->generate_key( 128, 65537 );
    my $private = $key->export_key_pem('private');
    my $secrets = Test::MockModule->new('Trog::Secrets');
    $secrets->redefine( held => sub { my ( undef, $ref ) = @_; return $ref eq $secrets{$path}{ref} ? $private : undef } );
    my @records = $recipe->dns_records( domain => $DOMAIN );
    is_deeply( [ map { $_->{name} } @records ], [ "default._domainkey.$DOMAIN", "mail._domainkey.$DOMAIN" ], 'the registrar publishes its public half under both selectors' );

    is( [ $recipe->guest_secrets( '/bogus', $TENANT ) ]->@*, 0, 'a domain that shares the guest gets no key, because the machine signs' );
    is( [ $recipe->dns_records( domain => $TENANT ) ]->@*,   0, 'and publishes no record' );
    foreach my $server (qw{mail mailrelay}) {
        $CONFIG{$DOMAIN} = { $server => {} };
        is( [ $recipe->guest_secrets( '/bogus', $DOMAIN ) ]->@*, 0, "with $server, the mail server keeps the key" );
        is( [ $recipe->dns_records( domain => $DOMAIN ) ]->@*,   0, 'and mailsender publishes no record beside its own' );
    }
    $CONFIG{$DOMAIN} = {};
};

subtest 'a relay must run mailrelay' => sub {
    like( exception { generated( relay => { host => 'nowhere.test.test' } ) }, qr/runs[ ]no[ ]mailrelay/, 'a guest without it is refused' );
};

subtest 'on a guest with a mail server, the server sends the mail' => sub {
    foreach my $server (qw{mail mailrelay}) {
        my %got = generated( modules => [ 'mailsender', $server ] );
        unlike( $got{fragment}, qr{/etc/postfix}, "with $server, the fragment installs nothing" );
        like( $got{fragment}, qr/the[ ]mail[ ]server[ ]of[ ]this[ ]guest[ ]sends[ ]its[ ]mail/, 'and says why' );
    }
    like( exception { generated( modules => [qw{mailsender mail}], relay => { host => $RELAY } ) }, qr/set[ ]relay[ ]of[ ]mail[ ]instead/, 'and a relay here is refused, because mail has its own' );
};

subtest 'every recipe requires mailsender' => sub {
    my $tmpfs    = Provisioner::Cookbook->load( 'tmpfs', distro => 'ubuntu' );
    my %required = Provisioner::Recipe::required_recipes( $tmpfs, domain => $DOMAIN );
    ok( exists $required{mailsender}, 'one that requires nothing else of its own' );
    is_deeply( { $required{mailsender}->() }, {}, 'and asks it for nothing, so that mailsender runs with its defaults' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

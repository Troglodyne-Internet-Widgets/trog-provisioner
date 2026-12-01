#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/new_config-secrets.t - what bin/new_config tells bin/provision to put on a guest, and what it never writes down

=cut

# Every filetest here is on a file this test just made, in a temporary directory
# nothing else can see, so the TOCTOU policies have nothing to catch.
## no critic (ValuesAndExpressions::ProhibitFiletest_f, ValuesAndExpressions::ProhibitFiletest_e)

use FindBin;
use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- the whole file reads it after BEGIN returns, which local would undo

use Test::More;
use IPC::Run3();
use Test::Fatal qw{exception};
use File::Temp();
use File::Slurper();
use YAML::XS();
use Trog::Secrets();
use Provisioner::Cookbook();
use Provisioner::Utils();
use Test::MockModule qw{strict};

# Deliberately not t/new_config.t: that one runs under Test::MockFile in strict
# mode, and a secret store is a real file being really written to.
require_ok("$FindBin::Bin/../bin/new_config") or die "could not require SUT: $@";

sub store {
    my $dir  = File::Temp::tempdir( CLEANUP => 1 );
    my $kdbx = "$dir/secrets.kdbx";

    # Something already in it, so this is a store being added to rather than made.
    Trog::Secrets->create( $kdbx, 'throwaway', 'secret:seed/entry/password' => 'written by an operator' );
    return ( $dir, $kdbx );
}

sub signing_key_wanted {
    return (
        '/opt/domains/matrix.vm.test/homeserver.signing.key' => {
            ref      => 'secret:matrix/vm.test-signing-key/password',
            generate => sub { 'ed25519 a_test c2VjcmV0' },
            owner    => 'matrix-synapse:matrix-synapse',
            mode     => '0600',
        },
    );
}

subtest 'the manifest says where a secret goes, never what it is' => sub {
    my ( $dir, $kdbx ) = store();

    my %wanted = signing_key_wanted();
    my $held   = Trog::Provisioner::Config::Generator::write_guest_secrets( $dir, 'vm.test', \%wanted, $kdbx, 'throwaway' );

    is( $held->{'secret:matrix/vm.test-signing-key/password'}, 'ed25519 a_test c2VjcmV0', 'the secret was made and kept in the store' );

    my $manifest = "$dir/guest-secrets.yaml";
    ok( -f $manifest, 'a manifest was written beside the domain' );

    my $text = File::Slurper::read_binary($manifest);
    unlike( $text, qr/ed25519|c2VjcmV0/, 'and the secret itself is nowhere in it' );
    like( $text, qr{secret:matrix/vm\.test-signing-key/password}, 'only the reference that will fetch it' );

    my $read = YAML::XS::Load($text);
    is( $read->{'/opt/domains/matrix.vm.test/homeserver.signing.key'}{owner}, 'matrix-synapse:matrix-synapse', 'with the owner the file has to end up with' );
    is( $read->{'/opt/domains/matrix.vm.test/homeserver.signing.key'}{mode},  '0600',                          'and the mode' );

    ## no critic (ProhibitLeadingZeros) -- a file mode, which is octal
    is( ( stat $manifest )[2] & 07777, 0600, 'and the manifest is ours alone' );

    chmod 0644, $manifest;
    Trog::Provisioner::Config::Generator::write_guest_secrets( $dir, 'vm.test', \%wanted, $kdbx, 'throwaway' );
    is( ( stat $manifest )[2] & 07777, 0600, 'also when it replaces one that anybody could read' );
    ## use critic
};

subtest 'the same domain provisioned twice gets the same secret' => sub {
    my ( $dir, $kdbx ) = store();

    my $calls  = 0;
    my %wanted = (
        '/opt/domains/matrix.vm.test/homeserver.signing.key' => {
            ref      => 'secret:matrix/vm.test-signing-key/password',
            generate => sub { $calls++; return "ed25519 a_test made-$calls" },
            owner    => 'matrix-synapse:matrix-synapse',
            mode     => '0600',
        },
    );

    my $first  = Trog::Provisioner::Config::Generator::write_guest_secrets( $dir, 'vm.test', \%wanted, $kdbx, 'throwaway' );
    my $second = Trog::Provisioner::Config::Generator::write_guest_secrets( $dir, 'vm.test', \%wanted, $kdbx, 'throwaway' );

    is_deeply( $second, $first, 'the second run is answered with what the first one made' );
    is( $calls, 1, 'and nothing was generated twice' );
};

subtest 'the host key that the run read is pinned for the machine and its tenants' => sub {
    my %conf    = ( _shared => { 'host.test.test' => ['blog.test.test'] }, 'host.test.test' => { ntp => undef }, 'blog.test.test' => { ntp => undef } );
    my $private = Provisioner::Utils::new_ssh_private_key( 'Ed25519', 256, 'root@host.test.test' );
    my $public  = Provisioner::Utils::ssh_pubkey_from_private( \$private );

    my $mock = Test::MockModule->new('Provisioner::Cookbook');
    $mock->redefine( configuration => sub { return \%conf } );
    my $ref = Provisioner::Cookbook->load('sshd')->host_key_ref('blog.test.test');
    is( $ref, Provisioner::Cookbook->load('sshd')->host_key_ref('host.test.test'), 'a tenant names the key of its host' );

    my $file = "$ENV{TROG_PROVISIONER_CONFIG}/known_hosts";
    unlink $file;

    {
        local %Trog::Secrets::HELD = ();
        is( Trog::Provisioner::Config::Generator::write_known_hosts( 'blog.test.test', \%conf ), undef, 'a run that read no host key pins nothing' );
        ok( !-e $file, 'and writes no file' );
    }

    local %Trog::Secrets::HELD = ( $ref => $private );
    is( Trog::Provisioner::Config::Generator::write_known_hosts( 'blog.test.test', \%conf ), $file,                                     'a run that read it pins it' );
    is( File::Slurper::read_binary($file),                                                   "host.test.test,blog.test.test $public\n", 'on one line for the machine and the domain on it' );
};

subtest 'a run that wants nothing placed leaves no manifest behind' => sub {
    my ( $dir, $kdbx ) = store();

    my %wanted = signing_key_wanted();
    Trog::Provisioner::Config::Generator::write_guest_secrets( $dir, 'vm.test', \%wanted, $kdbx, 'throwaway' );
    ok( -f "$dir/guest-secrets.yaml", 'there is one to start with' );

    # Otherwise bin/provision would go on placing a file no recipe asks for any
    # more, out of a manifest nothing rewrote.
    Trog::Provisioner::Config::Generator::write_guest_secrets( $dir, 'vm.test', {}, $kdbx, 'throwaway' );
    ok( !-e "$dir/guest-secrets.yaml", 'and asking for nothing takes it away' );
};

subtest 'a secret that another guest issues goes into the manifest, and not into the store' => sub {
    my ( $dir, $kdbx ) = store();

    my $issue  = { guest => 'ns.vm.test', command => 'issue a token' };
    my %wanted = ( '/etc/lexicon/web.vm.test.token' => { issue => $issue, owner => 'root:root', mode => '0600' } );

    my $credentials = Test::MockModule->new('Trog::Credentials');
    $credentials->redefine( prompt => sub { die "asked for the password of the store\n" } );

    my $held = Trog::Provisioner::Config::Generator::write_guest_secrets( $dir, 'vm.test', \%wanted, $kdbx, undef );
    is_deeply( $held, {}, 'without asking for the password of the store' );

    my $read = YAML::XS::Load( File::Slurper::read_binary("$dir/guest-secrets.yaml") );
    is_deeply( $read->{'/etc/lexicon/web.vm.test.token'}, { issue => $issue, owner => 'root:root', mode => '0600' }, 'the manifest says which guest issues it, and how' );
};

subtest 'the manifest is not something the guest is handed' => sub {

    # The payload is an explicit list -- the Makefile, what template_files
    # generated, openssl.conf, the scripts and t/ -- and the manifest is in none
    # of them.  It names references rather than secrets, but the guest has no
    # use for it either way, and a file that rides along is a file that ends up
    # in the tarball every backup keeps.
    my $packer = File::Slurper::read_text("$FindBin::Bin/../bin/new_config");
    my ($members) = $packer =~ m/my[ ]\@members[ ]=[ ]\((.*?)\);/;

    ok( defined $members, 'found what goes into data.tar.gz' );
    unlike( $members // '', qr/guest-secrets/, 'and the manifest is not among it' );
};

subtest 'the guest test lists each file that guest_secrets names, and only those' => sub {
    my $builder = Provisioner::Cookbook->load( 'mail', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => File::Temp::tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
    my $dir = File::Temp::tempdir( CLEANUP => 1 );
    mkdir "$dir/t";

    my %wanted = (
        signing_key_wanted(),
        '/etc/plain.key' => { ref => 'secret:plain/password' },
    );
    my $written = Trog::Provisioner::Config::Generator::write_secrets_test( $builder, $dir, \%wanted );
    is( $written, "$dir/t/guest_secrets.t", 'a test is written into t/' );

    my $text  = File::Slurper::read_binary($written);
    my $key   = q{/opt/domains/matrix.vm.test/homeserver.signing.key};      ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $entry = qr{q\{\Q$key\E\},\s+q\{matrix-synapse:matrix-synapse\},};
    like( $text, qr{$entry\s+q\{0600\}},                                   "it lists a path with its declared owner and mode" );
    like( $text, qr{q\{/etc/plain[.]key\},\s+q\{root:root\},\s+q\{0600\}}, 'and the defaults for an entry that declares none' );
    is( scalar( () = $text =~ m/^\s+\[\s+q\{/gm ), 2, 'and nothing else' );
    is( system( $^X, '-c', $written ) >> 8,        0, 'and what it wrote compiles' ) or diag $text;

    IPC::Run3::run3( [ $^X, $written ], \undef, \my $stdout, \my $stderr );
    my $found = $stdout . $stderr;
    like( $found, qr{not[ ]ok[ ]1[ ]-[ ]/etc/plain[.]key[ ]is[ ]root:root[ ]0600}, 'a file that is not there fails, and the name says which' );
    like( $found, qr{it[ ]is:[ ]no[ ]such[ ]file},                                 'and says what was found' );
    like( $found, qr{should[ ]be[ ]owned[ ]by[ ]matrix-synapse:matrix-synapse},    "with the declared owner" );
    like( $found, qr{with[ ]mode[ ]0600},                                          "and mode" );

    Trog::Provisioner::Config::Generator::write_secrets_test( $builder, $dir, {} );
    ok( !-e "$dir/t/guest_secrets.t", 'and a guest with no secrets has no such test, not even an old one' );
};

# bin/new_config loads Carp::Always, so a die anywhere under it carries a trace.
# By the time a recipe validates, every secret: reference is its value, and a
# trace that showed arguments printed them.
subtest 'a configuration that fails names no secret in its trace' => sub {
    my $recipe = Provisioner::Cookbook->load( 'clod', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => File::Temp::tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
    my $secret = 'resolved-from-the-store';                                                                                   ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q
    my $died   = exception { $recipe->validated( domain => 'bot.test.test', bot => 'test-bot', github_token => $secret ) };
    like( $died, qr/is[ ]not[ ]valid.*[ ]called[ ]at[ ]/, 'the recipe refuses it, with a trace' );
    unlike( $died, qr/\Q$secret\E/, 'and the trace does not hold the token' ) or diag $died;
};

done_testing();

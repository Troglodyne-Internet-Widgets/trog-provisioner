#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-perldocmcp.t - the MCP server of perldoc beside the CPAN
mirror: what the recipe takes, and what its application and its indexer do

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Path  qw{make_path};
use File::Slurper();
use File::Slurper::Temp();
use IPC::Run3();
use Plack::Util();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

my $DOMAIN = 'perldocmcp.test.test';
my $REF    = 'a' x 40;

sub generated {
    my (%extra) = @_;

    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'perldocmcp', distro => 'ubuntu' )->new(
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

    $recipe->generate_files( $dir, %vars );
    return ( $dir, $recipe );
}

sub slurp { my ( $dir, $file ) = @_; return File::Slurper::read_text("$dir/$file") }

subtest 'what it needs, and what it fetches' => sub {
    my ( undef, $recipe ) = generated();

    my %required = $recipe->required_recipes();
    is_deeply( [ sort keys %required ], [qw{cpanmirror perl}], 'the mirror that it indexes, and the perl that runs it' );
    is_deeply(
        { $required{perl}->() },
        { cpan_deps => [ { install => ['Starman'] }, { dzil => '/opt/perldoc-mcp' } ] },
        'perl installs Starman, and what the checkout says it needs'
    );
    is_deeply( [ $recipe->fetch_hosts() ],                                            ['github.com'],    'the build clones from the host of the default repository' );
    is_deeply( [ $recipe->fetch_hosts( repo_url => 'https://git.test.test/p.git' ) ], ['git.test.test'], 'or from that of the configured one' );
    ok( !$recipe->is_multi_tenant(), 'one index on a machine, as there is one mirror' );
};

subtest 'it runs a commit, from a repository with no credential in its URL' => sub {
    is( exception { generated( ref => $REF ) },     undef, 'a full sha of SHA-1 passes' );
    is( exception { generated( ref => 'b' x 64 ) }, undef, 'and one of SHA-256, which perldoc-mcp uses' );
    like( exception { generated( ref      => 'b' x 63 ) },                          qr/ref/,      'a length between the two is refused' );
    like( exception { generated( ref      => 'master' ) },                          qr/ref/,      'a branch, which can move, is refused' );
    like( exception { generated( ref      => 'a' x 39 ) },                          qr/ref/,      'and so is a sha that is one character short' );
    like( exception { generated( ref      => 'A' x 40 ) },                          qr/ref/,      'and one in upper case, which git would not print' );
    like( exception { generated( repo_url => 'https://u:p@git.test.test/p.git' ) }, qr/repo_url/, 'a URL with a credential in it is refused' );
    like( exception { generated( repo_url => 'git@git.test.test:p.git' ) },         qr/repo_url/, 'and so is one over ssh, for which the guest has no key' );
};

# The rendered application, loaded with a stand-in for Perldoc::MCP::PSGI that
# keeps what it was given.
our %GIVEN;

sub load_application {
    my ($dir) = @_;
    my $lib = tempdir( CLEANUP => 1 );
    make_path("$lib/Perldoc/MCP");
    File::Slurper::Temp::write_text( "$lib/Perldoc/MCP/PSGI.pm", <<'STUB' );
package Perldoc::MCP::PSGI;
sub new    { my ( $class, %args ) = @_; %main::GIVEN = %args; return bless {}, $class }
sub to_app { return sub { return [ 200, [], ['stub'] ] } }
1;
STUB
    File::Slurper::Temp::write_text( "$lib/app.psgi", slurp( $dir, 'perldocmcp.psgi' ) );
    local @INC = ( $lib, @INC );
    %GIVEN = ();
    return Plack::Util::load_psgi("$lib/app.psgi");
}

subtest 'the application opens the index of the guest, and lets in only the configured origins' => sub {
    my ($dir) = generated( origins => [ 'https://tools.test.test', 'http://desk.test.test:8080' ] );
    my $app = load_application($dir);

    is( ref $app,           'CODE',                              'the file is a PSGI application' );
    is( $GIVEN{index_path}, '/var/lib/perldoc-mcp/index.sqlite', 'that reads the index the indexer writes' );
    is_deeply( $GIVEN{origins}, [ 'https://tools.test.test', 'http://desk.test.test:8080' ], 'and allows each configured origin, as written' );

    ($dir) = generated();
    load_application($dir);
    is_deeply( $GIVEN{origins}, [], 'with none configured, it allows no browser' );

    like( exception { generated( origins => ['https://tools.test.test/'] ) }, qr/origins/, 'an origin with a path, which no browser sends, is refused' );
    like( exception { generated( origins => ["https://t.test.test'"] ) },     qr/origins/, 'and so is one that would end its string in the application' );
};

# The script of the indexer, pointed at files of this test, with a perl that
# prints its arguments one to a line in place of the one of the guest.
sub run_indexer {
    my (%case) = @_;
    my ($dir)  = generated();
    my $work   = tempdir( CLEANUP => 1 );

    File::Slurper::Temp::write_text( "$work/minicpanrc", $case{minicpanrc} );
    make_path("$work/darkpan/modules");
    File::Slurper::Temp::write_text( "$work/darkpan/modules/02packages.details.txt.gz", q{} ) if $case{darkpan};
    File::Slurper::Temp::write_text( "$work/perl",                                      qq{#!/bin/sh\nfor a in "\$\@"; do echo "\$a"; done\n} );
    chmod 0755, "$work/perl";

    my $script = slurp( $dir, 'perldocmcp.index.sh' );
    my $swaps  = 0;
    $swaps += ( $script =~ s{/etc/cpanmirror/minicpanrc}{$work/minicpanrc}g );
    $swaps += ( $script =~ s{/var/lib/darkpan}{$work/darkpan}g );
    $swaps += ( $script =~ s{/opt/perl5/current/bin/perl}{$work/perl}g );
    File::Slurper::Temp::write_text( "$work/index.sh", $script );

    IPC::Run3::run3( [ 'sh', "$work/index.sh" ], \undef, \my $printed, \my $err );
    my @args = split /\n/, $printed // q{};
    return ( $? >> 8, $swaps, \@args );
}

subtest 'the indexer reads the mirror that minicpan writes, and the darkpan once it has an index' => sub {
    my ( $exit, $swaps, $args ) = run_indexer( minicpanrc => "local: /srv/bogus/mirror\nremote: https://cpan.test.test/\n" );
    ok( $swaps >= 4, 'the script names the configuration of minicpan, the darkpan and the perl of the guest' );
    is( $exit, 0, 'it runs' );
    is_deeply(
        $args,
        [qw{-I/opt/perldoc-mcp/lib /opt/perldoc-mcp/bin/perldoc-index --index /var/lib/perldoc-mcp/index.sqlite --quiet --source cpan=/srv/bogus/mirror --core}],
        'over the mirror and the POD of perl, and not a darkpan that has no index, which perldoc-index counts as a failure'
    ) or diag explain $args;

    ( $exit, undef, $args ) = run_indexer( minicpanrc => "local: /srv/bogus/mirror\n", darkpan => 1 );
    my %source = map { $args->[$_] eq '--source' ? ( $args->[ $_ + 1 ] => 1 ) : () } 0 .. $#{$args};
    ok( ( grep { m{\A darkpan= .* /darkpan \z}x } keys %source ), 'a darkpan with an index is read too' ) or diag explain $args;
    ok( $source{'cpan=/srv/bogus/mirror'},                        'beside the mirror' );

    ( $exit, undef, $args ) = run_indexer( minicpanrc => "remote: https://cpan.test.test/\n" );
    isnt( $exit, 0, 'a configuration of minicpan that names no mirror stops it' );
    is_deeply( $args, [], 'before it runs anything' );
};

subtest 'nginx sends the path to the socket of the server, and a sync starts the indexer' => sub {
    my ($dir) = generated( path => '/perldoc', workers => 3 );

    my $location = slurp( $dir, 'perldocmcp.nginx.conf' );
    my $unit     = slurp( $dir, 'perldocmcp.service' );
    my ($socket) = $unit =~ m{--listen[ ](\S+)};
    like( $unit,     qr/--workers[ ]3[ ]/,               'Starman runs the configured workers' );
    like( $location, qr{^location[ ]=[ ]/perldoc[ ]\{}m, 'the location is the configured path' );
    my $proxy = 'proxy_pass http://unix:' . ( $socket // q{-} ) . ';';
    ok( ( grep { s/\A\s+//r eq $proxy } split /\n/, $location ), 'and it proxies to the socket that Starman listens on' ) or diag $location;

    like( slurp( $dir, 'perldocmcp.onsuccess.conf' ), qr/^\[Unit\]\nOnSuccess=perldoc-mcp-index\.service$/m, 'a sync that succeeds starts the indexer' );
    like( slurp( $dir, 'perldocmcp.index.service' ),  qr/^TimeoutStartSec=0$/m,                              'which systemd does not kill after ninety seconds' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

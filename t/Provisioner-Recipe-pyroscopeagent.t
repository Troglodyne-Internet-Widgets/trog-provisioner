#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-pyroscopeagent.t - where a guest pushes its profiles, and
what Alloy makes of the configuration that it is given

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Slurper();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

my $DOMAIN = 'web.test.test';

sub generated {
    my (%extra) = @_;

    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'pyroscopeagent', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $dir,
        distro        => 'ubuntu',
    );
    $recipe->generate_files(
        $dir,
        domain      => $DOMAIN,
        install_dir => '/opt/domains',
        script_dir  => '/root/bin',
        host        => 'logs.test.test',
        ipmap       => { 'logs.test.test' => '192.0.2.9' },
        %extra,
    );
    return $dir;
}

sub alloy { my ($dir) = @_; return File::Slurper::read_text("$dir/pyroscopeagent.alloy") }

subtest q{push_address} => sub {
    my $recipe = Provisioner::Cookbook->load('pyroscopeagent');
    my %where  = ( domain => $DOMAIN, ipmap => { 'logs.test.test' => '192.0.2.9' } );

    is( $recipe->push_address( %where, host => 'logs.test.test' ), '192.0.2.9',      'a host the pool knows is its address' );
    is( $recipe->push_address( %where, host => 'elsewhere.test' ), 'elsewhere.test', 'a host the pool does not know is used as written' );
    is( $recipe->push_address( %where, host => $DOMAIN ),          '127.0.0.1',      'the guest that runs pyroscope pushes over loopback' );
    like( exception { $recipe->push_address( %where, host => 'http://logs.test.test:4040' ) }, qr/is\s+a\s+URL/, 'a URL is refused, because the recipe builds it' );
};

subtest 'required_recipes' => sub {
    my %required = Provisioner::Cookbook->load('pyroscopeagent')->required_recipes();
    is_deeply( [ keys %required ],           ['hardening'],                                 'only hardening' );
    is_deeply( { $required{hardening}->() }, { sysctl => { 'kernel.kptr_restrict' => 1 } }, 'at a kptr_restrict that lets the tracer read kallsyms, which 2 does not' );
};

subtest 'the configuration of alloy' => sub {
    my $conf = alloy( generated() );
    like( $conf, qr{url\s+=\s+"http://192\.0\.2\.9:4040"}, 'pushes to the address of the host, on the default port' );
    like( $conf, qr/sample_rate\s+=\s+97\b/,               'at the default rate' );

    $conf = alloy( generated( port => 14040, sample_rate => 499, collect_interval => '1m' ) );
    like( $conf, qr{url\s+=\s+"http://192\.0\.2\.9:14040"}, 'on the port it is given' );
    like( $conf, qr/sample_rate\s+=\s+499\b/,               'at the rate it is given' );
    like( $conf, qr/collect_interval\s+=\s+"1m"/,           'and on the interval it is given' );
};

subtest 'args' => sub {
    like( exception { generated( host             => undef ) },        qr/host/,             'host is required' );
    like( exception { generated( sample_rate      => 0 ) },            qr/sample_rate/,      'a rate of none is refused' );
    like( exception { generated( collect_interval => '15 seconds' ) }, qr/collect_interval/, 'an interval Alloy cannot read is refused' );
    ok( !exception { generated( sample_rate => 1000 ) }, 'a rate of 1000 is the most it takes' );
    like( exception { generated( sample_rate => 1001 ) }, qr/sample_rate/, 'and 1001 is refused' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

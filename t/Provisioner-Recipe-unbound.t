#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-unbound.t - a guest asks the recursor of pdns where it has
one, and unbound where it does not, and never gets both

=cut

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use Test::Fatal      qw{exception};
use Test::MockModule;

# An empty configuration, so that the installation of whoever runs this cannot
# decide which domain runs pdns.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use FindBin::libs;
use Provisioner::Cookbook();

use_ok('Provisioner::Recipe::unbound') or BAIL_OUT('Provisioner::Recipe::unbound does not load');

my $UNBOUND = 'Provisioner::Recipe::unbound';
my %PROV    = ( output_dir => '/bogus', libdir => '.', target_packager => 'deb' );

subtest 'enrich' => sub {
    my %opts = $UNBOUND->new(%PROV)->enrich();
    is( $opts{address}, '127.0.0.2', 'the templates get the address that unbound listens on' );
};

subtest 'on_pdns, requirement and address_for' => sub {
    my $cookbook = Test::MockModule->new( 'Provisioner::Cookbook', no_auto => 1 );
    $cookbook->redefine(
        configuration => sub {
            return {
                'dns.test.test'    => { pdns            => {} },
                'plain.test.test'  => { mail            => {} },
                'tenant.test.test' => { mail            => {} },
                _shared            => { 'dns.test.test' => ['tenant.test.test'] },
            };
        }
    );

    my %case = (
        'a guest whose configuration names pdns'      => [ 1, domain => 'dns.test.test' ],
        'a tenant of a machine that runs pdns'        => [ 1, domain => 'tenant.test.test' ],
        'a guest that the command line gives pdns'    => [ 1, domain => 'plain.test.test', modules => [qw{fetchcache pdns}] ],
        'a guest without pdns'                        => [ 0, domain => 'plain.test.test', modules => ['fetchcache'] ],
        'no domain and no list of recipes, as a test' => [0],
    );
    foreach my $name ( sort keys %case ) {
        my ( $pdns, %opts ) = @{ $case{$name} };
        my %required = $UNBOUND->requirement(%opts);
        if ($pdns) {
            is_deeply( [ keys %required ], [], "$name requires no unbound" );
            is( $UNBOUND->address_for(%opts), '127.0.0.1', '...and asks the recursor of pdns' );
        }
        else {
            is_deeply( [ keys %required ], ['unbound'], "$name requires unbound" );
            is( $UNBOUND->address_for(%opts), '127.0.0.2', '...and asks it' );
        }
    }
};

# Each package listens on 127.0.0.1:53 at first boot, before its target runs.
subtest 'never beside pdns' => sub {
    like(
        exception { Provisioner::Cookbook->recipes_with( [qw{unbound pdns}], domain => 'both.test.test' ) },
        qr/has[ ]both[ ]unbound[ ]and[ ]pdns/,
        'a guest that names both is refused'
    );

    my @recipes = Provisioner::Cookbook->recipes_with( [qw{fetchcache pdns}], domain => 'cache.test.test' );
    ok( !( grep { $_ eq 'unbound' } @recipes ), 'and a recipe that needs a resolver beside pdns does not bring unbound' ) or diag "@recipes";

    @recipes = Provisioner::Cookbook->recipes_with( ['fetchcache'], domain => 'cache.test.test' );
    ok( ( grep { $_ eq 'unbound' } @recipes ), 'but brings it without pdns' ) or diag "@recipes";
};

had_no_warnings();
done_testing();

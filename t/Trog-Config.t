#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Trog-Config.t - which directory holds the configuration, and that a test
never gets the real one

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};

use FindBin::libs;

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Trog::Config();

my $REFUSED = qr/\AA[ ]test[ ]asked[ ]for[ ]the[ ]configuration[ ]in[ ]/;

subtest 'a test gets the directory that it made' => sub {
    local $ENV{HARNESS_ACTIVE} = 1;
    my $dir = tempdir( CLEANUP => 1 );
    local $ENV{TROG_PROVISIONER_CONFIG} = $dir;
    is( Trog::Config->dir,                  $dir,                'a temporary directory is the configuration' );
    is( Trog::Config->path('recipes.yaml'), "$dir/recipes.yaml", 'and the files are in it' );
};

subtest 'a test never gets a directory outside the temporary one' => sub {
    local $ENV{HARNESS_ACTIVE} = 1;
    local $ENV{TMPDIR}         = '/bogus/tmp';

    local $ENV{TROG_PROVISIONER_CONFIG} = '/bogus/etc/trog-provisioner';
    my $exported = ( exception { Trog::Config->dir } ) // q{};
    like( $exported, $REFUSED, 'a variable that the shell exports, which names another directory, is refused' );
    is( index( $exported, '/bogus/etc/trog-provisioner, which is outside /bogus/tmp.' ), 38, 'and the refusal names both directories' );

    delete local $ENV{TROG_PROVISIONER_CONFIG};
    local $Trog::Config::DIR = $Trog::Config::DEFAULT;
    my $default = ( exception { Trog::Config->dir } ) // q{};
    like( $default, $REFUSED, 'and so is the default, when nothing names one' );
    is( index( $default, "$Trog::Config::DEFAULT," ), 38, 'and the refusal names it' );

    local $ENV{TROG_PROVISIONER_CONFIG} = '/bogus/tmpfoo/conf';
    like( exception { Trog::Config->dir }, $REFUSED, 'a directory that only starts with the same letters is outside it' );

    local $ENV{TROG_PROVISIONER_CONFIG} = '/bogus/tmp/conf';
    is( Trog::Config->dir, '/bogus/tmp/conf', 'and one under TMPDIR is inside, also with no stat of it' );

    local $ENV{TMPDIR} = '/bogus/tmp/';
    is( Trog::Config->dir, '/bogus/tmp/conf', 'also where TMPDIR ends with a slash' );
};

subtest 'outside a harness, the configuration is the real one' => sub {
    delete local $ENV{HARNESS_ACTIVE};
    delete local $ENV{TROG_PROVISIONER_CONFIG};
    is( Trog::Config->dir, $Trog::Config::DIR, 'the default, when nothing names another' );

    local $ENV{TROG_PROVISIONER_CONFIG} = '/bogus/etc/trog-provisioner';
    is( Trog::Config->dir, '/bogus/etc/trog-provisioner', 'and the variable, when it names one' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

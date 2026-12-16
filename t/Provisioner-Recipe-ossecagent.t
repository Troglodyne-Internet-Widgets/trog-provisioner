#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-ossecagent.t - the agent sends to the address of its
manager, and holds the key that its manager issues

=cut

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Test::More;
use Test::NoWarnings qw{had_no_warnings};
use Test::Fatal      qw{exception};
use Test::MockModule();

use FindBin::libs;

use_ok('Provisioner::Recipe::ossecagent') or BAIL_OUT('Provisioner::Recipe::ossecagent does not load');

my $recipe = 'Provisioner::Recipe::ossecagent'->new( output_dir => '/bogus', libdir => '.', target_packager => 'deb' );

subtest 'enrich' => sub {
    my %base = ( domain => 'guest.test.test', manager => 'logs.test.test', ipmap => { 'logs.test.test' => '192.0.2.9' } );

    my %opts = $recipe->enrich(%base);
    is( $opts{manager_ip}, '192.0.2.9', 'the agent sends to the address that the pool assigns the manager' );

    %opts = $recipe->enrich( %base, ipmap => {} );
    is( $opts{manager_ip}, q{}, 'and none when the pool assigns it none, so the guest looks up the name' );

    my $err = exception { $recipe->enrich( %base, manager => 'https://logs.test.test' ) };
    like( $err, qr/is[ ]a[ ]URL/, 'and the build stops on a URL, which names no host to send to' );
};

subtest 'grants' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration => sub { return { _shared => { 'guest.test.test' => ['tenant.test.test'] } } } );

    is_deeply(
        [ $recipe->grants( 'guest.test.test', manager => 'logs.test.test' ) ],
        [ { recipe => 'ossec', guest => 'logs.test.test', client => 'guest.test.test' } ],
        'the ossec recipe of the manager issues the key of the agent of this guest'
    );
    is_deeply( [ $recipe->grants('guest.test.test') ],                                 [], 'and a guest whose logs no manager reads holds nothing' );
    is_deeply( [ $recipe->grants( 'tenant.test.test', manager => 'logs.test.test' ) ], [], 'nor for a tenant, whose machine holds the key of its one agent' );
};

# bin/destroy asks with the configuration as the file holds it, where
# logshipper added this recipe and nothing names its manager.
subtest 'revocations' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine(
        configuration => sub {
            return {
                _base              => { logshipper        => { host => 'logs.test.test' } },
                _shared            => { 'guest.test.test' => ['tenant.test.test'] },
                'logs.test.test'   => { logcollector      => {} },
                'guest.test.test'  => {},
                'tenant.test.test' => {},
            };
        }
    );

    my @revoked = $recipe->revocations('guest.test.test');
    is( scalar @revoked,      1,                                                    'the destruction of a guest revokes the key of its agent' );
    is( $revoked[0]{guest},   'logs.test.test',                                     'on the collector whose manager reads its logs' );
    is( $revoked[0]{command}, '/usr/local/sbin/ossec-agent-revoke guest.test.test', 'with the command that removes the agent' );
    is_deeply( [ $recipe->revocations('tenant.test.test') ], [], 'and that of a tenant revokes nothing, because its machine keeps the agent' );
};

subtest 'enrich names the agent for the machine' => sub {
    my $cookbook = Test::MockModule->new('Provisioner::Cookbook');
    $cookbook->redefine( configuration => sub { return { _shared => { 'guest.test.test' => ['tenant.test.test'] } } } );

    my %base = ( manager => 'logs.test.test', ipmap => { 'logs.test.test' => '192.0.2.9' } );
    is( { $recipe->enrich( %base, domain => 'tenant.test.test' ) }->{agent}, 'guest.test.test', 'a tenant runs the agent of its machine' );
    is( { $recipe->enrich( %base, domain => 'guest.test.test' ) }->{agent},  'guest.test.test', 'and a machine its own' );
};

subtest 'machine_wide' => sub {
    is_deeply( { $recipe->machine_wide( manager => 'logs.test.test' ) }, { manager => 'logs.test.test' }, 'the one agent of a machine sends to one manager' );
};

subtest 'required_recipes' => sub {
    my %required = $recipe->required_recipes();
    is_deeply( { $required{configd}->() }, { languages => ['ossec'] }, 'configd makes ossec.conf, as on the manager' );
};

had_no_warnings();
done_testing();

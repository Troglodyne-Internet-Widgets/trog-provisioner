#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

=head1 NAME

t/Provisioner-Recipe-distrowatch.t - which feed C<distrowatch> hands C<deluged>, and
when its reaper runs

=cut

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use Cpanel::JSON::XS();

use FindBin::libs;

use Provisioner::Cookbook();

my %G = (
    domain      => 'seed.test.test',
    install_dir => '/opt/domains',
    script_dir  => '/root/bin',
    admin_user  => 'someadmin',
);

my $DISTROWATCH = 'https://distrowatch.com/news/torrents.xml';

# A fresh object for each configuration, because validate is memoized on it.
sub recipe {
    my ( $name, $dir ) = @_;
    return Provisioner::Cookbook->load( $name, distro => 'ubuntu' )->new(
        template_dirs   => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir      => $dir // tempdir( CLEANUP => 1 ),
        distro          => 'ubuntu',
        target_packager => 'deb',
    );
}

# Each file that a recipe generates, by name.
sub generated {
    my ( $name, %opts ) = @_;
    my $dir = tempdir( CLEANUP => 1 );
    my $r   = recipe( $name, $dir );
    $r->generate_files( $dir, %G, %opts );
    my %files = reverse $r->template_files();
    return {
        map {
            $_ => do { local ( @ARGV, $/ ) = "$dir/$_"; <> }
        } keys %files
    };
}

subtest 'required_recipes hands deluged the feed of DistroWatch, all of it' => sub {
    my %required = recipe('distrowatch')->required_recipes();
    is_deeply( { $required{deluged}->() }, { rss => { feeds => [ { url => $DISTROWATCH, name => 'distrowatch' } ] } }, 'the public feed by default, named for the reaper, with no match' );

    %required = recipe('distrowatch')->required_recipes( feed_url => 'https://mirror.test.test/torrents.xml' );
    is( ( { $required{deluged}->() }->{rss}{feeds}[0]{url} ), 'https://mirror.test.test/torrents.xml', 'or the mirror that the operator names' );

    my %opts = recipe('distrowatch')->validate(%G);
    is( $opts{feed_url}, $DISTROWATCH, 'and the schema says the same default' );
};

subtest 'deluged reads the feed, beside those of the operator' => sub {
    my %domain_conf = (
        distrowatch => {},
        deluged     => { rss => { feeds => [ { url => 'https://mine.test.test/rss', name => 'mine' } ] } },
    );
    Provisioner::Cookbook->resolve_dependencies(
        modules       => [qw{distrowatch deluged}],
        domain_conf   => \%domain_conf,
        global_config => {%G},
        distro        => 'ubuntu',
        provisioner   => { template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'), output_dir => tempdir( CLEANUP => 1 ), distro => 'ubuntu' },
        domain        => $G{domain},
    );

    my $files = generated( 'deluged', %{ $domain_conf{deluged} } );
    my %feeds = map { ( $_->{name} => $_ ) } @{ Cpanel::JSON::XS->new->decode( $files->{'deluged_rss.json'} )->{feeds} };
    is_deeply( $feeds{distrowatch}, { url => $DISTROWATCH, name => 'distrowatch' }, 'the feed of DistroWatch reaches deluged-rss, with no match' );
    ok( $feeds{mine}, 'and the feed of the operator stays' );
};

subtest 'the reaper runs on its schedule, as debian-deluged, with its grace' => sub {
    my $files = generated('distrowatch');
    like( $files->{'distrowatch_reaper.timer'}, qr/^OnCalendar=daily$/m, 'daily by default' );
    my ($exec) = $files->{'distrowatch_reaper.service'} =~ m/^ExecStart=([^\n]*)$/m;
    is( $exec, '/usr/local/bin/distrowatch-reaper --feed distrowatch --grace-days 30', 'for the feed of DistroWatch, after 30 days' );
    like( $files->{'distrowatch_reaper.service'}, qr/^User=debian-deluged$/m, 'as the account of the daemon' );

    $files = generated( 'distrowatch', schedule => 'Mon *-*-* 04:00:00', grace_days => 7 );
    like( $files->{'distrowatch_reaper.timer'},   qr/^OnCalendar=Mon[ ][*]-[*]-[*][ ]04:00:00$/m, 'on the schedule of the operator' );
    like( $files->{'distrowatch_reaper.service'}, qr/--grace-days[ ]7$/m,                         'with the grace of the operator' );

    foreach my $bad ( "daily\nExecStart=/bogus", 'daily; rm', q{} ) {
        like( exception { recipe('distrowatch')->validate( %G, schedule => $bad ) }, qr/schedule/, "a schedule of '$bad' is refused, because it goes unquoted into the timer" );
    }
    like( exception { recipe('distrowatch')->validate( %G, grace_days => 0 ) }, qr/grace_days/, 'and a grace of no days, which would remove a release the day its successor arrived' );
};

subtest 'reaper false installs no timer' => sub {
    my @on = split m/\n/, recipe('distrowatch')->render(%G);
    ok( grep( { m/systemctl[ ]enable[ ]distrowatch-reaper[.]timer/ } @on ),                                                     'the timer is enabled by default' );
    ok( grep( { $_ eq '/root/bin/queue_postrun_task systemctl start distrowatch-reaper.timer' } @on ),                          'and starts after the build' );
    ok( grep( { $_ eq 'install -o root -g root -m 0755 /root/bin/distrowatch_reaper /usr/local/bin/distrowatch-reaper' } @on ), 'and the reaper is installed' );

    my @off = split m/\n/, recipe('distrowatch')->render( %G, reaper => 0 );
    ok( !grep( { m/distrowatch-reaper[.](?:timer|service)/ } @off ), 'with the reaper off, neither unit is installed' );
    ok( grep( { m{/usr/local/bin/distrowatch-reaper\z} } @off ),     'but the program is, for a dry run by hand' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

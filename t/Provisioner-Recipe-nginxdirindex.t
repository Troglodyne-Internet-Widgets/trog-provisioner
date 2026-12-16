#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-nginxdirindex.t - the names the directory index answers to

=cut

## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Test::More;
use Test::NoWarnings;
use File::Temp qw{tempdir};

use FindBin::libs;

use Provisioner::Cookbook();

my $dir = tempdir( CLEANUP => 1 );
my $r   = Provisioner::Cookbook->load( 'nginxdirindex', distro => 'ubuntu' )->new(
    template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
    output_dir    => $dir,
    distro        => 'ubuntu',
);

# The aliases that bin/new_config hands every recipe.
$r->generate_files(
    $dir,
    domain      => 'index.test.test',
    install_dir => '/opt/domains',
    admin_user  => 'someadmin',
    script_dir  => '/root/bin',
    main_ip     => '192.0.2.9',
);
my $conf = do { local ( @ARGV, $/ ) = "$dir/nginxdirindex.domain.conf"; <> }
  // q{};

# Each server block reads its names and its limits from the files that nginx
# writes for the vhost of the domain.  Provisioner::Recipe::nginx decides what
# is in them.
my @includes = $conf =~ m{^ \s* include \s+ (\S+) ; }xmg;
is_deeply(
    \@includes,
    [ map { ( '/etc/nginx/names/index.test.test.conf', '/etc/nginx/limits/index.test.test.conf*', "/etc/nginx/proxied/index.test.test.$_.conf*" ) } 443, 80 ],
    'each server block includes the names and the limits of the vhost of the domain, and the listener for a proxy on its port when there is one'
);
my @own = $conf =~ m{^ \s* server_name \s+ ([^;]+) ; }xmg;
is_deeply( \@own, [ ('www.index.test.test') x 2 ], 'and names www, which this recipe serves, itself' );

my %required = $r->required_recipes( domain => 'index.test.test' );
is_deeply( { $required{nginx}->( domain => 'index.test.test' ) }, { sites => [qw{index.test.test www.index.test.test}] }, 'the vhost is declared to nginx as the one that serves the domain, and www' );

subtest 'root says which directory both server blocks list' => sub {
    my @roots = $conf =~ m{^ \s* root \s+ (\S+) ; }xmg;
    is_deeply( \@roots, [ ('/opt/domains/index.test.test') x 2 ], 'the domain directory by default' );

    my $out    = tempdir( CLEANUP => 1 );
    my $tenant = Provisioner::Cookbook->load( 'nginxdirindex', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $out,
        distro        => 'ubuntu',
    );
    $tenant->generate_files( $out, domain => 'index.test.test', install_dir => '/opt/domains', admin_user => 'someadmin', script_dir => '/root/bin', root => '/srv/bogus/share' );
    my $shared = do { local ( @ARGV, $/ ) = "$out/nginxdirindex.domain.conf"; <> }
      // q{};
    is_deeply( [ $shared =~ m{^ \s* root \s+ (\S+) ; }xmg ], [ ('/srv/bogus/share') x 2 ], 'and the root that the operator names, in both' );

    my $died = eval { $tenant->validate( domain => 'index.test.test', install_dir => '/opt/domains', root => 'relative/dir' ); 1 } ? q{} : $@;
    like( $died, qr/root/, 'a relative root is refused' );
};

# The two find lines of the fragment, run on a directory of files with
# different modes, as the guest runs them.
subtest 'the fragment opens to nginx only what lacks read access, and no dot entry' => sub {
    my $root = tempdir( CLEANUP => 1 );
    mkdir "$root/closed" or die "Cannot make $root/closed: $!";
    my %files = ( 'closed/file' => '0600', 'open' => '0644', '.ssh' => '0700' );
    foreach my $name ( sort keys %files ) {
        open( my $fh, '>', "$root/$name" )        or die "Cannot write $root/$name: $!";
        close $fh                                 or die "Cannot write $root/$name: $!";
        chmod( oct $files{$name}, "$root/$name" ) or die "Cannot chmod $root/$name: $!";
    }
    chmod( 0700, "$root/closed", $root ) or die "Cannot chmod $root: $!";

    my $out    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'nginxdirindex', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => $out,
        distro        => 'ubuntu',
    );
    my @finds = grep { m/\Afind[ ]/ } split m/\n/, $recipe->render( domain => 'index.test.test', install_dir => '/opt/domains', admin_user => 'someadmin', script_dir => '/root/bin', root => $root );
    is( scalar @finds, 2, 'the fragment walks the root twice' );
    foreach my $find (@finds) {
        is( system( 'bash', '-c', $find ), 0, "and '$find' succeeds" );
    }

    my %mode = map { $_ => sprintf( '%04o', ( stat "$root/$_" )[2] & oct '7777' ) } ( keys %files, 'closed', q{.} );
    is( $mode{'closed/file'}, '0604', 'a file nobody else could read becomes readable' );
    is( $mode{closed},        '0705', 'a directory becomes readable and searchable' );
    is( $mode{'.ssh'},        '0700', 'a dot entry keeps its mode' );
    is( $mode{q{.}},          '0705', 'and the root becomes listable' );
    is( $mode{open},          '0644', 'a file that is open already keeps its mode' );
};

Test::NoWarnings::had_no_warnings();

done_testing();

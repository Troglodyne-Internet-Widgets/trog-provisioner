#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-perllsp.t - the vim plugins: pinned, fetched as tarballs,
and replaced rather than cloned over

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

my $SHA = 'a' x 40;

sub recipe {
    return Provisioner::Cookbook->load( 'perllsp', distro => 'ubuntu' )->new(
        template_dirs => Provisioner::Cookbook->template_dirs('ubuntu'),
        output_dir    => tempdir( CLEANUP => 1 ),
        distro        => 'ubuntu',
    );
}

sub rendered {
    my (%extra) = @_;
    return recipe()->render( admin_user => 'admin', script_dir => '/root/bin', %extra );
}

subtest 'the vim-lsp family, each pinned to a commit' => sub {
    my %opts = recipe()->validate();

    is_deeply( [ map { $_->{dir} } @{ $opts{plugins} } ], [qw{async asyncomplete-lsp.vim asyncomplete.vim vim-lsp}], 'all four, in directory order' );
    ok( !( grep { $_->{ref} !~ m/\A[\da-f]{40}\z/ } @{ $opts{plugins} } ), 'every one at a commit rather than a branch' );

    # On the members, so one more plugin is not four fewer.
    my %added = recipe()->validate( vim_plugins => { 'vim-surround' => { repo => 'tpope/vim-surround', ref => $SHA } } );
    is( scalar @{ $added{plugins} }, 5, 'naming another adds it to the defaults' );

    my %moved = recipe()->validate( vim_plugins => { 'vim-lsp' => { repo => 'prabirshrestha/vim-lsp', ref => $SHA } } );
    my ($lsp) = grep { $_->{dir} eq 'vim-lsp' } @{ $moved{plugins} };
    is( $lsp->{ref}, $SHA, 'and naming a default moves its pin' );
};

subtest 'what it will not take' => sub {
    like( exception { recipe()->validate( vim_plugins => { x => { repo => 'o/r', ref => 'master' } } ) }, qr/ref/, 'a branch, which moves' );
    like( exception { recipe()->validate( vim_plugins => { x => { repo => 'o/r' } } ) },                  qr/ref/, 'no commit at all' );

    # The fragment empties this directory before unpacking into it.
    like( exception { recipe()->validate( vim_plugins => { '..' => { repo => 'o/r', ref => $SHA } } ) }, qr/plain[ ]directory[ ]name/, 'a directory that is not one plain path component' );
};

subtest 'the fragment fetches each pinned tarball into an emptied directory' => sub {
    my $out   = rendered();
    my $start = '/home/admin/.vim/pack/lsp/start';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

    my $ref = '2082d13bb195f3203d41a308b89417426a7deca1';    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

    # The four lines for one plugin, from its fetch on.
    my @lines = split( m/\n/, $out );
    my ($at)  = grep { index( $lines[$_], q{/async.vim/tar.gz/} ) >= 0 } 0 .. $#lines;
    my @async = @lines[ $at .. $at + 3 ];
    like( $async[0], qr{^curl[ ]-fsSL[ ]--retry[ ]3[ ]--retry-all-errors[ ]-o[ ]'perllsp\.async\.tar\.gz'[ ]'https://codeload\.github\.com/prabirshrestha/async\.vim/tar\.gz/\Q$ref\E'$}, 'fetched as the pinned commit' );                                            ## no critic (RegularExpressions::ProhibitComplexRegexes)
    like( $async[1], qr{^rm[ ]-rf[ ]'\Q$start\E/async'$},                                                                                                                                 'into a directory emptied first, so a re-provision does not fail on it' );
    like( $async[3], qr{^tar[ ]-xzf[ ]'perllsp\.async\.tar\.gz'[ ]--strip-components=1[ ]-C[ ]'\Q$start\E/async'$},                                                                       'unpacked without the directory codeload wraps it in' );                     ## no critic (RegularExpressions::ProhibitComplexRegexes)

    # Make eats a single dollar before the shell sees it.
    unlike( $out, qr/(?<!\$)\$(?!\$)/, 'and nothing in it is a make variable by accident' );
};

subtest 'the server is a release tarball, refused unless its SHA-256 matches' => sub {
    my %opts = recipe()->validate();
    is( index( $opts{server_url}, 'https://github.com/teodesian/PerlNavigator/releases/download/' ), 0, 'by default, a release of the fork' );
    like( $opts{server_sha256}, qr/\A[\da-f]{64}\z/, 'with the SHA-256 of its tarball' );

    my $url   = 'https://cpan.test.test/perlnavigator-server-9.9.9.tgz';
    my $sha   = 'b' x 64;
    my @lines = split( m/\n/, rendered( server_url => $url, server_sha256 => $sha ) );
    my ($at)  = grep { index( $lines[$_], 'perllsp.server.tgz' ) >= 0 } 0 .. $#lines;
    is_deeply(
        [ @lines[ $at .. $at + 2 ] ],
        [ "curl -fsSL --retry 3 --retry-all-errors -o perllsp.server.tgz '$url'", "echo '$sha  perllsp.server.tgz' | sha256sum -c --quiet -", 'npm install -g ./perllsp.server.tgz' ],
        'fetched, checked, and only then installed'
    );
    ok( !( grep { m/npm[ ]install[ ]-g[ ]perlnavigator-server/ } @lines ), 'and the package of npm is not installed as well' );

    is_deeply( [ recipe()->fetch_hosts( server_url => $url ) ], [qw{codeload.github.com cpan.test.test}], 'the cache fronts the host of the tarball' );
    is_deeply( [ recipe()->fetch_hosts() ],                     [qw{codeload.github.com github.com}],     'which is github.com by default' );

    like( exception { recipe()->validate( server_url    => 'http://cpan.test.test/x.tgz' ) },   qr/server_url/,    'a URL that is not https' );
    like( exception { recipe()->validate( server_url    => "https://cpan.test.test/x'.tgz" ) }, qr/server_url/,    'a URL that would end the quotes of the fragment' );
    like( exception { recipe()->validate( server_sha256 => 'B' x 64 ) },                        qr/server_sha256/, 'a SHA-256 that is not lower-case hex' );
    like( exception { recipe()->validate( server_sha256 => 'b' x 63 ) },                        qr/server_sha256/, 'or is one digit short' );
};

# perllsp does not require perl, so a guest can run it with the system perl.
subtest 'the vimrc looks for the built perl only on a guest that builds one' => sub {
    foreach my $case ( [ [qw{perllsp}], 0 ], [ [qw{perl perllsp}], 1 ] ) {
        my ( $modules, $built ) = @$case;
        my $dir = tempdir( CLEANUP => 1 );
        recipe()->generate_files( $dir, domain => 'lsp.test.test', install_dir => '/opt/domains', admin_user => 'admin', script_dir => '/root/bin', main_ip => '192.0.2.9', modules => $modules );
        my $vimrc = do { local ( @ARGV, $/ ) = "$dir/perllsp.vim"; <> }
          // q{};
        my $what = join( ' and ', @$modules );
        if ($built) {
            like( $vimrc, qr{/opt/perl5}, "a guest with $what looks under /opt/perl5" );
        }
        else {
            unlike( $vimrc, qr{/opt/perl5|perl[ ]recipe[ ]is[ ]active}, "a guest with $what does not" );
        }
    }
};

Test::NoWarnings::had_no_warnings();

done_testing;

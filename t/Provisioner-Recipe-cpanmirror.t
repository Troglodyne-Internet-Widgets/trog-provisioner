#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-cpanmirror.t - the CPAN mirror and its darkpan: what the
recipe writes, and what the upload application lets in

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};
use File::Path  qw{make_path};
use File::Slurper();
use File::Slurper::Temp();
use Archive::Tar();
use IO::Uncompress::Gunzip();
use HTTP::Request::Common qw{POST};
use MIME::Base64          qw{encode_base64};
use Plack::Test();
use Plack::Util();

use FindBin::libs;

# Never the installation's real /etc/trog-provisioner: what these assert on
# should not depend on which machine they run on, or on what is deployed there.
## no critic (CompileTime) -- setting it at compile time is the point:
## anything that reads it must be loaded after, not before.
BEGIN { require File::Temp; $ENV{TROG_PROVISIONER_CONFIG} = File::Temp::tempdir( CLEANUP => 1 ) }    ## no critic (Variables::RequireLocalizedPunctuationVars) -- read after BEGIN returns, so it cannot be local to it

use Provisioner::Cookbook();

my $DOMAIN = 'cpanmirror.test.test';                                                                 ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a literal, which every match that uses it quotes with \Q

sub generated {
    my (%extra) = @_;

    my $dir    = tempdir( CLEANUP => 1 );
    my $recipe = Provisioner::Cookbook->load( 'cpanmirror', distro => 'ubuntu' )->new(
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

    my @written = $recipe->generate_files( $dir, %vars );
    return ( $dir, \@written, $recipe, \%vars );
}

sub slurp { my ( $dir, $file ) = @_; return File::Slurper::read_text("$dir/$file") }

# The text of each server block of the vhost, keyed on its port.
sub servers {
    my ($vhost) = @_;
    my %by_port;
    foreach my $block ( split m/^server[ ]\{$/m, $vhost ) {
        my ($port) = $block =~ m/^\s+listen[ ](\d+)/m or next;
        $by_port{$port} = $block;
    }
    return %by_port;
}

subtest 'minicpanrc says what to mirror and where to put it' => sub {
    my ($dir) = generated( remote => 'https://cpan.test.test/', spool => '/srv/cpan' );
    my $conf = slurp( $dir, 'cpanmirror.minicpanrc' );

    like( $conf, qr{^local:[ ]+/srv/cpan/mirror$}m,           'the copy goes under the spool' );
    like( $conf, qr{^remote:[ ]+https://cpan\.test\.test/$}m, 'from the configured remote' );
    like( $conf, qr/^skip_perl:[ ]+1$/m,                      'without the tarballs of perl itself' );

    # CPAN::Mini makes its directories 0711.  nginx runs as another account, and
    # autoindex cannot list a directory that it cannot read.
    like( $conf, qr/^dirmode:[ ]+0755$/m, 'with directories that nginx can list' );
};

subtest 'the sync is a unit systemd will not kill, and it records when it finished' => sub {
    my ($dir) = generated( spool => '/srv/cpan' );
    my $unit = slurp( $dir, 'cpanmirror.service' );

    like( $unit, qr/^Type=oneshot$/m,      'a oneshot' );
    like( $unit, qr/^TimeoutStartSec=0$/m, 'with no start timeout' );
    like( $unit, qr/^User=cpanmirror$/m,   'as its own account' );
    my $minicpan = qr{/usr/bin/minicpan[ ]};
    like( $unit, qr{^ExecStart=$minicpan.*-C[ ]/etc/cpanmirror/minicpanrc$}m, 'running minicpan with its configuration' );

    # A oneshot runs its ExecStart lines in order, and stops at the first that
    # fails, so the stamp says that a sync finished.
    my @exec = $unit =~ m/^ExecStart=(\N*)$/mg;
    is( scalar @exec, 2, 'then one more command' );
    like( $exec[1] // q{}, qr{/srv/cpan/var/last_sync},        'which writes the time of the finished sync' );
    like( $unit,           qr{^RequiresMountsFor=/srv/cpan$}m, 'and it waits for the mounts of the spool' );
};

subtest 'own_spool decides whether the spool is given to the account of the sync' => sub {

    # A recipe for each case, because generate_files fixes the variables that
    # a later render of the same recipe sees.
    my $spool = sub {
        my (%opts) = @_;
        my ( undef, undef, $recipe, $vars ) = generated( spool => '/srv/cpan', %opts );
        return [ grep { m{\A (?:mkdir|chown|chmod|runuser) [ ] .* /srv/cpan}x } split m/\n/, $recipe->render(%$vars) ];
    };
    my $children = q{'/srv/cpan/mirror' '/srv/cpan/var'};

    is_deeply(
        $spool->(),
        [ q{mkdir -p '/srv/cpan'}, q{chown cpanmirror:cpanmirror '/srv/cpan'}, "runuser -u cpanmirror -- mkdir -p $children" ],
        'by default the spool belongs to cpanmirror, which makes the directories of the copy'
    );
    is_deeply(
        $spool->( own_spool => 0 ),
        [ q{mkdir -p '/srv/cpan'}, "mkdir -p $children", "chmod 0777 $children" ],
        'on a share that ignores ownership, root makes them writable by every account, which the -w of minicpan reads, and no line gives them to an account'
    );
};

subtest 'the refresh goes through that same unit' => sub {
    my ($dir) = generated( refresh => '30 4 * * 6' );
    like( slurp( $dir, 'cpanmirror.cron' ), qr/^30[ ]4[ ]\*[ ]\*[ ]6[ ]root[ ]systemctl[ ]start[ ]--no-block[ ]cpanmirror\.service$/m, 'on the configured schedule' );    ## no critic (RegularExpressions::ProhibitComplexRegexes)

    like( exception { generated( refresh => "15\n2 * * *" ) }, qr/refresh/, 'and a schedule that is not one line of five fields is refused' );
};

subtest 'a remote that the firewall would not let the sync reach is refused' => sub {

    # ufw denies outgoing traffic, and only the profile of nginx opens 80 and
    # 443.  A remote on another port is a sync that never connects.
    like( exception { generated( remote => 'https://cpan.test.test:8443/' ) }, qr/remote/, 'a port' );
    like( exception { generated( remote => 'ftp://cpan.test.test/' ) },        qr/remote/, 'a scheme that is not http or https' );
    like( exception { generated( remote => 'https://u@cpan.test.test/' ) },    qr/remote/, 'user info, which is a credential in the configuration' );
    is( exception { generated( remote => 'http://cpan.test.test/CPAN/' ) }, undef, 'while http, a host and a path pass' );
};

subtest 'the vhost serves both copies on 80 and 443, and takes uploads only over TLS' => sub {
    my ($dir) = generated( path => '/CPAN', spool => '/srv/cpan', darkpan => { path => '/pan', max_upload_mb => 12 } );
    my %server = servers( slurp( $dir, 'cpanmirror.nginx.conf' ) );

    is_deeply( [ sort keys %server ], [qw{443 80}], 'one server on each port' );
    foreach my $port (qw{80 443}) {
        my $block = $server{$port} // q{};
        like( $block, qr/^\s+server_name[ ]192\.0\.2\.9;$/m,                        "$port answers for the address" );
        like( $block, qr{^\s+include[ ]/etc/nginx/names/\Q$DOMAIN\E\.conf;$}m,      "$port answers for the names of the domain" );
        like( $block, qr{^\s+location[ ]/CPAN/[ ]\{\s+alias[ ]/srv/cpan/mirror/;}m, "$port serves the mirror" );
        like( $block, qr{^\s+location[ ]/pan/[ ]\{\s+alias[ ]/var/lib/darkpan/;}m,  "$port serves the darkpan" );
        like( $block, qr{^\s+include[ ]/etc/nginx/cpanmirror\.d/\*\.conf;$}m,       "$port serves what other recipes add beside the mirror" );
    }

    unlike( $server{80} // q{}, qr/authenquery/, 'port 80 takes no upload, which would carry a password in the clear' );
    like( $server{443}  // q{}, qr{^\s+location[ ]=[ ]/authenquery[ ]\{}m,                    'port 443 takes them' );
    like( $server{443}  // q{}, qr/^\s+client_max_body_size[ ]12m;$/m,                        'up to the configured size' );
    like( $server{443}  // q{}, qr{^\s+ssl_certificate\s+/etc/ssl/certs/\Q$DOMAIN\E\.pem;$}m, 'with the certificate of the domain' );
};

subtest 'an uploader is a name and a password, and nothing that breaks the file of uploaders' => sub {
    my %bad = (
        'a colon in the name, which Basic Auth splits on' => { name => 'a:b', password => 'x' },
        'a name that is not an account name'              => { name => 'Bob', password => 'x' },
        'no password'                                     => { name => 'bob' },
        'a newline in the password, which ends its line'  => { name => 'bob', password => "x\ny" },
        'an empty password'                               => { name => 'bob', password => q{} },
    );
    foreach my $what ( sort keys %bad ) {
        like( exception { generated( darkpan => { uploaders => [ $bad{$what} ] } ) }, qr/uploaders/, "refused: $what" );
    }

    # Xslate escapes for HTML.  A password must reach the file as it was written.
    my ($dir) = generated( darkpan => { uploaders => [ { name => 'bob', password => q{p&ss<w'rd} } ] } );
    is( slurp( $dir, 'cpanmirror.darkpan.users' ), "bob:p&ss<w'rd\n", 'and the file holds each password as the operator wrote it' );
};

subtest 'what it needs, and what a rebuild keeps' => sub {
    my ( undef, undef, $recipe, $vars ) = generated();

    my %required = $recipe->required_recipes();
    is_deeply( [ sort keys %required ], [qw{cron nginx perl}],                            'nginx to serve, cron to start the sync, and perl for the upload application' );
    is_deeply( { $required{cron}->() }, { files => { cpanmirror => 'cpanmirror.cron' } }, 'cron installs the schedule' );

    my @installs = map { @{ $_->{install} // [] } } @{ { $required{perl}->() }->{cpan_deps} };
    is_deeply( [ sort @installs ], [qw{OrePAN2::Server Starman}], 'perl installs the darkpan server and the server that runs it' );

    # The mirror is a copy of CPAN, which a sync fetches again.  The darkpan
    # holds what was uploaded, which nothing else has.
    is_deeply( { $recipe->remote_files( '/opt/domains', $DOMAIN ) }, { '/var/lib/darkpan/' => 'darkpan/' }, 'only the darkpan is salvaged, and not the mirror' );
    is_deeply(
        { $recipe->restores(%$vars) },
        { '/var/lib/darkpan' => { from => "/opt/domains/$DOMAIN/darkpan" } },
        'and it goes back where the upload application writes'
    );
    ok( !$recipe->is_multi_tenant(), 'one mirror on a machine' );
};

# A distribution with one module, as a tarball in $dir.
sub probe_tarball {
    my ($dir) = @_;
    my $tar = Archive::Tar->new();
    $tar->add_data( 'Acme-TrogProbe-0.001/lib/Acme/TrogProbe.pm', "package Acme::TrogProbe;\nour \$VERSION = '0.001';\n1;\n" );
    $tar->add_data( 'Acme-TrogProbe-0.001/META.json',             '{"name":"Acme-TrogProbe","version":"0.001","meta-spec":{"version":2},"abstract":"probe","author":["nobody"],"license":["perl_5"],"dynamic_config":0,"release_status":"stable"}' );
    my $file = "$dir/Acme-TrogProbe-0.001.tar.gz";
    $tar->write( $file, Archive::Tar::COMPRESS_GZIP() ) or die $tar->error;
    return $file;
}

subtest 'the upload application takes a distribution from an uploader, and nothing else' => sub {
    my ($dir) = generated( darkpan => { uploaders => [ { name => 'bob', password => 'sekrit' } ] } );

    # The rendered application, pointed at a directory of this test.
    my $work    = tempdir( CLEANUP => 1 );
    my $darkpan = "$work/darkpan";
    make_path($darkpan);
    File::Slurper::Temp::write_text( "$work/users", slurp( $dir, 'cpanmirror.darkpan.users' ) );
    my $psgi = slurp( $dir, 'cpanmirror.darkpan.psgi' );
    is( ( $psgi =~ s{/var/lib/darkpan}{$darkpan}g ), 1, 'the application names the darkpan once' );
    ok( ( $psgi =~ s{/etc/cpanmirror/darkpan[.]users}{$work/users}g ), q{and the file of uploaders} );
    File::Slurper::Temp::write_text( "$work/app.psgi", $psgi );

    my $app   = Plack::Util::load_psgi("$work/app.psgi");
    my $test  = Plack::Test->create($app);
    my $probe = probe_tarball($work);
    my %auth  = ( Authorization => 'Basic ' . encode_base64( 'bob:sekrit', q{} ) );

    my $upload = sub {
        my ( $headers, %form ) = @_;
        return $test->request( POST '/authenquery', Content_Type => 'form-data', %$headers, Content => [%form] );
    };

    is( $upload->( {}, pause99_add_uri_httpupload => [$probe], HIDDENNAME => 'bob' )->code, 401, 'no password is refused' );
    is( $upload->( { Authorization => 'Basic ' . encode_base64( 'bob:wrong', q{} ) }, pause99_add_uri_httpupload => [$probe] )->code, 401, 'and so is a wrong one' );

    # The upload server of OrePAN2 also takes a module parameter.  It fetches a
    # git or http URL, or copies a local file, as the account of the darkpan,
    # into a directory that anyone can read.
    is( $upload->( \%auth, module => "$work/users", author => 'bob' )->code, 400, 'a path on the guest in place of a file is refused' );
    ok( !-e "$darkpan/authors", 'and nothing was copied into the darkpan' );

    # The server joins the name of the file to its temporary directory as sent.
    is( $upload->( \%auth, pause99_add_uri_httpupload => [ $probe, '../../escape.tar.gz' ] )->code, 400, 'a file name with a directory in it is refused' );

    my $ok = $upload->( \%auth, pause99_add_uri_httpupload => [$probe], HIDDENNAME => 'bob' );
    is( $ok->code, 200, 'an uploader with a distribution is let in' ) or diag $ok->content;

    my $index = "$darkpan/modules/02packages.details.txt.gz";
    ok( -e $index, 'and the darkpan has an index' );
    IO::Uncompress::Gunzip::gunzip( $index => \my $packages ) or diag $IO::Uncompress::Gunzip::GunzipError;
    my $tarball = qr{B/BO/BOB/Acme-TrogProbe-0\.001\.tar\.gz};
    like( $packages // q{}, qr{^Acme::TrogProbe\s+0\.001\s+$tarball$}m, 'which cpanm can find the module in' );
};

Test::NoWarnings::had_no_warnings();

done_testing;

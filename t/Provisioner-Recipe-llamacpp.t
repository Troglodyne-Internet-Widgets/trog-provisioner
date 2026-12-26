#!/usr/bin/env perl
use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

=head1 NAME

t/Provisioner-Recipe-llamacpp.t - what the llamacpp recipe makes of its models, and who it lets reach them

=cut

use Test::More;
use Test::NoWarnings;
use Test::Fatal qw{exception};
use File::Temp  qw{tempdir};

use FindBin::libs;

use Provisioner::Cookbook();

my %PROV = (
    template_dirs   => Provisioner::Cookbook->template_dirs('ubuntu'),
    output_dir      => tempdir( CLEANUP => 1 ),
    distro          => 'ubuntu',
    target_packager => 'deb',
);

my %G = (
    domain      => 'llm.test.test',
    install_dir => '/opt/hosts',
    script_dir  => '/root/bin',
    admin_user  => 'someadmin',
    user        => 'llm',
);

my $SHA = 'a' x 64;

# A model with a drafter, which is the shape that has the most keys.
my %MUSE = (
    repo             => 'meta-models/Muse-Glimmer-1.5-30B-GGUF',
    file             => { name => 'model.gguf', sha256 => $SHA },
    draft            => { name => 'draft.gguf', sha256 => 'b' x 64 },
    ctx_size         => 131072,
    reasoning_effort => 'high',
    sampling         => { temp => 1.0, top_p => 0.95, top_k => 64 },
);

sub recipe { return Provisioner::Cookbook->load( 'llamacpp', distro => 'ubuntu' )->new(%PROV) }

sub config (@overrides) { return ( %G, cuda_arch => '89', models => { muse => {%MUSE} }, @overrides ) }

subtest 'each model is a section of the presets, with its files under the domain' => sub {
    my %got = recipe()->validated( config() );
    my ($muse) = @{ $got{presets} };
    is( $muse->{name}, 'muse', 'one section, named as a client asks for the model' );
    my %pairs = map { $_->{key} => $_->{value} } @{ $muse->{pairs} };
    is_deeply(
        \%pairs,
        {
            model                => '/opt/hosts/llm.test.test/models/model.gguf',
            'model-draft'        => '/opt/hosts/llm.test.test/models/draft.gguf',
            'spec-type'          => 'draft-dflash',
            'spec-draft-n-max'   => 15,
            'n-gpu-layers-draft' => 'all',
            'ctx-size'           => 131072,
            'reasoning-effort'   => 'high',
            temp                 => 1.0,
            'top-p'              => 0.95,
            'top-k'              => 64,
        },
        'with the keys of llama-server, and the defaults of the drafter'
    );
    is_deeply( [ map { $_->{name} } @{ $got{model_files} } ], [qw{model.gguf draft.gguf}], 'and both files to download' );
    is( $got{model_files}[0]{revision}, 'main', 'from the main branch, when no revision is named' );
    is( $got{first_model},              'muse', 'which is the model that the guest test asks' );

    my $presets = recipe()->render_file( 'files/llamacpp.presets.ini.tt', config() );
    ok( index( $presets, "\n[muse]\nmodel = /opt/hosts/llm.test.test/models/model.gguf\n" ) >= 0, 'the presets file has the section' ) or diag $presets;
    like( $presets, qr/^reasoning-effort[ ]=[ ]high$/m, 'and its thinking level' );
    unlike( $presets, qr/mmproj/, 'and no projector, which this model does not name' );

    %got   = recipe()->validated( config( models => { muse => { ( map { $_ => $MUSE{$_} } grep { $_ ne q{reasoning_effort} } keys %MUSE ), preset => { q{cache-type-k} => q{q4_1} } } } ) );
    %pairs = map { $_->{key} => $_->{value} } @{ $got{presets}[0]{pairs} };
    ok( !exists $pairs{'reasoning-effort'}, 'without a level, the chat template decides' );
    is( $pairs{'cache-type-k'}, 'q4_1', 'and a key that the schema does not know goes in through preset' );
};

subtest 'a configuration that cannot be served is refused before a guest is built' => sub {
    ok( exception { recipe()->validated( config( models => {} ) ) },                                                                      'no model' );
    ok( exception { recipe()->validated( config( models => { muse => { %MUSE, file => { name => 'm.gguf', sha256 => 'A' x 64 } } } ) ) }, 'a SHA-256 that sha256sum would never print' );
    ok( exception { recipe()->validated( config( models => { muse => { %MUSE, file => { name => '../m.gguf', sha256 => $SHA } } } ) ) },  'a file outside the directory of the models' );
    ok( exception { recipe()->validated( config( models => { muse => { %MUSE, reasoning_effort => 'max' } } ) ) },                        'a level that llama.cpp does not know' );
    ok( exception { recipe()->validated( config( models => { muse => { %MUSE, preset => { '--ctx-size' => 1 } } } ) ) },                  'a preset key written as an option' );
};

subtest 'only the guest reaches it, unless it asks for a key' => sub {
    ok( !exception { recipe()->validated( config() ) }, 'on loopback, no key is needed' );
    like( exception { recipe()->validated( config( bind => '0.0.0.0' ) ) }, qr/api_key/, 'on any other address, a missing key is refused' );
    ok( !exception { recipe()->validated( config( bind => '0.0.0.0', api_key => 'not-a-real-key' ) ) }, 'and a key lets it listen there' );
    foreach my $bad ( "two\nlines", ' leading-space', q{"quoted"}, 'back\\slash', q{} ) {
        ok( exception { recipe()->validated( config( bind => '0.0.0.0', api_key => $bad ) ) }, 'a key that the environment file would not carry as it is is refused' );
    }

    is_deeply( [ recipe()->listens() ],                                  [qw{127.0.0.1:9931}], 'it claims its port on loopback by default' );
    is_deeply( [ recipe()->listens( bind => '0.0.0.0', port => 8080 ) ], [qw{8080}],           'and every address when it binds them all' );

    my $said = recipe()->render( config() );
    unlike( $said, qr/applications[.]d|llamacpp[.]env/, 'on loopback it opens no port and installs no key' );
    $said = recipe()->render( config( bind => '::1' ) );
    unlike( $said, qr/applications[.]d/, 'nor on the loopback of IPv6' );

    my %host = ( '127.0.0.1' => '127.0.0.1', '::1' => '[::1]', '0.0.0.0' => '127.0.0.1', q{::} => '[::1]', '192.0.2.7' => '192.0.2.7', '2001:db8::7' => '[2001:db8::7]' );
    foreach my $bind ( sort keys %host ) {
        my %enriched = recipe()->enrich( recipe()->validated( config( bind => $bind, api_key => 'not-a-real-key' ) ) );
        is( $enriched{client_host}, $host{$bind}, "the guest test reaches a server on $bind at $host{$bind}" );
    }
    $said = recipe()->render( config( bind => '0.0.0.0', api_key => 'not-a-real-key' ) );
    like( $said, qr{/etc/ufw/applications[.]d/llamacpp},                 'off loopback, ufw gets a profile for the port' );
    like( $said, qr{-m[ ]0600[ ]-o[ ]root[ ]-g[ ]root[ ]llamacpp[.]env}, 'and the key goes where only root reads it' );
};

subtest 'the fragment checks each download before it uses it' => sub {
    my $said  = recipe()->render( config() );
    my @lines = $said =~ m{^(if\ !\ echo\ .*?^fi)$}gms;
    is( scalar @lines, 2, 'one line for each file' ) or diag $said;
    ok( index( $lines[0], q{'https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B-GGUF/resolve/main/model.gguf'} ) >= 0, 'from the repository and the revision of the model' ) or diag $lines[0];
    ok( index( $lines[0], "echo '$SHA  /opt/hosts/llm.test.test/models/model.gguf.part' | sha256sum -c" ) < index( $lines[0], 'mv ' ), 'whose SHA-256 is checked before it is moved into place' );
    like( $said, qr/-DCMAKE_CUDA_ARCHITECTURES='89'/, 'and llama.cpp is built for the architecture of the GPU' );
};

subtest 'it needs the driver and the toolkit' => sub {
    my %required = recipe()->required_recipes();
    is_deeply( { $required{nvidia}->() }, { toolkit => 1 }, 'the nvidia recipe, with the toolkit to build against' );
    my @pkgs = Provisioner::Cookbook->load( 'nvidia', distro => 'ubuntu' )->new(%PROV)->deps( toolkit => 1 );
    is_deeply(
        \@pkgs,
        [qw{linux-modules-nvidia-620-server-open-generic nvidia-headless-no-dkms-620-server-open nvidia-utils-620-server nvidia-cuda-toolkit}],
        'which installs the open modules of the default branch, prebuilt, and the toolkit'
    );
};

Test::NoWarnings::had_no_warnings();

done_testing();

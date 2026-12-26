package Provisioner::Recipe::llamacpp;

#ABSTRACT: A llama.cpp server for local models, on a guest with an NVIDIA GPU.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use List::Util();

# A commit of llama.cpp, in full, because a short id can come to name two.
my $COMMIT = qr/\A [[:xdigit:]]{40} \z/;

# A repository of Hugging Face: an owner and a name.
my $HF_REPO = qr/\A [[:alnum:]_.-]+ \/ [[:alnum:]_.-]+ \z/;

# The name of a file in such a repository, with no directory in it.
my $FILE_NAME = qr/\A [[:alnum:]_.-]+ \z/;

my $SHA256 = qr/\A [\da-f]{64} \z/;

# The name of a model as a client asks for it, which is a section of the
# presets file.
my $MODEL_NAME = qr/\A [[:alnum:]_.-]+ \z/;

# CUDA architectures as CMake takes them: 89, or 86;89.
my $CUDA_ARCH = qr/\A \d+ (?: ; \d+ )* \z/;

# A key of the presets file, which is a long option of llama-server without its
# dashes.
my $PRESET_KEY = qr/\A [[:lower:]] [[:lower:][:digit:]-]* \z/;

# The addresses that only the guest itself reaches.
my @LOOPBACK = qw{127.0.0.1 ::1};

# A key as the environment file and the guest test can carry it unquoted:
# systemd strips quotes and backslashes from a value, and cuts it at a newline.
my $API_KEY = qr/\A [[:alnum:]._~+\/=-]+ \z/;

=head1 Provisioner::Recipe::llamacpp

=head2 CONFIGURATION

    somedomain:
        _global:
            hypervisor: gpuhost
            hostdev: "0000:01:00.0 0000:01:00.1"
            memory: 24576
            size: 107374182400
        llamacpp:
            cuda_arch: "89"
            models:
                muse-glimmer-1.5:
                    repo: meta-models/Muse-Glimmer-1.5-30B-GGUF
                    file:
                        name: Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf
                        sha256: "..."
                    draft:
                        name: dflash-Muse-Glimmer-1.5-30B-INT4-Q4_K.gguf
                        sha256: "..."
                    ctx_size: 131072
                    reasoning_effort: high
                    sampling: { temp: 1.0, top_p: 0.95, top_k: 64 }

=head2 DESCRIPTION

Serves the models of C<models> over HTTP, on C<bind> and C<port>, with the
router of llama.cpp: C<llama serve --models-preset>.  A client names a model,
and the router starts a server of llama.cpp for that model when the first
request for it comes.  Each server lets its model go after
C<sleep_idle_seconds> with no request, so a guest that nobody asks gives the
memory of its GPU back.

The router speaks the API of OpenAI at F</v1/chat/completions> and that of
Anthropic at F</v1/messages>.  So Claude Code and Pi can both use it, as other
clients of either API can.

The guest needs a GPU of its own.  C<hostdev> of L<Provisioner::Recipe::vm>
gives it one, and L<Provisioner::Recipe::nvidia>, which this recipe requires,
installs its driver and the CUDA toolkit.

=head2 The build

The fragment clones llama.cpp and builds the commit C<llamacpp_commit> with
CUDA, for the architectures in C<cuda_arch>, as the service user.  It builds
again only for another commit.  The build includes the kernels of flash
attention for each pair of cache types in C<fa_quants>.  llama.cpp builds a
few pairs by default, and a server that asks for a pair that it lacks refuses
to start.

=head2 The models

Each model is a section of F</etc/llamacpp-presets.ini>.  The section has the
path of the model, the drafter of speculative decoding and the projector for
images when the model has them, and its own settings.  C<reasoning_effort>
becomes C<reasoning-effort>, so it is the level of every client that does not
ask for one.  Without it, the chat template of the model decides.  C<preset>
adds any other key, as the long option of C<llama-server> without its dashes.

The fragment downloads each file from Hugging Face, at C<revision>, and checks
it against C<sha256>.  A file whose SHA-256 is wrong is deleted, and the build
stops.  A download that stops part way is resumed by the next build.  A file
that is already there with the right SHA-256 is not downloaded again.  The
models are large, so give the guest the C<size> of the files and the build
with room to spare.

=head2 Who can reach it

Only the guest, by default, on C<127.0.0.1>.  On any other address the build
refuses a configuration with no C<api_key>, and the server asks each request
for it.  ufw then lets C<port> in.

=head1 METHODS

=head2 args()

The schema of the options.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

sub args {
    my %file = (
        type                 => 'object',
        required             => [qw{name sha256}],
        additionalProperties => 0,
        properties           => {
            name   => { type => 'string', pattern => "$FILE_NAME", description => 'The name of the file in the repository.' },
            sha256 => { type => 'string', pattern => "$SHA256",    description => 'The SHA-256 of the file.  Hugging Face shows it as the oid of the file in Git LFS, in lower case, as sha256sum prints it.' },
        },
    );

    return (
        type     => 'object',
        required => [qw{cuda_arch models}],

        # A server that anybody else reaches asks for a key.
        anyOf      => [ { properties => { bind => { enum => \@LOOPBACK } } }, { required => ['api_key'] } ],
        properties => {
            llamacpp_commit => {
                type        => 'string',
                pattern     => "$COMMIT",
                default     => '0376b39f91ade6d482b3a863771cb18114c6fa9e',
                description => 'The commit of llama.cpp to build, in full.  The default is the commit that this recipe was last checked against.',
            },
            cuda_arch => {
                type        => 'string',
                pattern     => "$CUDA_ARCH",
                description => 'The CUDA architectures to build for, as CMAKE_CUDA_ARCHITECTURES takes them: 89 for Ada, such as an RTX 4090, 86 for Ampere, such as an RTX 3090, and 86;89 for both.',
            },
            fa_quants => {
                type        => 'string',
                default     => 'f16-f16;bf16-bf16;q4_0-q4_0;q8_0-q8_0;q4_1-q4_1',
                description => 'The pairs of K and V cache types to build the kernels of flash attention for, as GGML_CUDA_FA_QUANTS takes them.  The default adds q4_1, for a 4-bit cache.',
            },
            bind => {
                type        => 'string',
                default     => '127.0.0.1',
                description => 'The address to listen on.  Any address but loopback needs api_key.',
            },
            port => {
                type        => 'integer',
                minimum     => 1024,
                maximum     => 65535,
                default     => 9931,
                description => 'The port to listen on.  The default is the one that the llama.cpp provider of Pi expects.',
            },
            api_key => {
                type        => 'string',
                pattern     => "$API_KEY",
                'x-secret'  => 1,
                description => 'The key that each request must give, as a bearer token or as x-api-key.  Letters, digits and ._~+/=- only, as a token of base64 or hex has, because the environment file that carries it takes no quote, space or backslash as it is.',
            },
            sleep_idle_seconds => {
                type        => 'integer',
                minimum     => 0,
                default     => 900,
                description => 'How long a model stays loaded with no request.  Then its server lets it go, and gives the memory of the GPU back.  0 keeps each model loaded.',
            },
            models => {
                type                 => 'object',
                minProperties        => 1,
                propertyNames        => { pattern => "$MODEL_NAME" },
                description          => 'The models to serve, by the name that a client asks for.',
                additionalProperties => {
                    type                 => 'object',
                    required             => [qw{repo file}],
                    additionalProperties => 0,
                    properties           => {
                        repo     => { type => 'string', pattern => "$HF_REPO", description => 'The repository of Hugging Face that holds the files.' },
                        revision => { type => 'string', default => 'main',     description => 'The branch, tag or commit of the repository.  The SHA-256 of each file pins its content whichever this is.' },
                        file     => { %file, description => 'The model, as GGUF.' },
                        draft    => {
                            %file,
                            description => 'The drafter of speculative decoding, as GGUF.',
                            properties  => {
                                %{ $file{properties} },
                                spec_type => { type => 'string',  default => 'draft-dflash', description => 'How llama.cpp drafts with it, as --spec-type takes it.' },
                                n_max     => { type => 'integer', minimum => 1, default => 15, description => 'The most tokens to draft at once.' },
                            },
                        },
                        mmproj           => { %file, description => 'The projector for images, as GGUF.  It costs memory on the GPU.' },
                        ctx_size         => { type => 'integer', minimum => 0,                           description => 'The context of the model, in tokens.  Without it, the model decides.' },
                        reasoning_effort => { type => 'string',  enum    => [qw{low medium high xhigh}], description => 'The default thinking level of the model.  Without it, the chat template decides.' },
                        sampling         => {
                            type                 => 'object',
                            additionalProperties => 0,
                            description          => 'The defaults of sampling, which a client can override.',
                            properties           => { map { $_ => { type => 'number' } } qw{temp top_p top_k min_p} },
                        },
                        preset => {
                            type                 => 'object',
                            propertyNames        => { pattern => "$PRESET_KEY" },
                            additionalProperties => { type    => [qw{string number}] },
                            description          => 'Further keys of the section of the model in the presets file, each a long option of llama-server without its dashes.',
                        },
                    },
                },
            },
        },
    );
}

=head2 $recipe->enrich(%opts)

The paths of the checkout and of the models, under the directory of the domain,
and what the templates write from C<models>.

Takes the options of the recipe.

Returns them with these added:

=over 4

=item C<src_dir>, C<model_dir>

The checkout of llama.cpp and the directory of the models.

=item C<llamacpp_short>

The first seven characters of C<llamacpp_commit>, which C<llama --version>
prints.

=item C<model_files>

Each file to download, as C<repo>, C<revision>, C<name> and C<sha256>.

=item C<presets>

Each model, in the order of its name, as C<name> and C<pairs>, the keys and
values of its section of the presets file.

=item C<first_model>

The name of the first of them, which the guest test asks for one token.

=item C<loopback>

True when C<bind> is an address that only the guest reaches, so no port is
opened for it.

=item C<client_host>

The host part of a URL by which the guest reaches the server: loopback when
C<bind> is every address, and an IPv6 address in brackets.

=back

    my %enriched = $recipe->enrich(%opts);

=cut

sub enrich {
    my ( $self, %opts ) = @_;

    $opts{src_dir}        = "$opts{install_dir}/$opts{domain}/llama.cpp";
    $opts{model_dir}      = "$opts{install_dir}/$opts{domain}/models";
    $opts{llamacpp_short} = substr( $opts{llamacpp_commit}, 0, 7 );
    $opts{loopback}       = ( List::Util::any { $_ eq $opts{bind} } @LOOPBACK ) ? 1 : 0;

    my %any  = ( '0.0.0.0' => '127.0.0.1', q{::} => '::1' );
    my $host = $any{ $opts{bind} } // $opts{bind};
    $opts{client_host} = index( $host, q{:} ) >= 0 ? "[$host]" : $host;

    my ( @files, @presets );
    foreach my $name ( sort keys %{ $opts{models} } ) {
        my $model = $opts{models}{$name};
        my @mine  = grep { $model->{$_} } qw{file draft mmproj};
        push @files, map { { repo => $model->{repo}, revision => $model->{revision}, name => $model->{$_}{name}, sha256 => $model->{$_}{sha256} } } @mine;

        my $path  = sub ($which) { return "$opts{model_dir}/$model->{$which}{name}" };
        my @pairs = (
            model => $path->('file'),
            (
                $model->{draft}
                ? (
                    'model-draft'        => $path->('draft'),
                    'spec-type'          => $model->{draft}{spec_type},
                    'spec-draft-n-max'   => $model->{draft}{n_max},
                    'n-gpu-layers-draft' => 'all',
                  )
                : ()
            ),
            ( $model->{mmproj}                   ? ( mmproj             => $path->('mmproj') )          : () ),
            ( defined $model->{ctx_size}         ? ( 'ctx-size'         => $model->{ctx_size} )         : () ),
            ( defined $model->{reasoning_effort} ? ( 'reasoning-effort' => $model->{reasoning_effort} ) : () ),
            ( map { ( tr{_}{-}r => $model->{sampling}{$_} ) } sort keys %{ $model->{sampling} // {} } ),
            ( map { ( $_        => $model->{preset}{$_} ) } sort keys %{ $model->{preset}     // {} } ),
        );
        my @keyed;
        while ( my ( $key, $value ) = splice( @pairs, 0, 2 ) ) {
            push @keyed, { key => $key, value => $value };
        }
        push @presets, { name => $name, pairs => \@keyed };
    }

    $opts{model_files} = \@files;
    $opts{presets}     = \@presets;
    $opts{first_model} = $presets[0]{name};

    return %opts;
}

=head2 $recipe->required_recipes(%opts)

L<Provisioner::Recipe::nvidia>, with its toolkit, which the build compiles
against.

Returns one pair, from C<nvidia> to a sub that returns its options.

    my %required = $recipe->required_recipes();

=cut

sub required_recipes {
    return ( nvidia => sub { return ( toolkit => 1 ) } );
}

=head2 $recipe->listens(%opts)

C<port> on C<bind>.  Defaulted here as in the schema, because this runs before
validation.

Returns the claim, as a list of one.

    my @claims = $recipe->listens( bind => '0.0.0.0', port => 9931 );

=cut

sub listens {
    my ( $self, %opts ) = @_;
    my $port    = $opts{port} // 9931;
    my $address = $opts{bind} // '127.0.0.1';
    return $address eq '0.0.0.0' || $address eq q{::} ? $port : index( $address, q{:} ) >= 0 ? "[$address]:$port" : "$address:$port";
}

=head2 template_files()

The presets of the router, its unit, the file that hands it C<api_key>, and the
profile of ufw for C<port>.

Returns a map from each template to the file that it renders, as a list of
pairs.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'llamacpp.presets.ini.tt' => 'presets.ini',
        'llamacpp.service.tt'     => 'llamacpp.service',
        'llamacpp.env.tt'         => 'llamacpp.env',
        'llamacpp.ufw.conf.tt'    => 'llamacpp_ufw.conf',
    );
}

=head2 tests()

Returns a list of the test templates that run on the guest: F<llamacpp.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{llamacpp.tt};
}

=head2 $recipe->fetch_hosts()

C<huggingface.co>, which the URL of each model names.  Not C<github.com>, which
the fragment reaches with git, and not through a cache.

Returns the host name as a list.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    return qw{huggingface.co};
}

=head2 $recipe->cache_classes()

A file at a commit of a repository is that file for good.  A file at a branch
is not.

Returns one hash reference, with C<class> and C<pattern>, the pattern of nginx
for the URLs of that class.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    return (
        { class => 'immutable', pattern => 'huggingface\\.co/[^/]+/[^/]+/resolve/[0-9a-f]{40}/' },    ## no critic (RegularExpressions::ProhibitRegexInStrings) -- a pattern for nginx, which fetchcache.nginx.conf.tt writes into its configuration; a qr// would write (?^aa:...) there
    );
}

1;

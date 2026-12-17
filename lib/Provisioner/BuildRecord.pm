package Provisioner::BuildRecord;

#ABSTRACT: What a guest was built from, so that a later check can tell what changed since.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Cpanel::JSON::XS();
use Encode();
use IPC::Run3();
use JSON::Validator::Schema::Troglodyne;
use POSIX();

use File::Slurper::Temp();

=head1 NAME

Provisioner::BuildRecord - what a guest was built from, so that a later check
can tell what changed since

=head1 SYNOPSIS

    use Provisioner::BuildRecord();

    my $record = Provisioner::BuildRecord::make(
        domain   => 'web.test.test',
        checkout => '/bogus/trog-provisioner',
        digest   => 'c0ffee',
        recipes  => [qw{ubuntu vm nginx}],
    );
    Provisioner::BuildRecord::write_to( '/bogus/web.test.test', $record );

=head1 DESCRIPTION

F<bin/new_config> writes a record into the directory of each domain that it
generates.  The payload carries it to the guest, and F<setup.sh> installs it at
F</var/log/$domain.build.json> before it starts make, beside
F</var/log/$domain.setup.status>, which holds the exit code of make.
So the record describes the last build that started, and the status file says
how that build ended.  F<bin/health> reads both.

=head2 The record

A JSON object, with these keys:

=over 4

=item * C<version>: 1, the version of this format.

=item * C<domain>: the domain.

=item * C<generated>: when F<bin/new_config> wrote it, in UTC, as ISO 8601.

=item * C<commit>: the commit of the checkout of the provisioner that wrote
it, in full.  Null when the checkout is not a git work tree.

=item * C<branch>: the branch of that checkout, or C<HEAD> when it was on no
branch.  Null when C<commit> is.

=item * C<dirty>: true when the work tree of that checkout had changes that
were not committed, files that git does not know among them.  Then the commit
alone does not say what built the guest.

=item * C<configuration>: C<configuration_digest> of L<Provisioner::Cookbook>
for the domain, the SHA-256 of what the configuration says about it.  The
digest is of the configuration as the files say it, with each C<secret:>
reference as a reference.  No value of the secret store goes into the record.

=item * C<recipes>: each recipe of the build, after the dependencies were
resolved, in the order of the build.  The distro recipe and C<vm> are among
them, because they also shape the guest.

=back

=head2 Why JSON

The guest reads nothing in it, and every reader is perl here.  JSON is what
this repository writes for a machine, see F<.preferred_modules.ini>.  Unlike
YAML, a JSON object has one spelling for a list and for a null, so the record
reads the same with every parser.  It holds no secret, so it is readable by
every account of the guest, as the logs beside it are not.

=head2 Why F</var/log>

The status file is there, so one look at one directory says what the build was
and how it ended.  A record elsewhere could outlive its status file, or the
other way round.

=cut

# The version of the format, in each record.
our $VERSION_OF_FORMAT = 1;

# The file in the directory of a domain.
our $FILE = 'build.json';

=head1 FUNCTIONS

=head2 git($checkout, @args)

Runs git in C<$checkout> with C<@args>, and returns its exit code and what it
printed.  Every question here that git answers goes through this, so that a
test can answer for git.

=over 4

=item checkout - Str - the work tree

=item args - Str - the arguments of git

=back

Returns a list: Int, the exit code, then Str, the output.  The exit code is
-1 when git could not run.

    my ( $code, $out ) = Provisioner::BuildRecord::git( $dir, qw{rev-parse HEAD} );

=cut

sub git ( $checkout, @args ) {
    my ( $out, $err ) = ( q{}, q{} );
    my $ran = eval { IPC::Run3::run3( [ 'git', '-C', $checkout, @args ], \undef, \$out, \$err ); 1 };
    return ( -1,      q{} ) unless $ran;
    return ( $? >> 8, $out // q{} );
}

=head2 checkout_state($checkout)

The commit, the branch, and whether the work tree is dirty, of C<$checkout>.

=over 4

=item checkout - Str - the work tree

=back

Returns HashRef of C<commit>, C<branch> and C<dirty>.  C<commit> and C<branch>
are undef when C<$checkout> is not a git work tree.

    my $state = Provisioner::BuildRecord::checkout_state('/bogus/trog-provisioner');

=cut

sub checkout_state ($checkout) {
    my ( $code, $commit ) = git( $checkout, qw{rev-parse --verify HEAD} );
    return { commit => undef, branch => undef, dirty => Cpanel::JSON::XS::false } if $code;
    chomp $commit;

    my ( undef, $branch ) = git( $checkout, qw{rev-parse --abbrev-ref HEAD} );
    chomp $branch;

    my ( $status_code, $changes ) = git( $checkout, qw{status --porcelain} );

    # A status that git could not give is not a clean tree.
    my $dirty = $status_code || length $changes;
    return { commit => $commit, branch => $branch, dirty => $dirty ? Cpanel::JSON::XS::true : Cpanel::JSON::XS::false };
}

=head2 make(%args)

The record of a build.  It asks git about C<checkout> through
C<checkout_state>.

=over 4

=item domain - Str - the domain

=item checkout - Str - the checkout of the provisioner

=item digest - Str - C<configuration_digest> of the domain

=item recipes - ArrayRef[Str] - the recipes of the build, in order

=back

Returns HashRef, the record, as L</The record> says.

    my $record = Provisioner::BuildRecord::make(%args);

=cut

sub make (%args) {
    my $state = checkout_state( $args{checkout} );
    return {
        version       => $VERSION_OF_FORMAT,
        domain        => $args{domain},
        generated     => POSIX::strftime( '%Y-%m-%dT%H:%M:%SZ', gmtime ),
        commit        => $state->{commit},
        branch        => $state->{branch},
        dirty         => $state->{dirty},
        configuration => $args{digest},
        recipes       => [ @{ $args{recipes} } ],
    };
}

=head2 write_to($dir, $record)

Writes C<$record> to C<$FILE> in C<$dir>, and returns the path.

=over 4

=item dir - Str - the directory of the domain

=item record - HashRef - the record

=back

Returns Str, the path.

    my $path = Provisioner::BuildRecord::write_to( $cfg_dir, $record );

=cut

sub write_to ( $dir, $record ) {
    state $json = Cpanel::JSON::XS->new->canonical->pretty;
    my $path = "$dir/$FILE";
    File::Slurper::Temp::write_binary( $path, Encode::encode( 'UTF-8', $json->encode($record) ) );
    return $path;
}

=head2 parse($text)

Reads a record.  Dies when C<$text> is not JSON, or not a record of a version
that this reads, and says why.

=over 4

=item text - Str - the record, as bytes

=back

Returns HashRef, the record.

    my $record = Provisioner::BuildRecord::parse($text);

=cut

# A commit, in full, and a SHA-256, each in hex.
my $COMMIT = qr/\A [[:xdigit:]]{40,64} \z/;
my $SHA256 = qr/\A [[:xdigit:]]{64} \z/;

# The name of a recipe.
my $RECIPE = qr/\A \w+ \z/;

my %SCHEMA = (
    type       => 'object',
    required   => [qw{version domain commit dirty configuration recipes}],
    properties => {
        version       => { type => 'integer', enum => [$VERSION_OF_FORMAT] },
        domain        => { type => 'string' },
        generated     => { type => 'string' },
        commit        => { type => [qw{string null}], pattern => "$COMMIT" },
        branch        => { type => [qw{string null}] },
        dirty         => { type => 'boolean' },
        configuration => { type => 'string', pattern => "$SHA256" },
        recipes       => { type => 'array',  items   => { type => 'string', pattern => "$RECIPE" } },
    },
);

sub parse ($text) {
    my $record = eval { Cpanel::JSON::XS->new->utf8->decode($text) };
    die "The build record is not JSON: $@" unless ref $record eq 'HASH';

    my @errors = JSON::Validator::Schema::Troglodyne->new->validate( $record, \%SCHEMA );
    die "The build record is not one that this reads:\n" . join( q{}, map { "  $_\n" } @errors ) if @errors;
    return $record;
}

=head2 knows_commit($checkout, $commit)

Whether C<$checkout> has C<$commit>.  A guest built from a branch that was
never pushed, or from another clone, was built from a commit that this one
does not have.

=over 4

=item checkout - Str - the work tree

=item commit - Str - the commit

=back

Returns Bool.

    print "unknown\n" unless Provisioner::BuildRecord::knows_commit( $dir, $sha );

=cut

sub knows_commit ( $checkout, $commit ) {
    my ($code) = git( $checkout, 'cat-file', '-e', "$commit^{commit}" );
    return !$code;
}

=head2 changed_between($checkout, $from, $to, @paths)

The paths of C<@paths> whose content differs between the commits C<$from> and
C<$to>.  The trees are compared, and not the commits between them.  So a change
that a later commit undid is no change, and a guest built from a branch is
compared with what the branch held.

=over 4

=item checkout - Str - the work tree

=item from - Str - the commit that built the guest

=item to - Str - the commit to compare with, such as C<HEAD>

=item paths - Str - the files to compare

=back

Returns a list of Str, the paths that differ, relative to the root of the
checkout.  Dies when git fails.

    my @changed = Provisioner::BuildRecord::changed_between( $dir, $sha, 'HEAD', @files );

=cut

sub changed_between ( $checkout, $from, $to, @paths ) {
    return () unless @paths;
    my ( $code, $out ) = git( $checkout, qw{diff --name-only}, $from, $to, '--', @paths );
    die "git could not compare $from with $to in $checkout\n" if $code;
    return split m/\n/, $out;
}

=head2 changed_after($checkout, $epoch, $to, @paths)

The paths of C<@paths> that a commit reachable from C<$to> changed after the
time C<$epoch>, by its committer date.  This is the guess for a guest that has
no record: a commit date is not the date of its merge, and the guest may have
been built from a branch, so the answer is approximate.

=over 4

=item checkout - Str - the work tree

=item epoch - Int - the time, in seconds since the epoch

=item to - Str - the commit to look back from, such as C<HEAD>

=item paths - Str - the files to look at

=back

Returns a list of Str, the paths, relative to the root of the checkout, each
once.  Dies when git fails.

    my @changed = Provisioner::BuildRecord::changed_after( $dir, $mtime, 'HEAD', @files );

=cut

sub changed_after ( $checkout, $epoch, $to, @paths ) {
    return () unless @paths;
    my ( $code, $out ) = git( $checkout, 'log', "--since=\@$epoch", '--name-only', '--format=', $to, '--', @paths );
    die "git could not list the changes since $epoch in $checkout\n" if $code;
    my %seen;
    return grep { $_ ne q{} && !$seen{$_}++ } split m/\n/, $out;
}

=head1 SEE ALSO

L<Provisioner::Cookbook>, F<bin/health>

=cut

1;

package Provisioner::Recipe::distrowatch;

#ABSTRACT: Seed every release that DistroWatch announces, and drop the ones it replaces.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

=head1 Provisioner::Recipe::distrowatch

=head2 CONFIGURATION

    somedomain:
        distrowatch: ~

With every option:

    somedomain:
        distrowatch:
            feed_url: https://mirror.test.test/torrents.xml
            reaper: true
            grace_days: 30
            schedule: daily

=head2 DESCRIPTION

Seeds the torrents of the releases that DistroWatch announces, and removes a
release, with its data, once a newer release of the same distribution has
replaced it.

The recipe requires L<Provisioner::Recipe::deluged>, and hands it the torrent
feed of DistroWatch, C<feed_url>, as a feed named C<distrowatch>, with no
C<match>.  So F<deluged-rss> adds every item of the feed.  The feed is public,
and its URL holds no passkey.  C<feed_url> is there to point at a mirror of it.

=head3 The reaper

F<scripts/distrowatch_reaper>, installed as
F</usr/local/bin/distrowatch-reaper>, runs from a systemd timer on
C<schedule>, daily by default, as C<debian-deluged>.  Its POD says how it
groups the releases.  In short:

=over 4

=item * Only a torrent that the C<distrowatch> feed added is a candidate.  It
knows these by the info-hash that F<deluged-rss> records with each torrent
that it adds.  A torrent added by hand is never touched, nor one that the feed
added before F<deluged-rss> recorded the info-hash.

=item * It keeps the newest release of each group, such as
C<AlmaLinux-*-x86_64> on its line 9.  A major version, or an LTS line of the
Ubuntu kind, keeps a newest of its own.

=item * It removes an older release with its data only once a newer one of its
group has finished downloading, and the feed added it C<grace_days> ago or
more.

=item * A name that it cannot read safely is never removed.

=back

The journal of C<distrowatch-reaper.service> names each torrent that it
removed.  Set C<reaper> to false to seed every release and never remove one.

=head3 Run it dry first

Before the timer first runs on a session that matters, see what it would
remove:

    distrowatch-reaper --feed distrowatch --grace-days 30 --dryrun

It changes nothing.  The first removal can come no sooner than C<grace_days>
after the feed added the newer release, so there is time to read the list.

=head1 METHODS

=head2 feed_url()

The URL of the torrent feed of DistroWatch, the default of C<feed_url>.

Returns Str.

    my $url = Provisioner::Recipe::distrowatch->feed_url();

=cut

sub feed_url { return 'https://distrowatch.com/news/torrents.xml' }

=head2 feed_name()

The name of the feed in F<deluged-rss>, by which the reaper finds what the
feed added.

Returns Str.

    my $name = Provisioner::Recipe::distrowatch->feed_name();

=cut

sub feed_name { return 'distrowatch' }

=head2 $recipe->required_recipes(%opts)

C<deluged>, with C<feed_url> of C<%opts> as a feed named C<feed_name()>, and
no C<match>.  C<feed_url> defaults to C<feed_url()> here as well, because this
is called before validation.

Returns a list of pairs, from the name of the recipe to a sub that returns its
options.

    my %required = $recipe->required_recipes( feed_url => 'https://mirror.test.test/torrents.xml' );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    my $url = $opts{feed_url} // $self->feed_url();
    return ( deluged => sub { ( rss => { feeds => [ { url => $url, name => $self->feed_name() } ] } ) } );
}

=head2 $recipe->is_multi_tenant()

False.  It feeds the one deluged of the guest, which is not multi-tenant
either, and installs one reaper.

Returns 0.

    my $shared = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

=head2 args()

The schema of the options: C<feed_url>, which the schema of
L<Provisioner::Recipe::deluged> checks, as the C<url> of a feed, C<reaper>, a boolean, true by default,
C<grace_days>, an integer of 1 or more, 30 by default, and C<schedule>, when
the reaper runs, as the C<OnCalendar> of a systemd timer, C<daily> by default.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

# A systemd calendar expression goes unquoted into the timer, one line of it.
my $CALENDAR = qr{\A [[:alnum:]*:,./~ -]+ \z};

sub args {
    my ($self) = @_;
    return (
        type       => 'object',
        properties => {
            feed_url => {
                type        => 'string',
                default     => $self->feed_url(),
                description => 'The torrent feed of DistroWatch, or a mirror of it.  It is public, so it holds no passkey.  deluged checks it, as the url of a feed.',
            },
            reaper => {
                type        => 'boolean',
                default     => 1,
                description => 'Remove a release, with its data, once a newer one of the same distribution has replaced it.  False seeds every release for good.',
            },
            grace_days => {
                type        => 'integer',
                minimum     => 1,
                default     => 30,
                description => 'Days that a newer release must have been in the session, and finished, before the reaper removes the one that it replaces.',
            },
            schedule => {
                type        => 'string',
                pattern     => "$CALENDAR",
                default     => 'daily',
                description => 'When the reaper runs, as the OnCalendar of a systemd timer.',
            },
        },
    );
}

=head2 $recipe->enrich(%opts)

Returns C<%opts> with C<feed_name> set to C<feed_name()>, for the unit of the
reaper.

    my %vars = $recipe->enrich(%opts);

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    $opts{feed_name} = $self->feed_name();
    return %opts;
}

=head2 template_files()

The units of the reaper: F<distrowatch_reaper.service> from
F<distrowatch.reaper.service.tt>, and F<distrowatch_reaper.timer> from
F<distrowatch.reaper.timer.tt>.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    return (
        'distrowatch.reaper.service.tt' => 'distrowatch_reaper.service',
        'distrowatch.reaper.timer.tt'   => 'distrowatch_reaper.timer',
    );
}

=head2 tests()

Returns a list of the test templates that run on the guest: F<distrowatch.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{distrowatch.tt};
}

1;

package Provisioner::Recipe::deluged;

#ABSTRACT: Set up a Deluge seedbox with public HTTP downloads.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use parent qw{Provisioner::Recipe};

use Cpanel::JSON::XS();
use Trog::Patterns();

=head1 Provisioner::Recipe::deluged

=head2 CONFIGURATION

    somedomain:
        deluged:
            web_port: 8112
            ipv6: true

A seedbox that replaces another, whose downloads are on a share, with its web
UI off the public vhost:

    somedomain:
        deluged:
            download_location: /srv/files/torrents
            own_download_location: false
            web_interface: 127.0.0.1
            web_proxy: false
            rss:
                interval: 60
                feeds:
                    - url: https://feeds.test.test/rss
                      match: '\.iso\.torrent\z'
                      name: isos
                    - url: "secret:deluged/private-tracker/password"

=head2 DESCRIPTION

Sets up a Deluge BitTorrent seedbox daemon, and serves the completed downloads
over public HTTP.

The vhost comes from C<nginxproxy>, which this recipe requires.  It serves the
completed downloads at C</torrents/> on the domain, with C<autoindex> on.  So a
person or a torrent app can browse the directory listings as an HTTP feed.  The
vhost sends every other request to the Deluge web UI on C<web_port>.

The recipe registers the BitTorrent listen ports (6881-6891) as a UFW
application profile.  If the C<ufw> recipe is also loaded, it opens these ports.

=head3 A seedbox that takes over from another

C<download_location> is where deluged saves what it downloads.  It is
F<torrents> in the domain directory by default.  Each torrent in
F<torrents.state> holds the absolute path that it was saved to.  So to take
over the torrents of another machine without a recheck of each, set
C<download_location> to the path that the old machine used, and mount the
files there.

Mount a share with the C<nfs> list of L<Provisioner::Recipe::mounts>.  deluged
starts only after the download location is mounted, by the
C<RequiresMountsFor> that the NFS section of that recipe describes, in a
drop-in on F<deluged.service>.  For a local path it does nothing.  The recipe
makes the download location after every target, because the mounts target can
come later and its mount point refuses a write until it is mounted.

The recipe gives the download location to C<debian-deluged>, with the group
C<www-data>, so that nginx can read it.  Set C<own_download_location> to false
when the location is on a share that ignores ownership, such as an NFS export
that maps every client to one account and forces the mode.  On such a share a
C<chown> fails or does nothing, and the files are already open to every
account on the client.

To publish the share as a plain directory listing, give another domain
C<nginxdirindex> with its C<root> on the share, as a tenant of this one in
C<_shared>.  See L<Provisioner::Recipe::nginxdirindex>.

The C</torrents/> of the vhost of this recipe is always F<torrents> in the
domain directory, because the C<public_dir> of nginxproxy names a directory
under it.  With C<download_location> elsewhere, it lists nothing.

=head3 Keeping the web UI private

C<web_proxy>, true by default, says whether the vhost sends requests to the web
UI.  When it is false, the vhost serves only C</torrents/>, and answers 404 for
everything else.

C<web_interface> is the address that C<deluge-web> listens on.  Without it,
C<deluge-web> listens where its package says, which is every address.  nginx
reaches the web UI on 127.0.0.1, so C<127.0.0.1> keeps the proxy working and
takes the UI off every other address.  With C<web_proxy> false as well, reach
it through an ssh tunnel:

    ssh -L 8112:127.0.0.1:8112 $domain

and open L<http://127.0.0.1:8112/> on your own machine.

=head3 Feeds

C<rss.feeds> lists RSS or Atom feeds for the daemon.  F<scripts/deluged_rss>
reads each of them, every C<rss.interval> minutes, from a systemd timer, as
C<debian-deluged>.  It adds each item whose title matches C<match>, or every
item when a feed has no C<match>.  It remembers what it added, in
F</var/lib/deluged/rss/>, so it adds an item once.  Its POD says how it finds
the torrent of an item.  The journal of C<deluged-rss.service> lists each
torrent that it added.

A feed URL often carries a passkey.  Such a URL goes into the configuration as
a C<secret:> reference, as the second feed above does.  A URL with no passkey
can be written in as it is, but C<bin/preflight> then notes it as a secret in
the clear, because the field is marked as a secret.

Another recipe can hand this one a feed through C<required_recipes>.  The feeds
of every source are merged into one list, and a URL that two sources give runs
once.  When two sources give two intervals, the shorter applies.

The timer is installed only when there is a feed.

The guest may connect out to ports 80 and 443 of any host.  A feed on another
port needs that host and port in the C<egress> of L<Provisioner::Recipe::ufw>.

=head3 Talking to the daemon

F</usr/local/bin/deluged-console>, from F<scripts/deluged_console>, runs
C<deluge-console> as C<debian-deluged> against the configuration directory of
the daemon, which logs in as the local client with no password.  Run it as
root or as C<debian-deluged>:

    deluged-console info

The feeds use it.  So should anything else that talks to the daemon, such as a
recipe that removes old torrents.  C<console()> gives its path.

=head3 What survives a rebuild

C<remote_files> salvages C</var/lib/deluged/config/state/>.  The package
starts deluged at the reboot after cloud-init, before the makefile.  So the
fragment stops it and puts the salvage back before it starts deluged again.
When the state directory on the guest holds no torrent, the fragment replaces
it with the salvage.  When it holds a torrent, the guest keeps it.  That
directory holds C<torrents.state> and the fastresume data next to it.  They are the list
of torrents that deluged seeds, and the progress of each one.  Without them, a
rebuilt seedbox starts idle, and nothing else on the machine knows what it did.

It also salvages C</var/lib/deluged/rss/>, the items that the feeds already
added.  Without it, a rebuilt seedbox adds again each item that is still in a
feed.  The daemon refuses a torrent that it has, but a torrent that was removed
on purpose comes back.

The recipe does not salvage the rest of the configuration directory, on purpose:

=over 4

=item * The recipe writes C<core.conf> from its own template on every new guest,
so a salvaged copy preserves nothing.

=item * The daemon generates the C<auth> file of credentials on first start, and
C<deluge-web> copies them into its own configuration.  If you restore only one
half of that pair, the web UI cannot talk to its daemon.  Two halves that are
generated together agree.

=back

A file that regenerates correctly does not belong in C<remote_files>.

=head3 No jail

This recipe declares no fail2ban jail, because nothing it logs can name the
host of a failed login.  C<deluge-web> logs C<Login failed (ClientIP
127.0.0.1)>, which is nginx, not the client.  nginx answers a failed login and
a good one with the same C<POST /json> and the same 200, so its access log
cannot tell them apart.  A web UI that faces the public can be guessed at
without a ban.

The fetch reads the guest as root.  So the whole path down to C<state/> stays
C<debian-deluged:debian-deluged>, and no other account gets access to it.

=head1 METHODS

=head2 $recipe->required_recipes(%opts)

C<nginxproxy>, with a vhost on port 80 that redirects to SSL, and one on port
443 that serves the directory C<torrents>.  Unless C<web_proxy> of C<%opts> is
false, the vhost on 443 sends every other request to the web UI on
C<web_port> of 127.0.0.1.  C<ipv6> of C<%opts> says whether the vhost on 443
listens on IPv6.  C<web_port> defaults to 8112, and C<web_proxy> and C<ipv6>
to true, because this is called before validation.

Returns a list of pairs, from the name of the recipe to a sub that returns its
options.

    my %required = $recipe->required_recipes( web_port => 8112, ipv6 => 1 );

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;
    my $port  = $opts{web_port}  // 8112;
    my $ipv6  = $opts{ipv6}      // 1;
    my $proxy = $opts{web_proxy} // 1;
    return (
        nginxproxy => sub {
            (
                vhosts => {
                    80  => { ssl_redirect => 1, ipv6 => 1 },
                    443 => {
                        ssl        => 1,
                        public_dir => 'torrents',
                        ipv6       => $ipv6,
                        ( $proxy ? ( proxy_uri => "http://127.0.0.1:$port" ) : () ),
                    },
                },
            )
        },
    );
}

=head2 $recipe->listens(%opts)

deluge-web on C<web_port>, on C<web_interface>, or on every address without
it, and the daemon on 58846, on 127.0.0.1.  The torrent port is not
claimed, because deluged picks it at random.  Nor are 1900/udp and 6771/udp,
which it binds for C<UPnP> and for local peer discovery.  It binds 1900 on each
address of the guest, not on the wildcard, and a claim here would refuse any
other recipe that uses C<UPnP>.

Returns the two claims as a list, a port or an address with a port, and an
address with a port.

    my @claims = $recipe->listens( web_port => 8112 );

=cut

sub listens {
    my ( $self, %opts ) = @_;

    # Defaulted here as well as in args, as required_recipes does.
    my $web   = $opts{web_port} // 8112;
    my $iface = $opts{web_interface};
    my $where = !defined $iface ? q{} : index( $iface, ':' ) >= 0 ? "[$iface]:" : "$iface:";
    return ( "$where$web", "127.0.0.1:58846" );
}

=head2 $recipe->is_multi_tenant()

False.  There is one deluged and one F</var/lib/deluged/config/core.conf>, and
its download location is the directory of this domain.  A second domain points
the daemon at its own directory.  Then the client of the first domain writes to
a place that the first domain does not look.

Returns 0.

    my $shared = $recipe->is_multi_tenant();

=cut

sub is_multi_tenant { return 0 }

=head2 console()

The path of F<deluged-console> on the guest.  See L</Talking to the daemon>.

Returns Str.

    my $console = Provisioner::Recipe::deluged->console();

=cut

sub console { return '/usr/local/bin/deluged-console' }

=head2 args()

The schema of the options: C<web_port>, an integer of 1024 or more, 8112 by
default, C<ipv6>, a boolean, true by default, C<download_location>,
C<own_download_location>, a boolean, true by default, C<web_interface>, an
IPv4 or IPv6 address, C<web_proxy>, a boolean, true by default, and
C<rss>, with its C<feeds> and its C<interval> in minutes, 60 by default.  Each
feed has a C<url>, which is a secret, and optionally a C<match>, a regex on the
title of an item, and a C<name> for the journal.

Returns the schema as a list of pairs, for C<args()> of L<Provisioner::Recipe>.

    my %schema = $recipe->args();

=cut

my $FEED_URL  = qr{\A https?:// \S+ \z};
my $FEED_NAME = qr{\A [\w.-]+ \z};

sub args {
    return (
        type       => 'object',
        properties => {
            web_port => { type => 'integer', minimum => 1024, default => 8112 },
            ipv6     => { type => 'boolean', default => 1 },

            # No default here, because the default is under the domain
            # directory, which a schema cannot name.  enrich fills it in.
            download_location => {
                type        => 'string',
                pattern     => "$Trog::Patterns::UNQUOTED_PATH",
                description => 'The absolute path where deluged saves what it downloads.  The torrents directory of the domain by default.  To take over the torrents of another machine, set the path that it used, so that its torrents.state finds every file.',
            },
            own_download_location => {
                type        => 'boolean',
                default     => 1,
                description => 'Give the download location to debian-deluged, with the group www-data.  Set it false for a share that ignores ownership, such as an NFS export that maps every client to one account.',
            },

            # No default, because without it deluge-web keeps the command of
            # its package, and a guest that sets nothing does not change.
            # The type goes in each branch, because JSON::Validator checks no
            # format in a branch that has no type.
            web_interface => {
                anyOf       => [ { type => 'string', format => 'ipv4' }, { type => 'string', format => 'ipv6' } ],
                description => 'The address that deluge-web listens on.  Every address by default.  127.0.0.1 still lets the vhost proxy to it.',
            },
            web_proxy => {
                type        => 'boolean',
                default     => 1,
                description => 'Send the requests to the vhost that are not for /torrents/ to the web UI.  When false, the vhost answers them with 404.',
            },
            rss => {
                type       => 'object',
                default    => {},
                properties => {
                    interval => { type => 'integer', minimum => 5, default => 60, description => 'Minutes between two reads of the feeds.' },

                    # Defaulted here, on the member, because another recipe can
                    # hand over feeds, and the operator can add more.
                    feeds => {
                        type    => 'array',
                        default => [],
                        items   => {
                            type       => 'object',
                            required   => [qw{url}],
                            properties => {
                                url   => { type => 'string', 'x-secret' => 1,            pattern     => "$FEED_URL", description => 'The URL of an RSS or Atom feed.  A URL with a passkey goes in as a secret: reference.' },
                                match => { type => 'string', format     => 'regex',      description => 'A regex that the title of an item must match.  Every item matches when there is none.' },
                                name  => { type => 'string', pattern    => "$FEED_NAME", description => 'The name of the feed in the journal, which never shows its URL.  "feed N" by default.' },
                            },
                        },
                    },
                },
            },
        },
    );
}

=head2 $recipe->enrich(%opts)

Returns C<%opts> with C<download_location> set to F<torrents> in the domain
directory when it is not set, C<console> set to C<console()>, the feeds with
each URL once, the first time that it appears, and C<rss_config>, the JSON that
F<scripts/deluged_rss> reads.

    my %vars = $recipe->enrich( %opts, install_dir => '/opt/domains', domain => 'test.test' );

=cut

sub enrich {
    my ( $self, %opts ) = @_;
    $opts{download_location} //= "$opts{install_dir}/$opts{domain}/torrents";
    $opts{console} = $self->console();

    my %listed;
    my @feeds = grep { !$listed{ $_->{url} }++ } @{ $opts{rss}{feeds} // [] };
    $opts{rss}{feeds} = \@feeds;
    my $json = Cpanel::JSON::XS->new->canonical;
    $opts{rss_config} = $json->pretty->encode( { feeds => \@feeds } );

    return %opts;
}

=head2 $recipe->resolve_conflict($path, $mine, $theirs)

The shorter of two C<rss.interval>s, when two sources give one.  A feed read
more often than its source asked loses nothing, and one read less often can
miss an item that leaves a short feed.  Any other conflict dies, as in
L<Provisioner::Recipe>.

Returns the value to use.

    my $minutes = $recipe->resolve_conflict( [qw{rss interval}], 60, 30 );

=cut

sub resolve_conflict {
    my ( $self, $path, $mine, $theirs ) = @_;
    return $mine < $theirs ? $mine : $theirs if join( q{.}, @$path ) eq 'rss.interval';
    return $self->SUPER::resolve_conflict( $path, $mine, $theirs );
}

=head2 template_files()

The files of the daemon, which take no list of recipes: F<deluged_core.conf>
from F<deluged.core.conf.tt>, F<deluged_ufw.conf> from F<deluged.ufw.conf.tt>,
F<deluged_mounts.conf>, the drop-in of F<deluged.service>, from
F<deluged.mounts.conf.tt>, F<deluged_web.conf>, the drop-in of
F<deluge-web.service> for C<web_interface>, from F<deluged.web.conf.tt>, and the
feeds: F<deluged_rss.json>, F<deluged_rss.service> and F<deluged_rss.timer>
from F<deluged.rss.json.tt>, F<deluged.rss.service.tt> and
F<deluged.rss.timer.tt>.

Returns a list of pairs, from each template to the name of the file that it
renders in the configuration directory.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ($self) = @_;
    return (
        'deluged.core.conf.tt'   => 'deluged_core.conf',
        'deluged.ufw.conf.tt'    => 'deluged_ufw.conf',
        'deluged.mounts.conf.tt' => 'deluged_mounts.conf',
        'deluged.web.conf.tt'    => 'deluged_web.conf',
        'deluged.rss.json.tt'    => 'deluged_rss.json',
        'deluged.rss.service.tt' => 'deluged_rss.service',
        'deluged.rss.timer.tt'   => 'deluged_rss.timer',
    );
}

=head2 $recipe->restores(%opts)

Puts F</var/lib/deluged/rss> back from the salvage of the domain, under
C<install_dir> and C<domain> of C<%opts>.  The torrent state is not in it,
because deluged starts before the makefile, so the fragment restores that
itself.  See L</What survives a rebuild>.

Returns a pair, from the path on the guest to a hash reference whose C<from> is
the path of the salvage.

    my %restores = $recipe->restores( install_dir => '/opt/domains', domain => 'test.test' );

=cut

sub restores {
    my ( $self,        %opts )   = @_;
    my ( $install_dir, $domain ) = @opts{qw{install_dir domain}};
    return ( '/var/lib/deluged/rss' => { from => "$install_dir/$domain/deluged/rss" } );
}

=head2 $recipe->remote_files($install_dir, $domain)

What a rebuild salvages: the torrent state, F</var/lib/deluged/config/state/>,
which goes to F<deluged/state/>, and what the feeds added,
F</var/lib/deluged/rss/>, which goes to F<deluged/rss/>.  It is the same for
every domain.

=over 4

=item install_dir - Str - the directory of the domains on the guest

=item domain - Str - the domain

=back

Returns a pair for each, from the path on the guest to the path in the salvage.

    my %path_map = $recipe->remote_files( '/opt/domains', 'test.test' );

=cut

sub remote_files {
    my ( $self, undef, undef ) = @_;
    return (
        # Only these.  See "What survives a rebuild" above.
        '/var/lib/deluged/config/state/' => 'deluged/state/',
        '/var/lib/deluged/rss/'          => 'deluged/rss/',
    );
}

=head2 tests()

Returns a list of the test templates that run on the guest: F<deluged.tt>.

    my @tests = $recipe->tests();

=cut

sub tests {
    return qw{deluged.tt};
}

1;

package Provisioner::Recipe::roundcube;

#ABSTRACT: Install and configure the Roundcube webmail client.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use UUID ();

use Provisioner::Recipe::nginx();

use parent qw{Provisioner::Recipe};
use Role::Tiny::With;

=head1 Provisioner::Recipe::roundcube

=head2 CONFIGURATION

In recipes.yaml:

    somedomain:
        roundcube:
            version: "1.6.9"
            ipv6: true

=head2 DESCRIPTION

Downloads the 'complete' Roundcube webmail tarball of the given version from
GitHub releases, and installs it into $install_dir/webmail.$domain.  php-fpm
serves it behind an nginx vhost at webmail.[domain], and port 80 redirects to
443.

Each domain gets its own php-fpm pool, which listens on its own unix socket.  So
several roundcube installs can run on one host.

User data (contacts, identities, preferences) lives in a SQLite database in
$install_dir/webmail.$domain_data.  Roundcube does not create its own schema, so
the fragment loads it from sqlite.initial.sql.  C<kept> names the database, so
the salvage takes a consistent copy of it off a guest that is rebuilt, and the
'backup' recipe picks up the copy.

C<restores> puts it back where the DSN in config.inc.php points.  The C<data>
target does this before the fragment runs, and the fragment loads the schema
only when no database is there.  Nobody can type a contact list back in, so the
only other choice is to lose it.

Expects IMAP on port 143, submission on port 587 and ManageSieve on port 4190
of its own guest, so it requires L<Provisioner::Recipe::mail> and is served from
the same guest.  That is the only arrangement this configures: config.inc.php
names localhost, with the peer name mail.[domain] for the certificate check, and
has no way to be told to name anything else.  Pointing a webmail install at a
mailserver somewhere else wants an IMAP provider a domain can choose, the way it
chooses the server of its zone -- see L<Provisioner::Recipe::registrar>.

The C<managesieve> plugin is on, so each user edits the sieve filters of the
account under Settings, Filters.  It reaches ManageSieve with STARTTLS.  This
recipe requires mail, so the plugin always has a server.  See
L<Provisioner::Recipe::mail/Sieve scripts, and ManageSieve>.

TLS uses the certificate provided by the 'letsencrypt' recipe.  The C<webmail>
name is declared in C<subdomains()> of L<Provisioner::Recipe>, not written into the
aliases of the domain.

Requires the nginx and mail recipes.

=head2 Webmail through a relay

When the nginx of the domain names a C<relay>, roundcube adds C<webmail.$domain>
to C<nginx.public_names>, so the relay sends it to this guest.  The operator
writes nothing for it.  A guest that runs L<Provisioner::Recipe::nginxrelay> is
its own relay, and does the same.  See C<relay_of()> of
L<Provisioner::Recipe::nginx>.

    internal.somedomain:
        nginx:
            relay: relay.somedomain
        mail: {}
        roundcube:
            version: "1.6.9"

nginx then gives the vhost the listeners for the relay.  Roundcube reaches IMAP,
submission and ManageSieve on its own guest, so webmail works through the relay
although the relay does not pass those ports.

A failed login comes through the relay, so a ban by ufw on this guest blocks
nothing.  So the C<roundcube-auth> jail goes to C<nginx.proxied_jails>, and it
bans through the relay as the jails of nginx do.  See
L<Provisioner::Recipe::nginx/Bans through the relay>.

=cut

sub required_recipes {
    my ( $self, %opts ) = @_;

    return (
        nginx => sub {
            my @sites = map { "$_.$opts{domain}" } $self->subdomains;
            return ( sites => \@sites ) unless defined Provisioner::Recipe::nginx::relay_of( $opts{domain} );
            return (
                sites         => \@sites,
                public_names  => { map { $_ => { vhost => $_ } } @sites },
                proxied_jails => [ sort keys %{ { $self->jails } } ],
            );
        },
        mail => sub { () },
    );
}

=head2 $recipe->subdomains()

C<webmail>, which is the only name this is served at:
F<roundcube.nginx.tt> answers for C<webmail.$domain> and nothing else.

Returns the one name, as a list.

    my @names = $recipe->subdomains();

=cut

sub subdomains {
    return qw{webmail};
}

=head2 $recipe->template_files(@modules)

The configuration of roundcube, its php-fpm pool and its nginx vhost.  It
ignores C<@modules>, the loaded recipes.

Returns a map from each template to the file that it renders, as a list.

    my %files = $recipe->template_files();

=cut

sub template_files {
    my ( undef, undef ) = @_;
    return (
        'roundcube.config.inc.php.tt' => 'config.inc.php',
        'roundcube.fpm.ini.tt'        => 'fpm.ini',
        'roundcube.nginx.tt'          => 'webmail_nginx.conf',
    );
}

sub makefile_vars {
    return (
        PHP_VER => q{$(shell php --version | egrep -o "[0-9]+\.[0-9]" | head -n 1)},
    );
}

sub args {
    return (
        required   => [qw{version}],
        properties => {
            version => { type => 'string' },
            ipv6    => { type => 'boolean', default => 1 },
        },
    );
}

sub enrich {
    my ( $self, %opts ) = @_;
    $opts{'des_key'} = 'rcube-' . UUID::uuid();
    return %opts;
}

=head2 $recipe->kept(%opts)

F<roundcube.db> in C<$install_dir/webmail.${domain}_data>, the database of user
data.  See L</DESCRIPTION>.  php-fpm writes it in WAL mode, so the salvage
takes the C<.backup> of C<sqlite3>.  See C<kept> in
L<Provisioner::RecipeRole::StagedSalvage>.

It goes back owned by the service user and the C<www-data> group, with the mode
C<0640> that the DSN in F<config.inc.php> names.  The salvage gets only
C<install_dir> and C<domain>, so the owner is there only when C<%opts> has the
configuration.

=over 4

=item opts - HASH - C<install_dir> and C<domain>, and C<user> or C<admin_user>

=back

Returns one pair, from C<roundcube.db> to the database.

    my %kept = $recipe->kept( install_dir => '/opt/domains', domain => 'test.test', user => 'svc' );

=cut

sub kept {
    my ( $self, %opts ) = @_;

    # user falls back to admin_user as validate does, because required_recipes
    # runs before validation.
    my $user = $opts{user} // $opts{admin_user};

    return (
        'roundcube.db' => {
            path   => "$opts{install_dir}/webmail.$opts{domain}_data/roundcube.db",
            sqlite => 1,
            mode   => '0640',
            ( defined $user ? ( owner => "$user:www-data" ) : () ),
        },
    );
}

=head2 $recipe->kept_salvage()

F<roundcube>, where this recipe salvaged the directory of the database before
it kept the database alone.  So a salvage that a data directory already holds
still counts, and so does the history of the C<roundcube1> target of the backup
recipe.

Returns Str, the path in the data directory.

    my $salvaged = $recipe->kept_salvage();

=cut

sub kept_salvage {
    return 'roundcube';
}

sub tests {
    return qw{roundcube.tt};
}

=head2 $recipe->jails()

The C<roundcube-auth> jail that fail2ban ships, which bans a host whose logins
to the webmail fail too often.  Roundcube logs a failed login to the journal
from php-fpm, which runs as the service user, so the jail reads every journal
and not only the system one.  See C<jails()> of L<Provisioner::Recipe>.

Returns the one jail and its settings, as a list of a name and a hash
reference.

    my %jails = $recipe->jails();

=cut

sub jails {
    return ( 'roundcube-auth' => { backend => 'systemd[journalflags=1]' } );
}

=head2 $recipe->fetch_hosts()

C<github.com>, which serves the release tarballs of roundcube.

Returns the hosts, as a list.

    my @hosts = $recipe->fetch_hosts();

=cut

sub fetch_hosts {
    return qw{github.com};
}

=head2 $recipe->cache_classes()

The classes for GitHub.  C<Provisioner::Recipe> holds them, so that the three
recipes that download a release do not each carry a copy.

Returns the classes, as a list.

    my @classes = $recipe->cache_classes();

=cut

sub cache_classes {
    my ($class) = @_;
    return $class->github_release_classes;
}

with 'Provisioner::RecipeRole::StagedSalvage';

1;

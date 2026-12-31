package Provisioner::Recipe::Ubuntu::grafana;

#ABSTRACT: What grafana needs installed on Ubuntu.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use parent qw{Provisioner::Recipe::grafana};

=head1 NAME

Provisioner::Recipe::Ubuntu::grafana - Ubuntu's C<deps> and archives for L<Provisioner::Recipe::grafana>.

=head1 DESCRIPTION

C<influxdb> comes from Ubuntu, and C<grafana> and C<telegraf> from the archives
of their vendors, which C<package_sources> below names.
L<Provisioner::Recipe::grafana/InfluxDB 1.x, and why that is not an accident>
says why C<influxdb> does not come from its vendor.

=cut

=head2 $recipe->deps()

C<influxdb> from Ubuntu, C<grafana> and C<telegraf> from the archives that
C<package_sources> names, and C<curl>.

Returns a list of Str, the names of the packages.

    my @pkgs = $recipe->deps();

=cut

sub deps {
    return qw{influxdb grafana telegraf curl};
}

=head2 $recipe->package_sources()

The archives of Grafana and InfluxData.  InfluxData also publishes
C<influxdb>, at a version above the one in Ubuntu.  So its archive pins that
package below every other, and apt keeps the one from Ubuntu.

Returns a list of HashRef, one per archive, as L<Provisioner::Packager::Deb/A
source> describes it.

    my @sources = $recipe->package_sources();

=cut

sub package_sources {
    return (
        grafana_archive(),
        {
            name => 'influxdata',
            uri  => 'https://repos.influxdata.com/debian',

            # influxdata-archive.key, not influxdata-archive_compat.key.  Much of
            # the published guidance still names the compat key, which expired
            # in January 2026.
            key        => 'https://repos.influxdata.com/influxdata-archive.key',
            suites     => ['stable'],
            components => ['main'],
            pin        => { packages => 'influxdb', priority => -1 },
        },
    );
}

=head2 grafana_archive()

The archive of Grafana, as one source.  L<Provisioner::Recipe::Ubuntu::pyroscope>
and L<Provisioner::Recipe::Ubuntu::pyroscopeagent> install from it too.  The
packager merges sources by name, and dies on two different sources under one
name.  So each recipe names this one, and no recipe keeps a copy that can drift.

Returns a HashRef, the source, as L<Provisioner::Packager::Deb/A source>
describes it.

    my $source = Provisioner::Recipe::Ubuntu::grafana::grafana_archive();

=cut

sub grafana_archive {
    return {
        name       => 'grafana',
        uri        => 'https://apt.grafana.com',
        suites     => ['stable'],
        components => ['main'],
        key        => 'https://apt.grafana.com/gpg.key',
    };
}

1;

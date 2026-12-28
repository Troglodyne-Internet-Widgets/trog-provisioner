package Provisioner::RecipeRole::SQLiteSalvage;

#ABSTRACT: A role for a recipe whose salvage takes a consistent copy of each live SQLite database, staged on the guest before the fetch.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Role::Tiny;    ## no critic (ProhibitUnusedImports) -- requires and around come from it

requires qw{sqlite_dbs recipe_name remote_prepare remote_files restores};

=head1 NAME

Provisioner::RecipeRole::SQLiteSalvage - a consistent copy of each live SQLite database, staged on the guest before the salvage fetches it

=head1 SYNOPSIS

    package Provisioner::Recipe::app;

    use parent qw{Provisioner::Recipe};
    use Role::Tiny::With;

    sub sqlite_dbs {
        my ( $self, %opts ) = @_;
        return ( 'app.db' => { path => "$opts{install_dir}/$opts{domain}/app/app.db", mode => '0600', private => 1 } );
    }

    with 'Provisioner::RecipeRole::SQLiteSalvage';

=head1 DESCRIPTION

The salvage fetches each tree of C<remote_files> off a live guest, see
L<Provisioner::Recipe>.  A fetch of an SQLite database in WAL mode misses what
is still in the log, and a fetch of one that is being written can take half of
a transaction.  A recipe with such a database assumes this role, and names the
database in C<sqlite_dbs>.  Then:

=over 4

=item * C<remote_prepare> takes the C<.backup> of C<sqlite3> of each database
into C<salvage_staging_dir>, before the fetch.

=item * C<remote_files> fetches the stage into C<salvage_destination_dir> in
the data directory.

=item * C<restores> puts each copy back at its path, with its owner and its
mode.

=item * C<remote_hide> keeps each database out of a tree that C<remote_files>
fetches whole, such as a checkout that holds it.  So the fetch never takes the
live database, and the data target never sends a torn copy over the copy of
the stage.

=back

L<Provisioner::Recipe> has a method of each name that does nothing, for a
recipe that assumes no such role.  This role implements them.

The role wraps C<remote_prepare>, C<remote_files> and C<restores> of the class
that assumes it, and adds what it stages to what the class returns.  So a
recipe that has other state too writes those methods as any recipe does, and
leaves the databases out of them.  A file that a plain copy salvages, because
nothing writes it in place, belongs in C<remote_files> of the recipe and not
here.

The wrappers are installed in the class that assumes the role.  A subclass
that overrides one of the three methods again is not wrapped, so a subclass of
a recipe, such as the one for a distribution, does not override them.
C<t/recipes.t> refuses a recipe whose three methods leave out a database.

Assume the role with C<with> after the subs of the recipe, so that
C<sqlite_dbs> is there to satisfy C<requires>.  A recipe that overrides a
method of the role, such as C<salvage_destination_dir>, keeps its own, because
a method of the class wins over the method of a role.

=head1 METHODS

=head2 $recipe->sqlite_dbs(%opts)

The recipe supplies it.  The SQLite databases of the recipe that a rebuild
keeps.  Never list one in C<remote_files> as well.

Each pair is the name of the copy in the stage, and a HashRef:

=over 4

=item path - Str - where the database is on the guest

=item owner - Str - optional: the C<owner[:group]> of the database after the
restore

=item mode - Str - optional: the mode of the database after the restore, as
C<chmod> takes it

=item private - Bool - optional: the copy holds a secret.  See C<restores> in
L<Provisioner::Recipe>.

=back

The method always gets C<install_dir> and C<domain>.  C<restores> passes the
whole configuration too, and the salvage passes only these two.  So a recipe
whose owner comes from the configuration, such as C<user>, can leave the owner
out when the configuration is not there.  The salvage needs no owner, because
C<sqlite3> runs as the user that owns the database on the guest.

The name of each copy is a file name, with no slash.  A path and a name hold no
single quote, and a path that a tree of C<remote_files> holds has none of
C<*?[\> either.

=over 4

=item opts - HASH - C<install_dir> and C<domain>, and the configuration of the recipe when C<restores> asks

=back

Returns a list of pairs, from the name of each copy to a HashRef as above.

    my %dbs = $recipe->sqlite_dbs( install_dir => '/opt/domains', domain => 'web.test.test' );

=head2 $recipe->remote_prepare($install_dir, $domain, %opts)

What the recipe returns, and what C<prepare_staged_files> returns.

=cut

around remote_prepare => sub {
    my ( $orig, $self, $install_dir, $domain, @opts ) = @_;
    return ( $self->$orig( $install_dir, $domain, @opts ), $self->prepare_staged_files( $install_dir, $domain ) );
};

=head2 $recipe->remote_files($install_dir, $domain, %opts)

What the recipe returns, and C<salvage_staging_dir>, which
C<prepare_staged_files> fills, to C<salvage_destination_dir>.  The stage is not
there when C<sqlite_dbs> names nothing.

=cut

around remote_files => sub {
    my ( $orig, $self, $install_dir, $domain, @opts ) = @_;
    my %dbs = $self->sqlite_dbs( install_dir => $install_dir, domain => $domain );
    return ( $self->$orig( $install_dir, $domain, @opts ), %dbs ? ( $self->salvage_staging_dir . '/' => $self->salvage_destination_dir . '/' ) : () );
};

=head2 $recipe->restores(%opts)

What the recipe returns, and what C<staged_restores> returns, unless
C<sqlite_dbs_restored_by_fragment> is true.

=cut

around restores => sub {
    my ( $orig, $self, %opts ) = @_;
    return ( $self->$orig(%opts), $self->sqlite_dbs_restored_by_fragment ? () : $self->staged_restores(%opts) );
};

=head2 $recipe->sqlite_dbs_restored_by_fragment()

Whether the fragment of the recipe restores the databases itself, so that
C<restores> leaves them out.  A recipe whose service owns the destination and
starts before the makefile does needs that, as C<restores> in
L<Provisioner::Recipe> says.  Its C<enrich> then gives the fragment what
C<staged_restores> returns.  C<t/recipes.t> finds them there as
C<staged_restores> in the options.

Returns Bool.  The default is false.

    my $late = $recipe->sqlite_dbs_restored_by_fragment;

=cut

sub sqlite_dbs_restored_by_fragment {
    return 0;
}

=head2 $recipe->salvage_staging_dir()

The directory on the guest where C<prepare_staged_files> copies each database.
Only root can open it.  The default is F</var/spool/salvage/> and the name of
the recipe.  It is not in a directory that the service user can write, because
root makes it and writes into it.

Returns Str, the path, with no slash at the end.

    my $stage = $recipe->salvage_staging_dir;    # '/var/spool/salvage/pdns'

=cut

sub salvage_staging_dir {
    my ($self) = @_;
    return '/var/spool/salvage/' . $self->recipe_name;
}

=head2 $recipe->salvage_destination_dir()

Where the stage lands in the data directory of the domain, and so in the domain
directory on the rebuilt guest.  The default is the name of the recipe and
C<-salvage>.  A recipe that salvaged into another name before overrides it, so
that the salvage that the data directory holds still counts.

Returns Str, the path relative to the data directory, with no slash at the end.

    my $salvaged = $recipe->salvage_destination_dir;    # 'pdns-salvage'

=cut

sub salvage_destination_dir {
    my ($self) = @_;
    return $self->recipe_name . '-salvage';
}

=head2 $recipe->prepare_staged_files($install_dir, $domain)

A command for each database of C<sqlite_dbs>, which copies it into
C<salvage_staging_dir>.  See C<remote_prepare> in L<Provisioner::Recipe>.

Each copy is the C<.backup> of C<sqlite3>, as the user that owns the database.
So root makes no C<-wal> or C<-shm> file that the service then cannot open.
The backup goes to a file beside the database, because the owner can write
there, and root copies it into the stage.  The owner can put anything at that
path, so root takes it only when it is a regular file, and never through a
link.  The command runs as root with the umask C<077>, so each copy is C<0600>
and the stage is C<0700>, both of root.

Each copy is made under a new name first, so a copy that fails keeps the last
good one, and the command fails.  A database that the guest does not have
keeps the copy that the stage has.

The commands are written out here and not installed on the guest, so a guest
built before its recipe assumed the role salvages too.  Each starts with an
C<if> of the shell.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=back

Returns the commands, as a list of Str.

Dies when a path, a name or the stage holds a single quote, because the command
quotes each with single quotes, and when a name holds a slash.

    my @commands = $recipe->prepare_staged_files( '/opt/domains', 'web.test.test' );

=cut

sub prepare_staged_files {
    my ( $self, $install_dir, $domain ) = @_;

    my %dbs = $self->sqlite_dbs( install_dir => $install_dir, domain => $domain );
    return () unless %dbs;
    my $stage  = $self->salvage_staging_dir;
    my $recipe = $self->recipe_name;

    my @commands;
    foreach my $name ( sort keys %dbs ) {
        my $path = $dbs{$name}{path};
        die "$recipe: the database $path, or its name $name, holds a single quote\n" if index( "$stage$path$name", q{'} ) >= 0;
        die "$recipe: the name $name of a database holds a slash\n"                  if index( $name,              '/' ) >= 0;

        my $new    = "$stage/$name.new";
        my $beside = ( $path =~ s{/[^/]+\z}{}r ) . "/.$name.salvage";

        # As the owner, so that root makes no -wal or -shm file that the owner
        # then cannot open.  stat does not follow a link, so a link in place of
        # the database names its own owner, who can read only what that user
        # can.  The owner can put anything at $beside, so root takes only a
        # regular file, and follows no link: cp -P copies a link as a link, and
        # the test after it refuses one.
        my $copy = "rm -f '$beside' && runuser -u \"\$(stat -c %U '$path')\" -- sqlite3 '$path' \".backup '$beside'\" && [ -f '$beside' ] && [ ! -L '$beside' ] && cp -P '$beside' '$new' && rm -f '$beside' && [ -f '$new' ] && [ ! -L '$new' ]";

        # An if first, so the command is a test of the shell and not a
        # program, which t/recipes.t would look for on the guest.
        push( @commands, "if [ -e '$path' ]; then umask 077 && mkdir -p '$stage' && chmod 0700 '$stage' && rm -rf '$new' && $copy && rm -rf '$stage/$name' && mv '$new' '$stage/$name'; fi" );
    }

    return @commands;
}

=head2 $recipe->staged_restores(%opts)

Each database of C<sqlite_dbs>, from its copy in the salvage, with its owner,
its mode and C<private>.  See C<restores> in L<Provisioner::Recipe>.

=over 4

=item opts - HASH - the configuration of the recipe, with C<install_dir> and C<domain>

=back

Returns a list of pairs, from each destination on the guest to a HashRef, as
C<restores> says.

    my %restores = $recipe->staged_restores( install_dir => '/opt/domains', domain => 'web.test.test' );

=cut

sub staged_restores {
    my ( $self, %opts ) = @_;

    my %dbs = $self->sqlite_dbs(%opts);
    return () unless %dbs;
    my $salvaged = "$opts{install_dir}/$opts{domain}/" . $self->salvage_destination_dir;

    my %restores;
    foreach my $name ( sort keys %dbs ) {
        my $db = $dbs{$name};
        $restores{ $db->{path} } = {
            from => "$salvaged/$name",
            map { local ($_) = $_; defined $db->{$_} ? ( $_ => $db->{$_} ) : () } qw{owner mode private},
        };
    }

    return %restores;
}

=head2 $recipe->remote_hide($install_dir, $domain, %opts)

The rsync patterns that keep each database of C<sqlite_dbs> out of a tree that
C<remote_files> fetches whole, with its C<-wal>, C<-shm> and C<-journal>.  See
C<remote_hide> in L<Provisioner::Recipe>.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=item opts - HASH - optional: the configuration, which C<remote_files> gets

=back

Returns a list of pairs, from each path of C<remote_files> that holds a
database to an ArrayRef of patterns, anchored at the top of that path.

Dies when a database that a tree holds has a character in its path that rsync
takes as a wildcard.

    my %hide = $recipe->remote_hide( '/opt/domains', 'web.test.test' );
    # ( '/opt/domains/web.test.test/app/' => [ '/app.db', '/app.db-wal', '/app.db-shm', '/app.db-journal' ] )

=cut

sub remote_hide {
    my ( $self, $install_dir, $domain, @opts ) = @_;

    my %dbs = $self->sqlite_dbs( install_dir => $install_dir, domain => $domain );
    return () unless %dbs;
    my %files = $self->remote_files( $install_dir, $domain, @opts );

    my %hide;
    foreach my $remote ( sort keys %files ) {
        my $top = $remote =~ s{/*\z}{/}r;
        foreach my $name ( sort keys %dbs ) {
            my $path = $dbs{$name}{path};
            next unless index( $path, $top ) == 0;

            my $relative = '/' . substr( $path, length $top );
            die $self->recipe_name . ": the database $path has a character that rsync takes as a wildcard\n" if $relative =~ m{[*?\[\\]};
            push( @{ $hide{$remote} }, map { "$relative$_" } ( q{}, qw{-wal -shm -journal} ) );
        }
    }

    return %hide;
}

1;

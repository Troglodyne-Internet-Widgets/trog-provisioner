package Provisioner::RecipeRole::StagedSalvage;

#ABSTRACT: A role for a recipe whose salvage takes a consistent copy of live state, staged on the guest before the fetch.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use Role::Tiny;    ## no critic (ProhibitUnusedImports) -- requires and around come from it

requires qw{kept recipe_name remote_prepare remote_files restores};

=head1 NAME

Provisioner::RecipeRole::StagedSalvage - a consistent copy of live state, staged on the guest before the salvage fetches it

=head1 SYNOPSIS

    package Provisioner::Recipe::app;

    use parent qw{Provisioner::Recipe};
    use Role::Tiny::With;

    sub kept {
        my ( $self, %opts ) = @_;
        return ( 'app.db' => { path => "$opts{install_dir}/$opts{domain}/app/app.db", sqlite => 1, mode => '0600', private => 1 } );
    }

    with 'Provisioner::RecipeRole::StagedSalvage';

=head1 DESCRIPTION

The salvage fetches each tree of C<remote_files> off a live guest, see
L<Provisioner::Recipe>.  A fetch of a file that a service writes can take half
of a transaction, and a fetch of an SQLite database in WAL mode misses what is
still in the log.  A recipe with such state composes this role, and declares
the state in C<kept>.  Then:

=over 4

=item * C<kept_prepare> copies each path into C<kept_stage>, before the fetch.
An SQLite database gets the C<.backup> of C<sqlite3>.

=item * C<kept_files> names the stage, and the salvage fetches it into
C<kept_salvage> in the data directory.

=item * C<kept_restores> puts each copy back at its path, with its owner and
its mode.

=item * C<kept_hide> keeps each kept path out of a tree that C<remote_files>
fetches whole, such as a checkout that holds a database.  So the fetch never
takes the live database, and the data target never sends a torn copy over the
copy of the stage.

=back

The role wraps C<remote_prepare>, C<remote_files> and C<restores> of the class
that composes it, and adds what the C<kept_> methods return to what the class
returns.  So a recipe that has other state too overrides those methods as any
recipe does, and leaves the kept paths out of them.

The wrappers are installed in the class that composes the role.  A subclass
that overrides one of the three methods again is not wrapped, so a subclass of
a recipe, such as the one for a distribution, does not override them.
C<t/recipes.t> refuses a recipe whose three methods leave out a kept path.

Compose the role with C<with> after the subs of the recipe, so that C<kept> is
there to satisfy C<requires>.  A recipe that overrides a C<kept_> method, such
as C<kept_salvage>, keeps its own, because a method of the class wins over the
method of a role.

=head1 METHODS

=head2 $recipe->kept(%opts)

The recipe supplies it.  The state of the recipe that a rebuild keeps, declared
in one place.  Never list a kept path in C<remote_files> as well.

Each pair is the name of the copy in the stage, and a HashRef:

=over 4

=item path - Str - where the state is on the guest

=item sqlite - Bool - optional: the path is an SQLite database, which
C<.backup> copies

=item owner - Str - optional: the C<owner[:group]> of the path after the
restore

=item mode - Str - optional: the mode of the path after the restore, as
C<chmod -R> takes it

=item private - Bool - optional: the copy holds a secret.  See C<restores> in
L<Provisioner::Recipe>.

=back

A path that is not an SQLite database is copied with C<cp -a>.  Use that for
state that changes under a lock, or for a file in a tree that the recipe must
not fetch whole.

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

    my %kept = $recipe->kept( install_dir => '/opt/domains', domain => 'web.test.test' );

=head2 $recipe->remote_prepare($install_dir, $domain, %opts)

What the recipe returns, and what C<kept_prepare> returns.

=cut

around remote_prepare => sub {
    my ( $orig, $self, $install_dir, $domain, @opts ) = @_;
    return ( $self->$orig( $install_dir, $domain, @opts ), $self->kept_prepare( $install_dir, $domain ) );
};

=head2 $recipe->remote_files($install_dir, $domain, %opts)

What the recipe returns, and what C<kept_files> returns.

=cut

around remote_files => sub {
    my ( $orig, $self, $install_dir, $domain, @opts ) = @_;
    return ( $self->$orig( $install_dir, $domain, @opts ), $self->kept_files( $install_dir, $domain ) );
};

=head2 $recipe->restores(%opts)

What the recipe returns, and what C<kept_restores> returns, unless
C<kept_restored_by_fragment> is true.

=cut

around restores => sub {
    my ( $orig, $self, %opts ) = @_;
    return ( $self->$orig(%opts), $self->kept_restored_by_fragment ? () : $self->kept_restores(%opts) );
};

=head2 $recipe->kept_restored_by_fragment()

Whether the fragment of the recipe restores the kept paths itself, so that
C<restores> leaves them out.  A recipe whose service owns the destination and
starts before the makefile does needs that, as C<restores> in
L<Provisioner::Recipe> says.  Its C<enrich> then gives the fragment what
C<kept_restores> returns.  C<t/recipes.t> finds them there as C<kept_restores>
in the options.

Returns Bool.  The default is false.

    my $late = $recipe->kept_restored_by_fragment;

=cut

sub kept_restored_by_fragment {
    return 0;
}

=head2 $recipe->kept_stage()

The directory on the guest where C<kept_prepare> copies what C<kept> names.
Only root can open it.  The default is F</var/spool/salvage/> and the name of
the recipe.  It is not in a directory that the service user can write, because
root makes it and writes into it.

It sorts after most paths of C<remote_files>, so the stage gets the next number
in the targets of the backup recipe, and the targets that a recipe had keep
their names.

Returns Str, the path, with no slash at the end.

    my $stage = $recipe->kept_stage;    # '/var/spool/salvage/pdns'

=cut

sub kept_stage {
    my ($self) = @_;
    return '/var/spool/salvage/' . $self->recipe_name;
}

=head2 $recipe->kept_salvage()

Where the stage lands in the data directory of the domain, and so in the domain
directory on the rebuilt guest.  The default is the name of the recipe and
C<-salvage>.  A recipe that salvaged into another name before overrides it, so
that the salvage that the data directory holds still counts.

Returns Str, the path relative to the data directory, with no slash at the end.

    my $salvaged = $recipe->kept_salvage;    # 'pdns-salvage'

=cut

sub kept_salvage {
    my ($self) = @_;
    return $self->recipe_name . '-salvage';
}

=head2 $recipe->kept_prepare($install_dir, $domain)

A command for each path of C<kept>, which copies it into C<kept_stage>.  See
C<remote_prepare> in L<Provisioner::Recipe>.

An SQLite database gets the C<.backup> of C<sqlite3>, as the user that owns the
database.  So root makes no C<-wal> or C<-shm> file that the service then
cannot open.  The backup goes to a file beside the database, because the owner
can write there, and root copies it into the stage.  The owner can put anything
at that path, so root takes it only when it is a regular file, and never
through a link.  The command runs as root with the umask C<077>, so each copy
is C<0600> and the stage is C<0700>, both of root.

Each copy is made under a new name first, so a copy that fails keeps the last
good one, and the command fails.  A path that the guest does not have keeps the
copy that the stage has.

The commands are written out here and not installed on the guest, so a guest
built before its recipe kept a path salvages it too.  Each starts with an
C<if> of the shell.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=back

Returns the commands, as a list of Str.

Dies when a path, a name or the stage holds a single quote, because the command
quotes each with single quotes, and when a name holds a slash.

    my @commands = $recipe->kept_prepare( '/opt/domains', 'web.test.test' );

=cut

sub kept_prepare {
    my ( $self, $install_dir, $domain ) = @_;

    my %kept = $self->kept( install_dir => $install_dir, domain => $domain );
    return () unless %kept;
    my $stage  = $self->kept_stage;
    my $recipe = $self->recipe_name;

    my @commands;
    foreach my $name ( sort keys %kept ) {
        my $path = $kept{$name}{path};
        die "$recipe: the kept path $path, or its name $name, holds a single quote\n" if index( "$stage$path$name", q{'} ) >= 0;
        die "$recipe: the kept name $name holds a slash\n"                            if index( $name,              '/' ) >= 0;

        my $new = "$stage/$name.new";
        my $copy;
        if ( $kept{$name}{sqlite} ) {
            my $beside = ( $path =~ s{/[^/]+\z}{}r ) . "/.$name.salvage";

            # As the owner, so that root makes no -wal or -shm file that the
            # owner then cannot open.  stat does not follow a link, so a link
            # in place of the database names its own owner, who can read only
            # what that user can.  The owner can put anything at $beside, so
            # root takes only a regular file, and follows no link: cp -P copies
            # a link as a link, and the test after it refuses one.
            $copy = "rm -f '$beside' && runuser -u \"\$(stat -c %U '$path')\" -- sqlite3 '$path' \".backup '$beside'\" && [ -f '$beside' ] && [ ! -L '$beside' ] && cp -P '$beside' '$new' && rm -f '$beside' && [ -f '$new' ] && [ ! -L '$new' ]";
        }
        else {
            $copy = "cp -a '$path' '$new'";
        }

        # An if first, so the command is a test of the shell and not a
        # program, which t/recipes.t would look for on the guest.
        push( @commands, "if [ -e '$path' ]; then umask 077 && mkdir -p '$stage' && chmod 0700 '$stage' && rm -rf '$new' && $copy && rm -rf '$stage/$name' && mv '$new' '$stage/$name'; fi" );
    }

    return @commands;
}

=head2 $recipe->kept_files($install_dir, $domain)

C<kept_stage>, which C<kept_prepare> fills, to C<kept_salvage>.  Nothing when
C<kept> names nothing.  See C<remote_files> in L<Provisioner::Recipe>.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=back

Returns a list of pairs of Str, from the stage to where it lands.

    my %path_map = $recipe->kept_files( '/opt/domains', 'web.test.test' );

=cut

sub kept_files {
    my ( $self, $install_dir, $domain ) = @_;
    my %kept = $self->kept( install_dir => $install_dir, domain => $domain );
    return () unless %kept;
    return ( $self->kept_stage . '/' => $self->kept_salvage . '/' );
}

=head2 $recipe->kept_restores(%opts)

Each path of C<kept>, from its copy in the salvage, with its owner, its mode
and C<private>.  See C<restores> in L<Provisioner::Recipe>.

=over 4

=item opts - HASH - the configuration of the recipe, with C<install_dir> and C<domain>

=back

Returns a list of pairs, from each destination on the guest to a HashRef, as
C<restores> says.

    my %restores = $recipe->kept_restores( install_dir => '/opt/domains', domain => 'web.test.test' );

=cut

sub kept_restores {
    my ( $self, %opts ) = @_;

    my %kept = $self->kept(%opts);
    return () unless %kept;
    my $salvaged = "$opts{install_dir}/$opts{domain}/" . $self->kept_salvage;

    my %restores;
    foreach my $name ( sort keys %kept ) {
        my $kept = $kept{$name};
        $restores{ $kept->{path} } = {
            from => "$salvaged/$name",
            map { local ($_) = $_; defined $kept->{$_} ? ( $_ => $kept->{$_} ) : () } qw{owner mode private},
        };
    }

    return %restores;
}

=head2 $recipe->kept_hide($install_dir, $domain, %opts)

The rsync patterns that keep each path of C<kept> out of a tree that
C<remote_files> fetches whole.  C<bin/new_config> gives them to C<get_dir> in
L<Trog::Machine> as C<hide>.  A hidden file does not come down, and the copy
that the data directory has of it moves out, as a file that the guest no longer
has does.  So the data target sends no old or torn copy of a database to the
rebuilt guest, and the restore of the copy of the stage does not decline.

An SQLite database hides with its C<-wal>, C<-shm> and C<-journal>.

This is not C<remote_skip>.  A skipped file stays in the data directory, and
goes back up to the next guest.

=over 4

=item install_dir - Str - where the files of domains live on the guest

=item domain - Str - the domain

=item opts - HASH - optional: the configuration, which C<remote_files> gets

=back

Returns a list of pairs, from each path of C<remote_files> that holds a kept
path to an ArrayRef of patterns, anchored at the top of that path.

Dies when a kept path that a tree holds has a character that rsync takes as a
wildcard.

    my %hide = $recipe->kept_hide( '/opt/domains', 'web.test.test' );
    # ( '/opt/domains/web.test.test/app/' => [ '/app.db', '/app.db-wal', '/app.db-shm', '/app.db-journal' ] )

=cut

sub kept_hide {
    my ( $self, $install_dir, $domain, @opts ) = @_;

    my %kept = $self->kept( install_dir => $install_dir, domain => $domain );
    return () unless %kept;
    my %files = $self->remote_files( $install_dir, $domain, @opts );

    my %hide;
    foreach my $remote ( sort keys %files ) {
        my $top = $remote =~ s{/*\z}{/}r;
        foreach my $name ( sort keys %kept ) {
            my $path = $kept{$name}{path};
            next unless index( $path, $top ) == 0;

            my $relative = '/' . substr( $path, length $top );
            die $self->recipe_name . ": the kept path $path has a character that rsync takes as a wildcard\n" if $relative =~ m{[*?\[\\]};
            push( @{ $hide{$remote} }, $kept{$name}{sqlite} ? map { "$relative$_" } ( q{}, qw{-wal -shm -journal} ) : $relative );
        }
    }

    return %hide;
}

1;

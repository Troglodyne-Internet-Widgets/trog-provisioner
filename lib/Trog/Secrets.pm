package Trog::Secrets;

#ABSTRACT: The KeePass database: what a configuration asks it for, and what it answers.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';
no autovivification;

use File::KeePass::KDBX();
use Scalar::Util qw{looks_like_number};
use Mutex::Flock();

# How many seconds a writer waits for another writer to finish with the store.
our $LOCK_WAIT = 120;

# What remember read or made in this process, by reference.  See held.
our %HELD;

=head1 NAME

Trog::Secrets - the KeePass database: what a configuration asks it for, and what
it answers.

=head1 SYNOPSIS

    use Trog::Secrets();

    my $file   = '/etc/trog-provisioner/secrets.kdbx';
    my $config = YAML::XS::Load(File::Slurper::read_binary('recipes.yaml'));

    my %needed = Trog::Secrets->needed($config);
    if (%needed) {
        my %values = Trog::Secrets->lookup($file, Trog::Credentials->store_password(), %needed);
        Trog::Secrets->apply($config, %values);
    }

=head1 DESCRIPTION

A recipe configuration must not carry a password.  It carries a reference that
says where the password is:

    registrar:
        key: "secret:registrar/easydns_token/password"

C<needed> finds each of those notes, at any depth.  C<lookup> resolves them
against a KeePass database.  C<apply> puts the answers back where the notes
were.  C<create> makes a new database, and only a test harness uses it.

=head2 The syntax of a reference

A reference is C<secret:GROUP/ENTRY/FIELD>.  GROUP is a group in the database,
ENTRY is an entry in that group, and FIELD is a field on that entry.  FIELD must
be C<password> or C<username>, because the database drops other fields when it
saves.

=head1 CLASS METHODS

=head2 needed($config)

=over 4

=item config - HashRef - a configuration

=back

Returns each C<secret:> reference in C<$config> as a hash.  A key is the place
of the reference, and its value is the reference.  Returns an empty list if
C<$config> is not a hash reference.

The place is the path of hash keys and array indices to the reference, joined
with C</>.  C<apply> reads this path to find the place again.

    my %needed = Trog::Secrets->needed($config);

=cut

sub needed {
    my ( $class, $config ) = @_;
    return () unless ref $config eq 'HASH';

    my %found;
    my @nodes = values %$config;
    my @paths = keys %$config;

    # Breadth first with a queue, not recursion, because a configuration can
    # nest to any depth.
    while (@nodes) {
        my $node = shift @nodes;
        my $path = shift @paths;
        my $type = ref $node;

        if ( $type eq 'HASH' ) {
            push @nodes, values %$node;
            push @paths, map { "$path/$_" } keys %$node;
        }
        elsif ( $type eq 'ARRAY' ) {
            push @nodes, @$node;
            push @paths, map { "$path/$_" } 0 .. $#$node;
        }
        elsif ( !$type ) {
            $found{$path} = $node if defined $node && index( $node, 'secret:' ) == 0;
        }

        # No other type that YAML gives can be a reference.
    }

    return %found;
}

# The group called $title, anywhere in the database, or undef.  Dies when two
# groups answer to the name, naming where each one is: a reference says which
# group it wants and nothing can choose between them.
#
# This walks the tree rather than calling find_group or find_entry.  Those take
# a group in their query, and File::KeePass::KDBX gives a group an id rather
# than the gid that File::KeePass documents, so the query matched on the title
# alone.
my sub group_named ( $kdbx, $title ) {

    # Pushed in reverse, so the groups are found in the order the store lists them.
    my @stack = reverse map { [ $_, $_->{title} ] } @{ $kdbx->groups // [] };
    my @found;
    while ( my $at = pop @stack ) {
        my ( $group, $here ) = @$at;

        push( @found, { group => $group, path => $here } ) if defined $group->{title} && $group->{title} eq $title;
        push( @stack, reverse map { [ $_, $here ? "$here/$_->{title}" : $_->{title} ] } @{ $group->{groups} // [] } );
    }

    die "More than one group is called '$title': " . join( ', ', map { $_->{path} } @found ) . ".\n" . "A reference names one group, so give them different names.\n"
      if @found > 1;

    return @found ? $found[0]{group} : undef;
}

# The entry called $title in $group, or undef.  Not in a subgroup of it: a
# reference names one group, and an entry of the same name a level down is a
# different entry.  Dies when the group holds two entries of that name.
my sub entry_named ( $group, $title ) {
    my @found = grep { defined $_->{title} && $_->{title} eq $title } @{ $group->{entries} // [] };
    die "The group '$group->{title}' holds " . scalar(@found) . " entries called '$title'.\n" . "A reference names one entry, so delete the ones that are not wanted: bin/forget_secret does that.\n"
      if @found > 1;

    return @found ? $found[0] : undef;
}

=head2 lookup($file, $password, %needed)

=over 4

=item file - Str - the path of the database

=item password - Str - the password of the database

=item %needed - Str - each reference, by its key

=back

Resolves each reference in C<%needed> against the database in C<$file>.
C<%needed> maps a key to a reference, as the return value of C<needed> does.

Returns a hash of the same keys to their values, as a list.

Dies if C<%needed> is empty, or if the database cannot be opened or unlocked.
Also dies with the name of a group, entry or field that is not there.  Without
this, a reference that resolves to nothing gets to a guest as an empty password.

    my %values = Trog::Secrets->lookup( $file, $password, token => 'secret:registrar/example_token/password' );

=cut

sub lookup {
    my ( $class, $file, $password, %needed ) = @_;

    die "Nothing to look up.\n" unless %needed;

    # Grouped so that the database is searched once for each group, not once
    # for each reference.
    my %by_group;
    foreach my $path ( keys %needed ) {
        my ( $group, $title, $field ) = $class->parse( $needed{$path} );
        push @{ $by_group{$group} }, { path => $path, title => $title, field => $field };
    }

    my $kdbx = File::KeePass::KDBX->load_db( $file, $password )
      or die "Could not open $file\n";
    $kdbx->unlock() or die "Could not unlock $file\n";

    my %values;
    foreach my $group ( keys %by_group ) {
        my $g = group_named( $kdbx, $group )
          or die "No group '$group' in $file\n";

        foreach my $want ( @{ $by_group{$group} } ) {
            my $entry = entry_named( $g, $want->{title} )
              or die "No entry '$want->{title}' in group '$group' of $file\n";

            die "Entry '$want->{title}' in '$group' has no $want->{field}\n"
              unless length $entry->{ $want->{field} };    ## no critic (ValuesAndExpressions::ProhibitDefinedBeforeLength) -- a secret of "0" is still a secret

            $values{ $want->{path} } = $entry->{ $want->{field} };
        }
    }
    $kdbx->lock();

    return %values;
}

=head2 found($file, $password, @refs)

=over 4

=item file - Str - the path of the database

=item password - Str - the password of the database

=item @refs - Str - the references to look for

=back

Opens the database in C<$file> once, and returns what it holds for each
reference in C<@refs> that names a value.  A reference that names a group, an
entry or a field that is not there, or a field that is empty, is not in the
result.  Use it to ask about many guests at once, when some of them were never
built.  C<lookup> dies on the first reference that is missing, so it suits a
configuration, where a missing secret is an error.

Returns a hash of each reference that names a value to that value, as a list.
Returns an empty list if C<@refs> is empty, and opens nothing then.

Dies if the database cannot be opened or unlocked.

    my %held = Trog::Secrets->found( $file, $password, 'secret:ssh/vm.test.test-host-key/password' );

=cut

sub found {
    my ( $class, $file, $password, @refs ) = @_;

    return () unless @refs;

    my $kdbx = File::KeePass::KDBX->load_db( $file, $password )
      or die "Could not open $file\n";
    $kdbx->unlock() or die "Could not unlock $file\n";

    my %values;
    foreach my $ref (@refs) {
        my ( $group, $title, $field ) = $class->parse($ref);
        my $g     = group_named( $kdbx, $group ) or next;
        my $entry = entry_named( $g, $title )    or next;
        next if ( $entry->{$field} // q{} ) eq q{};
        $values{$ref} = $entry->{$field};
    }
    $kdbx->lock();

    return %values;
}

=head2 apply($config, %values)

=over 4

=item config - HashRef - the configuration that C<needed> read

=item %values - Str - each value, by the place of its reference

=back

Puts each value in C<%values>, which is what C<lookup> returns, back where its
reference was in C<$config>.

Returns C<$config>, a HashRef.

Dies if a path does not lead back to a place in C<$config>.

    Trog::Secrets->apply( $config, %values );

=cut

sub apply {
    my ( $class, $config, %values ) = @_;

    foreach my $path ( keys %values ) {
        my @steps = split( m{/}, $path );
        my $leaf  = pop @steps;

        # Walked, never built into a string and evaluated, because the path
        # comes from a configuration file.
        my $at = $config;
        foreach my $step (@steps) {
            $at = looks_like_number($step) ? $at->[$step] : $at->{$step};
            die "Could not follow '$path' back to where the secret was\n" unless ref $at;
        }

        if   ( looks_like_number($leaf) ) { $at->[$leaf] = $values{$path} }
        else                              { $at->{$leaf} = $values{$path} }
    }

    return $config;
}

=head2 create($file, $password, %value_by_ref)

=over 4

=item file - Str - the path of the new database

=item password - Str - the password of the new database

=item %value_by_ref - Str - each value, by its reference

=back

Makes a new database in C<$file> that holds a value for each reference in
C<%value_by_ref>.

Returns C<$file>, a Str.

Use it to make a throwaway store to provision against.  The caller chooses the
values.  Do not use it on a real store, because it replaces the whole file.

    Trog::Secrets->create( "$dir/secrets.kdbx", 'test', 'secret:guests/vm.test.test/password' => $key );

=cut

sub create {
    my ( $class, $file, $password, %value_by_ref ) = @_;

    my $kdbx = File::KeePass::KDBX->new;
    $kdbx->add_group( { title => 'Root' } );

    my %groups;
    foreach my $ref ( sort keys %value_by_ref ) {
        my ( $group, $title, $field ) = $class->parse($ref);

        $groups{$group} //= $kdbx->add_group( { title => $group } );
        my $entry = entry_named( $groups{$group}, $title ) // $kdbx->add_entry( { group => $groups{$group}, title => $title } );

        $entry->{$field} = $value_by_ref{$ref};
    }

    $kdbx->save_db( $file, $password );
    return $file;
}

=head2 remember($file, $password, %generator_by_ref)

=over 4

=item file - Str - the path of the database

=item password - Str - the password of the database

=item %generator_by_ref - CodeRef - each generator, by its reference

=back

A generator is a coderef.  If a reference holds nothing, this calls its generator
and keeps the result in the database.  A reference that holds a value keeps
that value, and its generator is not called.

Returns a hash of each reference in C<%generator_by_ref> to its value, as a
list.  Returns an empty list if C<%generator_by_ref> is empty.

A generator gets one argument, a coderef that takes another reference and
returns what the store holds for it, or undef.  A secret that moves to a new
reference uses it to take over the value of its old one, so the move does not
make a new secret.  The old entry stays where it is.

    'secret:ssh/vm.test-host-key/password' => sub ($stored) {
        return $stored->('secret:relay/vm.test-ssh-host-key/password') // new_key();
    },

Use it for a secret that the provisioner owns, such as a signing key.  The
secret stays the same when the guest is rebuilt.  It is never written into the
domain directory, where the data recipe would put it into each backup.

Dies if the database cannot be opened or unlocked, or if a generator returns a
false value.  Also dies if the database did not keep a new value: after a save
it opens the file again and makes sure that each new value is there.

Each value is also kept for C<held>, for the rest of the process.

    my %values = Trog::Secrets->remember( $file, $password, 'secret:dkim/vm.test.test/password' => sub ($stored) { new_key() } );

=cut

sub remember {
    my ( $class, $file, $password, %generator_by_ref ) = @_;

    return () unless %generator_by_ref;

    return $class->locked(
        $file,
        sub {
            my $kdbx = File::KeePass::KDBX->load_db( $file, $password )
              or die "Could not open $file\n";
            $kdbx->unlock() or die "Could not unlock $file\n";

            # What the open store holds for another reference, for a generator
            # that takes over the value of a reference that it replaces.
            my $stored = sub ($other) {
                my ( $group, $title, $field ) = $class->parse($other);
                my $g     = group_named( $kdbx, $group ) or return undef;
                my $entry = entry_named( $g, $title )    or return undef;
                my $value = $entry->{$field} // q{};
                return $value ne q{} ? $value : undef;
            };

            my ( %values, %made );
            foreach my $ref ( sort keys %generator_by_ref ) {
                my ( $group, $title, $field ) = $class->parse($ref);

                my $g     = group_named( $kdbx, $group );
                my $entry = $g && entry_named( $g, $title );

                if ( $entry && length $entry->{$field} ) {    ## no critic (ValuesAndExpressions::ProhibitDefinedBeforeLength) -- a secret of "0" is still a secret
                    $values{$ref} = $entry->{$field};
                    next;
                }

                my $made = $generator_by_ref{$ref}->($stored)
                  or die "The generator for $ref produced nothing\n";

                $g     //= $kdbx->add_group( { title => $group } );
                $entry //= $kdbx->add_entry( { group => $g, title => $title } );
                $entry->{$field} = $made;

                $values{$ref} = $made;
                $made{$ref}   = 1;
            }

            %HELD = ( %HELD, %values );

            # Save only when there is something new, because a save rewrites the store
            # that every other domain also uses.
            return %values unless %made;

            $kdbx->save_db( $file, $password );
            $kdbx->lock();

            # Read it back, because the database drops a field it does not store
            # when it saves, and then a secret that must stay the same changes on
            # each provision.  See "The syntax of a reference".
            my $kept = File::KeePass::KDBX->load_db( $file, $password )
              or die "Could not re-open $file to check what was written to it\n";
            $kept->unlock() or die "Could not unlock $file\n";

            foreach my $ref ( sort keys %made ) {
                my ( $group, $title, $field ) = $class->parse($ref);
                my $g     = group_named( $kept, $group );
                my $entry = $g && entry_named( $g, $title );

                next if $entry && defined $entry->{$field} && $entry->{$field} eq $values{$ref};

                $kept->lock();
                die "$file did not keep $ref.  A reference has to name a field the database stores,\n" . "which is password or username; '$field' is not one and was dropped on save.\n";
            }
            $kept->lock();

            return %values;
        }
    );
}

=head2 held($ref)

=over 4

=item ref - Str - a C<secret:> reference

=back

Returns the value that C<remember> read or made for C<$ref> earlier in this
process, a Str, or undef.  It opens no store.  So a recipe can derive something public from a
secret that the provisioner owns, such as the public half of a key for a DNS
record, once C<bin/new_config> has read the secrets of the guest.  A test sets
C<%Trog::Secrets::HELD> with C<local>.

    my $key = Trog::Secrets->held('secret:dkim/vm.test.test/password');

=cut

sub held {
    my ( $class, $ref ) = @_;
    return $HELD{$ref};
}

=head2 replace($file, $password, %value_by_ref)

=over 4

=item file - Str - the path of the database

=item password - Str - the password of the database

=item %value_by_ref - Str - each value, by its reference

=back

Sets each reference in C<%value_by_ref> to its value, in the database that is
already in C<$file>.  It adds a group or entry that is not there.

Returns 1, or 0 if C<%value_by_ref> is empty.

Dies if the database cannot be opened or unlocked.

C<create> makes a new database that holds only what it gets.  This sub opens
the store, sets the fields that you name, and does not change other secrets.

C<remember> keeps a value that is already there.  This sub replaces it.  Use it
for a value that changes on each provision, such as a guest key.

    Trog::Secrets->replace( $file, $password, 'secret:guests/vm.test.test/password' => $key );

=cut

sub replace {
    my ( $class, $file, $password, %value_by_ref ) = @_;

    return 0 unless %value_by_ref;

    return $class->locked(
        $file,
        sub {
            my $kdbx = File::KeePass::KDBX->load_db( $file, $password )
              or die "Could not open $file\n";
            $kdbx->unlock() or die "Could not unlock $file\n";

            foreach my $ref ( sort keys %value_by_ref ) {
                my ( $group, $title, $field ) = $class->parse($ref);

                my $g     = group_named( $kdbx, $group ) // $kdbx->add_group( { title => $group } );
                my $entry = entry_named( $g, $title )    // $kdbx->add_entry( { group => $g, title => $title } );

                $entry->{$field} = $value_by_ref{$ref};
            }

            $kdbx->save_db( $file, $password );
            $kdbx->lock();
            return 1;
        }
    );
}

=head2 put($file, $password, %opts)

=over 4

=item file - Str - the path of the database

=item password - Str - the password of the database

=item ref - Str - the C<secret:> reference to put

=item value - Str - the value of the secret

=item overwrite - Bool - replace a value that is already there

=back

Puts one secret into the database in C<$file>, and reads it back.  This is what
C<bin/add_secret> and the mail account tools do, so they cannot disagree about
when a value may be replaced.

Returns a Str, one of these:

=over 4

=item C<added>, when the reference was not there.

=item C<same>, when it already held C<$value>.  Nothing is written.

=item C<replaced>, when it held another value and C<overwrite> is true.

=item C<refused>, when it held another value and C<overwrite> is false.  Nothing
is written, because whatever authenticated with the old value would stop
working.

=back

Dies if the database does not hold C<$value> after a write.  The database drops
a field that it does not keep, and a tool that reported success then would have
written nothing.

    my $outcome = Trog::Secrets->put( $file, $password, ref => 'secret:mail/user@test.test/password', value => $value, overwrite => 0 );

=cut

sub put {
    my ( $class, $file, $password, %opts ) = @_;
    my ( $ref, $value ) = @opts{qw{ref value}};

    # Look before writing, because remember() keeps an existing value and does
    # not say so.
    my %found = eval { $class->lookup( $file, $password, probe => $ref ) };
    my $held  = $found{probe};

    if ( defined $held ) {
        return 'same'    if $held eq $value;
        return 'refused' if !$opts{overwrite};
        $class->replace( $file, $password, $ref => $value );
    }
    else {
        $class->remember( $file, $password, $ref => sub { $value } );
    }

    my %now = $class->lookup( $file, $password, probe => $ref );
    die "$file did not come back holding the new value of $ref\n" unless defined $now{probe} && $now{probe} eq $value;

    return defined $held ? 'replaced' : 'added';
}

=head2 forget($file, $password, @refs)

=over 4

=item file - Str - the path of the database

=item password - Str - the password of the database

=item @refs - Str - each reference to remove

=back

Removes the entry that each reference in C<@refs> names.  A reference whose group or entry is not there is not an
error: the point of asking is to end with it gone.

The whole entry goes, not the one field the reference names.  An entry with its
password taken out still holds a title that says what the password was for, and
that is not what somebody asking to delete a secret means.

The group stays, even when it is left empty.  A group is the operator's filing
rather than this module's, and one of them holding nothing costs nothing.

Returns the references that it removed, as a list.

Dies if the database cannot be opened or unlocked.  Nothing is written when no
reference matched anything.

    my @gone = Trog::Secrets->forget( $file, $password, 'secret:mail/user@test.test/password' );

=cut

sub forget {
    my ( $class, $file, $password, @refs ) = @_;

    return () unless @refs;

    return $class->locked(
        $file,
        sub {
            my $kdbx = File::KeePass::KDBX->load_db( $file, $password )
              or die "Could not open $file\n";
            $kdbx->unlock() or die "Could not unlock $file\n";

            my @gone;
            foreach my $ref (@refs) {
                my ( $group, $title ) = $class->parse($ref);

                my $g     = group_named( $kdbx, $group ) or next;
                my $entry = entry_named( $g, $title )    or next;

                $kdbx->delete_entry( { id => $entry->{id} } );
                push( @gone, $ref );
            }

            unless (@gone) {
                $kdbx->lock();
                return ();
            }

            $kdbx->save_db( $file, $password );
            $kdbx->lock();

            return @gone;
        }
    );
}

=head2 locked($file, $work)

=over 4

=item file - Str - the path of the database

=item work - CodeRef - what to run while the lock is held

=back

Runs the coderef C<$work> while this process holds the store in C<$file> for
writing.  Every
sub here that saves the store calls it, around everything from its load to its
save.

A save writes the whole store, from what the writer loaded.  So two writers
that load before either saves each save what the other did not see, and the
second save throws away the change of the first.  Code outside this module that
loads and saves the store, as C<bin/regroup_secrets> does, must call this too.

The lock is one of L<Mutex::Flock> on C<$file.lock>, beside the store, which this sub
makes if it is not there.  It is not on the store itself, because a save
replaces the store with a new file, and a lock on the old file does not stop a
writer that opens the new one.  A reader needs no lock, because a save
replaces the file whole.

Returns what C<$work> returns, in the context of the call.

Waits up to C<$Trog::Secrets::LOCK_WAIT> seconds for another writer.  Dies if
the lock file cannot be opened, or if the wait runs out.  The lock is released
when C<$work> returns or dies.

C<$work> must not call a sub here that saves the store.  That sub opens the
lock file again through a handle of its own, and the lock makes it wait for
the one that its own process holds, until the wait runs out.

    Trog::Secrets->locked( $file, sub { regroup( $file, $password ) } );

=cut

sub locked {
    my ( $class, $file, $work ) = @_;

    my $path  = "$file.lock";
    my $mutex = eval { Mutex::Flock->new( path => $path ) } or die "Could not open $path: $@";

    $mutex->timedwait($LOCK_WAIT)
      or die "Another process has been writing $file for $LOCK_WAIT seconds, and still holds $path.\n";

    # The lock is held, so synchronize takes it without a wait, and lets it go
    # when $work returns or dies.
    return $mutex->synchronize($work);
}

=head2 parse($reference)

=over 4

=item reference - Str - a C<secret:> reference

=back

Returns the group, entry and field that C<$reference> names, as a list of
three Str.

Dies if C<$reference> does not start with C<secret:>, or if it does not name all
three parts.

    my ( $group, $entry, $field ) = Trog::Secrets->parse('secret:registrar/example_token/password');

=cut

sub parse {
    my ( $class, $reference ) = @_;

    die "Malformed secret '" . ( $reference // '' ) . "': must start with secret:\n"
      unless defined $reference && index( $reference, 'secret:' ) == 0;

    my ( $group, $title, $field ) = split( m{/}, substr( $reference, length 'secret:' ) );
    die "Malformed secret '$reference': wanted secret:group/entry/field\n"
      unless $group && $title && $field;

    return ( $group, $title, $field );
}

=head1 SEE ALSO

L<File::KeePass::KDBX>

=cut

1;

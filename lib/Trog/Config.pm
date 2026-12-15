package Trog::Config;

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

Trog::Config - where this installation keeps its configuration

=head1 SYNOPSIS

    use Trog::Config();

    my $recipes = Trog::Config->path('recipes.yaml');
    my $fleet   = Trog::Config->path('hypervisors.conf');

=head1 DESCRIPTION

The configuration of this installation is in F</etc/trog-provisioner>, and this
module is the one place that says so.

These files describe an installation, not this software.  They say which
machines exist, what addresses they have, and which hypervisors can hold them.
They also hold the passwords for all of it.  Because they are outside the
checkout, a commit to the public repository does not include them.  A command
also finds them from any directory.

Set C<TROG_PROVISIONER_CONFIG> to use a different directory.  Examples are
another installation, or a temporary directory for a test that must not read
the real one.

=head1 CLASS METHODS

=cut

our $DEFAULT = '/etc/trog-provisioner';
our $DIR     = $ENV{TROG_PROVISIONER_CONFIG} // $DEFAULT;

=head2 dir

Returns the configuration directory.  C<TROG_PROVISIONER_CONFIG> overrides it
at each call.

Under a test harness, where C<HARNESS_ACTIVE> is set, it dies when the
directory is outside C<TMPDIR>, or F</tmp> without it, where L<File::Temp>
makes its directories.  A test makes a directory of its own there.  A
C<TROG_PROVISIONER_CONFIG> that the shell of the operator exports, which names
the real configuration, does not count.

    my $dir = Trog::Config->dir;

=cut

sub dir {
    my $dir = $ENV{TROG_PROVISIONER_CONFIG} // $DIR;
    die "A test asked for the configuration in $dir, which is outside " . ( $ENV{TMPDIR} // '/tmp' ) . ".  Set TROG_PROVISIONER_CONFIG to a temporary directory of the test, or mock what asked.\n"
      if $ENV{HARNESS_ACTIVE} && $dir ne q{} && !in_tmpdir($dir);
    return $dir;
}

# Whether $dir is under the directory where File::Temp makes its directories.
# By name only, because a test that mocks the file system in strict mode
# refuses a stat that it did not mock.
sub in_tmpdir {
    my ($dir) = @_;
    my $tmp = $ENV{TMPDIR} // '/tmp';
    $tmp =~ s{/+\z}{};
    return index( "$dir/", "$tmp/" ) == 0;
}

=head2 path($name)

=over 4

=item name - Str - the name of a file in the configuration directory

=back

Returns the path of the file C<$name> in the configuration directory.  It does
not look for the file.

    my $recipes = Trog::Config->path('recipes.yaml');

=cut

sub path {
    my ( $class, $name ) = @_;
    return $class->dir . "/$name";
}

=head1 SEE ALSO

L<Trog::Hypervisors>

=cut

1;

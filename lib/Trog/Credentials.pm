package Trog::Credentials;

#ABSTRACT: Passwords handed to a run that has nobody to ask.

use 5.041;

use strict;
use warnings FATAL => 'all';
use re '/aasx';

use Trog::Utils();

=head1 NAME

Trog::Credentials - passwords handed to a run that has nobody to ask.

=head1 SYNOPSIS

    use Trog::Credentials();

    my $passphrase = Trog::Credentials->get('keepass');
    my $sudo       = Trog::Credentials->get('sudo');

=head1 DESCRIPTION

This tool asks for two passwords that it cannot store.  One is the passphrase
of the secrets database.  The other is the sudo password on the hypervisor, when
the login there does not have passwordless sudo.

L<Trog::Secrets> opens the store with the passphrase, and L<Trog::Machine>
asks for the sudo password.

A prompt works when a person is at the terminal.  It does not work when
something else drives the run, for example the reprovision button of tCMS, a
cron job or a CI job.  Those have no terminal.  So the run dies several minutes
in, on a prompt that nobody sees.

Instead, the caller can give them on standard input, before anything runs:

    keepass: correct horse battery staple
    sudo: hunter2

Each line is C<name: value>.  Reading stops at a blank line or at the end of
input.  The order does not matter, but the names do.  Nothing else here reads
standard input, so nothing competes for it.

The names must match exactly.  An unknown name is an error, and is not ignored.
A misspelled C<keypass> that silently meant "prompt for it" makes a run that
hangs, and a hang is what this module prevents.

Whitespace around the value stays, because a password can contain some.  A
value can be empty.

=head2 WHY STANDARD INPUT

Standard input is the one channel that is not the process table, the
environment or a file.  Everybody can read an argument while the process lives.
Anything that can read C</proc> as the same user can read the environment, and
every child inherits it.  A file must be created, given its mode and deleted,
with no failure between those steps.  A pipe has none of these problems.  The
writer holds one end, this process holds the other, and it exists only while
the two talk.

=head2 IT HAS TO BE ASKED FOR

Nothing here reads anything until something calls C<load>.
C<bin/provision --credentials> and C<bin/new_config --credentials> do that.

A read that nobody asked for can hang.  Some callers are not a terminal, have
nothing to give, and never close their end, for example a test harness or a
daemon.  A read from such a caller never returns.  That is the same hang that
this module prevents, only earlier in the run.

If a name was not given, the run asks for it.  So you can give the sudo password
in the block and type the passphrase, if a person is present to type it.

=head1 CLASS METHODS

=cut

# The names a caller can give.  See DESCRIPTION for why an unknown name dies.
our %KNOWN = map { $_ => 1 } qw{keepass sudo};

our %CREDENTIAL;

# Where prompt asks when told to use the terminal.  A test points it at a file.
our $TERMINAL = '/dev/tty';

# Die unless $name is one a caller may ask for.  $where says where it came from.
my sub known ( $name, $where ) {
    return 1 if $KNOWN{$name};
    die "Unknown credential '$name'$where.\n" . 'Known names: ' . join( ', ', sort keys %KNOWN ) . "\n";
}

# Opens the terminal with $mode, for IO::Prompter to ask at.
my sub terminal ( $mode, $what ) {
    open( my $fh, $mode, $TERMINAL ) or die "Cannot ask for $what at a terminal: $TERMINAL: $!\n" . "Standard input is already spoken for, so it has to be typed there.\n";
    return $fh;
}

=head2 prompt($message, $name, %opts)

=over 4

=item message - Str|Undef - the question, C<Enter password:> by default

=item name - Str|Undef - the name of the password in C<%KNOWN>

=item %opts - C<terminal> to ask at F</dev/tty>

=back

Returns the password.  It asks for the password only if this run does not
already have it.  Every password this tool asks for comes through here,
including the sudo password that L<Trog::Machine> needs.

C<$name> says which password this is, and must be a name in C<%KNOWN>.  With a
name, a run that has no terminal can give the password in advance, and this
returns it with no prompt.  Without a name, it always asks.

It asks on standard input, or at the terminal that is connected to it.  The
option C<terminal> makes it ask at F</dev/tty> instead.  Use that when standard
input is already in use.  For example, C<bin/add_secret --stdin> reads the
secret from standard input, so nothing is left there to answer a prompt.

An empty answer is a valid answer.

Dies if the input ends before an answer, and does not return an empty password.
Dies if C<terminal> is set and it cannot open the terminal.  Dies before it
asks if C<$name> is not a known name.

    my $sudo = Trog::Credentials->prompt( 'Sudo password on the hypervisor:', 'sudo' );

=cut

sub prompt {
    my ( $class, $message, $name, %opts ) = @_;
    $message //= 'Enter password:';
    my $what = $name // 'a password';

    # Before asking, because remember would refuse the name after somebody had
    # already typed the answer.
    known( $name, q{} )       if defined $name;
    return $class->get($name) if defined $name && $class->have($name);

    my @at = $opts{terminal} ? ( -in => terminal( '<', $what ), -out => terminal( '>>', $what ) ) : ();

    my $answer = Trog::Utils::prompt( $message, -echo => '*', @at );

    # The answer is false only when no line arrived.  An empty line is true.
    die "Nothing was typed for $what: its input ended before an answer.\n" unless $answer;

    my $typed = "$answer";
    $class->remember( $name, $typed ) if defined $name;

    return $typed;
}

=head2 store_password(%opts)

=over 4

=item %opts - the options of C<prompt>

=back

Returns the password of the secret store, the KeePass database, through
C<prompt> under the name C<keepass>.  The prompt names the store, so that a
person who has just typed a secret for it does not take the question for a
second ask of that secret.  C<%opts> goes to C<prompt>.

    my $passphrase = Trog::Credentials->store_password( terminal => 1 );

=cut

our $STORE_PROMPT = 'Password of the secret store, the KeePass database:';

sub store_password {
    my ( $class, %opts ) = @_;
    return $class->prompt( $STORE_PROMPT, 'keepass', %opts );
}

=head2 typed_twice($message, $what)

=over 4

=item message - Str - the first question

=item what - Str - what the value is, for the error

=back

Asks at the terminal, F</dev/tty>, for a value that nobody can check by eye,
two times.  C<$message> is the first question.  Standard input stays free for
the caller.

Returns the value.  Dies if the two answers differ, saying that nothing was
stored for C<$what>.  Dies if there is no terminal.

This is the prompt of C<bin/add_secret --prompt> and of the mail account tools.
It shows a C<*> for each character, as every other prompt here does.

    my $password = Trog::Credentials->typed_twice( 'New mail password:', 'user@test.test' );

=cut

sub typed_twice {
    my ( $class, $message, $what ) = @_;

    my $first = $class->prompt( $message,          undef, terminal => 1 );
    my $again = $class->prompt( 'The same again:', undef, terminal => 1 );
    die "The two values typed for $what differ, so nothing was stored.\n" unless $first eq $again;

    return $first;
}

=head2 remember($name, $value)

=over 4

=item name - Str - a name in C<%KNOWN>

=item value - Str - the credential

=back

Keeps a credential that a person typed, so that the rest of the run does not
ask for it again.

A provision reads the store two times.  The first fills in the C<secret:> notes
of a configuration.  The second puts on the guest the files that a recipe reads
but must not generate.  A second prompt is worse than a nuisance, because the
usual caller pipes the answer in, and a pipe answers once.

Returns 1.  Dies if C<$name> is not a known name.

    Trog::Credentials->remember( keepass => $passphrase );

=cut

sub remember {
    my ( $class, $name, $value ) = @_;

    known( $name, q{} );

    $CREDENTIAL{$name} = $value;
    return 1;
}

=head2 get($name)

=over 4

=item name - Str - a name in C<%KNOWN>

=back

Returns the credential, or undef if it was not given.

    my $passphrase = Trog::Credentials->get('keepass');

=cut

sub get {
    my ( $class, $name ) = @_;
    return $CREDENTIAL{$name};
}

=head2 have($name)

=over 4

=item name - Str - a name in C<%KNOWN>

=back

Returns 1 if the credential was given, and 0 if not, without reading it.  In a
boolean test, C<get> is false for an empty value and for a missing one.

    my $passphrase = Trog::Credentials->have('keepass') ? Trog::Credentials->get('keepass') : undef;

=cut

sub have {
    my ( $class, $name ) = @_;
    return exists $CREDENTIAL{$name} ? 1 : 0;
}

=head2 load($fh)

=over 4

=item fh - FileHandle|Undef - where the block is, standard input by default

=back

Reads the block.  C<$fh> defaults to standard input.  A test passes its own
handle.

This is what C<--credentials> does.  C<bin/provision --credentials> and
C<bin/new_config --credentials> call it once, before anything that can want a
password.  Nothing else calls it.  See L</IT HAS TO BE ASKED FOR>.

C<prompt> gets one credential when something wants it, and on a pipe that is
the next line that arrives.  C<load> takes several credentials at once, each
with a name, so the order of the requests does not matter.  A run with no
terminal can need the passphrase of the store and a sudo password.  It cannot
know which it needs first.  So pipe a block, not a bare password:

    printf 'keepass: %s\nsudo: %s\n\n' "$STORE_PASS" "$SUDO_PASS" \
        | bin/provision --credentials some.domain

C<prompt> looks first at what this reads, so nothing asks again for a password
given here.

Returns 1.  Dies if a line is not C<name: value>, or if a name is not known.

    Trog::Credentials->load( \*STDIN );

=cut

sub load {
    my ( $class, $fh ) = @_;
    $fh //= \*STDIN;

    while ( my $line = <$fh> ) {
        chomp $line;
        last unless $line;

        my ( $name, $value ) = $line =~ m/^(\w+):[ ]?(\N*)$/;
        die "Could not read the credentials given on standard input.\n" . "Expected 'name: value', got: $line\n" . 'Known names: ' . join( ', ', sort keys %KNOWN ) . "\n"
          unless defined $name;

        known( $name, ' given on standard input' );

        $CREDENTIAL{$name} = $value;
    }

    return 1;
}

=head2 forget()

Drops every credential that C<load> or C<remember> kept.  Only tests need this.

Returns 1.

    Trog::Credentials->forget;

=cut

sub forget {
    %CREDENTIAL = ();
    return 1;
}

=head1 SEE ALSO

L<Trog::Secrets>
L<Trog::Machine>

=cut

1;

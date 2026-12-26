package Trog::Patterns;

#ABSTRACT: the regular expressions of the names that more than one place checks

use 5.041;

use strict;
use warnings FATAL => 'all';

use re '/aasx';

=head1 NAME

Trog::Patterns - the regular expressions of the names that more than one place
checks

=head1 SYNOPSIS

=for test_synopsis
my ($user);

    use Trog::Patterns();

    die "not a user name\n" unless $user =~ $Trog::Patterns::ACCOUNT_NAME;

    # In a schema, as a string.
    agent_user => { type => 'string', pattern => "$Trog::Patterns::ACCOUNT_NAME" },

=head1 DESCRIPTION

Each variable here is a compiled regular expression, anchored at both ends
with C<\A> and C<\z>, so that a name with a newline at the end does not
match.  Match with it as it is.  A schema takes it as a string,
C<"$ACCOUNT_NAME">: a compiled expression keeps its modifiers when it becomes
one, as C<(?^aasx:...)>, and JSON::Validator compiles the C<pattern> of a
schema as Perl.  So the C</aa> of this file reaches the schema, and
C<[[:alnum:]]> means ASCII there too.  A pattern written as a string in the
schema loses both.

A rule that one place checks stays in that place.  This module is for the
rules that two or more places must agree on.

=head1 VARIABLES

=head2 $ACCOUNT_NAME

A user or group name that useradd and groupadd take, and that sudoers reads as
one word: a lower-case letter or C<_>, then up to 31 lower-case letters,
digits, C<_> and C<->.

=cut

our $ACCOUNT_NAME = qr/\A [[:lower:]_] [[:lower:][:digit:]_-]{0,31} \z/;

=head2 $LINK_NAME

A name that the kernel takes for a link, such as a bridge: from 1 to 15 bytes,
of ASCII letters, digits, C<_>, C<.> and C<->, the first a letter or a digit.
So no name that it matches holds a character that a path or the address of an
alias would read.

=cut

our $LINK_NAME = qr/\A [[:alnum:]] [[:alnum:]_.-]{0,14} \z/;

=head2 $GITHUB_LOGIN

The login of a GitHub user or organization: up to 39 letters, digits and
hyphens, the first and the last not a hyphen.

=cut

# A login without its anchors, which $GITHUB_REPO starts with too.
my $LOGIN = qr/[[:alnum:]] (?: [[:alnum:]-]{0,37} [[:alnum:]] )?/;

our $GITHUB_LOGIN = qr/\A $LOGIN \z/;

=head2 $GITHUB_REPO

A repository on GitHub as C<OWNER/NAME>: the owner a L</$GITHUB_LOGIN>, and the
name up to 100 letters, digits, C<_>, C<.> and C<->, but not C<.> or C<..>,
which a path reads as this directory and the one above.

=cut

our $GITHUB_REPO = qr/\A $LOGIN \/ (?! [.]{1,2} \z ) [[:alnum:]_.-]{1,100} \z/;

=head2 $COMMIT_EMAIL

The address that a commit carries, as a configuration writes it into a quoted
string: no white space, no control character, no quote and no backslash, and an
C<@> with something on each side of it.  An C<&>, C<< < >> and C<< > >> pass,
so a template must not HTML-escape the address.  A control character does not
pass, because a JSON string cannot hold one.

=cut

our $COMMIT_EMAIL = qr/\A [^\s[:cntrl:]"'\\]+ @ [^\s[:cntrl:]"'\\]+ \z/;

=head2 $GIT_COMMIT

The full name of a git commit, in lower case: 40 hex digits in a repository of
SHA-1, and 64 in one of SHA-256.  A recipe that pins what it checks out names a
commit, because a branch or a tag can move.

=cut

our $GIT_COMMIT = qr/\A (?: [[:digit:]a-f]{40} | [[:digit:]a-f]{64} ) \z/;

=head2 $DOTTED_VERSION

A version of three numbers, such as C<5.40.1>.

=cut

our $DOTTED_VERSION = qr/\A [[:digit:]]+ [.] [[:digit:]]+ [.] [[:digit:]]+ \z/;

=head2 $INFLUX_DURATION

A duration as a retention policy of InfluxDB takes it: a whole number and one
unit of C<s>, C<m>, C<h>, C<d> or C<w>, such as C<48h> or C<90d>.

=cut

our $INFLUX_DURATION = qr/\A [[:digit:]]+ [smhdw] \z/;

=head2 $NGINX_SIZE

A size as nginx takes it: a whole number of bytes, or of kilobytes or megabytes
with C<k>, C<K>, C<m> or C<M>, such as C<512k> or C<5m>.  nginx takes C<g> only
in an offset, not in a size.

=cut

our $NGINX_SIZE = qr/\A [[:digit:]]+ [kKmM]? \z/;

=head2 $CRON_SCHEDULE

The five time fields of a line of cron, such as C<15 2 * * *>.  Between the
fields only a space or a tab will do.  C<\s> takes a newline, which would split
the line in two, and cron then refuses the whole file, with every other job in
it.  The space is C<\x20>, because under C</xx> a space in a bracket class is
ignored.  The schedules of aptmirror and cpanmirror are each one.

=cut

our $CRON_SCHEDULE = qr/\A \S+ (?: [\x20\t]+ \S+ ){4} \z/;

=head2 $SSHD_PATH

An absolute path that a line of sshd can hold unquoted: letters, digits and
C<._/+->.  The domain directory in the key line of a guest is one, and so is
the directory of guest keys that the configuration of sshd names.
F<scripts/guest_authorized_keys> checks the same rule, written out, because it
loads nothing outside the core.

=cut

our $SSHD_PATH = qr{\A / [[:alnum:]._/+-]+ \z};

=head2 $UNQUOTED_PATH

An absolute path that a template can write unquoted into a shell command, a
systemd unit, a JSON string and an nginx directive, and that the HTML escape
of Xslate leaves alone: no space, control character, quote, backslash, C<;>,
brace, C<&>, C<< < >> or C<< > >>.  The C<root> of nginxdirindex is one, and
so is the C<download_location> of deluged.

=cut

our $UNQUOTED_PATH = qr{\A / [^\s[:cntrl:];{}"'\\&<>]* \z};

1;

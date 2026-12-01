# Perl Style

The perl here is tidied with `perltidy` and the `.perltidyrc` beside this file.
You do not run it yourself.  The git pre-commit hook tidies what you staged,
runs perlcritic over it, compiles it, and runs the tests that the change can
break.  If any of those fails, the hook refuses the commit.  Install it, and the
hooks that keep its choice of tests current, once:

    cp git-hooks/pre-commit git-hooks/post-commit git-hooks/post-merge \
       git-hooks/post-rewrite git-hooks/refresh-coverage .git/hooks/

Without it the tree drifts out of tidy, and then the first person to run
perltidy on a file they were only changing three lines of gets a hundred line
diff for their trouble -- which is how it drifted in the first place.

## Characters and UTF-8

Never use any kind of character but ASCII in perl source files, nor in templates.
Never `use utf8`.
Never `use feature 'unicode_strings'.

If you must convert from chars to octets or vice versa, use the facilities in the `Encode` module.

## Imports and Dependencies
- Always use `strict` and `warnings FATAL => 'all'`
- Use `parent` for inheritance, not `use base`
- Group imports logically: core modules first, then CPAN modules, then stuff in lib/
- `use feature 'signatures'`, and convert traditional perl subroutines where feasible.
- `use feature 'state'` when you need to memoize variables for performance.
- Otherwise avoid features.

## IP addresses and CIDR blocks

Two modules do this work here, and each one has its own job.

Use `Net::IP` for one block at a time.  `Net::IP->new` refuses a block that
is not valid, and `Net::IP::Error` says why.  The object gives `ip`, `mask`,
`prefix`, `last_ip` and `reverse_ip`.  `overlaps` tells a block inside
another apart from a partial overlap, which `Net::CIDR` cannot do.

Use `Net::CIDR` for lists of blocks.  `cidradd` merges blocks, `range2cidr`
and `cidr2range` convert between ranges and blocks, and `cidrlookup` finds an
address in a list.  `addrandmask2cidr` turns an address and a netmask into a
block, and it refuses a netmask that is not a run of ones and then zeros.

Do not step through the addresses of a block with `++` on a `Net::IP` object.
It takes about a millisecond for each address, so a /16 takes most of a
minute.  Get the first and the last address, and count integers between them.
`Provisioner::IPPool::address_to_int` and `int_to_address` convert in each
direction.

Use `Socket` for the address of a socket, and `inet_pton` with `inet_ntop` for
one spelling of an address.  A test under `templates/tests/` runs under the
perl of the guest, and nothing installs either module there.  So it does its own
arithmetic.

## Naming Conventions
- Package names: `Provisioner::Recipe::recipename` (lowercase recipe names)
- Subroutines: lowercase, snake\_case (e.g., `remote_files`, `template_files`)
- Variables: lowercase, snake\_case
- Constants: UPPERCASE, snake\_case

## Error Handling
- Use with descriptive messages for fatal errors
- Use Carp::Always to make sure we get stack traces
- Include context in error messages: `die "Could not open $file: $!"`
- Validate inputs early in subroutines

## Control flow & Cyclomatic Complexity
Structure code to avoid deeply nested blocks.

- Prefer fall-throughs and short-circuits to if..else.
- Prefer postfix if/unless when only one thing needs to be done in response to a condition
- Prefer map/grep/any/reduce to using loops when transforming arrays.  any & reduce are in List::Util.

Example:
```perl
use List::Util qw{any};
sub do_stuff {
    return 'blahblah' if $condition;

    if ($other_condition) {
        do_other_thing();
        return 'bazbaz';
    }

    return 'ezbez' if (any { $_ eq $list_condition } @_);

    # Main function body proceeds from here
    ...
}
```

## POD Documentation

The example configuration of a recipe goes under `CONFIGURATION`, not
`SYNOPSIS`.  It is YAML, and the release tests compile every SYNOPSIS as perl.
A module that perl calls keeps a SYNOPSIS of perl that compiles.

```perl
=head1 Provisioner::Recipe::example

=head2 CONFIGURATION

    somedomain:
        example:
            option: value

=head2 DESCRIPTION

Brief description of what this recipe does.

=head3 subroutine_name

What it does.

=over 1

=item INPUTS: parameter descriptions

=item OUTPUTS: return value description

=back

=cut
```
## Scripts in bin/

Leverage `Pod::Usage::usage()` to produce `--help` output.

Use `Getopt::Long::GetOptionsFromArray()` to parse args.

Always follow the modulino pattern (script has a package declaration, and executes `main(@ARGV) unless caller;` at the end of the script to run.

# Testing the troglodyne way

This guide began as a copy of the `perl-slop:testing-perl` skill.
The skill changed after the copy.  It has rules that this file does not have, for example the rule for a list with no promised order.
Before you write or change a test, load the skill.

## Definitions

The purpose of a test is to formalize the system under test's *functional* and *non-functional* characteristics.

1. Functional characteristics are *cardinal*.     There exists a closed form solution to this problem; a definitive answer.
2. Non-Functional characteristics are *ordinal*.  There isn't a *wrong* answer, simply better or worse.  Ex. Performance, Accuracy of Approximations, Matters of Taste

A test is one of three types:

1. Structural / Unit : mocks or fakes all *direct* dependencies of the subroutine under test.
2. Integration : mocks or fakes all *indirect* dependencies of the subroutine under test; dependencies of our direct dependencies.
3. Acceptance : uses no mocks of any kind, but fakes of external systems are acceptable.  Only for testing non-functional characteristics.

Mocks are redefined variables or subroutines in particular perl packages we depend on directly or indirectly.
Fakes are generally things external to our program which we nevertheless interact with dummied up for testing purposes.

Fakes of things external to the system under test are mandatory for unit and acceptance tests.

Acceptance tests must not run without sandboxing of some kind; be it VMs, containers or jails.

It is preferrable that acceptance tests are *data-driven*, which is to say they accept some kind of data and feed it into the system under test.
It is preferrable for data driven tests to accept input on STDIN, but fall back to a `__DATA__` section when not provided.

In the perl context we are going to be testing 4 types of systems:

1. Modules      - these generally live in lib/ and have a .pm file extension. They must exit 1.
2. Plugins      - these are modules, but that are not intended to be used directly. Instead they are included dynamically, and are a subclass of other modules.
3. Modulinos    - these generally live in bin/ and are chmod +x,  declare a package and only execute `main()` when `caller()` is defined.
4. Scripts      - these generally live in scripts/, and have a .pl extension.
5. Applications - usually PSGI, these are intended to be run as a part or plugin of other perl applications.

Going forward we will abbreviate "system under test" as SUT.

## Implications on design of SUT

Most globals should be declared with `our` rather than `my` so that they can be locally overridden in tests.
Execution of external programs via `system` or `qx` and other builtins should be wrapped in a subroutine, so that it can be easily mocked.
In general "shelling out" should be avoided in favor of library and builtin equivalents for testing and performance reasons.
Code re-use (modularity) cuts down on unnecessary testing as it means less lines to cover.  DRY (Do not repeat yourself).

## Structure

Every test of modules MUST be named in the following form:

```
My-Module.t
```

Where lib/My/Module.pm is the system under test.

It is important to keep unit tests associated with the module that they test.

In the case of plugins (such as Provisioner::Recipe subclasses), it is better to iterate over these in one test file.
Name said tests as seems appropriate.
The idea is that we want to automatically get test coverage for most new plugins that we add.

It is important to test each subroutine in its own subtest / closure,
so as much local state and mocks as are possible can expire with the test of the particular sub.

All tests belong in `t/`
Integration tests must skip unless the `RELEASE_TESTING` env var = 1
Acceptance tests must skip unless  the `AUTHOR_TESTING` env var = 1

The pre-commit hook sets both variables.  So a test behind either one runs on
each commit that can break it, and must pass on the machine that commits.  Some
tests need more than that machine, such as a guest.  Such a test must check for
what it needs, and skip when that is not there.

## Approach to writing tests

Load the system under test with either `use_ok()` for modules, or require\_ok() for modulino binaries. Only use `ok do ...` when testing nonmodlino scripts.

Make no assertions verifying that dependencies are present in tests, ensure they are in Makefile.PL (or dist.ini if using Dist::Zilla) instead.

The only acceptable means of mocking subroutines is Test::MockModule in strict mode; use redefine() or define() as appropriate.

Whenever possible fake files using Test::MockFile.
Any deps of the SUT which do file access in BEGIN blocks will have to be `use`d in the test itself.
Any deps which use bareword filehandles will also require this treatment; any files they access cannot be mocked via MockFiles and should use File::Temp instead.
Test::Mockfile must be the last dependency loaded in the test before the SUT.

Prefer `Test2::V1 -i` over using Test::More where possible, but don't convert existing tests from one idiom to the other.

Use FindBin::libs to enable testing libdirs.

Use Test::NoWarnings or Test2::Plugin::NoWarnings as appropriate.
This may be omitted for scripts and modulinos, as it is expected that they may emit warnings.

It is acceptable for the system under test to `die()` during tests; in general we want negative results as fast as is possible.

When you are specifically testing for a termination condition, use Test::Fatal or Test2::Tools::Exception as appropriate.

When DB calls have to be faked, use DBIX::QuickDB.

When a piece of code is removed, don't assert that it isn't there - testing undefined behavior is a waste of time.

# Running tests

Run tests with `prove -m -j8`

Do not pass `-l`.  Each test puts `lib/` on its path itself, with `use
FindBin::libs`, before it loads anything from the repository.  With `-l`, a test
that loads a module first passes anyway, and then fails for anyone who runs
plain `prove`.

The pre-commit hook runs the tests that a commit can break, and
`git-hooks/pre-commit` says how it chooses them.  A test that reads a file
instead of loading it, such as a template or a script that runs on the system
perl, is found through `.tests-covering-map.pl`.  If you add a template that no
recipe names, `t/tests-covering-map.t` fails.

Re-run with `-v $testfile` option if you need details on why a specific test failed

# Test coverage

To discern coverage information run `cover -test -report json`.
It will output coverage information per test and total in `cover_db/cover.json`

We want coverage per file to be greater than or equal to what it was before a patchset.

# Test performance

Structural test files should not ever take more than 30 seconds to run, and we should aim for substantially less than that.
If the runtime of a test increases by 3 standard deviations versus what it previously took, profiling should be done; there is likely room for improvement.

`prove -MDevel::NYTProf -mv $testfile && nytprofhtml` will produce the profiling information you need to read in `nytprof/`

See the `perl-slop:profiling-perl` skill for more details.

# Nature of fake data

When you need a domain name, use `test.test` or a subdomain thereof.  Never use `example.test`.

Avoid any remotely plausible file path names where possible (example: /bogus).
If a test results in unintended system modifications this helps make them obvious.

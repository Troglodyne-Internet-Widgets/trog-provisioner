# Testing the troglodyne way

How a test is written here is in the `perl-slop:testing-perl` skill.
Before you write or change a test, load it.
This file has only what this repository adds to the skill, or does differently.

The skill is part of the perl-slop plugin:

- Read it at [skills/testing-perl/testing-perl.md](https://github.com/Troglodyne-Internet-Widgets/perl-slop-plugin/blob/master/skills/testing-perl/testing-perl.md) in [perl-slop-plugin](https://github.com/Troglodyne-Internet-Widgets/perl-slop-plugin).
- Install it from the [marketplace](https://github.com/Troglodyne-Internet-Widgets/claude-plugins-marketplace):

```
claude plugin marketplace add Troglodyne-Internet-Widgets/claude-plugins-marketplace
claude plugin install perl-slop@troglodyne-marketplace
```

# Integration and acceptance tests

The pre-commit hook sets `RELEASE_TESTING` and `AUTHOR_TESTING`.  So a test behind either one runs on
each commit that can break it, and must pass on the machine that commits.  Some
tests need more than that machine, such as a guest.  Such a test must check for
what it needs, and skip when that is not there.

# Running tests

Run tests with `prove -m -j8`.  This is not the `prove -lm` of the skill.

Do not pass `-l`.  Each test puts `lib/` on its path itself, with `use
FindBin::libs`, before it loads anything from the repository.  With `-l`, a test
that loads a module first passes anyway, and then fails for anyone who runs
plain `prove`.  The same goes for a profile: `prove -MDevel::NYTProf -mv $testfile`.

The pre-commit hook runs the tests that a commit can break, and
`git-hooks/pre-commit` says how it chooses them.  A test that reads a file
instead of loading it, such as a template or a script that runs on the system
perl, is found through `.tests-covering-map.pl`.  If you add a template that no
recipe names, `t/tests-covering-map.t` fails.

# Nature of fake data

The example configuration of a domain is in `example.test/`.
So do not use `example.test` as a fake domain in a test.

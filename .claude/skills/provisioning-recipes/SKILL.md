---
name: provisioning-recipes
trigger: Writing, changing or debugging a Provisioner::Recipe, when you need to know what it actually does on a real guest.
description: |
  Build a throwaway guest, run the recipe on it, and read back what happened.
  Uses a scratch configuration and a throwaway secret store, so the real one is
  never opened, and collects the four logs that say what a recipe actually
  did.
---

I'm using the provisioning-recipes skill to check a recipe on a real guest.

A recipe that renders is not a recipe that works. `t/recipes.t` proves the
templates produce text; it says nothing about whether the packages exist, the
service starts, the firewall lets it out, or the Makefile target succeeds. The
only thing that answers those is a guest.

Use this when making or changing a recipe. Everything below is either a tool in
`bin/` or a helper in `.claude/skills/provisioning-recipes/scripts/` — run them,
don't reimplement them. The split is whether it is useful outside this
procedure: `bin/preflight` and `bin/debug_boot` are, the scratch configuration
and its teardown are not.

## Before anything else

```
bin/preflight
```

Exits 0 if a run is worth starting, 1 if not, and prints what to fix. Every
check that fails still runs the rest, so you get the whole list in one go.

**Run it before concluding there is no hypervisor.** There is usually no libvirt
and no qemu on the machine this runs from, and that fact says nothing at all
about whether a guest can be built: the hypervisor is normally somewhere else.
`/etc/trog-provisioner/hypervisors.conf` is where the fleet is declared, and
`bin/preflight` with no arguments loads it, picks one and prints which -- so
`Hypervisor: qemu+ssh://...` on the first line of its output is the answer to
"do we have one", and `virsh`, `qemu-img` or `/var/run/libvirt` not existing
locally is not.

So: do not check for a local libvirt, and do not report "no hypervisor
available" on the strength of one being absent here. Run preflight and read what
it says. If the fleet genuinely is not configured it falls back to this machine
and the checks fail against it, which is a different message and a real one.

(`TROG_PROVISIONER_CONFIG` moves where it looks, and `--config DIR` does the
same for the scripts of the scratch configuration below. The fleet is copied
into the scratch directory with everything else, so a scratch run builds on the
same hypervisor a real one would.)

**If it reports no passwordless sudo, stop.** Print its guidance to the user and
go no further. Provisioning writes to the storage pool and defines domains, all
through sudo — a password prompt in the middle of
that has nowhere to be answered from, so the run *hangs* rather than failing,
and you will sit there until it times out. The fix is the user's to make: it is
a standing grant of root on a hypervisor, and not a decision to take for them.

Do not try to work around it. Not with `-t`, not by prompting, not by asking
them for the password. Say what preflight said and stop.

## Set up a scratch configuration

```
.claude/skills/provisioning-recipes/scripts/scratch_config --fleet-cache
```

Try the fleet's fetch cache first.  With `--fleet-cache`, a scratch guest gets
what it downloads from the hosts that the cache serves, CPAN among them, through
the cache that the real guests use.  A
fetch that the cache already holds then does not depend on the upstream host.
One scratch build here failed because the CPAN index did not answer for a
minute.

`--fleet-cache` asks the cache for `fetchcache-status` the way that a guest
does.  If the installation names no cache, or the cache does not answer, it
prints why and builds nothing.  Then run `scratch_config` again without the
option, to build without a cache.

The option copies the certificate of the authority of the cache into the
scratch directory, and never its key, which can sign for any host.  The
teardown of the last scratch domain removes the directory.  Do not
use it when you test the `fetchcache` recipe itself: see *Through a fetch
cache*.

`scratch_config` prints two lines:

```
export TROG_PROVISIONER_CONFIG=/tmp/...
export TROG_SCRATCH_PASS=...
```

Do not `eval` them.  The perl-slop hook refuses a shell variable, a command
substitution and a loop in a Bash call, because a value that is empty when a
command runs changes what the command does.  So read the directory and the
password out of the two lines, and write them out in each call that follows.
Below, `DIR` is the directory, `PASSWORD` is the password, and `DOMAIN` is the
name of the guest.  The password is throwaway, as the scratch store is.

Give `--config DIR` to each script in `scripts/`, as its first argument:

```
printf 'keepass: %s\n\n' 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/provision --config DIR --credentials DOMAIN
printf 'keepass: %s\n\n' 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/teardown --config DIR --credentials DOMAIN
```

Without `--config`, and without `TROG_PROVISIONER_CONFIG`, every tool falls
back to `/etc/trog-provisioner`, and it says nothing.  So run `new_guest`,
`new_config`, `provision` and `destroy` through the links of the same names in
`scripts/`, never from `bin/`.  Each link dies unless the configuration is
named, and then runs the tool in `bin/`.  The mail tools `add_mail_user`,
`reset_mail_password` and `remove_mail_user` have links there too, for the same
reason.  `teardown`, `collect_artifacts` and `ask_guest` make the same check.
A run against the real configuration names that path explicitly.

`--config` must come first, because a link passes every argument after it to
its tool unread.  A tool in `bin/`, such as `bin/debug_boot`, takes no
`--config`.  Name the configuration for it with an assignment in front of it,
with the directory written out: `TROG_PROVISIONER_CONFIG=DIR bin/debug_boot ...`.
The hook allows an assignment, because it expands nothing.

A session that runs under permission rules, such as a run of the App-Clod bot,
can use only what its rules allow.  `clod.json` at the top of this repository
allows the scripts in `scripts/` and three tools in `bin/`, and nothing else.
A command that begins with an assignment, such as `TROG_SETUP_TIMEOUT=3h` in
front of `provision`, matches no rule, so such a session builds with the default
timeout.  A pipe from `printf` or `echo` into a script is allowed, because
Claude Code checks each command of a pipe on its own.

Tear down each guest yourself, as for any other run.  If the session is a run
of App::Clod, App::Clod also cleans up after you.  It sets `TMPDIR` to the
scratch directory of the run, so `scratch_config` makes its directory there.
After the run, also a run that died, it runs `scripts/clean_scratch` with that
directory, because `clod.json` names that script as a `cleanup`.  Any other
harness that runs sessions without a person can do the same: give each session
its own `TMPDIR`, and run `clean_scratch` on that directory after the session.
It tears down every guest that a scratch configuration there still names.

It takes the settings of the installation out of the `_global` of `_base` in
its `recipes.yaml` and writes them into a `recipes.yaml` of its own, leaves
`recipes.d/` empty, and builds a KeePass DB holding a made-up value for every
`secret:` reference in that file.

**A hypervisor that needs a credential is left out** -- the token of a Linode or
SolusVM block.  The scratch configuration never opens the installation's store,
so it drops each block that names a secret and says which.  A scratch guest then
builds on a hypervisor that needs none, and the teardown asks only those.  That
is the usual case, and it needs nothing from the user.

**Never put a production credential in a scratch store.**  Its password is
printed, so anything in it can reach a transcript, and transcripts leak.  If a
scratch guest must go to a hypervisor that needs a credential:

1. Ask the user for a temporary token for that hypervisor.  It gets only the
   access that a build needs, and an expiry if the provider has one.  Do not ask
   for a value out of the real store, and do not open the real store.
2. Give the user this command to run with `!`.  It reads the token without an
   echo, so the token is not in the transcript:

   ```
   read -rsp 'temporary token: ' T; echo; printf '%s\n' "$T" | .claude/skills/provisioning-recipes/scripts/scratch_config --keep NAME > SCRATCHPAD/scratch.env; unset T
   ```

   `NAME` is the block in `hypervisors.conf`.  Write out the path of your
   scratchpad in place of `SCRATCHPAD`.  The user runs this command in their
   own shell, so its variable `T` is not yours to avoid.
3. This store holds a real token, so do not print its password.  Read only
   the directory out of the file:

   ```
   grep '^export TROG_PROVISIONER_CONFIG=' SCRATCHPAD/scratch.env
   ```

   Then let `sed` hand the password to each script that needs it, in place
   of `printf`:

   ```
   sed -n 's/^export TROG_SCRATCH_PASS=/keepass: /p' SCRATCHPAD/scratch.env | .claude/skills/provisioning-recipes/scripts/provision --config DIR --credentials DOMAIN
   sed -n 's/^export TROG_SCRATCH_PASS=//p' SCRATCHPAD/scratch.env | .claude/skills/provisioning-recipes/scripts/ask_guest --config DIR DOMAIN 'ss -lnt'
   ```
4. After the teardown, ask the user to revoke the token, and say so in the
   report.

Three things about it worth understanding:

- **Addresses look after themselves.** They come out of `ips.db` beside the rest
  of the configuration, and `new_config` takes one in a transaction — so a
  fan-out of provisions cannot hand two guests the same address, and there is
  nothing to edit by hand. The scratch
  configuration links the database of the installation rather than copying it,
  so a throwaway guest and a real one built at the same time cannot get one
  address. A scratch guest has a row there until its teardown releases it.

  `bin/assign_ip --hypervisor NAME DOMAIN` says what a domain holds, assigning
  one from the pool of that hypervisor if it has none;
  `bin/list_ip_pool` shows what is taken and what is free. Neither is something
  you have to run before provisioning.

  If the database and reality have drifted — something built, moved or destroyed
  by hand — `bin/reseed_ips` asks the hypervisors again. `--dryrun` first: it
  really asks and writes nothing. It rebuilds reservations and adds guests it
  finds, and never takes an address off a domain unless you say `--prune`.
- **`recipes.d/` is empty on purpose.** `new_config` gathers secrets across
  every domain it can see, so copying the real `recipes.d/` would mean needing
  every password in the real store to build one throwaway guest.
- **The values are visibly fake** — `throwaway:group/entry/field`. A recipe that
  talks to a registrar or an API will fail at the point it tries. That is the
  intent. If a recipe needs a credential that actually works, that is a thing to
  tell the user about, not to solve by opening the real store.  A temporary
  token for a hypervisor, as above, is the one exception.

The password is printed because `new_config` prompts for it. Feed it on stdin,
as the credentials block of *Build the guest* shows.

## Build the guest

```
.claude/skills/provisioning-recipes/scripts/new_guest --config DIR --user scratch <recipe> [<recipe> ...]
```

With no `--hostname` you get a UUID under `.test`. Take the name out of its
output — you need it for everything after.

**Give it a service user: `--user`.** Most recipes are written to run as one,
and every real domain names one in its `_global`. The `service_user` target
makes that account with the domain directory as its home -- which is where a
checkout lands, and the `bin` tpsgi puts on its service's `PATH`. Any name will
do. The service account is `nologin`, and it goes with the guest.

If you leave `--user` out, `user` falls back to the admin. The admin then runs
the domain, and the domain directory is its home, with its dotfiles and its
sudo. The admin account is not `nologin`. A recipe can then fail for reasons
that have nothing to do with it.

If it reports anything to fill in, the recipe requires a field it has no default
for. Fill it with something plausible and say so in your report; a `CHANGEME`
left in place stops `new_config` by design.

**A dependency's required fields are in that list too.**
`new_guest` scaffolds the recipes you named and then closes that set over
`required_recipes`, so a recipe nobody asked for gets a block and a `CHANGEME`
of its own where it wants something the recipe that pulled it in cannot supply.
`grafanasyslog` drags in `grafana`, whose `admin_password` has no default --
a password not being something a depending recipe can choose on an operator's
behalf -- and the report names `grafana.admin_password`.

It is the same walk `bin/new_config` does, so what it reports is what the build
will require -- and where a recipe cannot say what it wants because a global it
reads is missing, both of them refuse and name it rather than skipping the
dependency quietly. The globals come from `_global` in `recipes.yaml`; a
scratch configuration that has not got one has a file to fix.

So fill in what it lists, with values that are visibly throwaway, and say in
your report that you did:

    grafana:
        admin_password: scratch-only-throwaway

**Ask `new_config --dryrun` before you ask `provision`.** It is the same
configuration step `provision` starts with, it takes a second or two, and it is
where a refusal like that one comes from -- so it costs nothing to find out now
rather than ten minutes into a build that was never going to finish:

    printf 'keepass: %s\n\n' 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/new_config --config DIR --credentials --dryrun DOMAIN

**The `--dryrun` is not optional, and neither is doing it only once.**
`bin/provision` runs the generator itself, in process, before it waits for ssh.
The generator mints a fresh guest keypair every run and *overwrites* the store's
copy, so a plain `new_config` beforehand seals key one, `provision`'s own
generate seals key two, and the guest -- built from the first -- is then
unreachable with the second.  `--dryrun` is exactly the flag for this: in the
generator it means one thing only, that an existing key is kept rather than
replaced.

Then, and note the credentials block rather than a bare password:

```
printf 'keepass: %s\n\n' 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/provision --config DIR --credentials DOMAIN
```

**A bare password is not a slower `--credentials`.** Piping one answers
whichever prompt happens to come first; anything that wants the store later --
`key_path` fetching the guest key once `seal_key` has removed it from disk --
reads from an exhausted stdin and gets nothing.  The block is named, read once
up front, and satisfies every prompt in the run.  `Trog::Credentials` has the
whole of it.

This takes minutes. It is finished when it says so or when it dies; if it dies,
**go straight to collecting artifacts** — a failed run is when they matter most.

## CPAN test suites, when what you are testing is what gets installed

A scratch build skips the test suites of what it installs from CPAN, as a real
guest does -- the `perl` recipe's `cpan_notest` is on by default. Most scratch builds are checking
that a recipe's modules can be fetched and installed at all, through the fetch
cache and pinned where they are pinned, and a suite adds nothing to that but
time, and the chance that a failure in somebody else's distribution stops the
build before the part you were checking.

Turn them on when what you changed is what gets installed: the `cpan_deps` a
recipe hands the `perl` recipe, that recipe itself, or anything whose
correctness depends on a module actually working under the perl a guest builds.
Then a failing suite is the finding.

    .claude/skills/provisioning-recipes/scripts/scratch_config --cpan-tests

That writes `cpan_notest: 0` into the scratch `_base._global`, which reaches the
`perl` recipe on every guest. It costs time: a
recipe that installs a lot from CPAN -- `trogrunner`, with Dist::Zilla and
everything under it -- does not fit `bin/provision`'s default ninety minutes
with its suites on, so give it more:

    printf 'keepass: %s\n\n' 'PASSWORD' | TROG_SETUP_TIMEOUT=3h .claude/skills/provisioning-recipes/scripts/provision --config DIR --credentials DOMAIN

A failing suite stops the makefile in the `perl` recipe's target, and shows in
`setup.log` as the `cpan_install` line it stopped on. cpm prints the build log of
the distribution that failed above it, and cpanm prints the path to its log. Read which
distribution failed and why before deciding anything, and report it.

## Through a fetch cache

A scratch guest can provision through a fetch cache as a real one does, which
is how to check the `fetchcache` recipe, or a recipe's `fetch_hosts`. Build the
cache from the same scratch configuration, first, and name it there:

    .claude/skills/provisioning-recipes/scripts/scratch_config --cache fetchcache.test
    .claude/skills/provisioning-recipes/scripts/new_guest --config DIR --hostname fetchcache.test --user scratch fetchcache
    printf 'keepass: %s\n\n' 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/provision --config DIR --credentials fetchcache.test

and then build the guest under test as usual. The same configuration because a
scratch configuration has an authority of its own, made the first time the
cache is configured, and a guest trusts only the one its configuration has --
it will point nothing at a cache another one signed.  `--fleet-cache` does not
mix with this: it gives the scratch configuration the authority of the fleet,
and a cache built here would then be signed by it.

What happened is in two places. The guest's `setup.log` says which hosts went
through the cache on its `fetch_via_cache:` line, and names each it left going
upstream because the cache did not answer for it. The cache's
`/var/log/nginx/fetchcache.log` has every request, the host it was for, and what
the cache did about it: `MISS`, `HIT`, `STALE`. Tear both guests down at the end.

## Read what happened

```
echo 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/collect_artifacts --config DIR DOMAIN
```

The password opens the store for the key of the guest.  To log in with your ssh
agent instead, see `--agent` under *Ask the guest*.

Prints a directory holding whichever of these it found.  Under a scratch
configuration the directory is inside it, in `artifacts/`, so the teardown of
the last domain removes it with the rest:

| file | what it answers |
|---|---|
| `DOMAIN.setup.log` | the Makefile: every target, in order, and which one failed |
| `cloud-init.log`, `cloud-init-output.log` | everything before the Makefile — seed, packages, users, network |
| `new-outblocked.log` | egress the firewall stopped, as `SPT=`/`DPT=` pairs |
| `post_install.sh` | deferred work still waiting — empty unless the build stopped before `post_install` ran |
| `post_install.ran.sh` | the deferred work as it actually ran, with what each task exited with |

**Which ones are absent is itself the finding.** No `setup.log` means the guest
never got as far as running a Makefile — read `cloud-init-output.log` instead,
the answer is in there. "not there" means the file genuinely is not there: the
collector proves the connection before it reads anything, and dies rather than
reporting a guest it could not reach as a guest with no logs.

Both come out of `/root/post_install.db`, the queue that `post_install` keeps.
Each line of `post_install.sh` is the slot of the target that queued it, a tab,
and the task, and `post_install.ran.sh` has what the task exited with between
the two. `post_install` runs the tasks in slot order, which is the serial order
of the targets, because under `make -j` they finish in any order. On the guest,
`sqlite3 /root/post_install.db 'SELECT * FROM tasks'` shows all of it.

`post_install.sh` is the one to read backwards. It is empty on a build that got
through its deferred work, and holds lines when something stopped before that —
exactly what did not happen.

**Then ask whether the build finished, before you read anything else into what
the guest looks like.** The guest records what make exited with in
`/var/log/DOMAIN.setup.status`, which `collect_artifacts` brings back beside
the log: anything but `0` is a build that failed, however complete the log
looks. Guests built before that file existed answer the same question with two
lines in `setup.log` -- `prove -vm`, where their own tests run, and `touch
/root/install_complete` -- neither of which appears if make stopped somewhere
above. Until you have checked, every conclusion you draw from the guest's state
is a conclusion about a half-built machine.

That matters most for the work a recipe defers. `queue_postrun_task` puts a
command in `/root/post_install.db` to be run after the targets, so a build that
failed runs **none** of it: services never restarted, units never enabled, rules
never loaded. Absence there belongs to the failed build rather than to the
recipe, and a report naming the recipe sends the next person after a bug that is
not there.

**A state stamp does not mean the recipe is done.** `/etc/provisioner/state/`
gets a file per target, written by `touch $@` as the target's last line -- so a
stamp says the fragment's commands all ran, not that what they set out to do has
happened. `queue_postrun_task` succeeds the moment it adds the task to the
queue, which is why `auditd` stamps itself while `augenrules --load`
has not run at all: on a build that died further down, the stamp is there, the
rules are on disk, and nothing has loaded them. That pair reads exactly like a
broken recipe and was reported here as one. Read the stamps for which targets
ran, and `prove -vm` and the `postrun:` lines for what actually took effect.

Read the whole `setup.log`, not just the tail. `make` keeps going through some
failures, so the first error is often thousands of lines above the last one.

Check `new-outblocked.log` whenever a recipe's own log shows a hang, a timeout
or a failed fetch. A recipe that needs egress it was never given a hole for
shows up there and nowhere else, and the symptom in its own log will look like
an unrelated network problem.

## Ask the guest, while you still have one

```
echo 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/ask_guest --config DIR DOMAIN 'postconf -h mydestination'
```

The password goes on stdin because the key of the guest is in the store.
Without it, these two stop before they connect, and say that they have no key.

The store is needed only for that key.  The admin account of every guest also
trusts the keys of `admin_authorized_keys`.  If one of those keys is in your ssh
agent, give both scripts `--agent`, and pipe nothing in:

```
.claude/skills/provisioning-recipes/scripts/ask_guest --config DIR --agent DOMAIN 'ss -lnt'
.claude/skills/provisioning-recipes/scripts/collect_artifacts --config DIR --agent DOMAIN
```

You choose `--agent`.  A missing key never switches to the agent, and `--agent`
never asks the store for the key.  Without `SSH_AUTH_SOCK`, it is refused.  A guest on a hypervisor that needs
a token, such as a cloud, still tries the store to find the guest, because only
the API of the provider knows where the guest is.

Both reach the guest at the address that its hypervisor reports, which is the
guest itself, also for a domain behind a relay.  When no hypervisor can say
it, because none has the guest or the one that might could not open the store,
both warn and use the address that the name of the guest resolves to, as `ssh`
would.  For a guest whose own name reaches a relay, pass `--host` to
`collect_artifacts`, or give `ask_guest` the password of the store, so that the
hypervisor answers.  When you `ssh` to a guest by
hand, use its `internal_name`, which the registrar publishes as an `A` record
at that address: `internal.$domain` unless `_global` sets another.  Do not
use the public name of a domain behind a relay: it reaches the relay, and the
host key of the relay must not go into `known_hosts` under it.  See "The name of
the guest itself" in `perldoc Provisioner::Recipe::registrar`.  On a guest that
has just been built, the record can take a moment to reach your resolver.

Runs a command on the guest as root and prints what it said. `collect_artifacts`
gets the four logs and then the guest is usually destroyed; this is for the part
in between, where the question is one only a running service can answer. What
postfix made of its configuration, what is actually in a generated file, whether
a port answers -- `postconf -h`, `configd status`, `nginx -t`, `ss -lnt`. It is
the same "ask nginx, do not reason about nginx" rule with somewhere to put it.

**Batch the questions into one call.** Every invocation is a fresh SSH
connection, and the answer to several small questions is one command with
several small questions in it.

ufw's own `OpenSSH LIMIT` -- six connections in thirty seconds -- is what used
to make that a hard rule, and it is not applied any more: `setup-ufw-rules`
allows ssh like everything else and `setup-ufw-ratelimits` limits port 22 at
whatever `Provisioner::Recipe::ufw`'s `rate_limits` says, sixty-four new
connections a second by default. Asking a guest a dozen questions will not lock
you out of it.

So if a guest stops answering on 22 while other ports still do, do not write it
off as a rate limit you have hit. That is a firewall or a routing question and
it has an answer: `iptables -S ufw-before-input` and `iptables -S
trog-ratelimit` say what the guest is actually enforcing, and `admin_networks`
says who is exempt from the limits.

## When the guest never comes up at all

`collect_artifacts` needs a guest with a shell. A guest that never boots has no
lease, no ssh and no logs, and `bin/provision` can only tell you it never asked
for an address. `bin/debug_boot` is for that.

**Start with `--console`.** It points the guest's serial port at a file on the
hypervisor, restarts it, and hands back every line the kernel and systemd
printed — as text, greppable, from the first line of firmware:

```
TROG_PROVISIONER_CONFIG=DIR bin/debug_boot --console DOMAIN
```

A hang is the last line before the silence. This beats screenshots, which show
the last page of an 80x25 console and nothing before it. `--fetch` re-reads the
capture without another restart; `--shot` grabs the screen as it is now.

**To get inside it**, read the disk directly — the guest does not need to boot,
or even be running:

```
TROG_PROVISIONER_CONFIG=DIR bin/debug_boot --cat DOMAIN /var/log/cloud-init.log
TROG_PROVISIONER_CONFIG=DIR bin/debug_boot --ls  DOMAIN /etc/netplan
```

**To get a shell on a guest that will not finish booting**, `--single` writes
`single` onto the kernel command line in the guest's own grub.cfg and starts it,
so it comes up in rescue mode on its own. The guest must be off first — it is a
write to its disk. Then `--vnc` prints the ssh tunnel to reach the console.

These three need libguestfs on the hypervisor; `bin/preflight` says whether it
is there and how to install it. Without it, `--hold` turns on the firmware boot
menu and `--keys` sends keystrokes, which is holding ESC by hand and about as
reliable — use it only as the fallback.

**`--restore` puts the domain and the disk back.** Unnecessary before a
teardown, which is the usual ending, but do it on anything you intend to keep.

**A console capture is where it stopped, not why it stopped.** `--console` will
happily tell you the guest is sitting on
`Job systemd-networkd-wait-online.service/start running (40s / no limit)` and
that is not an answer, it is the question restated. Do not stop there and
conclude the network is broken, or that it is the hypervisor's fault. There are
two rungs above it and they are the ones that give reasons:

- `--cat` the configuration and the logs off the disk. The guest does not have
  to boot for this, so it works on the one that never will:
  `--cat DOMAIN /etc/netplan/50-cloud-init.yaml`,
  `--cat DOMAIN /var/log/cloud-init.log`, `--ls DOMAIN /etc/netplan`.
- `--single` for a shell on it, and then **bring the network up by hand**:
  `netplan apply`, `networkctl status`, `journalctl -u systemd-networkd`. A
  netplan that will not apply says why in one line — a duplicate address, an
  interface name nothing matched, a renderer that is not installed — and that
  line is what the forty seconds of asterisks were standing in for.

**And a guest that did not ask for an address is not always a broken guest.**
`bin/provision` waits thirty seconds for the lease. Two consecutive runs failing
there looks conclusive and is not: the third, on the same code and the same
hypervisor, came up clean. Retry once before you start bisecting, and if it
fails again, go up the rungs above rather than reasoning about what changed.

## When a provision "times out"

A timeout is a claim about elapsed time, and there are layers of them in play on
every remote provision. Establish *which* one fired before concluding anything
about the guest.

**Check the elapsed time against the setting.** If a provision fails after a
suspiciously round interval -- ten minutes, exactly -- and raising the setting
changes nothing, the number you are configuring is not the number doing the
killing, and you need to look for the actually relevant timeout.

**Beware guards that only one path reaches.** `unhang` in Trog::Machine returns early when the
hypervisor is local, so this never appeared against a local one. A guard on one
path means two code paths with different behavior and only one of them getting
daily use.

**Do not conclude "it is just slow" from a truncated measurement.**
Such a conclusion requires evidence, and a performance analysis with specific
testable recommendations.  If such interventions fall short of fixing code that
is timing out, something is still wrong - you can't just conclude "it's slow".

## What tends to be wrong

Every one of these came out of provisioning a recipe and reading what happened.
Most are cheap to check statically, before spending ten minutes on a guest.

**A recipe fragment is a Makefile, not a shell script.** Everything a recipe's
`.tt` emits becomes a make recipe line, and that has three consequences that
have each broken a recipe here:

- Make eats a single `$` before the shell sees it, so shell expansions need
  `$$`. `postgres` asked apt for `postgresql-client-` this way, and a trailing
  dash is how apt spells *remove*.
- Each line runs in its own shell, so a variable set on one line is gone by the
  next. That is the same postgres bug, and `plexmediaserver` wrote its
  preferences file to `/Preferences.xml` for it.
- A command spanning lines needs `\` on every one of them, or make hands the
  shell an unterminated quote. `plexmediaserver` had a seven-line `python3 -c "`.
- A heredoc cannot work at all. `cat > file <<'EOF'` is one line, so it gets no
  body, and the lines meant to be the file are handed to sh one at a time as
  commands -- `matrix` wrote its register-admin script this way and died on
  `Syntax error: end of file unexpected (expecting "done")` from the `for` loop
  inside it. Render a script as a `template_files` entry and install it, which
  is what every other generated script here does.
- Make runs recipe lines under **bash**: `makefile.tt` sets `SHELL := /bin/bash`
  and the first-boot package list installs it, so a fragment may use what bash
  has. It was dash until recently, and the scars are worth knowing because the
  older fragments were written against it: `gogs` made its four directories in
  one brace expansion and got a single directory named
  `{repos,data,log,custom/conf}`, and wrote `id -u gogs &>/dev/null || useradd`,
  which dash read as a background `&` and a redirection -- so the guard always
  succeeded and the `useradd` was dead code.

  What still has to be POSIX is anything make does not run. `at` hands its job
  to `/bin/sh` whatever shebang the script carries, which is why `setup.sh` is
  started as `bash /root/setup.sh` rather than left to speak for itself.

**A template that moves a file `template_files` does not generate** kills the
target and everything after it. `deluged` and `matrix` both moved an nginx vhost
that no template produced — in both cases the vhost was `nginxproxy`'s, which
they already require.

**A template that uses a variable the recipe does not declare** renders it
empty. `nginxproxy` emitted `listen 443 ssl backlog=;`, which nginx refuses
outright.

**An apostrophe inside a `[%# ... %]` comment empties the rest of the file.**
Xslate lexes the inside of a directive, comments included, so `every domain's
aliases` opens a string that runs to the next quote and swallows everything
between — silently, with no error and a zero exit. The nginx vhost came out two
bytes long. `t/recipes.t` checks every template comment closes its quotes; run
it after editing one.

**A render by hand can come from bytecode compiled from a file you have
already fixed.** Xslate decides whether a compiled template is stale by mtime,
at one-second granularity, so an edit in the same second as the compile is not
seen.  Measured: render a template, rewrite it at once, render again in a new
process, and the first version comes back.  A second later the change appears.
The cache is also keyed by the path string it was given, so `templates` and
`t/../templates` are two entries.

The tests are safe from this.  `Provisioner::Recipe->xslate_cache` turns the
cache off when `HARNESS_ACTIVE` is set, which `prove` does, so every test
renders the file as it is on disk.  Outside a harness, as in `bin/new_config`
or a render you do with `perl -e`, the cache is on, in `.xslate_cache` at the
top of the checkout.  Git ignores it, and no other checkout shares it.  The
tell is a render that does not change after an edit that you made, usually in
the break-it-on-purpose loop.  `rm -rf .xslate_cache` at the top of the
checkout clears it.  `perldoc Provisioner::Recipe` has the options, under
`xslate_cache`.

**A default on a field that is only true sometimes is wrong for everything
else.** `nginxproxy` defaulted `ssl` to true for every vhost, so a port 80 vhost
that asked for neither `ssl` nor `ssl_redirect` came out `listen 80 ssl` and
spoke TLS on the plain HTTP port. Its neighbour `ssl_redirect` had the default
removed for exactly this reason and the comment saying so was sitting right
above it.

**A URL nothing checks is a URL nobody has fetched.** Fetch every literal URL in
the templates and scripts; it takes a minute and it found three. `garage` took
its version and its binary from a GitHub mirror that has never cut a release.
`plexmediaserver` pointed at a host Plex retired, with a signing key that has
since been replaced by a different one -- so reaching the old host would not
have been enough either. And matrix's admin interface was still being fetched
under its old name: `synapse-admin` is `ketesa` now, and the release asset went
with it, so the admin vhost was serving an empty directory.

**A 403 is not always a refusal.** Every path under plex's old `/repos/` prefix
answered `403 AccessDenied` -- over IPv4 and IPv6 -- which read as the far end
blocking us. It was S3, which answers 403 rather than 404 for a key that is not
there when listing is denied. Ask for a path you know is missing on the same
host before concluding anything: `plex-keys/definitely-not-there` also 403'd,
while the real key returned 200.

**A file `template_files` generates that nothing installs** is dead, and it is
one of two things: something that should be installed and is not, or a limb to
prune. Decide which; do not leave it rendering. `ufw` rendered its real rate
limits into a `ufw.user.rules` nothing installed -- and nothing could, because
ufw owns that file and rewrites it whenever a rule changes. They belong in
`before.rules`, which is where they are now.

**A package name that is not in the archive is never installed and never
complained about.** Three were wrong here. Ask the archive, do not assume.

**A `required` field that nothing fills in is the operator's to supply.**
enrich runs after validation, so it cannot satisfy one -- but that is the
mechanism, not the lesson. A field marked required with nothing downstream
filling it in is saying that the person configuring the domain is meant to
provide it. Do not quietly default it in `enrich` to make a recipe build;
**ask**. `perl` required a user, and the answer there happened to be the admin
user, but that was a decision to put to somebody rather than one to infer.

(`user` itself now defaults to `admin_user` in `Provisioner::Recipe::validate`,
so no recipe needs an `enrich` for it. That default is a fallback, not the
intended configuration: most recipes are meant to run under a service user, so
build scratch guests with one -- see *Build the guest*.)

**`enrich` must not write into what it was handed.** `validate` deep-copies its
options first, so enrich may rewrite freely -- but only because of that copy.
`%opts` is otherwise a shallow copy and everything nested in it belongs to the
caller: `nginxproxy` rewriting a vhost's `proxy_uri` in place was visible to
every later render, and the validator coercing `ssl => 1` into a
`JSON::PP::Boolean` was enough to make the same configuration look like a
different one. `render_file` goes through the memoized `validated`, so enrich
runs once per recipe rather than once per template file.

**Find out where the service logs before guessing at it.** Three services here
send their reasons somewhere systemd never sees, so `systemctl` reports
`status=1/FAILURE` and the journal has nothing at any level: `gogs` with
`[log] MODE = file`, `pdns` through syslog into `/var/log/pdns.log`, and
`fail2ban` into its own log. The collector fetches those two files and reads the
journal at warning level; when a service still says nothing, change it to log to
the console rather than keep guessing -- setting gogs to `console, file` turned a
week of theories into one line naming the wrong config key.

**An assertion that cannot fail is a bug, and so is one that cannot pass.** Both
happened here in a day. `nvm` compared two empty strings; the perl test compared
a value with itself, because `$^V` inside backticks is interpolated by the perl
running the test rather than the one being asked. And `postfix check` warns on a
perfectly healthy system, so demanding empty output would have failed every
guest. Write the assertion, then ask what would make it fail, and what would
make it pass.

**Ask nginx, do not reason about nginx.** `systemctl restart nginx` failing tells
you nothing; the guest's `nginx -t` tells you exactly what is wrong. Three
recipes were blocked on one line — a socket in a `proxy_pass` inside
`location @default`, which nginx refuses because a named location may not carry
a URI part, while the socket form requires one. No amount of reading the
template would have produced that sentence. Keep a guest and ask it.

**A guest test that renders no assertions fails the build**, because Test::More
exits 255 on none. `t/recipes.t` renders all of them, compiles each, and checks
each asserts something -- run it after touching one, rather than finding out at
the end of a provision.

**A binary that is there is not a binary that runs.** `command -v node` answers
with a path whether or not the thing at the end of it can start, and the node
builds nvm downloads link against a library Ubuntu does not install -- so node
was present, unrunnable, and passing every check in its own test. Run the thing:
`--version` is enough, and it is the difference between checking a filename and
checking a program.

**Ask whether the test would notice.** Several here passed while the thing they
named was broken: `nvm` compared two empty strings, `matrix`'s chrony test ran
before the config it checks was applied, and asking `systemctl is-active nginx`
says nothing about a config file nginx has not read yet — `nginx -t` does.

## A few things about the harness

**One background command per thing you are waiting for, and not two.** A
provision takes ten to twenty minutes, so it goes in the background -- and the
harness tells you when a background command exits. Starting a poll loop *as well*
(`until ! pgrep -f bin/provision; do sleep 30; done`) buys nothing: the
completion notification arrives first, you act on it, and the loop keeps spinning
until something reaps it.

So: put `bin/provision` in the background, wait for *its* notification, and write
no second waiter. Where you genuinely have to wait on something the harness
cannot see, make that one backgrounded command which exits when the condition is
true, and do not run a foreground `sleep` to pass the time either.

The reason is that it buys nothing and hides failures, not that it is expensive.
Measured, a waiter is the cheapest thing in the picture:

| | resident |
|---|---|
| an idle poll loop, `bash` plus its `sleep` | 5.6M |
| an `ssh` client, while connected | 8.6M |
| `bin/provision`, at its peak | 119M |
| the agent's own process | 285M to 461M, and almost all of it private |

So a dozen idle waiters is around 67M -- a rounding error beside one agent
process, and half of one provision. If you are deciding how far to fan out,
those are the two numbers that matter and the waiters are not in the running.

Do the arithmetic against the host rather than carrying a rule of thumb. The
guests themselves usually do not enter into it: they are the hypervisor's
memory, not this machine's, and a hypervisor built for the job has far more of
it than a workstation does -- `bin/preflight` and `Trog::HV`'s capacity
arithmetic are what answer that question.

**And when what you are waiting on is the guest, wait on the guest.** Put the
loop on the far side of one ssh connection rather than reconnecting from here on
a timer. `Trog::Guest::wait_for_makefile` is the shape, and it is already in the
tree:

    sudo timeout 90m bash -c 'until [ $(atq | wc -l) = 0 ]; do sleep 1; done;'

One command, one connection, blocking until the guest says so. The alternative
-- `until ask_guest "$D" atq | grep -q ...; do sleep 60; done` -- opens a fresh
connection every iteration, and that costs three things:

- **It cannot tell you what is wrong.** A connection that is refused, dropped or
  filtered looks exactly like "not finished yet", so a firewall problem and a
  slow build are the same observation. Held open, a failure is a failure and you
  find out at once.
- **It does not survive the guest configuring its own firewall.** ufw's chain
  accepts `RELATED,ESTABLISHED` near the top, so a connection already open rides
  through the reload that postrun does; the next new one meets whatever rules the
  guest just installed. That is the difference between `wait_for_makefile` never
  once being locked out and a reconnecting poller timing out on a guest that was
  building perfectly well.
- **It spends connections for nothing.** Not enough to trip the rate limit --
  ssh is limited at whatever `Provisioner::Recipe::ufw`'s `rate_limits` says,
  sixty-four new connections a second by default, and a poll loop on a timer is
  nowhere near that. It is simply a handshake a minute buying an answer one
  blocking command would have given.

**Never edit a script while it is running.** bash reads a script incrementally,
by byte offset, so editing one mid-run resumes it somewhere meaningless. Editing
`run_one` while a sweep was using it killed the run that was in flight and left
an orphaned guest behind. Copy the harness to a new directory for the next batch
instead.

**A sweep's guests get a service user too** -- `--user` on every `new_guest`
it runs, as in *Build the guest*.

**A dummy value that is no longer needed is worse than none.** `perl.user` was
pinned to `www-data` back when the field was required. It is filled in from the
service user now, so the dummy did nothing but override it -- and `/var/www`
does not exist on a guest with no web server, so the perl build stopped and
`imagemagick`, which builds against that perl, had nothing to build against.
Re-read the dummies when the schema they were written for changes.

**Do not edit templates while a sweep is provisioning either** — the run picks up
whatever is on disk when it generates its configuration, so a batch started
before a change and finished after it tells you nothing you can attribute.

## When you find something, pin it with the guest's own test

Every recipe ships a test that runs **on the guest**, at the end of the
Makefile. `templates/tests/<recipe>.tt` is rendered into the domain's `t/` and
run by `prove -vm` as the Makefile's last target, so a recipe that provisions
but does not work fails the build.

That is the point of them, and it means a provisioning bug you find here has a
regression test with an obvious home. **When a run turns up a real problem, fix
the recipe and add the assertion that would have caught it**, in the same
patchset. `templates/tests/ufw.tt` is the shape:

```perl
my $ufw_status = `ufw status 2>/dev/null | head -1`;
chomp $ufw_status;
like($ufw_status, qr/active/i, 'ufw is active');
```

Assert on the thing that was broken, from the guest's point of view: the
service running, the port answering, the file present with the right contents,
the command on `$PATH`. Not that a template rendered — `t/recipes.t` covers
that, and it is exactly what did not catch this.

If the recipe has no `sub tests` yet, add one; it returns the template names,
the same way `template_files` does.

Then re-run the provision and check the test actually fails against the
unfixed recipe before you call it done. A regression test that never went red
is a regression test you are guessing about.

## Clean up

```
printf 'keepass: %s\n\n' 'PASSWORD' | .claude/skills/provisioning-recipes/scripts/teardown --config DIR --credentials DOMAIN
```

**Always, including after a failure.** A half-built guest still holds an address
out of the pool, a disk in the storage pool and a definition in libvirt, and the
next run collides with all three. Collect the artifacts first — they are gone
after this, and after the teardown of the last domain, so are the artifacts
that collect_artifacts wrote.  Copy out anything that you want to keep.

**Give it the credentials block.** `bin/destroy` logs in to each guest that
granted this one something -- a pdns guest, for the token and the allowed
address of its client -- and the key of that guest is in the store.  Without
the block it cannot log in, says so, and the grant stays on that guest.

Tearing down is also what gives the address back: `bin/destroy` releases it, and
nothing else does. A guest abandoned without one keeps its address reserved
against a domain that no longer exists.

It also takes the guest's directory out of the data source, on this machine and
on the hypervisor. That is the one nothing else would ever notice: `new_config`
makes `$data_source/$domain` for the datadirs the recipes ask for and ships a
copy over for the guest to pull its payload out of, and neither is anybody's
once the guest is destroyed. They are not empty, either: a guest built with the
`backup` recipe leaves the private half of its backup key in there, which is the
one file that recipe goes out of its way to delete from the guest itself.
`--keep-data` when the next run should start from what this one produced.

**If a run ended without one — a killed session, a provision that died — sweep
for what it left:**

```
.claude/skills/provisioning-recipes/scripts/destroy --config /etc/trog-provisioner --orphans --dryrun
```

Every `.test` directory that no hypervisor has a guest for and no recipe
configuration names, in both of the places a run leaves one — the data source
and the domain directory — here and across the fleet. Read the dry run, then run
it without `--dryrun`. Those two exclusions are the whole safety of it, so do not
reach past them: a name libvirt still knows about is a live guest however old its
directory looks, and a hypervisor that will not say what it has stops the sweep
rather than being taken to hold nothing.

## Reporting

Say what the recipe did, not that the script ran. Specifically:

- Whether the Makefile target succeeded, and if not, the actual error line.
- Anything in `new-outblocked.log`, since that is a `ufw` change, not a recipe
  change.
- Anything that only worked because a credential was fake, or only failed
  because it was.
- What you had to fill in, if `new_guest` asked for anything.

Quote the log lines that support each of those. A provision that succeeded is
one line; a provision that failed is worth the detail.

## What this does not tell you

The guest is fresh, on the `.test` TLD, with fake credentials, and nothing
depends on it. So it will not catch anything about upgrading an existing guest,
anything needing real DNS or a real registrar, anything about a recipe
interacting with a neighbour on the same host, or anything that only shows up
under load or over time. Say so rather than implying a clean run means more than
it does.

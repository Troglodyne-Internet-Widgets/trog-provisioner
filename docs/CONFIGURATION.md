# Configuring an installation

These files describe an *installation*, not this software, and they live in
`/etc/trog-provisioner` rather than in the checkout. `TROG_PROVISIONER_CONFIG`
points somewhere else; every command also takes `--recipes` and `--hvconf`
individually.

| | |
|---|---|
| `hypervisors.conf` | the machines you can build on, what to spare on each, and which reach each other |
| `admin_authorized_keys` | the administrator's public keys, written into every guest cloud-init builds |
| `recipes.yaml` | the settings every guest shares, and the base recipe every guest gets |
| `recipes.d/` | one file per guest, named for it |
| `secrets.kdbx` | the passwords the recipes reach for, and a cloud's credential secret when `clouds.yaml` refers to it |

Domains are always written in full. There is no `tld` to append to a short name
and no separate path for anything under a different parent: the top-level key of
every recipe names a fully qualified domain.
An older installation must run `bin/qualify_site_data` once.  The tool is
removed, and this prints it from the history:

    git show $(git log -1 --format=%H --diff-filter=D -- bin/qualify_site_data)^:bin/qualify_site_data

## The settings every guest shares

They are the `_global` of `_base` in `recipes.yaml`, and a domain overrides one
in its own `_global`. `Provisioner::Cookbook->global_schema` declares them, and
`bin/new_config` refuses to build a guest while one that is required is missing.

`_global` also holds settings that a recipe declares, such as `cpus` for `vm`.
A key that neither `global_schema` nor a recipe declares reaches nothing, so
`bin/new_config` and `bin/preflight` refuse it and name it. Delete the key.

```yaml
_base:
  _global:
    basedir: /opt/domains
    admin_user: test
    admin_gecos: Testy Testerson
    admin_email: test@test.test

tickle.test.test:
  _global:
    aliases: [chase.test.test, kiss.test.test]
```

These used to be a second file, `ipmap.cfg`, in the format `Config::Simple`
reads. An installation that still has one moves it across in one command:

    bin/ipmap_to_globals --dryrun
    bin/ipmap_to_globals

The addresses of the guests are not moved. They live in `ips.db`, which
`Provisioner::IPPool` owns, and nothing has read them out of a file since
`bin/assign_ip` took over handing them out.

`basedir` is where the generated configuration for each domain lands **on this
machine**, one directory per fully qualified name. It is easy to confuse with
`install_dir`, which is where the files of a domain land **on the guest**. The
default of `basedir` is `/opt/domains`, and the default of `install_dir` is
`/opt/hosts`. They differ so that a guest that runs the provisioner does not
install its own domains among the directories of the guests that it builds.

The resolvers, the gateway and the address pool of a guest are not here.
They are facts of the network that the guest is on, so the block of its
hypervisor in `hypervisors.conf` names them.  See [Networks](#networks).
`_global` cannot set them.  The `ip_pool` of `_global` names only the bins
that belong to no hypervisor, such as the clients of a VPN.

**Do not put a loopback address in `resolvers`.** It answers only on a guest
running its own DNS server, and for that guest
`Provisioner::Recipe::nostubresolver` puts `127.0.0.1` in front by itself. Named
for a hypervisor, it reaches every guest there, and on the rest nothing is
listening there.  That wastes a lookup each time.
`bin/new_config` refuses one rather than letting it through.

Three optional settings say how a guest reaches back here for its payload, and
none is normally needed:

```yaml
    transfer_user: whoever_runs_trog_provisioner
    transfer_ip: 192.0.2.10
    transfer_port: 22
```

The account defaults to whoever is running the tool, the port to what this
machine's `sshd_config` says, and the address to whichever of ours a guest on
the hypervisor's network can route to. Set `transfer_ip` when this machine has
more than one way to be reached and the kernel picks the wrong one.

Whatever the account, sshd on this machine must let the keys of guests in for
it.  Run this once, as root, with the account that guests connect as:

```
sudo scripts/setup_transfer_user ACCOUNT
```

It installs the sandbox that each key runs, and gives sshd a helper that reads
the key of each guest from `/var/lib/trog-provisioner/guest-keys`, where
`bin/provision` writes it.  The account needs a shell, because sshd runs the
command of a key through it.  When the account that runs the tool has none,
name another account as `transfer_user`, and give the account that runs the
tool as the second argument.  `bin/preflight` says when this is missing.

Guests can fetch from another machine than the one that runs the tool, when
both machines see the domain directories at the same paths, as shares of one
directory.  Then the keys of guests must go into a directory on a share too.
Name it in the `_global` of `_base`:

```yaml
    guest_keys: /opt/domains/.trog-provisioner/guest-keys
```

Give it a directory of its own, because the script makes a missing parent
owned by root.  Then run the script on the machine that guests fetch from,
with that directory:

```
sudo env TROG_GUEST_KEYS=/opt/domains/.trog-provisioner/guest-keys scripts/setup_transfer_user ACCOUNT PROVISION_ACCOUNT
```

Each machine that runs the tool writes the keys there, and the sshd of the
machine that guests fetch from reads them.

`bin/new_config tickle.test.test` writes a configuration for that name at that
address. It populates a `users.yaml` creating the admin user, granting them
admin rights and authorizing the keys from `admin_authorized_keys`; you can add
to that with a `users.yaml` in the data directory. Aliases become vhost aliases
and CNAMEs if you have picked the recipes that do that.

A recipe that serves a name under the domain, such as `webmail` for
`roundcube`, needs a DNS record and a certificate for it. So it requires
`registrar` and `letsencrypt`, and hands each one the name. You do not add
these names to `aliases`.

## admin_authorized_keys

The administrator's public keys, one per line, in the format sshd reads. Blank
lines and `#` comments are ignored. Every guest cloud-init builds is given
these, on the account that can sudo.

`bin/preflight` checks the file is there and offers to fill it in from an online
identity when there is a terminal to ask at. To do it by hand:

```
ssh-import-id -o /etc/trog-provisioner/admin_authorized_keys gh:yourname
```

`lp:` for Launchpad. A key you have locally can simply be appended; nothing here
requires that they came from a service.

This used to be a single `admin_key` in the settings naming an identity
(`gh:someone`) which cloud-init resolved **on the guest, at first boot**. That
made every provision wait on GitHub answering, and fail when it did not -- and a
raw public key had no way in at all. Holding the keys here resolves them once,
where a failure is somebody's to look at rather than a guest that will not come
up.

## recipes.yaml and recipes.d/

What each guest is made of. `recipes.yaml` holds what every guest gets;
`recipes.d/` holds one file per guest, named for it. Both are read the same way.

```yaml
---
tickle.test.test:
    _global:
        user: my_service_user
        size: disk_size_in_bytes
        memory: ram_size_in_mb
        cpus:  num_cpus
        data_source: /opt/client-data
        install_dir: /opt/hosts
    adminconfig:
        skel: "/opt/dotfiles/test"
        pkgs: [vim, tig, tmux, plocate]
    perl:
    tpsgi:
    fail2ban:
    letsencrypt:
    ufw:
        port_forwards:
            - from: 25
              to: 2500
    cron:
        from: "cron"
        root_scripts:
            - cmd: "do_some_other_thing"
              interval: "*/5 * * * *"
              mailto: "foo@bar.baz"
    nginxproxy:
        proxy_uri: http://localhost:5000
    pdns:
    registrar:
        type: "cloudflare"
        user: "someGuy"
        key:  "secret:registrar/cloudflare/password"
```

`registrar` is a recipe and not a `_global` setting. It usually lives in
`_base`, so that every domain inherits one. It says which server holds the zone
of a domain, so that dehydrated can write an `_acme-challenge` record into it.
A guest under a TLD that RFC 2606 reserves holds its own zone, because no
public registrar can hold a zone for one, unless its registrar names another
guest as its `authority`. So does a guest whose registrar names
the guest itself as its `authority`. Such a guest must list `pdns`, as a guest
that another guest names as its `authority` must. `bin/new_config` refuses it
otherwise, and `bin/new_guest` writes `pdns` for it. Every
other guest uses the registrar that `type`, `user` and `key` name. That
includes a guest that runs `pdns` for other guests and leaves its own name to
the registrar.

A pdns guest can also be the registrar of other guests. A guest names it as
the `authority` of its registrar:

```yaml
web.lab.example.net:
    registrar:
        authority: ns.example.net
```

The pdns guest then holds a zone of the name of the guest, and the guest
writes its records there through the API of the pdns guest. The guest asks the
pdns guest for the names in its zone.

Outside a reserved TLD, a zone that a pdns of this installation holds is
delegated from the zone above. That is true on another guest and on the guest
itself. The guest writes the NS record of its zone through the registrar that
the `type`, `user` and `key` of its `registrar` recipe name. The NS record
names the authority, or `ns1` of a guest that holds its own zone. Where that
name is inside the zone, as `ns1` is, the guest also writes its address in the
zone above as glue. The domain needs at least three labels. A registered domain
needs glue records at the registry, and most registrars have no API that can
change them.

The setting names the pdns guest, so `bin/provision` builds that guest first.
When it builds the other guest, it makes the zone and a token on the pdns
guest, and `bin/destroy` removes them. `perldoc Provisioner::Recipe::registrar`
has the details.

A second pdns guest can serve every zone of the first one as a secondary.
Configure it as you configure the first one, and add `secondary_of`:

```yaml
ns2.example.net:
    pdns:
        secondary_of: ns1.example.net
```

`bin/provision` builds the primary first. Then the primary sends each zone to
the secondary, and names it in the NS records of each zone. The zone above
names the secondary as well. No guest names a secondary as its `authority`,
because the zones of a secondary are written on its primary.

That includes the secondary itself, and `bin/new_config` refuses a secondary
that would hold its own zone. A secondary under a reserved TLD would hold it,
and so would a secondary that names itself as its `authority`. Such a secondary
names its primary as its `authority`, and the primary holds its zone:

```yaml
ns2.example.net:
    registrar:
        authority: ns1.example.net
    pdns:
        secondary_of: ns1.example.net
```

A secondary outside a reserved TLD can instead leave its own name to the
registrar that `type`, `user` and `key` name. "Secondaries" in
`perldoc Provisioner::Recipe::pdns` has the details.

Credentials written under `_global` are refused, naming the domain: they used to
live there and nothing reads them now.

See [EXAMPLE.md](../EXAMPLE.md) for a worked one, and each recipe's own POD
(`perldoc Provisioner::Recipe::nginxproxy`) for what it takes.

`_global` also carries the settings that describe how the **hypervisor** builds
the guest rather than what goes on it: `size`, `memory` and `cpus`, and
optionally `machine`, `cpu_mode` and the `disk_*` keys. Those belong to the `vm` recipe, so
`bin/recipes vm` prints what each of them is and what it defaults to. They are
copied into the guest's `provision.conf`, which is where `bin/provision` reads
them.

Those three describe a guest on a machine of ours. A hypervisor that sells sizes
by name asks instead for the one you want, and each has a key of its own:
`linode_type` for Linode, `openstack_flavor` for OpenStack. A guest that names
none is not built on that kind of hypervisor at all, which is how a guest is
kept off a cloud, and off the bill. `memory`, `cpus` and `size` still say what
the guest needs, and placement refuses a type too small to hold it.

You do not have to work the size out yourself. When no machine of ours has room
for a guest, placement asks each hypervisor that sells sizes for the cheapest
one that holds it, and offers the cheapest of those: what it would build, what
that costs a month, and where. Accept it and the size is written into
`recipes.d/<domain>.yaml`, so the next run does not ask. A run with nobody at
the terminal -- cron, CI, the reprovision button -- never waits for an answer.
It fails, with the offer and the line to add in the error.

Placement takes the cheapest hypervisor that has room, so a guest that names
`linode_type` still goes on a machine of ours when one has room. To build a
guest on one hypervisor every time, name its block in `hypervisors.conf`:

```yaml
edge.example.test:
    _global:
        hypervisor: linode
        linode_type: g6-nanode-1
```

A guest that is up stays where it is, and `--hypervisor` names another
hypervisor for one run.

`machine` is the libvirt machine type, and it is `q35` by default: a guest gets
a PCIe topology, which is what an assigned PCIe device needs.  `pc` asks for the
older i440fx instead.  It decides the PCI topology the guest knows, so changing
it on a guest that exists is a new machine to that guest.

The `disk_*` ones are all optional and none of them are emitted blind -- the `vm`
recipe asks the hypervisor's libvirt and qemu what they will accept and leaves
out anything they will not, so the same `recipes.yaml` builds on a machine that
has not been reinstalled since 20.04 and on one that has. The guest's own side of
the same disk is the `diskqueue` recipe.

A password is never written here. `secret:GROUP/ENTRY/FIELD` names an entry in
`secrets.kdbx` and is resolved when the configuration is read -- see
`Trog::Secrets`.

The same reference works in two other files, for the same reason. Any value in a
`hypervisors.conf` block can be one, which is where a Linode token belongs; it is
resolved when something reads that value, so a run that touches no hypervisor
whose block holds one is never asked for the passphrase. In `clouds.yaml`, the
`application_credential_secret` can be one, and `Trog::OpenStack::Auth` resolves
it only when it has to ask Keystone for a token. A reference in any other value
of that file is refused when it is read, because nothing resolves those.

Nothing else that reads `clouds.yaml` understands a reference: the OpenStack
tools read the file as it is written, so they send the reference itself to
Keystone and get a 401 that explains nothing. `bin/openstack-env` resolves the
credential and prints the environment they do read, so
`eval "$(bin/openstack-env)"` gives you a shell that `openstack` works in. It
refuses to print to a terminal, where the secret would stay in the scrollback.

The group is part of the address. `secret:koan/somebox-github-ssh/password` and
`secret:github/somebox-github-ssh/password` are two different secrets, and an
entry is only found in the group its reference names. Two entries of one name
inside one group are refused, naming the group, because nothing can choose
between them.

`bin/add_secret` writes one, `bin/forget_secret` removes one, and
`bin/regroup_secrets` is a one-time repair: `Trog::Secrets` used to drop the
group on the way to the database, so every entry this tooling wrote landed in
the root group whatever its reference said. Run it once after upgrading, with
`--dryrun` first. Until it has run, the entries the tooling wrote are where the
new code does not look, and a reference that resolves to nothing is one that
`bin/new_config` generates a fresh value for.

### Host keys of the guests

Each guest keeps its ssh host key in the store, so the key stays the same when
the guest is rebuilt. `bin/new_config` writes the public half to
`known_hosts` in the configuration directory each time that it runs for the
guest. A tenant gets the line of its host. The file holds no secret.

To fill the file for guests that were configured before it existed, run
`bin/known_hosts` once. It opens the store one time. `--merge FILE` also
merges the lines into another known_hosts file, and replaces a stale key there.
To trust the file without a copy, add it to `~/.ssh/config`:

    Host *
        UserKnownHostsFile ~/.ssh/known_hosts /etc/trog-provisioner/known_hosts

### Mail accounts of a running guest

The `mail` recipe makes its accounts from `mail.names`. Three tools change an
account while the guest runs, and change the configuration with it, so that the
next build makes the same account:

    bin/add_mail_user DOMAIN NAME [--gecos TEXT] [--mailbox NAME ...]
    bin/reset_mail_password DOMAIN NAME [--kick]
    bin/remove_mail_user DOMAIN NAME [--kick]

Each asks for the password with no echo. Each opens the secret store, so each
reads the passphrase and the sudo password the way `bin/provision` does, and
takes `--credentials` for a run with nobody at the terminal.

`add_mail_user` stores the password as `secret:mail/DOMAIN-NAME/password`,
adds the account to `recipes.d/DOMAIN.yaml` with that reference, and adds the
line to `/mail/DOMAIN/passwd` on the guest. It also adds a line to the postfix
tables `/etc/postfix/domains/DOMAIN/sender_login`, `virtual_aliases` and
`virtual_maps`, so that the account can send and its mail reaches its own
mailbox. `remove_mail_user` takes those lines out. `reset_mail_password`
replaces the value in the store and the hash in the one line, and changes no
table. The tools refuse an account
that is in the wrong state for the job, before they change anything. They cannot
change an account that `recipes.yaml` holds, because `recipes.d` does not
override it. Change it there.

A build refuses an account that the salvaged `passwd` holds and `mail.names`
lacks. `mail.unlisted_accounts: keep` copies it instead. `bin/recipes mail`
shows the option, and `perldoc Provisioner::Recipe::mail` explains both.

## `_global`

Variables every recipe's templates for that domain can see.

`user` is the one to know about: the service account the application runs as,
which recipes set ownership to. Leaving it unset gives you the admin user, which
is what you want while developing; a production host generally names one.

`distro` is the other. It names the distribution the guest is built on, which
decides three things nothing else can: the cloud image its disk is layered over,
the packager the makefile invokes, and which version of each recipe supplies the
package names -- `Provisioner::Recipe::Ubuntu::nginx` rather than
`Provisioner::Recipe::nginx`. It defaults to `ubuntu`, which is what every guest
built before there was anywhere to say so is running, so an existing
`recipes.yaml` needs no change:

```yaml
_base:
    _global:
        distro: ubuntu
```

A name that is not one of `lib/Provisioner/Recipe/`'s distribution directories
is refused up front, rather than quietly falling back to recipes that name no
packages at all. `perldoc Provisioner::DistroRecipe` is what a distribution has
to answer for; adding one is adding files.

`release` names the release of that distribution, by codename. It defaults to
the release that the distro recipe pins, `noble` for `ubuntu`, so the fleet moves
only when the pin moves. A domain that names another moves alone:

```yaml
somedomain.example.test:
    _global:
        release: resolute
```

The release decides the cloud image of the guest, and the suite of every vendor
archive that follows the release, such as PostgreSQL's `resolute-pgdg`. The
schema of the distro recipe takes only the releases whose version it knows, so a
typo is refused before anything is built. A domain on the guest of another
domain has to name the same release as its host, and is refused when it does
not. `perldoc Provisioner::Recipe::ubuntu` has the rest.

`internal_name` is the name that reaches the guest of a domain itself. The public
names of a domain behind a relay reach the relay, so they cannot do that. The
registrar publishes the name as an `A` record at the address of the guest, and
`ssh`, `collect_artifacts` and `ask_guest` use it. It defaults to
`internal.$domain`, so most domains need nothing:

```yaml
web.example.test:
    _global:
        internal_name: guest.web.example.test    # only to name it otherwise
```

Three decisions hold for it:

- The name is per domain. A domain in `_shared` has a name of its own, which
  reaches the guest that it shares.
- One rule applies to every domain, whether it is behind a relay or not.
- The name goes in the zone of the domain. A registrar that cannot take a
  private address needs `registrar.unmanaged`. The guest then publishes nothing,
  and the setup log says which record you have to make by hand, in a zone that
  you control or in the DNS of your LAN. There is no second zone setting.

Set `internal_name` in the `_global` of a domain, never in `_base`, where it
would give every guest the same name. `ssh` to this name. The public name of a
domain behind a relay reaches the relay, and the host key of the relay must not
be accepted under it. `perldoc Provisioner::Recipe::registrar` has the details,
under "The name of the guest itself".

`mirror` names a package mirror for guests to prefer over the distribution's own
archive. Two shapes:

```yaml
_base:
    _global:
        mirror: aptmirror.example.test          # a domain here, resolved to its address
        # mirror: http://mirror.example.test/ubuntu   # or a URL, used as written
```

To have one of your own to name, give a domain the `aptmirror` recipe and build
it like any other guest; `perldoc Provisioner::Recipe::aptmirror` covers how big
a mirror is and how to seed one from a mirror you already have. Nothing requires
that recipe, and nothing points at the guest until you write it in here.

A **URL** is used exactly as given, which is how you name a mirror this
installation does not run. **Anything else is a domain name**, and is resolved to
that domain's address out of the ip pool with the distribution's path appended --
not through DNS, because a guest runs cloud-init before it has a resolver, so a
name would be no use to it. A bare name the pool has no address for is an error
saying to use a URL instead.

Whichever you give, the distribution's own archive stays configured behind it, so
a mirror that is behind, incomplete or down costs a fallback rather than a build.

**Empty by default, and empty means no mirror**: the guest uses whatever sources
its image shipped with, which is a per-region archive cloud-init chose, and gets
no `/etc/apt/mirrorlist` at all.

> **Upgrading.** Guests used to be told unconditionally that there was a mirror
> on their hypervisor's NAT address, whether or not one was running. If yours
> *is*, set it explicitly to keep it -- `mirror: http://192.168.122.1/ubuntu`,
> using that hypervisor's bridge address. If you run one on each hypervisor and
> they are on different subnets, no single value can name them all; the honest
> answer there is one mirror guest that the whole fleet points at.

`mirror_insecure` lets apt install from a repository it cannot verify. It
defaults to on when a mirror is configured and off when one is not, which is what
every guest has had. Turn it off against a mirror that carries the archive's own
signed indices -- one built by the `aptmirror` recipe does, being a byte-for-byte
copy.

A fleet does not need the `aptmirror` recipe. A fleet without a mirror builds
exactly as it always has, only slower, and `bin/preflight` says so rather than
failing. When `mirror` names a domain of this installation, `bin/provision`
builds that guest first if it is not up. See [Upstream guests](#upstream-guests). `perldoc Provisioner::Recipe::aptmirror` has the sizes, which are the
first thing to know before building one.

The fetch cache of a guest is not a setting of `_global`. It is the `cache` in
the block of its hypervisor in `hypervisors.conf`: a domain here, resolved to its
address, or an IPv4 address. While a guest provisions, each host its recipes
download from -- what they name in `fetch_hosts`, which `perldoc
Provisioner::Recipe` describes -- is pointed at the cache in the guest's
`/etc/hosts`. So a template's `https://github.com/...`, cpanm and git are
answered by the cache without knowing it is there, and every host goes back to
upstream once the guest's deferred work is done.

```ini
[hv1]
libvirt_uri = qemu+ssh://root@hv1.example.test/system
cache       = fetchcache.test
```

The cache belongs to the hypervisor because a guest reaches only a cache on its
own network, or through its NAT. A block that names no cache, such as one for a
cloud, gives its guests none, with nothing to turn off domain by domain. A
runner, whose ip pool does not hold the cache of the fleet, names it by the
address that its guests reach it at. `bin/new_config` refuses a `cache` in
`_global`, and says where it went.

To have one to name, give a domain the `fetchcache` recipe. It fetches from those
hosts on a guest's behalf, keeps what it fetched, and hands out what it already
has when upstream is failing, which is the point of it: GitHub answering 503 for
an hour stops being an hour of failed builds. It answers under the hosts' own
names, with a certificate signed by an authority `bin/new_config` makes in the
configuration directory the first time one is needed, and a guest trusts that
authority only while it provisions. Another installation whose guests use the
same cache, such as a runner, holds the certificate of that authority and never
its key. `perldoc Provisioner::Recipe::fetchcache` has how long it keeps what,
and how to add a host.

A guest points a host at the cache only if the cache answers for it when the
guest starts, so a cache that is down costs a build nothing. A guest built
before its cache is up downloads from upstream, so build the cache first.
Nothing requires the recipe, and the cache itself fetches from upstream rather
than from itself.

`cpan_notest` skips the test suites of what is installed from CPAN, and is
**on by default**: a guest has ninety minutes for its makefile and deferred work
together, and the suites of everything a recipe like `trogrunner` installs under
a freshly built perl do not fit. It is the `perl` recipe's -- every recipe that
installs from CPAN depends on that one and hands it what to install -- and set
here in `_global` it reaches every guest's. Turn it off when what you are
testing is what gets installed, and a failing suite is the thing to find; the
provisioning-recipes skill's `scratch_config --cpan-tests` does that for a
scratch build. What each recipe installs is what it hands the `perl` recipe:
`perldoc Provisioner::Recipe::perl`.

## Where a guest sends its logs

Two recipes, and neither reaches onto the other's machine. `logshipper` goes on
the guests that send; `logcollector` goes on the guest that keeps what arrives.

```yaml
_base:
    logshipper:
        host: logs.example.test        # every guest ships

logs.example.test:
    logcollector:
        retain: 52
```

`logshipper`'s **`host` is required and has no default**. There is no "off"
setting, because a guest that does not run the recipe already ships nowhere and
keeps its own logs -- so a guest that names the recipe and does not say where to
send is a mistake, and the build stops rather than forwarding nothing.
`protocol` (`relp`), `relp_port` (2514), `port` (514, for `tcp` or `udp`)
and `selector` (`*.*`) are settings rather than constants; the selector is where
you decide how much of a guest's log stream is worth sending at all.

**The guests ship over RELP, through a queue on disk.** The collector
acknowledges each message, so a restart of the collector loses none that were
in flight, which plain TCP did. The queue holds `queue_size` messages in memory
and spills to `/var/spool/rsyslog` up to `queue_disk_space` (`512m`); rsyslog
writes it there when it stops, so a reboot of the guest loses nothing either.
`retry` is `-1`, forever, because the disk bound is what limits the queue.

**The collector listens for both** RELP on `relp_port` and plain syslog on `port`
over `protocol`, because a guest built before the change still sends plain TCP
until it is built again. When no guest connects to the plain port any more, it
can go; `perldoc Provisioner::Recipe::logcollector` says how to tell.
`allowed_senders` limits only the plain listener: without TLS, rsyslog has no
such list for RELP, so the firewall is what limits it.

**A name the ip pool has an address for is resolved to that address**, so logs
from inside this installation do not need DNS to arrive -- including the logs
that would tell you DNS is down. Anything else is used as written, which is how
you name a syslog service somebody else runs. A guest configured to ship to
itself ships nowhere and says so, since one `_base` block necessarily covers the
collector too.

`logcollector` writes one file per sending host under `log_dir`
(`/var/log/hosts`), routing on the hostname in each message rather than on a
list of senders -- it is built before most of the guests that will ship to it
exist, so it cannot have one. A new guest starts logging there the moment it is
built, and nothing has to be added anywhere.

Nothing depends on either recipe, and `bin/preflight` says so rather than
failing when a collector is built and nothing points at it.

> **Upgrading.** Guests used to be told, unconditionally, that their logs went to
> their hypervisor's NAT address, and provisioning wrote a per-domain collector
> configuration onto the hypervisor to match. Neither half asked whether anything
> there was listening, and a guest cannot tell: rsyslog queues, retries, suspends
> and discards without logging a word. If your hypervisor **is** a working
> collector, keep using it with `logshipper: { host: <its bridge address> }` --
> an address, since it is not a domain the pool knows. Otherwise build a
> `logcollector` guest. `bin/preflight` lists the drop-ins left on the hypervisor
> and the command to remove them.

## A guest that builds guests

`trogrunner` makes a guest able to run this software: a perl new enough to load
it, the CPAN dependencies, an `/etc/trog-provisioner` of its own, and -- when
asked for one -- a key a hypervisor will trust.

```yaml
runner.example.test:
    trogrunner:
        checkout: 0                   # this one manages its own repositories
        deps_from:
            - /srv/code/trog-provisioner

        hypervisors:
            hv1:
                libvirt_uri:    qemu+ssh://runner@hv1.example.test/system
                resolvers:      [192.0.2.254, 1.1.1.1]
                dhcp_nics:        [virbr0]
                static_nics:      [br0]
                gateway_br0:      192.0.2.254
                ip_addresses_br0: [192.0.2.180, 192.0.2.181]
                ip_pool_br0:      [192.0.2.192/28]
                prefix_br0:       24
                ip_db:       /var/lib/trog-provisioner/ips.db
                pool_path:   /srv/vm-disks/runner
                pool_name:   runner_disks
                partition:   /machine/runner

        hypervisor_access: least

        recipes:
            _base:
                _global:
                    install_dir: /opt/hosts
```

Nothing in it is required, and `config` inherits `admin_user`, `admin_email`
and `admin_keys` from the guest's own -- a runner administers what it
builds the way this installation administers it, unless told otherwise. Give a
hypervisor `static_nics`, with the pool and the gateway of each, when something
other than the runner must reach its guests there. A remote hypervisor with a
static adapter also needs `ip_db`, the path of its address database on that
hypervisor. The first build of a guest makes that database. Without a static adapter,
each guest that it builds takes only a lease on the NAT network of its
hypervisor. The runner reaches it there, because the runner is itself a guest of
that hypervisor. That is enough for throwaway guests, but not for a guest whose
recipes write its address into a record, such as `pdns` and `mail`.
`bin/new_config` refuses such a guest there. See
[Networks](#networks).

A guest whose address goes into a record needs an address from a pool, also
when nothing else must reach it.  For guests on a network of their own on the
hypervisor, see [A network of their own for the guests of a
session](#a-network-of-their-own-for-the-guests-of-a-session).

Four more parts are worth knowing before writing one.

**It takes longer than the default budget allows.** A runner builds perl from
source, runs the test suite of every distribution that goes on top of it, and
only then installs the forty-odd this repository declares. Measured on a
four-CPU guest that does not fit the ninety minutes `Trog::Guest` allows, so
build one with `TROG_SETUP_TIMEOUT=3h bin/provision <domain>`. (How much of that
is avoidable is #123.) Forgetting costs
you the guest test result and nothing else -- the queue runs under `atd` on the
guest and carries on after `bin/provision` has stopped waiting.

**`checkout` is optional** because a runner that manages its own repositories --
a coding agent, say -- already has one, and a second copy under `install_dir` is
a second copy to get out of step. Set it to `0` and name the path it does clone
to in `deps_from`; the dependencies get installed either way.

`deps_from` is additive rather than an alternative, so it is optional whichever
way `checkout` is set: every path in it gets `dzil authordeps` and `dzil
listdeps` run against it, and the checkout this recipe makes gets the same
treatment when there is one. A runner with both ends up with the union.

**Secrets in `recipes` are written `store:`, not `secret:`.** `bin/new_config`
resolves every `secret:` reference in the whole configuration before any recipe
is built, so one written in here would arrive resolved and be dumped into the
runner's `recipes.yaml`, into `data.tar.gz` and into every backup of the domain.
`store:GROUP/TITLE/FIELD` passes through untouched and comes out the other end
as `secret:GROUP/TITLE/FIELD` -- a reference, like a hand-written `recipes.yaml`
holds, which the runner resolves against its own store.

**`hypervisor_access` defaults to `none`.** With `least` or `full`,
`bin/provision` writes the public half of the key of the runner into the
`authorized_keys` of the user of each `libvirt_uri`, and `bin/destroy` takes it
out again. The key itself is made either way and kept in the secret store, so a
rebuild reuses it. `full` is `NOPASSWD:ALL` for that user, and is only wanted
for a first install of `virtiofs-better`.

Give a hypervisor an `account` block to make that user an account of its own,
which builds in a libvirt session instead of on the system daemon:

```yaml
            hv1:
                libvirt_uri: qemu+ssh://runner@hv1.example.test/session
                pool_path:   /srv/vm-disks/runner
                pool_name:   runner_disks
                account:
                    quota: 500G
                    cores: 4
```

`bin/provision` makes the account, and `bin/destroy` takes it away. The guests
of a session run as the account, so they can open only what it can open, and
the kernel holds them to the quota of the pool and the CPU of the user slice.
On the system URI the user would need the `libvirt` group, and a member of that
group can define a domain that reads any file of the host. A guest of a session
has no virtiofs share (#537), and does not start with the host (#536). See
ACCOUNTS in `perldoc Provisioner::Recipe::trogrunner`.

## `_base`

A top-level `_base` holds recipes every host gets. A domain's own configuration
is merged over it, so anything it sets wins.

Nested objects merge key by key, so a domain saying one thing about a recipe
keeps everything else `_base` said about it. **Lists concatenate rather than
replace**: a domain naming a list `_base` also names gets both, in that order.
That is what `Hash::Merge` does under every behavior it has, so it is worth
knowing before putting a list in `_base` that a domain might want to narrow.

## `_shared`

Guests that share a machine, rather than getting one each:

```yaml
---
_shared:
    my.shared.host:
        - my.client.on.shared.host
my.shared.host:
my.client.on.shared.host:
    ...
```

A guest on the shared host is added to the running machine. `bin/provision`
connects to it, runs the new cloud-init of the guest again, and runs its makefile.
The host is left as it is. It is built first only when no hypervisor has it up.
To rebuild the host, provision the host itself.

A recipe that needs the machine rather than the domain -- the DNS server's
credential belongs to one guest however many domains it serves -- asks
`Provisioner::Cookbook->host_of`, which is this list read back.

## Networks

A block of `hypervisors.conf` can name the network that its guests are on:

```ini
[home1]
libvirt_uri = qemu+ssh://root@home1.example.test/system
network     = home

[home2]
libvirt_uri = qemu+ssh://root@home2.example.test/system
network     = home

[linode]
linode_token = secret:linode/api/password
region       = us-east
network      = linode-us-east
```

The guests of hypervisors with the same `network` reach each other, and the
guests of two different ones do not. So `network` is the machines on one LAN,
or one region of one cloud. Every block that names no network is on one network
with the others that name none, so a fleet that names none behaves as it did
before this setting existed.

It matters to a guest that needs another guest up; see
[Upstream guests](#upstream-guests). `bin/new_config` looks up where each guest
that it needs is, and places it only on a hypervisor of that guest's network:

- A guest that is up on a hypervisor of another network is refused, because it
  cannot move, and so is a guest pinned to one, with `--hypervisor` or
  `hypervisor` in `_global`.
- A guest that needs guests on two networks is refused, because no hypervisor
  reaches both.
- A guest on the network of the VPN server of an `openvpnclient` limits
  nothing, because the client reaches that network from anywhere.
- A guest that it needs and that is itself a VPN client, with an address in a
  bin that names a `via`, limits the choice to the network of that `via`.  The
  other guests reach a VPN client at its address in the tunnel, through the
  VPN server, not on the network of the hypervisor of the client.  See
  [Static addresses for VPN clients](NETWORK.md#static-addresses-for-vpn-clients).
- A guest that it needs and that is not up yet limits nothing, and it says so.
  `bin/provision` builds that guest first, so it is up by the time the guest
  that needs it is placed.

A guest needs each guest that a setting of its configuration names, as
`named_guests` in `perldoc Provisioner::Cookbook` finds them.  That is every
setting of `_global` and of each recipe, the settings that `_base` gives it
included, and the authority that holds its zone.  A guest that only writes
down the address of another, as a VPN client does for every guest, does not
need it.  A weak setting counts as well, because weak says only that the build
can go on without the guest, not that the guest can reach it from anywhere.  So
a `logshipper` in `_base` ties every guest to the network of the collector.  A
guest on another network, such as a relay at a cloud, needs an `openvpnclient`
whose server is on the network of the collector.  Without one, it is refused,
and the message names the collector.

A block also names the resolvers that its guests use:

```ini
[linode]
linode_token = secret:linode/api/password
region       = us-east
network      = linode-us-east
resolvers    = 1.1.1.1, 8.8.8.8
```

A guest of that hypervisor gets these resolvers, and the block of every
hypervisor must name some.  `bin/new_config` refuses a guest of a hypervisor
whose block names none.  An installation with no `hypervisors.conf` needs one
block for its own hypervisor, with its resolvers.

The resolvers differ from one hypervisor to the next.  A hypervisor on the
network of the installation can name its gateway.  A guest on a cloud cannot
reach that gateway, and each of its lookups waits for the gateway to time out.
So a block for a cloud names resolvers that a guest there reaches.

A block for a libvirt hypervisor names the adapters of its guests, and the
static addresses and the gateway of each static adapter.  See
[The adapters of a guest](#the-adapters-of-a-guest).

```ini
[hv1]
libvirt_uri      = qemu+ssh://hv1.test.test/system
network          = office
resolvers        = 192.0.2.254, 1.1.1.1
dhcp_nics        = virbr0
static_nics      = br0
gateway_br0      = 192.0.2.254
ip_addresses_br0 = 192.0.2.10, 192.0.2.11
ip_pool_br0      = 192.0.2.64/26
prefix_br0       = 24
```

The pools are the bin named `guests`, see `BINS` in `perldoc
Provisioner::IPPool`.  A cloud gives its guests their addresses and their
route, so a block for a cloud names none of these keys, and one that does
cannot be built.  `bin/assign_ip --hypervisor` takes an address from the pool
of one block.

A block with no static adapter and no cloud behind it leaves each guest only a
lease on the NAT network of its hypervisor.  The configuration then assigns the
guest no address.  So `bin/new_config` refuses
a guest whose recipes write its address into a record, and names them.  These
are `pdns`, whose zone names the guest at its address, and each recipe that
has `addressed_names`, such as `mail`, whose `mail.` and `autodiscover.` names
are `A` records at the address.  `needs_address` in `perldoc
Provisioner::Recipe` says which.  Give that block a static adapter, with
`static_nics`, `ip_pool_NIC` and `gateway_NIC`, or build the guest without
those recipes.

### The adapters of a guest

A guest of a libvirt hypervisor has one adapter for each bridge of two lists in
the block of the hypervisor:

```ini
dhcp_nics       = virbr0
static_nics     = virbr1, br0
ip_pool_virbr1  = 10.0.0.0/25
gateway_virbr1  = 10.0.0.1
ip_pool_br0     = 192.0.2.64/26
gateway_br0     = 192.0.2.254
prefix_br0      = 24
```

- **`dhcp_nics`**: each adapter takes a lease.  The first one takes the lease
  that this machine finds the guest by, so it is the bridge of the `default`
  network of libvirt.  Without `dhcp_nics`, a guest has that one adapter, on the
  bridge that libvirt says the `default` network has.  The others take a lease
  and no route from it.
- **`static_nics`**: each adapter gets an address from the pool of its bridge:
  `ip_pool_NIC`, one or more CIDR blocks, and `ip_addresses_NIC`, single
  addresses, for the bridge `NIC`.  Every static adapter needs a pool.  The
  first one gets the address of the guest: the one in `ipmap`, in its records,
  its certificates and `provision.conf`, and the only default route, through
  `gateway_NIC`, which it must name.  The others get an address on their own
  subnet and no route.  Without `static_nics`, the guest gets no address from a
  pool.

The adapters are in the guest in that order, `dhcp_nics` and then
`static_nics`, in PCI slots 3, 4, 5 and so on, so the guest calls them `ens3`,
`ens4`, `ens5`.  The MAC of each comes from its place.  So a block with one
bridge in each list gives its guests the same two adapters, MACs and names as
they had before these keys.

Each static address gets the length of the prefix of the network of its
bridge, in the network configuration of the guest, which is what its netmask
must be for it to reach its gateway and its neighbours:

- `prefix_NIC` when the block names it, from 8 to 30.  A pool that is a part
  of a larger network needs it: `ip_pool_br0 = 192.0.2.64/26` on a LAN whose
  gateway is `192.0.2.254` names `prefix_br0 = 24`, and its guests get
  addresses such as `192.0.2.65/24`, not `/26`.
- Otherwise the prefix of `ip_pool_NIC`, when that is one block and holds
  `gateway_NIC`, because then the pool is the network itself:
  `ip_pool_virbr1 = 10.0.0.0/25` with `gateway_virbr1 = 10.0.0.1` gives `/25`.
- Otherwise the block cannot be built, and the error asks for `prefix_NIC`.
  The prefix of a pool that is a part of a network is never taken for the
  prefix of the network, because a guest with it could not reach its gateway.

An address of `ip_addresses_NIC` may carry its own prefix, `10.0.0.5/26`, and
keeps it.  One with none gets the prefix of the network.  The gateway and every
block and address of the pool must be inside that one network, or the block
cannot be built.  `bin/guest_network` builds the network with that prefix, and
`bin/preflight` checks it against the network that the bridge is on: the one of
the libvirt network that owns it, or the address that the host has on it.

A guest has no adapter on any other bridge.  A block that names a bridge twice,
a static adapter without a pool, a first static adapter without a gateway, or a
pool or a gateway for a bridge that `static_nics` does not name cannot be
built, and `bin/preflight` says so.

The address database records the bridge of each address.  A guest with two
static adapters holds two addresses, one in the pool of each bridge, and keeps
them when it is built again.  Two blocks that name the same pool for a bridge of
the same name share its addresses: that is one network, such as the LAN of two
hypervisors, and its bridge must have the same name on both.  Pools that overlap
and are not the same, or the same pool under two bridge names, are refused,
because then one address would belong to two networks, or the database could
not tell on which bridge a guest holds it.  `network` stays: it says which
guests reach each other, which placement asks, and a pool does not say that.

These keys replaced `virbr_device`, `bridge_device`, `gateway`, `pool_cidr` and
`pool_addresses`.  A block that still names one of them cannot be built, and the
error says what to name instead.

`dhcp_nics` and `static_nics` are for libvirt.  A block for Linode, OpenStack
or SolusVM that names them cannot be built.  Linode can give a guest a VLAN or a
VPC interface, and Nova a port on each of several networks, so the lists could
name those one day.  This software asks for none of them yet.

#### A network of their own for the guests of a session

An installation whose guests build in a session of libvirt and need an address
that a recipe can put in a record has no bridge to the LAN.  Give its guests a
network of their own on the hypervisor, with the pool on that network:

```ini
[runner-hv]
libvirt_uri    = qemu+ssh://$user@hv1.test.test/session
network        = guests
resolvers      = 10.0.0.1
dhcp_nics      = virbr0
static_nics    = virbr1
ip_pool_virbr1 = 10.0.0.64/26
gateway_virbr1 = 10.0.0.1
prefix_virbr1  = 24
```

When the block is the block of a runner with an `account`, in the `hypervisors`
of the `trogrunner` recipe, `bin/provision` makes this network when it builds
the runner, and `bin/destroy` takes it away again.  It is named `USER-BRIDGE`,
such as `runner-virbr1`.  The account may join the bridges of the block of the
runner and no other, not the bridges of the block that makes the account.
`outside_steps` in `perldoc Provisioner::Recipe::trogrunner` has the rest.

For any other block, `bin/guest_network` makes the network of a static adapter
from the block.  The block of a session cannot define a network of the system
daemon, so `--via` names the block of an account on the system URI of the same
host, with sudo:

```
bin/guest_network --hypervisor runner-hv --nic virbr1 --via hv1 --dryrun
bin/guest_network --hypervisor runner-hv --nic virbr1 --via hv1
```

It defines the network `guests` with NAT on `virbr1`, at `10.0.0.1/24`, with no
DHCP, starts it, and starts it with the host.  Then it lets `$user` join
`virbr1` through qemu-bridge-helper.  It refuses a pool that is not inside the
network.  A second run changes nothing.  The `/24` is `prefix_virbr1`, the
prefix that each guest gets with its address, so the network and its guests
cannot disagree about it.  `--name` changes the name of the network.

`bin/preflight --hypervisor runner-hv` then asks whether each bridge of the two
lists is there, whether the first of `dhcp_nics` is the bridge of the `default`
network, whether each network that owns a bridge runs and starts with the host,
whether qemu-bridge-helper lets `$user` join each one, and whether each pool is
inside the network of its bridge, with its prefix, behind its gateway, and
outside its DHCP ranges.

libvirt lets a guest of a NAT network start a connection out, and refuses a new
connection in from outside the host.  So this machine still reaches the guest by
its lease on `virbr0`, and the guests of the network reach each other and the
hypervisor.  A machine elsewhere does not reach them.  When one must, define
the network with `<forward mode='route'/>` instead, by hand with `virsh
net-define`, and give the router of the network of the hypervisor a route to
`10.0.0.0/24` through the hypervisor.

## Upstream guests

A guest needs every other guest of this installation that one of its settings
names. `bin/provision` and `bin/new_config` read every setting of the domain:
its `_global`, with what it takes from `_base`, and each of its recipes. You do
not list what a guest needs anywhere else. A setting names a guest when its value
is one of these:

- A domain of this installation, such as `mirror: mirror.example.test`.
- That domain with a port, such as `logs.example.test:514`.
- A URL whose host is that domain, such as `http://mirror.example.test/ubuntu`.

An address, an email address, a `secret:` reference, a path and a host outside
this installation name nothing. So does a setting that names the domain itself.
In practice the settings that name guests are `mirror` in `_global`,
the `host` of `logshipper`, the `ldap_uri` of `sssd`, the `hosts` of
`backupdestination`, and the `via` of a bin in `ip_pool`. A new recipe whose
setting names a guest takes part with no extra code.

Before it builds anything, `bin/provision` prints each setting that names a
guest that it is about to build, for example:

```
web.example.test names logs.example.test in logshipper.host, so it is built after that guest when it can be, and uses it once it is up.
```

It names the guests that are up and that it leaves alone in one line, without
their settings.

`bin/provision` builds each of those guests first when no hypervisor has it,
and each guest that they name in turn, in order, and then the domain you asked
for. It leaves a guest that is up alone, unless you pass
`--rebuild-upstream-guests`. So one line puts the whole fleet behind a mirror,
and the mirror guest is built on the way to the first guest that needs it:

```yaml
_base:
    _global:
        mirror: mirror.example.test
```

The mirror guest names itself there too, and does not wait for itself.

Each of those settings is weak. A weak setting names a guest that a build can go
on without. A guest installs from the archive while the mirror is down, and queues its logs while the
collector is down. SSSD starts offline while the directory is down. A guest
writes the route to a bin through the address of its `via`, which the pool
gives, and the route works once that guest is up. A backup destination pulls
from its hosts at night, so it needs none of them to build. They are built
first all the same, and `--rebuild-upstream-guests` on the destination rebuilds
each of them. The schema of a recipe marks a weak field
with `'x-weak' => 1`. A setting that nothing marks is strong: a build waits for
the guest that it names.

A weak setting must also take effect on its own once the named guest comes up,
with no rebuild. rsyslog retries the collector, and SSSD goes online when the
directory answers. The mirror is the other kind: a guest uses it only while it
builds, so a guest built without it lost time and nothing else. That is what
makes a loop of weak settings safe to ignore: when every guest in it is up, the
loop has resolved itself, or cost a build some time. A setting that a guest
needs, and reads only when it is built, does not resolve, so leave it strong.

A guest that only writes down the address of another guest does not wait for
it at all, because the pool gives the address before the guest is built. A VPN
client writes the address of every guest into `/etc/hosts`, and a `pdns` guest
lets each domain whose zone it holds call its API from the address that it
knew. Neither is built after those guests. `bin/new_config` still asks before
one of them gets a new address, because the guests that wrote it down keep the
old one until each is built again.

So a loop of guests that name each other is ignored when one of its settings is
weak. The one line above and a `logshipper` in `_base` make such a loop: the
mirror ships its logs to the collector, and the collector installs from the
mirror. Both settings are weak, so `bin/provision` builds the mirror first and
then the collector. Of the guests in a loop, it builds first the one that the
others name most. That is usually the mirror, so that the others build from it.

A loop in which every setting is strong is refused, because no order builds
those guests. The message names each setting in the loop. Change one of them so
that it does not name the next guest.

A loop of that kind stops nothing when all of its guests are up, because
`bin/provision` leaves them as they are. So for the build of another guest,
`bin/provision` names the loop and asks whether to go on. The loop still stops
the next rebuild of one of its guests, and `--rebuild-upstream-guests` on
another guest. If there is no terminal to ask on, `bin/provision` refuses, as it
does for any loop.

A guest is placed only on the network of the guests it needs; see
[Networks](#networks). A guest that should run somewhere else, such as a cloud
with a collector of its own, needs a configuration of its own without those
settings. Its cache is the one that the block of its hypervisor names, so it
needs nothing for that:

```yaml
prod.example.test:
    logshipper:
        host: logs.provider.example
```

When a build fails, `bin/provision` offers to put that guest back to the
snapshot it took before rebuilding it. `--on-failure rollback` or `keep` answers
ahead of time, for a run with no terminal. A guest built for the first time has
no snapshot to go back to.

## Data directories

The `data` recipe rsyncs `from/<domain>` on this machine to `to/<domain>` on the
guest, and that path is what templates see as `data_dir`. With the example
above, `/opt/client-data/tickle.test.test` here arrives at
`/opt/hosts/tickle.test.test` on the guest.

The guest fetches it from here directly. It used to be shipped to the
hypervisor first so the guest could pull it from there, which meant a domain's
data crossed the network twice per provision and the guest's private key lived
on the hypervisor; neither is true now. What that costs is a requirement: a
guest has to be able to reach this machine, and `bin/preflight` says whether it
can.

It is also where `remote_files` puts what it salvages off an existing guest, so
the data directory is both what you restore from and what a backup tars up.

The salvage mirrors the guest. If the guest no longer has a file, the file
leaves the data directory too, and is not lost: it moves to
`salvage-deleted/<UTC time>/` in the domain directory, at the same relative
path. Without that, a file that an update of the guest removed comes back on
every guest built from the salvage. Nothing removes `salvage-deleted/`. If
you need the space, look in it and empty it.

## Recipes that pull in other recipes

Most recipes that need another one configure it themselves, so asking for the
application is usually enough:

```yaml
    tpsgi:
```

That gets an `nginxproxy` with vhosts on 80 and 443, because that is what a
proxied application almost always wants. Say it yourself when it is not:

```yaml
    tpsgi:
        nginxproxy:
            vhosts:
                8080:
                    proxy_uri: /foo/whatever.sock
                    nocache_prefix: "/secure"
                    static_dir: "www/static"
                    ssl: true
```

Configuring a dependency explicitly replaces the default for it rather than
adding to it. Dependencies of dependencies work, and several recipes can layer
onto one shared dependency -- `tcms` builds on `tpsgi` and adds to the same
vhost.

Where two of them ask for the same field and disagree, the recipe being depended
on decides, and **dies** if it has no rule for that field: two applications both
claiming a domain's 443 vhost is a misconfiguration rather than something to
settle by merge order. `ufw` is the exception that has a rule -- two recipes
listening on one port both get the higher of their rate limits. See
`Provisioner::Recipe::resolve_conflict`.

Some recipes cannot be on one guest, because each of them claims a name that
only one recipe can have. Each recipe that installs an nginx vhost lists the
names that its vhost answers for, and nginx serves a name from one vhost only.
So two recipes whose vhosts serve the domain itself, such as `nginxproxy` and
`nginxdirindex`, cannot be on one guest. `new_config` stops with this message:

```
nginx: invalid configuration: multiple recipes configured to serve $domain
```

The same is true for any other name that two vhosts list. "The names that each
vhost answers for" in `perldoc Provisioner::Recipe::nginx` has the rule.

## Known gaps

One, carried over from the old documentation and still true:

* A few recipes -- `mail` most of all -- were not idempotent the way the global
  fragment mechanism wants, because the software they configure has no `conf.d`
  directory and the config file had to be edited rather than added to. The
  `configd` recipe closes most of this: postfix, opendkim, opendmarc and redis
  now get a fragment directory each, so `mail` and `redis` write a file named
  for the domain instead of rewriting the service's config. What is left is the
  settings that genuinely cannot have two values -- postfix's TLS certificate
  and opendmarc's `AuthservID` -- and the postfix map files,
  which are still one per guest written by whichever domain provisioned last.
  Those are visible now (`configd status postfix` lists the fragments and who
  wrote them) rather than silent.

## Writing a recipe

`perldoc Provisioner::Recipe` -- it covers the makefile fragment contract, the
global and per-domain halves, generated files, salvaged files, tests, and the
conventions a recipe is expected to keep. [STYLE.md](../STYLE.md) covers how we
write the perl itself, and [APPROACH.md](APPROACH.md) the choices a recipe
should make.

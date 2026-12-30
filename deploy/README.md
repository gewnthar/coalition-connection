# Deployment units

Coalition Connection runs as rootless Podman Quadlet units in one pod, on AlmaLinux 10 with
SELinux enforcing, behind Cloudflare ([docs/architecture.md](../docs/architecture.md#deployment)).
This folder holds the units as they are written. The units need Podman 5.1 or later.
[docs/install.md](../docs/install.md) is the install guide, step by step; this page says why
each unit is the way it is.

| File | What it is | Installed at | systemd unit |
| --- | --- | --- | --- |
| `coalition-connection.pod` | The pod: the network its containers share, on pasta, publishing nginx's port 8443 alone | `~/.config/containers/systemd/` | `coalition-connection-pod.service` |
| `coalition-connection.container` | The server: serves web requests on its local socket only | `~/.config/containers/systemd/` | `coalition-connection.service` |
| `coalition-connection-migrate.container` | One-shot, before the server: migrates the schema as the database's owner and grants the app's role what it uses | `~/.config/containers/systemd/` | `coalition-connection-migrate.service` |
| `Containerfile` | The server's image: the ReleaseSafe binary on an empty base | - | - |
| `nginx.container` | nginx: ends TLS from Cloudflare, applies the Cloudflare rules, proxies to the app's local socket | `~/.config/containers/systemd/` | `nginx.service` |
| `coalition-connection-run.volume` | The directory the app makes its socket in, shared with nginx | `~/.config/containers/systemd/` | `coalition-connection-run-volume.service` |
| `nginx/nginx.conf` | nginx's config | `~/.config/coalition-connection/nginx/` | - |
| `postgres.container` | Postgres, on 127.0.0.1 inside the pod only | `~/.config/containers/systemd/` | `postgres.service` |
| `coalition-connection-postgres.volume` | Postgres's data | `~/.config/containers/systemd/` | `coalition-connection-postgres-volume.service` |
| `postgres/` | `app-role.sh`, which makes the owner's and the app's Postgres roles on a fresh data volume | `~/.config/coalition-connection/postgres/` | - |
| `valkey.container` | Valkey, on 127.0.0.1 inside the pod only | `~/.config/containers/systemd/` | `valkey.service` |
| `coalition-connection-valkey.volume` | Valkey's snapshots | `~/.config/containers/systemd/` | `coalition-connection-valkey-volume.service` |
| `valkey/` | Valkey's config (`valkey.conf`), its start script and its health check | `~/.config/coalition-connection/valkey/` | - |
| `coalition-connection-ranges@.service` | Root system unit: refreshes Cloudflare's ranges for nginx and firewalld | `/etc/systemd/system/` | `coalition-connection-ranges@<user>.service` |
| `coalition-connection-ranges@.timer` | Starts the refresh once a day | `/etc/systemd/system/` | `coalition-connection-ranges@<user>.timer` |
| `ranges-install.sh` | The refresh's root step: installs the checked files and reloads | `/usr/local/libexec/coalition-connection/ranges-install` | - |
| `mail/mail.conf` | A drop-in for the server's unit that mounts the mail service's API key, only with email on ([Email](#email)) | `~/.config/containers/systemd/coalition-connection.container.d/` | - |
| `backup.sh` | The nightly database backup: a dump only its owner can read, read back whole before it is kept, the newest 14 kept ([docs/install.md](../docs/install.md#backups)) | `~/.local/libexec/coalition-connection/` | - |
| `coalition-connection-backup.service`, `coalition-connection-backup.timer` | Run `backup.sh` as the service user once a night | `~/.config/systemd/user/` | `coalition-connection-backup.timer` |
| `restore.sh` | Restores a dump into an empty database, then runs the migrate unit ([docs/install.md](../docs/install.md#getting-the-data-back)) | - (run from this folder) | - |
| `check-host.sh` | Checks the host is ready before the units go in; changes nothing | - (run from this folder) | - |
| `ci/` | Fixtures for CI only: never installed | - | - |

The units and nginx's config are under the service user's home; the refresh's three files are the
host's, owned by root. Beside `nginx.conf` go `site-hosts.map`, one
`<host> 1;` line for each name the site answers to (a request naming any other host is
closed unanswered), and a `cloudflare/` folder with three files:

- `real-ip.conf`: a `set_real_ip_from <range>;` line for each of Cloudflare's published
  ranges.
- `ranges.geo`: a `<range> 1;` line for each of the same ranges, for the peer check.
- `origin-pull-ca.pem`: the certificate authority that signed the client certificate
  uploaded to Cloudflare for this zone (Authenticated Origin Pulls with your own
  certificate). Never Cloudflare's shared origin-pull CA: every Cloudflare zone's requests
  carry that one, so anyone could point a zone of their own at the origin.

The two range files must list the same ranges, so neither is written by hand:
`coalition-connection-ranges` writes both from Cloudflare's two published lists (see
[The Cloudflare ranges](#the-cloudflare-ranges)). The origin certificate and its key are
Podman secrets, `coalition-connection-origin-cert` and `coalition-connection-origin-key`,
mounted readable by nginx's user alone.

## Postgres and Valkey

Both run the images' own unprivileged users, 999, with read-only roots and no
capabilities, and listen on 127.0.0.1 inside the pod: the pod publishes nginx's port alone,
so nothing outside the pod reaches either. Each keeps its data on a named volume of its
own, labeled `:Z`, and each reads its password from a Podman secret readable by its user
alone. Make the four secrets before the first start, from long random passwords of
letters and digits only (Valkey refuses any other, and one shorter than 32 characters):

```sh
openssl rand -hex 32 > postgres-password
openssl rand -hex 32 > postgres-owner-password
openssl rand -hex 32 > postgres-app-password
openssl rand -hex 32 > valkey-password
podman secret create coalition-connection-postgres-password postgres-password
podman secret create coalition-connection-postgres-owner-password postgres-owner-password
podman secret create coalition-connection-postgres-app-password postgres-app-password
podman secret create coalition-connection-valkey-password valkey-password
shred -u postgres-password postgres-owner-password postgres-app-password valkey-password
```

Postgres has three passwords:

| Secret | Whose | Mounted for |
| --- | --- | --- |
| `coalition-connection-postgres-password` | `coalition`, the superuser: backups, upgrades and anything else an admin does | Postgres alone |
| `coalition-connection-postgres-owner-password` | `coalition_owner`, which owns the database and every table in it | Postgres (read on the first start) and the migrate unit |
| `coalition-connection-postgres-app-password` | `coalition_app`, the app's own role | Postgres (read on the first start) and the app |

On its first start Postgres makes the `coalition` superuser and the `coalition` database,
then runs `postgres/app-role.sh`, which makes `coalition_owner` and `coalition_app` and
gives the database to the owner. Neither role is a superuser, and neither can create
databases or roles, replicate or bypass row security; only a superuser may connect to the
`postgres` and `template1` databases. Postgres asks for the password on every connection,
its local socket's too.

Each time the server's unit starts, the migrate unit runs first: `coalition-connection migrate` from the
app's image as `coalition_owner`, which brings the schema to the image's version, then grants
`coalition_app` what the app uses. That is SELECT, INSERT, UPDATE and DELETE on every
table, but only SELECT and INSERT on `audit_log` and only SELECT on `schema_migrations`,
with the sequences and functions the tables use. `coalition_app` owns nothing and can
create nothing, so it can't change or remove an audit log entry, nor switch off the
triggers that keep the log append-only. The server's unit requires the migrate unit and
starts after it. The server itself only checks: it waits up to a minute for exactly its
own schema version, and refuses to start, naming why, when its role owns `audit_log` or
may update, delete or truncate it. Its container never gets the owner's password.

The script runs only while the data volume is empty.

### Moving a database from 0.1.0

A database the 0.1.0 release made has `coalition_app` owning the database and every table,
and the server migrated it itself. Stop the app, make the owner's secret as above, put the
new `postgres/app-role.sh` and both units in place, including the new
`postgres.container`, which mounts the owner's secret. Reload systemd and restart Postgres,
then, as the superuser, make the owner's role with its password, and hand it the database
and everything `coalition_app` owns:

```sh
systemctl --user stop coalition-connection.service
systemctl --user daemon-reload
systemctl --user restart postgres.service
podman exec -i coalition-connection-postgres sh -c \
    'PGPASSWORD=$(cat /run/secrets/postgres-password) exec psql -v ON_ERROR_STOP=1 -X -h 127.0.0.1 \
    -U coalition -d coalition --set=owner_password_file=/run/secrets/postgres-owner-password' <<'SQL'
SET log_min_error_statement = panic;
SET log_statement = 'none';
\set owner_password `cat :'owner_password_file'`
CREATE ROLE coalition_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
    PASSWORD :'owner_password';
\unset owner_password
ALTER DATABASE coalition OWNER TO coalition_owner;
REASSIGN OWNED BY coalition_app TO coalition_owner;
REVOKE CREATE, TEMPORARY ON DATABASE coalition FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SQL
systemctl --user start coalition-connection.service
```

Starting the app starts the migrate unit first, which migrates and grants. A volume made
before `app-role.sh` existed has no `coalition_app` either: make it first, as the
superuser, with `CREATE ROLE coalition_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE
NOREPLICATION NOBYPASSRLS PASSWORD :'app_password'`, reading the password from its secret
the same way, in a session with the same two `SET` lines first so a failure never logs
the password, and hand any table the superuser made to `coalition_owner` with
`ALTER TABLE ... OWNER TO coalition_owner`.

Valkey's default user is off; the
app signs in as the ACL user `coalition`, which may run only what the app and the health
check send (`HELLO`, `AUTH`, `PING`, `GET`, `SET` and `DEL`), only on the app's keys
(`login:*` and `session:*`), and on no pub/sub channel. CI's `deploy-check` job starts
the pinned image with `valkey/start.sh` and checks that those work and others are refused. `valkey/start.sh` gives Valkey its config on standard input, so the password is never
in a file or on a command line.

Both report healthy only once they answer (`pg_isready` on 127.0.0.1, and a signed-in
`PING`), and systemd counts their units started only then. The app's unit requires both
and starts after them, so it never starts before they answer, and on a stop systemd stops
it first, while both are still up for its drain. The migrate unit requires Postgres and
starts after it too.

## Checking the host

Before installing the units, run the host check as root from this folder, naming the
service user:

```sh
sh check-host.sh <user>
```

It changes none of the host's setup, and checks that SELinux is enforcing now and at the
next boot (the config file, and no kernel booting with `selinux=0` or `enforcing=0`),
Podman is 5.1 or later, pasta is installed (Podman's package requires the passt its
release works with), firewalld is running, the service user exists and
lingers with at least 10001 subordinate user and group ids, firewalld forwards port 443 from
Cloudflare's IPv4 ipset to port 8443 ([The web port](#the-web-port)) while that zone opens
8443 to no one by port or by service, and every Podman secret the
units' `Secret=` lines name exists for that user. Each failure prints what is wrong and the
command that fixes it; none of them turns SELinux off. It exits 1 if any check failed, 2 on a usage error and 0
when all passed. It asks Podman for the secrets as the service user, which may start that
user's rootless pause process, as any Podman command does. A second argument names another folder holding the units, such as the
user's `~/.config/containers/systemd`. CI's SELinux smoke test runs it in the VM before
the units start, for a user short of subordinate ids and without linger (it must fail on
those), for the service user before its secrets exist (it must fail on exactly those) and
once they and the forward exist (it must pass).

## Users

The app runs as user and group 10001, a number no image in the pod uses for its own users,
so no other container's process runs as the owner of the app's socket. nginx runs as the
official image's unprivileged `nginx` user, 101, which the app's config names as
`proxy_user`: the app closes any connection from another user. nginx also joins group
10001, the app's group, so it may connect to the app's socket; the socket's directory
belongs to the app's user and group and nginx mounts it read-only. These IDs mean the same
in every container only because the pod's containers share one user namespace, so no unit
of the pod may set `UserNS=` on its own.

## The server

Build the binary, then the image from the binary's folder alone, as the service user:

```sh
zig build --release=safe
podman build -f deploy/Containerfile -t localhost/coalition-connection:latest zig-out/bin
```

The image holds the static binary and nothing else, and runs as the app's user and group,
10001. Its config goes in `~/.config/coalition-connection/app/config.zon`, owned by the
service user and naming nginx's user, 101, as `proxy_user`
([docs/config.example.zon](../docs/config.example.zon) has every field). The unit mounts
the app role's Postgres password and the Valkey password ([Postgres and Valkey](#postgres-and-valkey) makes them)
and the EVE client secret as Podman secrets, readable by the app's user alone, so make the
EVE client secret too before the first start:

```sh
podman secret create coalition-connection-eve-client-secret <file>
```

The unit mounts the token key file the same way: the key pilots' stored tokens are
encrypted with. It is binary, a key ID byte and 32 random bytes. Back it up offline, never
beside the database's dumps: without it no stored token opens.

```sh
{ printf '\001'; openssl rand 32; } > token-key
podman secret create coalition-connection-token-key token-key
# Once token-key is in the offline backup:
shred -u token-key
```

On its first start the app writes the key's check value to the database; every later
start checks the key file against it and against the keys stored tokens use, and stops,
naming why, when they disagree.

The config names the EVE application's client ID and its callback URL, exactly as
registered on EVE's developer site: `https://<your site>/sso/callback`, and Postgres's
port on the pod's loopback, 5432 unless Postgres runs elsewhere. The app reads the client
secret and the Valkey and Postgres passwords from the files the unit mounts at startup,
and stops there, naming the file, when one is missing, readable by others or malformed.
Before it serves, it checks the database's schema, which the migrate unit brought up
([Postgres and Valkey](#postgres-and-valkey)): it waits up to a minute for exactly its own
version, and stops, naming why, when the schema is newer than the binary's, still older
after that minute, or Postgres can't be reached. The image
holds no CA bundle, and SELinux refuses containers the host's own, so each start of the
unit copies the host's (`/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem`, kept by the
`ca-certificates` package) into the config's directory, where the app reads it to check
EVE's certificates; `check-host.sh` checks the host has one.

The unit keeps Podman's default seccomp profile, and the host keeps its io_uring setting.
Where either refuses io_uring (AlmaLinux 10 does by default), the server logs one line
saying so and serves on epoll. A stop drains every connection, which takes up to 281 s
with the default timeouts and the login's 90 s waits, so Podman waits 300 s before killing
it and systemd waits longer. On a shutdown, though, the service user's whole systemd instance
(`user@<uid>.service`) is stopped within its own timeout, 120 s by default, which cuts a
long drain short; a root drop-in raising that unit's `TimeoutStopSec=` above 330 s keeps
it whole. nginx starts after the app, so when both stop together, as on a shutdown,
systemd stops nginx first and nothing new arrives while the app drains; stopping or
restarting the app alone leaves nginx running, answering with errors until it is back.

CI builds the image, checks it holds only the binary, and starts it as the unit runs it
under Docker's default seccomp profile (`ci/check-image.sh`): it must log the epoll
fallback, answer nginx's user on its socket, refuse the connect to a user outside its
group, and stop with 0. It also runs Quadlet's dry run on the unit.

## Email

Email is off in the default install: nothing is queued, no page offers it, and the unit
needs no mail secret. The app sends mail only through Brevo's HTTPS API, at most 300 a day
unless the config says otherwise (Brevo's free plan). To turn it on, as the service user:

1. Make a Brevo account, verify the sender's address (or its domain) there, and create an
   API key for its transactional email API.
2. Store the key as a Podman secret, and install the drop-in that mounts it:

   ```sh
   # Paste the key at the prompt: it is not echoed, nor kept in the shell's history.
   IFS= read -rs key && printf '%s' "$key" | podman secret create coalition-connection-mail-api-key - && unset key
   mkdir -p ~/.config/containers/systemd/coalition-connection.container.d
   cp deploy/mail/mail.conf ~/.config/containers/systemd/coalition-connection.container.d/
   ```

3. Add the mail fields to the config ([docs/config.example.zon](../docs/config.example.zon)
   shows them): `mail_service = "brevo"`, the sender's address and name, the key's file,
   `/run/secrets/mail-api-key`, and, if your plan allows more, `mail_daily_max`.
4. `systemctl --user daemon-reload`, then restart `coalition-connection.service`.

`check-host.sh` checks the secret exists once the drop-in is beside the units. The app
stops at startup, naming why, when the key file is missing, readable by others or not a
key. When Brevo refuses the key, the app logs it and pauses sending for an hour; queued
messages wait and are given up a day after they were queued.

## The SELinux smoke test

CI's `selinux-smoke` job boots a throwaway AlmaLinux 10 VM under KVM, from the cloud image
the workflow pins by SHA-256, and runs `ci/selinux-smoke.sh` in it as root. The script
makes a service user, loads ipsets of documentation ranges, sets up the forward as
[The web port](#the-web-port) does, and starts the pod's units as that user with SELinux
enforcing. A request to port 443 from an address inside the ranges must get the app's page;
one to port 443 from outside them, and one straight to 8443, firewalld must refuse; and one
from outside, with 8443 opened to it alone, nginx must close unanswered. It fails on
any SELinux denial, and then proves that check can fail with a container reading a file
that has no `:Z` label. It also checks that Postgres and Valkey were healthy before the
app started, take their passwords on 127.0.0.1 inside the pod, refuse a client without
one, and can't be reached from the host ([docs/architecture.md](../docs/architecture.md#how-deployment-is-tested)).
To move to a newer AlmaLinux image, put its URL and the SHA-256 from that folder's
`CHECKSUM` file in the job's `env`.

## Bumping nginx

`nginx.container` pins the official image's stable release by digest, so the image can't
change under the unit. To move to a newer stable release, put the digest of the new
`docker.io/library/nginx:stable` in its `Image=` line (`podman image inspect` or
`docker buildx imagetools inspect` shows it) and open a pull request. CI's `deploy-check`
job pulls the pinned image and checks that it is a stable release (an even minor version)
at 1.30.9 or later; runs `nginx -t` in it with the unit's user, groups, capabilities,
read-only root and file modes; checks the config's rules (`ci/check-nginx.sh`); and runs
Quadlet's dry run on the units. It also prints the digest the stable tag names that day.

## Bumping Postgres and Valkey

`postgres.container` pins the official Postgres image's major release 18, and
`valkey.container` the Valkey project's image, major release 9, each by digest. To take a
newer patch release, put the digest of the new `docker.io/library/postgres:18` or
`docker.io/valkey/valkey:9` in the unit's `Image=` line and open a pull request. CI's
`deploy-check` job pulls each pinned image, checks its major release and that its user is
999, checks that Valkey is release 9.1.5 or later, and prints the digest each tag names
that day.

## Bumping by tag first

Without a registry at hand, a bump to any of the three images can set the new release's
tag in the unit's `Image=` line first (`docker.io/valkey/valkey:9.1.5`, say). CI's
`deploy-check` job prints what each unit's own `Image=` names, then fails, since the pin
isn't a digest yet; a second commit on the same pull request pins the digest it printed. A new major release of Postgres needs
its data upgraded first, so it is a change of its own, never a bump.

## The Cloudflare ranges

`coalition-connection-ranges`, built and installed with the server (`zig build`), turns
Cloudflare's two published lists into every file that holds the ranges, so nginx's
real-IP rules, its peer check and firewalld's ipsets come from one list:

```sh
curl -fsS --proto '=https' -o ips-v4 https://www.cloudflare.com/ips-v4
curl -fsS --proto '=https' -o ips-v6 https://www.cloudflare.com/ips-v6
coalition-connection-ranges ips-v4 ips-v6 <output directory>
```

It writes four files into the output directory:

| File | For |
| --- | --- |
| `real-ip.conf` | nginx: a `set_real_ip_from` line per range |
| `ranges.geo` | nginx: a `<range> 1;` line per range, for the peer check |
| `cloudflare-ipv4.xml` | firewalld: the `cloudflare-ipv4` ipset (`hash:net`, `inet`) |
| `cloudflare-ipv6.xml` | firewalld: the `cloudflare-ipv6` ipset (`hash:net`, `inet6`) |

Both lists are checked whole before anything is written. Each line must be one range,
with no address bits set past its prefix, no IPv6 range in the IPv4 list or the other way
round, no two ranges that overlap, none wider than a /12 (IPv4) or a /24 (IPv6), and none
touching a special-purpose block (private, loopback, link-local, multicast, IPv4-mapped,
NAT64, Teredo or 6to4 space). A refused list leaves the files already there as they were,
and the command exits 1 naming the file and the line. A download cut short at the end of a
line still parses, so run the command only when `curl -f` reports success, as above. Each
file is written under a temporary name in the same directory and renamed into place once
all four are written; a run takes an exclusive lock on the directory, and a second run at
the same time exits 1 with `OutputBusy`.

`ci/ips-v4` and `ci/ips-v6` hold documentation ranges (RFC 5737 and RFC 3849) in place of
Cloudflare's; `ci/real-ip.conf`, `ci/ranges.geo` and the two ipset files are what the
command writes from them, and `zig build test` fails if they differ. CI runs `nginx -t` on
the two nginx files; the ipset files are checked only against those fixtures.

### Refreshing the ranges

Cloudflare changes its ranges now and then, so a root system timer fetches them once a
day (`coalition-connection-ranges@<user>.timer`, where `<user>` is the service user). Root
is kept to the install:

1. As a dynamic user in a sandbox, curl downloads both lists over HTTPS and
   `coalition-connection-ranges` (installed at `/usr/local/bin/`) checks them and writes
   the four files into its state directory. A failed download or a refused list stops the
   run there, and the files in use stay as they were.
2. `ranges-install` runs as root and trusts nothing the sandboxed step left. It refuses to
   go on while any process of that step is still running, then runs
   `coalition-connection-ranges --check`, which reads the four files without following
   links, requires each to be exactly what the ranges in the ipset files generate, and
   copies them into a directory of root's own under `/run`; only those copies are
   installed. The check runs as root on bytes the sandbox wrote, so it reads them only
   through the same bounded parser, with no allocation, and refuses the directory while a
   generator still holds its lock. It never opens a path in the service user's home: it hands the nginx files
   over in that directory, and everything in the home runs as the service user. When the files differ from those in use, each is
   written beside the file it replaces, with that file's mode and SELinux label, so
   nginx's container can still read it. The ipsets go into `/etc/firewalld/ipsets/` and
   must pass `firewall-cmd --check-config`; the nginx files go in and must pass `nginx -t`
   in the running container. Then firewalld and the service user's nginx reload
   (`ReloadSignal=SIGHUP` in `nginx.container`). If any of this fails, every old file is
   put back, so nothing new stays installed.

The nginx files must already exist for a refresh to replace them, so set them up once by
hand, running `coalition-connection-ranges` on the two lists as above. Then install and
start the timer:

```
install -D -m 0755 ranges-install.sh /usr/local/libexec/coalition-connection/ranges-install
install -m 0644 coalition-connection-ranges@.service coalition-connection-ranges@.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now coalition-connection-ranges@<user>.timer
```

`systemctl start coalition-connection-ranges@<user>.service` runs a refresh at once, and
`journalctl -u coalition-connection-ranges@<user>.service` shows what it did.

## The web port

Rootless Podman can't publish a port below 1024 without a system-wide setting, so the pod
publishes nginx's port 8443 and firewalld forwards the public port 443 to it, only from
Cloudflare's ranges. The forward is a local redirect, so nginx still sees Cloudflare's
address as its peer, and no system-wide setting changes. The origin is IPv4 only: nginx
listens on IPv4 and the site has no AAAA record, so Cloudflare reaches it over IPv4 and
only the IPv4 ipset is forwarded. 8443 itself stays closed in the zone Cloudflare's
traffic arrives in, and `check-host.sh` fails, naming the zone, if it is opened there by
port or by a service; from loopback, or an interface in another zone that lets it through,
nginx's own range check is the only guard.

The forward names the IPv4 ipset, so set it up once the first refresh has loaded it, as
root, in the zone of the interface the default route leaves by (`public` here):

```sh
firewall-cmd --permanent --zone=public --add-rich-rule='rule family="ipv4" source ipset="cloudflare-ipv4" forward-port port="443" protocol="tcp" to-port="8443"'
firewall-cmd --reload
```

Each refresh then changes only the ipset's entries, and the forward follows them. The host
check fails until the rule is in that zone, both now and in the permanent config.

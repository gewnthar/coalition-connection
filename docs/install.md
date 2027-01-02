# Installing Coalition Connection

This page takes you from a clean AlmaLinux 10 server to a working site, in the order the
steps are done, and shows how to get the data back after losing the server. It assumes you
know Linux, not this project. [deploy/README.md](../deploy/README.md) says why each unit
is the way it is; this page doesn't repeat it.

Coalition Connection is a hobby project, vibe coded for fun and testing. Read the code
before you trust it with your coalition's data.

Commands marked **root** run as root (or through `sudo`); the rest run as the service user,
`coalition` here. Replace `auth.example.org` with your site's name throughout.

## 1. What you need first

- **A server**: AlmaLinux 10 on x86_64, with a public IPv4 address, SELinux enforcing (the
  default) and SSH access as an admin. 2 GB of memory and 20 GB of disk are enough to
  start; the database and its backups grow with your members.
- **A domain on Cloudflare**: the site's name (`auth.example.org`) must be in a zone that
  Cloudflare serves, on any plan. The origin only ever talks to Cloudflare.
- **An EVE developer application**, made at <https://developers.eveonline.com> with
  "Authentication & API Access", the callback URL `https://auth.example.org/sso/callback`,
  and every scope in this list ticked. Each is for one of the features a member can choose;
  a scope that isn't ticked makes the login of anyone choosing its feature fail.

<!-- scopes: begin -->
| Scope | Feature |
| --- | --- |
| `esi-skills.read_skills.v1` | My characters |
| `esi-skills.read_skillqueue.v1` | My characters |
| `esi-location.read_location.v1` | My characters |
| `esi-location.read_ship_type.v1` | My characters |
| `esi-wallet.read_character_wallet.v1` | My characters |
| `esi-location.read_online.v1` | Last time in game |
| `esi-assets.read_assets.v1` | Inventory |
| `esi-characters.read_blueprints.v1` | Inventory |
| `esi-universe.read_structures.v1` | Inventory |
| `esi-planets.manage_planets.v1` | Planets |
| `esi-contracts.read_character_contracts.v1` | Contracts |
| `esi-contracts.read_corporation_contracts.v1` | Contracts |
| `esi-corporations.read_projects.v1` | Corporation projects |
| `esi-industry.read_character_jobs.v1` | Industry jobs |
| `esi-structures.read_character.v1` | Mercenary dens |
| `esi-activities.read_character.v1` | Mercenary dens |
| `esi-fleets.read_fleet.v1` | Fleet participation |
<!-- scopes: end -->

`zig build test` fails when this list and `src/sso/scopes.zig` differ. Keep the
application's client ID and secret at hand for step 4.

## 2. The host and the service user

**root**: install what the steps use, start firewalld, and check SELinux is enforcing:

```sh
dnf install -y podman git firewalld openssl curl tar xz jq rsync systemd-container
systemctl enable --now firewalld
getenforce    # must print Enforcing
```

**root**: make the service user, let its services run without a login, and check it has
subordinate IDs (useradd gives 65536; the pod needs at least 10001):

```sh
useradd --create-home coalition
loginctl enable-linger coalition
grep '^coalition:' /etc/subuid /etc/subgid
```

Every later step not marked root runs in a login of that user that reaches its systemd
instance: `machinectl shell coalition@` from root, or SSH as `coalition`. Plain `su` or
`sudo -u` doesn't reach it, and `systemctl --user` then fails.

## 3. The build

Get Zig 0.17.1 for x86_64 Linux from <https://ziglang.org/download/> and check its
signature as that page says. Then build the server and its image:

```sh
mkdir -p ~/.local/opt
tar -xJf zig-x86_64-linux-0.17.1.tar.xz -C ~/.local/opt
export PATH="$HOME/.local/opt/zig-x86_64-linux-0.17.1:$PATH"
git clone https://github.com/gewnthar/coalition-connection.git ~/coalition-connection
cd ~/coalition-connection
zig build --release=safe
podman build -f deploy/Containerfile -t localhost/coalition-connection:latest zig-out/bin
```

**root**: install the Cloudflare range tool the build made:

```sh
install -m 0755 /home/coalition/coalition-connection/zig-out/bin/coalition-connection-ranges /usr/local/bin/
```

## 4. The secrets

All of them are Podman secrets of the service user. The four database passwords
([Postgres and Valkey](../deploy/README.md#postgres-and-valkey) says whose each is):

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

The EVE application's secret, pasted at the prompt (not echoed, nor kept in the shell's
history):

```sh
IFS= read -rs secret && printf '%s' "$secret" | podman secret create coalition-connection-eve-client-secret - && unset secret
```

The token key, which pilots' stored tokens are encrypted with. Copy `token-key` somewhere
safe and offline, never beside the database's backups, before you shred it: a restore
needs it ([Getting the data back](#getting-the-data-back)).

```sh
{ printf '\001'; openssl rand 32; } > token-key
podman secret create coalition-connection-token-key token-key
# Once token-key is in the offline backup:
shred -u token-key
```

The origin certificate's two secrets come in step 7.

## 5. The config

```sh
mkdir -p ~/.config/coalition-connection/app
cp ~/coalition-connection/docs/config.example.zon ~/.config/coalition-connection/app/config.zon
```

Edit `config.zon`: set `eve_client_id` and `eve_callback_url` exactly as the EVE
application has them: nginx limits logins by address on `/login` and `/sso/callback`, so keep that
path. Leave the paths, `proxy_user = 101` and `postgres_port = 5432` as they
are: they are where the units mount things. [docs/config.example.zon](config.example.zon)
explains every field. The app refuses a config writable by anyone but its owner.

## 6. The units

```sh
cd ~/coalition-connection/deploy
mkdir -p ~/.config/containers/systemd ~/.config/coalition-connection/nginx/cloudflare \
    ~/.config/coalition-connection/valkey ~/.config/coalition-connection/postgres
cp coalition-connection.pod coalition-connection.container coalition-connection-migrate.container \
    nginx.container postgres.container valkey.container coalition-connection-run.volume \
    coalition-connection-postgres.volume coalition-connection-valkey.volume ~/.config/containers/systemd/
cp nginx/nginx.conf ~/.config/coalition-connection/nginx/
cp valkey/valkey.conf valkey/start.sh valkey/health.sh ~/.config/coalition-connection/valkey/
cp postgres/app-role.sh ~/.config/coalition-connection/postgres/
echo 'auth.example.org 1;' > ~/.config/coalition-connection/nginx/site-hosts.map
chmod -R u=rwX,go=rX ~/.config/coalition-connection
```

`site-hosts.map` lists each name the site answers to; nginx closes any request naming
another. The units pull their pinned images on the first start.

## 7. Cloudflare

In Cloudflare's dashboard, for the zone:

1. **DNS**: an `A` record for `auth.example.org` pointing at the server's IPv4 address,
   proxied (the orange cloud). No `AAAA` record: the origin is IPv4 only.
2. **SSL/TLS, Overview**: the mode **Full (strict)**.
3. **SSL/TLS, Origin Server**: create an origin certificate for `auth.example.org` and save
   the certificate and its key as `origin.crt` and `origin.key` on the server, then:

   ```sh
   podman secret create coalition-connection-origin-cert origin.crt
   podman secret create coalition-connection-origin-key origin.key
   shred -u origin.key && rm origin.crt
   ```

4. **Authenticated Origin Pulls with your own certificate**, so only your zone reaches the
   origin (never Cloudflare's shared certificate: see
   [deploy/README.md](../deploy/README.md#deployment-units)). Make a CA and a client
   certificate it signs, and give nginx the CA:

   ```sh
   openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=origin-pull-ca \
       -keyout ca.key -out origin-pull-ca.pem
   openssl req -newkey rsa:2048 -nodes -subj /CN=cloudflare-origin-pull \
       -keyout client.key -out client.csr
   openssl x509 -req -days 3650 -in client.csr -CA origin-pull-ca.pem -CAkey ca.key \
       -CAcreateserial -out client.crt
   cp origin-pull-ca.pem ~/.config/coalition-connection/nginx/cloudflare/
   ```

   Upload the client certificate and key as the zone's origin-pull certificate. Cloudflare
   takes it through its API, with a token allowed to edit the zone's SSL settings (pasted at
   the prompt) and the zone's ID from its overview page:

   ```sh
   jq -n --rawfile certificate client.crt --rawfile private_key client.key \
       '{certificate: $certificate, private_key: $private_key}' > aop.json
   IFS= read -rs token && printf 'header = "Authorization: Bearer %s"\n' "$token" |
       curl -K - -fsS -X POST -H 'Content-Type: application/json' --data @aop.json \
       "https://api.cloudflare.com/client/v4/zones/<zone id>/origin_tls_client_auth" && unset token
   shred -u client.key ca.key aop.json && rm client.csr
   ```

   Wait until the certificate shows as active, then turn on **Authenticated Origin Pulls**
   under SSL/TLS, Origin Server. Cloudflare's guide to "zone-level authenticated origin
   pulls" has the details.

5. **root**: load Cloudflare's ranges for nginx and firewalld, and forward the public port
   443 to the pod's 8443 from those ranges only ([The web port](../deploy/README.md#the-web-port)
   says why). `public` is the zone of the interface the default route leaves by
   (`firewall-cmd --get-active-zones`):

   ```sh
   mkdir -m 0700 /root/ranges && cd /root/ranges
   curl -fsS --proto '=https' -o ips-v4 https://www.cloudflare.com/ips-v4
   curl -fsS --proto '=https' -o ips-v6 https://www.cloudflare.com/ips-v6
   mkdir -m 0700 out && coalition-connection-ranges ips-v4 ips-v6 out
   install -o coalition -g coalition -m 0644 out/real-ip.conf out/ranges.geo \
       /home/coalition/.config/coalition-connection/nginx/cloudflare/
   install -m 0644 out/cloudflare-ipv4.xml out/cloudflare-ipv6.xml /etc/firewalld/ipsets/
   restorecon -R /etc/firewalld/ipsets /home/coalition/.config
   firewall-cmd --reload
   firewall-cmd --permanent --zone=public --add-rich-rule='rule family="ipv4" source ipset="cloudflare-ipv4" forward-port port="443" protocol="tcp" to-port="8443"'
   firewall-cmd --reload
   ```

## 8. The first start

**root**: check the host. It changes nothing, and names each problem with the command that
fixes it ([Checking the host](../deploy/README.md#checking-the-host)):

```sh
cd /home/coalition/coalition-connection/deploy && sh check-host.sh coalition
```

Then start everything. The migrate unit runs first and makes the schema:

```sh
systemctl --user daemon-reload
systemctl --user start coalition-connection.service nginx.service
```

**root**: install the daily refresh of Cloudflare's ranges, which needs nginx running
([Refreshing the ranges](../deploy/README.md#refreshing-the-ranges)):

```sh
cd /home/coalition/coalition-connection/deploy
install -D -m 0755 ranges-install.sh /usr/local/libexec/coalition-connection/ranges-install
install -m 0644 coalition-connection-ranges@.service coalition-connection-ranges@.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now coalition-connection-ranges@coalition.timer
```

Turn on the nightly backups ([Backups](#backups)):

```sh
install -D -m 0755 ~/coalition-connection/deploy/backup.sh ~/.local/libexec/coalition-connection/backup.sh
mkdir -p ~/.config/systemd/user
cp ~/coalition-connection/deploy/coalition-connection-backup.service \
    ~/coalition-connection/deploy/coalition-connection-backup.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --now coalition-connection-backup.timer
```

The pod's units start again at boot by themselves.

## 9. The first login and the first admin

Open `https://auth.example.org/`, log in with EVE and choose the features you want. Then
make yourself the first admin: find your character's ID, the number in its address on
<https://evewho.com> or <https://zkillboard.com>, put it in `config.zon` as
`.first_admins = "2112625428",` (several are separated by commas, at most 16), and restart
the app:

```sh
systemctl --user restart coalition-connection.service
```

Log in again and `/admin/` opens. A first admin holds every admin permission.

## 10. What to check

- `systemctl --user status coalition-connection.service nginx.service postgres.service valkey.service`
  shows all four active, and `systemctl --user list-timers` shows the backup timer.
- **root**: `systemctl list-timers 'coalition-connection-ranges@*'` shows the ranges timer.
- The site answers through Cloudflare, and the origin refuses everyone else: from another
  machine, `curl -sS https://auth.example.org/` returns the front page, while
  `curl -k --max-time 5 https://<server's IPv4 address>/` fails to connect.
- **root**: `ausearch -m AVC -ts today` finds no denial, and `getenforce` still prints
  Enforcing.
- `systemctl --user start coalition-connection-backup.service` leaves a dump in
  `~/backups`, and after the first night `ls -l ~/backups` shows one from that night.

## 11. When a step fails

| What you see | Where to look |
| --- | --- |
| A unit didn't start | `journalctl --user -u <unit> -n 50`. The app names the file or step that stopped it: a secret missing or readable by others, the config, Postgres not answering. |
| The migrate unit failed | `journalctl --user -u coalition-connection-migrate.service`; a schema newer than the image means the image is older than the database. |
| The host check fails | It prints the command that fixes each problem. Never turn SELinux off to get past one. |
| An SELinux denial | **root**: `ausearch -m AVC -ts recent`. A file copied in by hand may lack its label: `restorecon -R /home/coalition/.config`. |
| Cloudflare's error 521 or 522 | The forward or the ipset: **root** `firewall-cmd --zone=public --list-rich-rules` and `firewall-cmd --ipset=cloudflare-ipv4 --get-entries`. |
| Cloudflare's error 525 or 526 | The origin certificate (Full (strict) needs Cloudflare's origin certificate for this name) or the origin-pull CA in `nginx/cloudflare/`; `journalctl --user -u nginx.service`. |
| The login fails at EVE | The callback URL or the scopes in the EVE application differ from `config.zon` and the list in step 1. |
| No new dump in `~/backups` | `systemctl --user status coalition-connection-backup.service` and `journalctl --user -u coalition-connection-backup.service`: backup.sh names what failed and keeps nothing half written. |
| `systemctl --user` can't connect | The login doesn't reach the user's systemd: use `machinectl shell coalition@` (step 2). |

## 12. Email (optional)

The site works without email, and nothing offers it until you turn it on. To send through
Brevo, follow [Email](../deploy/README.md#email) in deploy/README.md: a Brevo account, its
API key as a Podman secret, the drop-in, and the mail fields in `config.zon`.

To send from your own domain, authenticate it in Brevo (Senders, domains and dedicated
IPs, then Domains) and add the DNS records that page shows in Cloudflare, DNS only (the grey
cloud): Brevo's verification `TXT` record, its DKIM records, and a DMARC `TXT` record at
`_dmarc`, such as `v=DMARC1; p=none;` to start.

## Upgrades

Back up, pull, build, restart; the migrate unit brings the schema up before the app starts:

```sh
systemctl --user start coalition-connection-backup.service
cd ~/coalition-connection && git pull
zig build --release=safe
podman build -f deploy/Containerfile -t localhost/coalition-connection:latest zig-out/bin
install -m 0755 deploy/backup.sh ~/.local/libexec/coalition-connection/backup.sh
systemctl --user restart coalition-connection.service
```

When a release changes the units or the range tool, its notes say what to copy again.

## Backups

`coalition-connection-backup.timer` runs `deploy/backup.sh` every night: it dumps the whole
database in pg_dump's custom format into `~/backups/coalition-<UTC time>.dump`, readable by
the service user alone, reads the dump back to its end before giving it that name, and keeps
the newest 14, removing only its own older dumps. `backup.sh <directory> <keep>` runs it by
hand with another directory or count.

**A backup on the same server doesn't survive losing the server.** Copy the dumps somewhere
else. One way, from another machine you trust, run daily:

```sh
rsync -a --exclude '.partial-*' coalition@auth-server:backups/ /srv/coalition-backups/
```

Encrypted off-site backups are planned for later. The dumps hold everything the site keeps,
pilots' tokens encrypted, so keep the copies as private as the server.

The token key isn't in the dumps, and must not be kept with them: it is the offline copy
you made in step 4. Without it the data comes back, but no stored token opens, so every
pilot has to log in and grant access again.

## Getting the data back

On a new server, follow steps 1 to 7 with new passwords, but put back the **old token key**
from its offline copy in step 4 instead of making a new one. Then, in place of step 8's
start, start Postgres alone on its empty volume and restore the newest dump:

```sh
systemctl --user daemon-reload
systemctl --user start postgres.service
sh ~/coalition-connection/deploy/restore.sh /path/to/coalition-20260101T032000Z.dump
systemctl --user start coalition-connection.service nginx.service
```

`restore.sh` reads the dump to its end first and refuses one that is cut short, refuses a
database that already holds tables, makes the database roles if they are missing, restores
in one transaction and then runs the migrate unit, which brings the schema up to the
image's version. Carry on with the rest of step 8 and check the site as in step 10.

To restore over a broken database on the same server, stop the app, remove the data volume
and start again from an empty one:

```sh
systemctl --user stop nginx.service coalition-connection.service postgres.service
podman volume rm coalition-connection-postgres
systemctl --user restart coalition-connection-postgres-volume.service
systemctl --user start postgres.service
sh ~/coalition-connection/deploy/restore.sh ~/backups/<newest dump>
systemctl --user start coalition-connection.service nginx.service
```

Removing the volume deletes the database: be sure the dump is good first.

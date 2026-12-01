# Deployment units

Coalition Connection runs as rootless Podman Quadlet units in one pod, on AlmaLinux 10 with
SELinux enforcing, behind Cloudflare ([docs/architecture.md](../docs/architecture.md#deployment)).
This folder holds the units as they are written; the pod and the app's own unit come in
later slices. The units need Podman 5.1 or later.

| File | What it is | Installed at | systemd unit |
| --- | --- | --- | --- |
| `nginx.container` | nginx: ends TLS from Cloudflare, applies the Cloudflare rules, proxies to the app's local socket | `~/.config/containers/systemd/` | `nginx.service` |
| `coalition-connection-run.volume` | The directory the app makes its socket in, shared with nginx | `~/.config/containers/systemd/` | `coalition-connection-run-volume.service` |
| `nginx/nginx.conf` | nginx's config | `~/.config/coalition-connection/nginx/` | - |
| `coalition-connection-ranges@.service` | Root system unit: refreshes Cloudflare's ranges for nginx and firewalld | `/etc/systemd/system/` | `coalition-connection-ranges@<user>.service` |
| `coalition-connection-ranges@.timer` | Starts the refresh once a day | `/etc/systemd/system/` | `coalition-connection-ranges@<user>.timer` |
| `ranges-install.sh` | The refresh's root step: installs the checked files and reloads | `/usr/local/libexec/coalition-connection/ranges-install` | - |
| `ci/` | Fixtures for CI only: never installed | - | - |

The first three rows are under the service user's home; the refresh's three files are the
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

## Users

nginx runs as the official image's unprivileged `nginx` user, 101, which the app's config
names as `proxy_user`: the app closes any connection from another user. nginx also joins
group 10001, the app's group, so it may connect to the app's socket; the socket's
directory belongs to the app's user and group and nginx mounts it read-only. These IDs
mean the same in every container only because the pod's containers share one user
namespace, so no unit of the pod may set `UserNS=` on its own.

## Bumping nginx

`nginx.container` pins the official image's stable release by digest, so the image can't
change under the unit. To move to a newer stable release, put the digest of the new
`docker.io/library/nginx:stable` in its `Image=` line (`podman image inspect` or
`docker buildx imagetools inspect` shows it) and open a pull request. CI's `deploy-check`
job pulls the pinned image and checks that it is a stable release (an even minor version)
at 1.30.8 or later; runs `nginx -t` in it with the unit's user, groups, capabilities,
read-only root and file modes; checks the config's rules (`ci/check-nginx.sh`); and runs
Quadlet's dry run on the units. It also prints the digest the stable tag names that day.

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
2. `ranges-install` runs as root, but never opens a path in the service user's home: it
   hands the nginx files over in a directory of its own under `/run`, and everything in
   the home runs as the service user. When the files differ from those in use, each is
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

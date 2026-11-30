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
| `ci/` | Fixtures for CI only: never installed | - | - |

All paths are under the service user's home. Beside `nginx.conf` go `site-hosts.map`, one
`<host> 1;` line for each name the site answers to (a request naming any other host is
closed unanswered), and a `cloudflare/` folder with three files:

- `real-ip.conf`: a `set_real_ip_from <range>;` line for each of Cloudflare's published
  ranges.
- `ranges.geo`: a `<range> 1;` line for each of the same ranges, for the peer check.
- `origin-pull-ca.pem`: the certificate authority that signed the client certificate
  uploaded to Cloudflare for this zone (Authenticated Origin Pulls with your own
  certificate). Never Cloudflare's shared origin-pull CA: every Cloudflare zone's requests
  carry that one, so anyone could point a zone of their own at the origin.

The two range files must list the same ranges. A later slice writes both from one list of
Cloudflare's ranges; until then they are kept in step by hand. The origin certificate and
its key are Podman secrets, `coalition-connection-origin-cert` and
`coalition-connection-origin-key`, mounted readable by nginx's user alone.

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

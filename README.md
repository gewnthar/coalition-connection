# Coalition Connection

An open-source auth platform for EVE Online coalitions, written in Zig, meant to replace
Alliance Auth one day. It's a hobby project, vibe coded for fun and testing.

## Status

Not usable yet for a coalition. The project is before 1.0. The first release, 0.1.0, serves
a page through Cloudflare and nginx under SELinux and nothing more; its
[release notes](docs/releases/0.1.0.md) say what it does and its known limits. Between
releases, `main` is the next version with `-dev`; [docs/roadmap.md](docs/roadmap.md) has
the full release plan.

## Building and testing

You need exactly Zig 0.17.1, the latest stable release, which CI pins. Other versions aren't
supported. From the repository root:

```sh
zig build --release=safe                 # the server, in ReleaseSafe
zig fmt --check build.zig src fuzz sim   # formatting
zig build test                           # unit tests in Debug
zig build test --release=safe            # unit tests in ReleaseSafe
zig build fuzz --release=safe -Dseed=1   # seeded fuzzer
zig build sim --release=safe -Dseed=1    # seeded deterministic simulation
```

The first line installs the server as `zig-out/bin/coalition-connection`. It takes the
path of its config file, optionally preceded by `--io=epoll` (below), and [docs/config.example.zon](docs/config.example.zon)
is a working example. It serves on a local socket at the config's `socket_path`, whose
directory must be owned by you (or root), writable by nobody else, and carry no ACL. The
example's `/run/coalition-connection` is the service's, so once the first line has made
`zig-out/`, which git ignores, run the server on a private copy whose socket lives there.
The server accepts connections only from the config's `proxy_user`, nginx's user in
production, so the copy names you instead, letting your own requests through:

The config also names two secret files, the EVE client secret and the Valkey password
(letters and digits, at least 32), and the CA bundle the server checks EVE's certificates
against; the copy points them at files of your own and at your system's bundle (Debian's
path here; on RHEL it is /etc/pki/tls/certs/ca-bundle.crt). The secrets must be readable by you alone:

```sh
mkdir -m 700 zig-out/run
openssl rand -hex 32 > zig-out/run/eve-client-secret
openssl rand -hex 32 > zig-out/run/valkey-password
chmod 600 zig-out/run/eve-client-secret zig-out/run/valkey-password
sed -e "s|/run/coalition-connection/app.sock|$PWD/zig-out/run/app.sock|" \
    -e "s|\.proxy_user = 101,|.proxy_user = $(id -u),|" \
    -e "s|/run/secrets/|$PWD/zig-out/run/|" \
    -e "s|/etc/coalition-connection/app/ca-bundle.pem|/etc/ssl/certs/ca-certificates.crt|" \
    docs/config.example.zon > zig-out/config.zon
chmod 600 zig-out/config.zon
zig-out/bin/coalition-connection zig-out/config.zon
```

With no Valkey on 127.0.0.1:6379 taking that password, `/login` answers 503; everything
else is served as usual.

The path must be absolute and at most 107 bytes, so check out the repository somewhere with
a short path. The server prints its version once it is ready, then answers on the socket:
`curl --unix-socket zig-out/run/app.sock -H 'X-Real-IP: 127.0.0.1' http://localhost/`
gets the page. The header stands in for the client address nginx adds; without it the
server still answers, and logs that the request named no client address. Ctrl-C or SIGTERM
stops it: it closes idle connections, answers requests already arriving, and exits 0 once
every connection is closed. A stop waits at most about four minutes for a slow client
(the read and write timeouts, a login's wait and the retries after them), so a
supervisor's stop timeout should allow that long. A second Ctrl-C stops it at once.

The server runs on io_uring where the kernel allows it and on epoll where it doesn't:
RHEL 10 and AlmaLinux 10 switch io_uring off (`kernel.io_uring_disabled=2`), and container
seccomp profiles usually block it. On io_uring it logs nothing about it. When the kernel
refuses the ring it logs one line, `info: io: io_uring refused (io_uring_setup errno 1),
using epoll`, and serves the same way on epoll. To run on epoll where io_uring works, for a
test or by choice, put `--io=epoll` before the config path; it then logs `info: io: epoll,
chosen with --io=epoll`. Any other error setting up io_uring still stops the server. `zig
build test` starts the server once each way.

The config file must be owned by the user the server runs as or by root, and the server
refuses one that its group or others can write. A checkout made under a umask such as 002
leaves the example group-writable, hence the copy. `zig build test` starts the server on
its own 0600 copy of the example, in a directory of its own, asks it for the page and stops
it, so the tests don't depend on your umask.

It builds only for Linux. In the first block, the last three lines compile every target
in ReleaseSafe. A fuzz or simulation failure prints its seed, and the same `-Dseed`
replays it.
[CONTRIBUTING.md](CONTRIBUTING.md#running-the-checks) lists every check CI runs.

## Documentation

- [docs/install.md](docs/install.md): installing the site on a server, backups, and getting
  the data back.
- [docs/architecture.md](docs/architecture.md): the components, the rules every one of them
  follows, and how each is tested.
- [docs/roadmap.md](docs/roadmap.md): the release plan and the work each release needs.
- [CONTRIBUTING.md](CONTRIBUTING.md): what gets merged, signing your commits, and the coding
  standards.
- [SECURITY.md](SECURITY.md): how to report a vulnerability privately, never in a public
  issue, pull request or discussion.

## License

[Apache-2.0](LICENSE).

EVE Online is a trademark of CCP hf. This project is not affiliated with or endorsed by CCP.

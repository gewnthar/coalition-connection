# Roadmap

Versions work like Zig's. Releases stay below 1.0 and come in little steps, so bugs show
up early, and each release is something that runs on AlmaLinux 10 with SELinux enforcing. Between releases,
`main` is the next version with `-dev`, as Zig's master is (for example `0.1.0-dev`).

Slices are labelled by their milestone's name and number, such as core 38, taxes 3 or
SRP 8, so a slice label can't be mistaken for a version.

## Release plan

| Release | What it adds | Slices |
| --- | --- | --- |
| 0.1 | A page served through Cloudflare and nginx under SELinux | core 1 to 6, core 8, core 47 to 54 |
| 0.2 | EVE login and characters | core 7, core 9 to 14, core 17 to 21, core 31, core 36, core 38 |
| 0.3 | States, groups, the member and admin spaces, the audit log, in-game corporation roles, revocation on leaving, and each pilot's own characters (skills, location, wallet) | core 16, core 22 to 30, core 56 to 60; roles and revocation have no slices yet |
| 0.4 | Live pages, leave alerts, confirmed emails, account recovery and the record kept after a member leaves | core 15, core 32 to 35, core 37; emails, recovery and that record have no slices yet |
| 0.5 | Mumble on its own voice server, XMPP and Discord | core 43 to 46, core 61; the voice server's setup and Discord have no slices yet |
| 0.6 | The installer and the Alliance Auth import | core 39 to 42, core 55 |
| 0.7 | Taxes | the taxes milestone |
| 0.8 | Audits | the audits milestone |
| 0.9 | SRP | the SRP milestone |
| 0.10 | Fleet activity tracking | the fleet activity tracking milestone (no slices yet) |
| 0.11 | The shadow run and the coalition's cutover | the cutover milestone |
| 0.12 | Fleet schedule, calendar and timers | no slices yet |
| 0.13 | Structures and moons | no slices yet |
| 0.14 | Pings and announcements | no slices yet |
| 0.15 | Standings | no slices yet |
| 0.16 | Forum | no slices yet |
| 0.17 | Wiki | no slices yet |
| 1.0 | All of the above built and working | - |

Taxes come before audits because their rules are exact and easy to check against the old
app; audits come before SRP because SRP's skill checks need the audits' skill history.
Fleet activity tracking comes before the cutover because coalitions track fleet
participation. Any release can be split further if it grows.

Each slice ships in the first release that uses it: the audit log (core 16) comes with the
admin pages that write to it in 0.3, and Valkey pub/sub (core 15) with the live pages in
0.4. A pilot's own characters (core 59) come in 0.3, right after the ESI client, so the app
is useful for one's own characters long before the audits in 0.8, which add history to the
same reads.

Each slice is one pull request small enough to review in about 15 minutes, and ships with
the tests named beside it. **Decision** marks a slice that waits on a choice from the
maintainer; it is not started until that choice is written down. **Decided** marks one
whose choice is written down, with the date it was made.

## Every release

- **Upgrades keep the data.** From 0.3 on, each release upgrades an install of the release
  before it. Its release notes give the upgrade steps, starting with a backup of the
  database; its migrations (core 12) run at startup; and the upgrade test (core 60) passes
  before it is tagged.
- **Outside hosts are added on purpose.** Outgoing HTTPS reaches only a fixed list of hosts
  in the code ([architecture.md](architecture.md#boundaries)). A release that adds a
  service, such as email in 0.4 or Discord in 0.5, adds its host in a slice of its own,
  with any secret it needs kept as a Podman secret, a fuzzed parser for its replies and a
  simulation with the service down.

## Framework (done)

| Slice | Tests |
| --- | --- |
| Component folders with documented stubs; every limit in `src/constants.zig` | each stub's test |
| `StartupAllocator`: asserts on allocation after startup | phase and budget tests |
| I/O boundary contract and deterministic simulator | same-seed replay, fault-free run |
| `zig build test`, `fuzz` and `sim` steps; CI on every pull request | CI itself |

## Core

Releases 0.1 to 0.6; the release plan above says which slices go in each.

Built so far: every slice of 0.1 (core 1 to 6, core 8, core 47 to 54), released as 0.1.0
([release notes](releases/0.1.0.md)). Next: 0.2's slices, starting with EVE login.

### Foundations

| # | Slice | Tests |
| --- | --- | --- |
| core 1 | **Decided (2026-10-22):** the event loop is a hand-written io_uring loop of our own, not Zig's `std.Io`, so the core doesn't depend on the standard library's I/O interface while it keeps changing | - |
| core 2 | Real I/O implementation: monotonic clock, random bytes, and an io_uring ring that submits and polls sends | unit; contract check |
| core 3 | Real I/O: accept, read and write with fixed buffers, and the server loop that drives them; a connection that finds the response pool empty waits for a buffer, and the loop's per-connection state is a row of the memory table in `src/constants.zig` | unit; simulation |
| core 4 | Connection table sized from `http_connections_max`, with its row in the memory table | unit; seeded random accepts and closes against a model, up to a full table |
| core 5 | HTTP/1.1 request parser, bounded by `http_request_size_max` | unit; fuzz |
| core 6 | HTTP response writer and router | unit |
| core 7 | Outgoing TLS client for EVE SSO and ESI | unit against recorded handshakes |
| core 8 | Config file (ZON) loaded at startup into fixed limits | unit; fuzz the parser |

### Storage

| # | Slice | Tests |
| --- | --- | --- |
| core 9 | Postgres message framing: encode and decode | unit; fuzz |
| core 10 | Postgres startup and SCRAM-SHA-256 authentication | unit with RFC test vectors |
| core 11 | Postgres simple and extended queries | unit; simulation with timeouts |
| core 12 | Schema migrations, applied at startup | unit; simulation restart mid-migration |
| core 13 | Valkey RESP3 encode and decode | unit; fuzz |
| core 14 | Valkey commands for sessions and queues | unit; simulation |
| core 15 | Valkey pub/sub | unit; simulation with a dropped connection |
| core 16 | Audit log: append-only entries for admin actions and private-data views | unit |

### SSO, mains and alts

| # | Slice | Tests |
| --- | --- | --- |
| core 17 | SSO authorization redirect with state and PKCE | unit |
| core 18 | Token exchange and refresh; tokens are stored encrypted (needs core 38) | unit; simulation with SSO down |
| core 19 | JWT signature and claim checks against EVE's signing keys | unit; fuzz the JWT parser |
| core 20 | Users, mains and alts; owner-hash change unlinks a character | unit |
| core 21 | Sessions in Valkey, with logout and expiry | unit; simulation |

### ESI client

| # | Slice | Tests |
| --- | --- | --- |
| core 22 | Request queue and scheduler bounded by `esi_requests_in_flight_max` | unit; simulation |
| core 23 | Rate-limit group buckets read from response headers | unit; fuzz the header parser |
| core 24 | Error-limit floor and Retry-After handling | unit; simulation with 5xx bursts |
| core 25 | ETag caching and paged routes | unit; simulation |
| core 26 | Character affiliation polling | unit; simulation |

### States, groups and permissions

| # | Slice | Tests |
| --- | --- | --- |
| core 27 | States from corporation and alliance, matching Alliance Auth's rules | table-driven unit |
| core 28 | Groups: open, request, approval and automatic membership | unit |
| core 29 | Permissions from states and groups | unit; fuzz against a model |
| core 30 | Change events on every access change | unit; simulation |

### Live updates

| # | Slice | Tests |
| --- | --- | --- |
| core 31 | HTML rendering with escaping, into fixed buffers | unit; fuzz the escaper |
| core 32 | Websocket handshake and frame parser | unit; fuzz |
| core 33 | Event ids, the catch-up backlog (capped in events and in bytes, its index added to the memory table) and the fall-back reload | unit; simulation with dropped sockets |
| core 34 | Fan-out from Valkey pub/sub to watching pages | simulation |
| core 35 | The small client script that swaps fragments in | browser test |
| core 36 | First member-space pages: login, and a characters page where one person manages every character on every EVE account they own: add a character by logging in with it, choose the main, remove one (a character that changes hands also leaves at its new owner's login, core 20), label each with the EVE account it's on, since EVE doesn't say which characters share an account, and sort or group the list by name or label (after the Deployment group below, so they run deployed from the start) | unit; the CI VM |
| core 56 | Admin frame for the admin space at `/admin/`: its routes, its menu (links a user can't use are left out), and the per-page permission check the router runs before a page, deny by default; member pages take the user from the session, never from the request ([architecture.md](architecture.md#member-and-admin-spaces)) (needs core 16, core 29) | unit: every admin route names a permission, and a route without one fails the check; a request without the permission is refused before the page runs; the menu leaves out links the user can't use; removing the last person who holds every admin permission from a group, dropping such a permission from that person's last group, or deleting that group is refused |
| core 57 | First admin pages: users (each shown as one person, with their main and every alt, and found by any of their characters), states, groups, permissions and join requests (needs core 56) | unit: each page requires its permission; each action writes an audit-log entry |
| core 58 | Member-space groups page: the user's groups and requests, taken from the session (needs core 28, core 36) | unit |
| core 59 | My characters: one member-space page for all of the user's own characters, showing each one's skills and skill queue, location and ship, and wallet balance, read through the ESI client and taken from the session; sortable by any column, grouped by account label (core 36), with totals such as combined wallet balance and skill points. The pilot grants the scopes these reads need character by character, through a second EVE login that asks for them; no one else's characters are shown. Audits 2 and 5 later add history to these reads (needs core 18, core 22 to 26, core 36, core 38) | unit; simulation with ESI down, a refused token refresh and a character whose scopes no longer cover a read |
| core 37 | Leave alerts | unit; simulation |

### Importer

| # | Slice | Tests |
| --- | --- | --- |
| core 38 | **Decided (2026-10-23, details 2026-10-24):** ESI tokens are encrypted at rest with XChaCha20-Poly1305 from Zig's standard library, under a 32-byte key kept in its own file that only the service can read. This slice builds the token module: clear the dumpable flag with `prctl(PR_SET_DUMPABLE, 0)` in `main`, then load the key file (at most two keys) at startup; encrypt and decrypt one token at a time into fixed buffers sized by a new limit, `token_size_max`, with 11-byte associated data (version byte, key ID, `u8` token kind, little-endian `u64` character ID; the version is stored with each row) and nonces drawn through the I/O boundary; wipe plaintext with `std.crypto.secureZero` after use. At startup, count token rows per key ID in one bounded query and refuse to start when a key they use is missing from the key file, or when any key in the file or in use has a check value that is missing or doesn't match. A bounded re-encrypt sweep moves at most a fixed number of token rows per tick to the current key; the rotation step refuses to drop a key that token rows still name, and creates the check value for a key it adds. It is built before core 18, which stores the first tokens, even though it is listed here, and needs a random-bytes source added to the I/O contract and Postgres queries (core 11, core 12). The design is in [architecture.md](architecture.md#tokens-at-rest) | unit: missing key file, wrong-sized key, duplicate key ID, more than two keys, token longer than `token_size_max`, wrong key, unknown key ID, stored associated-data version other than 1, stored nonce or ciphertext of the wrong length, tampered row, row moved to another character or token kind, row under the previous key, plaintext buffer zeroed after use; a sweep tick moves no more than its bound, and the previous key and its check value are retired only once no token row uses it; the rotation step refuses to drop a key in use; on Linux, `PR_GET_DUMPABLE` reads 0 after startup; fuzz the key-file reader, and decrypt with random bytes expecting an error every time; simulation: at runtime, a token row under the wrong key or tampered returns an error without stopping the service; rows under key 1 with a key file holding keys 2 and 3 refuse to start and name key 1; a deleted check row refuses to start, also for a current key no token row uses yet; a check row copied into a token row fails to decrypt; same seed, same nonces |
| core 39 | Streaming JSON reader for dumpdata exports, one record at a time | unit; fuzz |
| core 40 | Users, characters and tokens; imported tokens are encrypted through core 38 | unit with a sample export |
| core 41 | States, groups and memberships | unit |
| core 42 | Comparison report: every user's state and groups against Alliance Auth's | unit |

### Services

| # | Slice | Tests |
| --- | --- | --- |
| core 43 | **Decided (2026-10-23):** Mumble login is written in Zig, with no bridge in another language. The service speaks the part of the ZeroC Ice protocol that Mumble's authenticator interface needs and registers itself as the authenticator. This slice first confirms that Ice is still Mumble's server interface and lists the calls Alliance Auth's authenticator uses, then encodes and decodes those Ice messages into fixed buffers | unit; fuzz the Ice message decoder |
| core 44 | **Decided (2026-10-23):** the service manages accounts on the coalition's existing XMPP server, Openfire, through its REST API plugin, unless a check of what most coalitions run finds something else. An XMPP server written in Zig follows 1.0 and removes the Java dependency | - |
| core 45 | Mumble: register as the authenticator over the Ice messages from core 43, then account and role sync. Mumble runs on its own voice server (decided 2026-10-26); Ice travels only inside the WireGuard tunnel across the private network, is reachable only on the tunnel's address, and every call into Mumble carries the Ice secret; the app's callback listener accepts only the voice server's tunnel address, and core 43 confirms whether Mumble's callbacks carry the secret too ([architecture.md](architecture.md#voice-server)) | unit; simulation with Mumble down, a Mumble restart, truncated or malformed Ice messages, an Ice call into Mumble without the right secret refused, and an Ice connection to the app from any address but the voice server's tunnel address refused |
| core 46 | XMPP account and role sync through Openfire's REST API (core 44) | unit; fuzz the Openfire response parser; simulation with Openfire down and with error or malformed replies |
| core 61 | Voice server test in CI: the voice server's setup boots in a throwaway VM of its own beside core 53's, with SELinux enforcing and the WireGuard tunnel between them. The app registers as Mumble's authenticator across the tunnel and a role sync goes through; Ice is refused from a public address and from a private address outside the tunnel; any AVC denial fails the job (needs core 45, core 54 and the voice server's setup) | the CI job itself; it also proves it can fail, with Ice published on a public address |

### Deployment

Deployment comes with the core: the first slice that serves a page runs on AlmaLinux 10
with SELinux enforcing, as a rootless Podman Quadlet behind Cloudflare. So this group is
built before core 36, the first pages, even though it is listed here. The requirements are in
[architecture.md](architecture.md#deployment).

| # | Slice | Tests |
| --- | --- | --- |
| core 47 | **Decided (2026-10-22):** TLS from Cloudflare ends at nginx, in the pod. nginx and firewalld enforce the Cloudflare rules, and the app listens only locally | - |
| core 48 | nginx Quadlet unit in the pod: TLS with a Cloudflare origin certificate (Full strict), websocket proxying with timeouts longer than the ping interval (core 32), proxy buffering on with room for a full `http_response_size_max` response, since the app's shared response buffers rely on it, SELinux-labeled volumes, proxying to the app's local socket (needs core 3) | CI runs `nginx -t` on the config and Quadlet's dry-run generator on the unit; the smoke test in core 54 |
| core 49 | Cloudflare rules at nginx and firewalld: from one list of Cloudflare's published ranges, nginx gets `set_real_ip_from` for each range with `real_ip_header CF-Connecting-IP`, and passes the client address to the app in `X-Real-IP`. nginx also refuses any connection whose original peer, `$realip_remote_addr`, is outside the ranges (a `geo` map on that variable). Plain `allow`/`deny` can't do this check, because they run after the real-IP module has replaced the peer address with the client's. firewalld's ipset opens the web port only to the same ranges. No CIDR matching in the app (needs core 48) | CI runs `nginx -t` on the generated config; the smoke test in core 54 |
| core 50 | Real client IP in the app: use `X-Real-IP` only on requests from nginx on the local socket; otherwise ignore the header, use the peer address and log it (needs core 5, core 51) | unit tests for the header rule; simulation with spoofed headers |
| core 51 | The app listens only on a local socket inside the pod that only nginx reaches, never on a published port (needs core 1, core 3) | unit; simulation with a non-local peer refused |
| core 52 | Rootless Podman Quadlet units in `deploy/`: one pod on `pasta` networking that publishes only nginx's port, unprivileged, read-only root, `:Z` volumes (private to the pod) mounted only where needed, the token key (core 38), the origin certificate's key, the Ice secret and the Openfire API key mounted as Podman secrets readable only by the service user, `LimitCORE=0` and `Ulimit=core=0` in the app's unit, the service's Ice listener published only on the WireGuard tunnel's private address, never on a public one, never privileged or unlabeled (needs a server binary from core 2 and core 3) | CI builds the image and runs Quadlet's dry-run generator on each unit; the app unit's dry-run output contains `LimitCORE=0` and `--ulimit core=0`, publishes no port to a public address except nginx's, and mounts the origin key as a secret |
| core 53 | **Decided (2026-12-04):** the SELinux test runs in CI, replacing the planned test server: a job on GitHub's hosted Ubuntu runner boots AlmaLinux 10's cloud image, pinned by SHA-256, as a throwaway VM under KVM, and runs core 54's checks inside it as root. The VM holds no secrets and is gone with the runner, so a pull request's code runs there as it already runs in every other CI job ([architecture.md](architecture.md#how-deployment-is-tested)) | the CI job itself; a changed pin or a VM that doesn't power off fails it |
| core 54 | SELinux enforcing smoke test: start the units on AlmaLinux 10, send a smoke request through Cloudflare's ranges and one from outside them, fail on any AVC denial, if nginx sees a peer other than the real one, or if the request from outside the ranges isn't refused. It runs in core 53's throwaway VM, with self-signed certificates, generated secrets and test addresses inside and outside the ranges (needs core 48, core 49, core 52, core 53) | the script itself (`deploy/ci/selinux-smoke.sh`); it also proves its denial check can fail, with a container reading an unlabeled file |
| core 60 | Upgrade test: in core 53's VM, install the release before this one from its tag, seed its database, upgrade to the new build, and check that the migrations ran, the seeded rows are intact and the page still answers. From 0.3 on, a release isn't tagged until it passes (needs core 12, core 54) | the CI job itself; it also proves it can fail, with a migration that drops a seeded column |

### After the core works

| # | Slice | Tests |
| --- | --- | --- |
| core 55 | Installer: one command that asks for the EVE app's client ID and secret, the callback URL, the domain, the database, the first admin character, the Cloudflare origin certificate and its key, and Openfire's address and REST API key, then writes the config and Quadlet units, generates the token key (core 38) and its check value, the Ice secret and Mumble's self-signed certificate (kept with the token key's backup), stores the token key, the origin key, the Ice secret and the Openfire API key as Podman secrets, loads the Cloudflare ranges into firewalld and nginx and starts the services; checks that SELinux is enforcing and never changes its mode | run in core 54's CI VM |

## Taxes

Release 0.7.

| # | Slice | Tests |
| --- | --- | --- |
| taxes 1 | **Decision:** tax rules: rate per ore type, price source (Fuzzwork or Janice), all mining or only corporation moons, interest on unpaid tax | - |
| taxes 2 | **Decided (2026-10-23):** the ledger lives in Postgres, shaped like TigerBeetle's accounts and transfers, so a later move to TigerBeetle is a backend swap. The shape is in [architecture.md](architecture.md#ledger) | - |
| taxes 3 | Double-entry ledger in the shape from taxes 2: accounts with running totals, append-only transfers with app-chosen IDs, pending transfers that post or void, linked batches, behind one Zig interface | unit; fuzz invariants (debits equal credits; a retried transfer posts once; a reused ID with different fields is refused; a pending transfer posts or voids once; a total that would overflow is refused); simulation with Postgres lost mid-batch |
| taxes 4 | Price feed import | unit; simulation with the feed down |
| taxes 5 | Mining ledger ingestion from ESI | unit |
| taxes 6 | Tax calculation per ore type | table-driven unit |
| taxes 7 | Payments matched from the corporation wallet by phrase | unit; fuzz the matcher |
| taxes 8 | Credits and monthly interest | unit |
| taxes 9 | Import balances and payment history | unit with a sample export |
| taxes 10 | Unknown characters mining your moons | unit |
| taxes 11 | Parity: a month of taxes matches the old app to the ISK | parity run |

## Audits

Release 0.8. Skills and the wallet are first read in core 59 (0.3); audits 2 and 5 add
their history.

| # | Slice | Tests |
| --- | --- | --- |
| audits 1 | **Decision:** which audit app's data the importer reads (Member Audit or Corp Tools) | - |
| audits 2 | Skills and skill queue, with history | unit |
| audits 3 | Corporation history | unit |
| audits 4 | Contacts | unit |
| audits 5 | Wallet journal and transactions | unit; simulation with paged routes |
| audits 6 | Assets | unit; simulation |
| audits 7 | Contracts | unit |
| audits 8 | Mail headers and bodies | unit |
| audits 9 | Character finder | unit |
| audits 10 | "Registered every character" check and removal alerts | unit; simulation |
| audits 11 | Audit views for corporations and alliances: each member shown as one person, their main with every alt, with the audited data sortable and filterable across all of their characters; each view logged in the audit log | unit |
| audits 12 | Import older audit records | unit with a sample export |

## SRP

Release 0.9.

| # | Slice | Tests |
| --- | --- | --- |
| SRP 1 | **Decided (2026-10-23):** when a pilot lacks a required skill in a skill-checked ship, the payout is the FC's call, recorded with the FC's name like a waiver | - |
| SRP 2 | **Decision:** source for the one-time doctrine and skill-requirement import | - |
| SRP 3 | Static data loader for ships, modules and their required skills | unit; fuzz the loader |
| SRP 4 | Doctrines with fits and skill sets | unit |
| SRP 5 | Programs: alliance and corporation, each with rules, budget and approvers | unit |
| SRP 6 | Killmail ingestion from ESI | unit; fuzz the killmail parser |
| SRP 7 | Checks: doctrine fit, skills at the moment of the loss (a missing skill goes to the FC, SRP 1), ship rules | table-driven unit |
| SRP 8 | Reviewer page: fit slot by slot, EFT copy, overrides with a reason, and the FC's call on a missing skill recorded with the FC's name (SRP 1) | unit |
| SRP 9 | Payouts into the ledger: a pending transfer on approval, posted on payout or voided on rejection (needs taxes 3) | unit; fuzz ledger invariants |
| SRP 10 | Import SRP requests and payouts | unit with a sample export |

## Fleet activity tracking

Release 0.10. No slices yet.

## Cutover

Release 0.11.

| # | Slice | Tests |
| --- | --- | --- |
| cutover 1 | Nightly shadow run: re-import and compare without acting | parity run |
| cutover 2 | Benchmark in CI: requests per second, p99 latency, memory | benchmark |
| cutover 3 | Cutover runbook on the same EVE application, and the way back | dry run |

The coalition moves over at 0.11: once the shadow run shows matching access and a full
month of taxes matching to the ISK, the runbook (cutover 3) moves it, with the way back
kept ready.

## Fleet schedule, calendar and timers

Release 0.12. No slices yet.

## Structures and moons

Release 0.13. No slices yet.

## Pings and announcements

Release 0.14. No slices yet.

## Standings

Release 0.15. No slices yet.

## Forum

Release 0.16. No slices yet.

## Wiki

Release 0.17. No slices yet.

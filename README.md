# Transparent Gateway (single container, xray-core native tun inbound)

A single container (`tun-gw-xray`) acts as a transparent gateway: any number
of ordinary sibling containers can have their non-local traffic routed
through a VLESS+Reality tunnel to a remote VPS, without adding any
capability to those sibling containers, without root on the host, and
without touching the host's own routing table. Works under both Docker and
Podman.

## How it works

- `tun-gw-xray` is built from the official `ghcr.io/xtls/xray-core` image
  plus a small busybox toolbox and a self-healing `entrypoint.sh` (see
  `Dockerfile` / `entrypoint.sh` for the exact mechanism).
- xray-core's native `"protocol": "tun"` inbound creates a `tun0` device and
  uses `autoSystemRoutingTable` to route all non-local traffic into it;
  `autoOutboundsInterface` is set to `"auto"`, which binds outbound sockets
  to the container's real physical interface (whatever it's named) to avoid
  routing back into itself.
- Sibling containers (B/C/...) are completely unmodified: zero extra
  capabilities, zero awareness of the proxy. The only thing ever changed
  about them is their own **default route**, pointed at the gateway's static
  IP by a one-shot helper container that borrows their network namespace
  (`--network container:<name>`) just long enough to run `ip route replace`
  — it never touches the host's routing table.
- The gateway container has no restart policy (it will not auto-start), but
  its entrypoint re-applies its internal route fix on every startup, so a
  manual `start`/`restart` is always enough to bring it back correctly.
- Routing policy is full-tunnel: everything except private/LAN addresses
  goes through `proxy` (see `config_tun.template.json`'s `routing.rules` -- there
  is no geoip/geosite China-direct bypass). The config also exposes a
  `socks` inbound (`mixed`: SOCKS5 + HTTP, no auth) on `0.0.0.0:10808`
  inside the gateway's netns, published on the host as `127.0.0.1:10808`
  only, in addition to the `tun` inbound: an explicit proxy for programs or
  users not routed by `host-gateway.sh` (`curl -x socks5h://127.0.0.1:10808
  ...`). Any local user and any container on the gateway's network can use
  it, so it sidesteps `host-gateway.sh`'s per-user selection -- drop the
  publish (see the compose override below) if that matters on a host.

## Prerequisites

- `config.json`: your real VLESS+Reality server details. This file contains
  secrets and is gitignored. Either copy `config_tun.template.json` by hand and
  fill in the placeholders, or generate it from a share link (see below).
- A helper image with `ip` (iproute2) for the one-shot route-fixup commands
  below: `docker.io/nicolaka/netshoot:latest`. Any image with `ip` works.

### Generating config.json from a vless:// link

`vless2config.py` parses a `vless://` share link into the "proxy" outbound
and splices it into `config_tun.template.json` (replacing its placeholder
`proxy` outbound), writing the result to `config.json`. A share link alone
only describes how to reach the remote server -- it says nothing about local
listening/routing/DNS -- so the script's job is exactly that splice; the raw
outbound fragment by itself would not be a usable gateway config, and the
shared inbound/dns/routing structure lives once in `config_tun.template.json`,
not duplicated inside the script.

The script only needs the standard library, but it's set up as a `uv`
project so running it doesn't depend on whatever Python happens to be on
your `PATH`:

```bash
uv sync                                                  # one-time: creates .venv
uv run vless2config.py 'vless://uuid@host:port?...#remark'   # writes config.json
```

It also reads this host's `/etc/resolv.conf` and adds a **local DNS split**:
names under the resolver's own `search`/`domain` suffixes (e.g. `lan` from a
home router's `search lan` / `nameserver 192.168.110.1`), plus any
`--local-domain` you pass, are sent to that resolver directly (`local-dns`
tag → `direct` outbound) instead of through the proxy -- the proxy's DNS
can't know `nas.lan` or a cloud provider's internal names. If the file only
points at systemd-resolved's `127.0.0.53` stub (unreachable from inside the
container), resolved's real upstreams from `/run/systemd/resolve/resolv.conf`
are used instead; IPv6 nameservers are skipped (the gateway's network is
IPv4-only).

```bash
uv run vless2config.py 'vless://...' --local-domain tencentyun.com
# after the host's network changes -- no link needed, edits config.json in place:
uv run vless2config.py --refresh-dns --local-domain tencentyun.com
docker restart tun-gw-xray
```

`--refresh-dns` recomputes the split from scratch each time (pass your
`--local-domain`s again); `--no-local-dns` skips it entirely. With no
suffixes found and no `--local-domain` (e.g. `search .`), nothing is added.

The split is by **domain**, never by failure, on purpose: xray's DNS module
moves on to its next server after *any* failed query -- NXDOMAIN and a proxy
timeout look the same to it (`serialQuery` in xray-core's `app/dns/dns.go`)
-- so a "fall back to the local resolver" server would receive every lookup,
in plaintext, whenever the proxy is down. Internal names you need must be
covered by a suffix; the last local server is `finalQuery`, so those names
are never passed on to a public resolver either.

Only `tcp` transport is supported, with `reality`, `tls` or no security
(matching what this gateway has actually been tested against); other
transports (`ws`/`grpc`/`kcp`/`quic`/`xhttp`) raise a clear error instead of
emitting a config that looks valid but doesn't work.

`config_tun.template.json` started from a desktop (v2rayN-style) export --
same `socks` + `tun` inbounds, same flattened vless outbound shape
(`settings.address/port/id` instead of `vnext`/`users`), `network: "raw"`,
`realitySettings.mldsa65Verify` -- trimmed of what the gateway never uses
(the `dns.hosts` pins other than the DoH server's own `cloudflare-dns.com`,
a bootstrap server those pins made unreachable, `geosite:private` sent to a
public resolver that can't know LAN names anyway, and the obsolete
`"type": "field"`), and with two deliberate differences from a literal copy:
- the `tun` inbound's device is named `"tun0"`, not a desktop-style
  `"utun46"`, because `entrypoint.sh` waits for and fixes up routing on
  a device literally named `tun0`;
- the desktop export's `process`-matched routing rules (matching the
  desktop app's own executable path to avoid looping back through itself)
  are dropped -- they reference paths that don't exist in this container,
  and this gateway already has its own, independently-verified anti-loop
  mechanism (`autoOutboundsInterface: "auto"` + the entrypoint's route-metric
  fix).

---

## Docker

### 1. Build the gateway image

```bash
docker build -t tun-gw-xray:local \
  --build-arg XRAY_BASE_IMAGE=ghcr.io/xtls/xray-core:26.11.9 .
```

### 2. Create the network

```bash
docker network create --subnet 10.90.0.0/24 tun-gw-network
```

### 3. Start the gateway container

```bash
docker run -d --name tun-gw-xray \
  --network tun-gw-network --ip 10.90.0.2 \
  --cap-add NET_ADMIN --device /dev/net/tun --user 0 \
  --sysctl net.ipv4.conf.all.forwarding=1 \
  -e HTTP_PROXY= -e HTTPS_PROXY= -e ALL_PROXY= -e NO_PROXY= \
  -e http_proxy= -e https_proxy= -e all_proxy= -e no_proxy= \
  -p 127.0.53.1:53:53/udp -p 127.0.53.1:53:53/tcp \
  -p 127.0.0.1:10808:10808/tcp \
  -v "$(pwd)/config.json:/usr/local/etc/xray/config.json:ro" \
  tun-gw-xray:local
```

- `-p 127.0.53.1:53:53/...`: publishes xray's `dns-in` inbound on a
  host-only loopback address, for
  [Stopping DNS leaks](#stopping-dns-leaks-optional). Harmless if you never
  turn that on.
- `-p 127.0.0.1:10808:10808/tcp`: the `socks` inbound, on host loopback
  only. Never publish it as a bare `10808:10808`: it has no auth, and
  Docker-published ports bypass ufw, so that is an open proxy on every
  interface. TCP only (SOCKS5 UDP ASSOCIATE doesn't survive the port
  mapping).
- `--user 0`: the base image defaults to a non-root UID, and Linux does not
  propagate `--cap-add`-granted capabilities to a non-root process without
  explicit ambient capabilities. Without this, building `tun0` / editing
  routes fails with "operation not permitted".
- The `-e ..._PROXY=` flags scrub Docker's own daemon-level proxy injection
  (from `~/.docker/config.json`'s `proxies.default`, if you have one
  configured) — otherwise it silently overrides this container's real
  upstream path. Podman has no equivalent injection; see the Podman section.

Check it came up correctly:

```bash
docker logs tun-gw-xray
# should end with: "[entrypoint] demoted engine-assigned default route via ... to metric 100"

docker run --rm --network container:tun-gw-xray --entrypoint ip \
  docker.io/nicolaka/netshoot:latest addr show tun0
```

### 4. Start a new container and attach it to the gateway

Start your own container normally — no extra capabilities, just
`--dns 10.90.0.2`:

```bash
docker run -d --name my-app --network tun-gw-network --dns 10.90.0.2 \
  -e HTTP_PROXY= -e HTTPS_PROXY= -e ALL_PROXY= -e NO_PROXY= \
  -e http_proxy= -e https_proxy= -e all_proxy= -e no_proxy= \
  my-image
```

`--dns 10.90.0.2` is what keeps `my-app`'s DNS from leaking. Without it,
Docker's embedded resolver (`127.0.0.11`, always the container's
`nameserver` on a user-defined network) forwards to the *host's* resolver
from the *host's* namespace -- `# ExtServers: [host(127.0.0.53)]` in the
container's `/etc/resolv.conf` -- straight out the host's uplink, whatever
the container's default route says. With it, the upstream is the gateway's
`dns-in` inbound, queried from the container's own namespace over the
bridge (`# ExtServers: [10.90.0.2]`), and xray's DNS module answers.
`127.0.0.11` stays the `nameserver`, so container-to-container name
resolution keeps working. It can only be set at creation: for an existing
container, recreate it (in compose: `dns: [10.90.0.2]` on the service).

Then point its default route at the gateway. This is the *only* command that
ever touches `my-app`; it runs inside `my-app`'s own network namespace (never
the host's) and exits immediately:

```bash
docker run --rm --network container:my-app --cap-add NET_ADMIN \
  --entrypoint ip docker.io/nicolaka/netshoot:latest \
  route replace default via 10.90.0.2
```

#### Already-running containers: `attach-gw.sh`

For a container that's already running and can't easily be recreated:

```bash
./attach-gw.sh my-app other-app          # -g 10.91.0.2 for a non-default gateway
```

For each container it re-points the default route at the gateway (the
command above), then checks how the container was created:
- **with `--dns 10.90.0.2`**: DNS is left alone -- it already goes to the
  gateway and survives restarts;
- **without it** (or with `--dns` some other server): its nameservers are
  replaced with the gateway in Docker's per-container `resolv.conf`. That
  drops the embedded `127.0.0.11`, so container-to-container *names* stop
  resolving in that container -- recreate it with `--dns` instead if it needs
  them.

Both changes are runtime-only: a container restart recreates its network
namespace and Docker regenerates its `resolv.conf`, so re-run the script
after every restart (a `--dns` container then only needs the route). It needs
docker access only, no sudo, and works on images without a shell (e.g.
distroless): both edits run from a throwaway container of the gateway image.
Stopped containers, ones on another network, and `host`/`none`/`container:`
network modes are reported and skipped.

### 5. Verify the tunnel

```bash
docker exec my-app curl -s https://api.ipify.org
# should print the VPS's IP, not your own

docker exec my-app cat /etc/resolv.conf | grep ExtServers
# should be: # ExtServers: [10.90.0.2]   (host(127.0.0.53) = DNS leaking)
docker logs --since 1m tun-gw-xray 2>&1 | grep dns-in
# my-app's lookups show up as: from <my-app IP>:... [dns-in -> dns]
```

### 6. Detach a container (revert to the normal gateway)

```bash
GW="$(docker network inspect tun-gw-network --format '{{(index .IPAM.Config 0).Gateway}}')"
docker run --rm --network container:my-app --cap-add NET_ADMIN \
  --entrypoint ip docker.io/nicolaka/netshoot:latest \
  route replace default via "$GW"
```

### 7. Gateway lifecycle

```bash
docker stop tun-gw-xray
docker start tun-gw-xray     # entrypoint re-applies the route fix automatically
docker restart tun-gw-xray   # same
docker logs -f tun-gw-xray
docker rm -f tun-gw-xray      # remove the gateway (sibling containers are untouched)
docker network rm tun-gw-network
```

### Alternative: docker compose

`docker-compose.yml` holds every option of the `docker run` in step 3, so
they live in the repo rather than in shell history (`docker save`/`load`
moves the image, never these). The network stays a one-time manual step --
it's `external` in the compose file, because sibling containers attach to it
too (so `compose down` must not remove it) and compose won't adopt a network
it didn't create:

```bash
docker network create --subnet 10.90.0.0/24 tun-gw-network   # once, as in step 2
docker compose up -d --build
docker compose down          # removes only the gateway container
```

Switching an existing `docker run` gateway over: `docker rm -f tun-gw-xray`
first (same container name), then `docker compose up -d`. Non-default
names/addresses go in a `.env` next to the compose file -- see its header.

On a host that only needs the gateway for sibling containers (no
`host-gateway.sh --dns`), the `127.0.53.1:53` publish is unnecessary:
siblings started with `--dns 10.90.0.2` reach `dns-in` directly over the
bridge. Turn it off per host with a `docker-compose.override.yml` next to
the compose file (picked up automatically, gitignored like `.env`), keeping
the socks publish:

```yaml
services:
  tun-gw-xray:
    ports: !override
      - "127.0.0.1:10808:10808/tcp"
```

(`ports: !reset []` drops the socks publish too.) Then `docker compose up
-d` again. Don't use `host-gateway.sh --dns` on such
a host -- with nothing on `127.0.53.1:53` the protected users' DNS just
fails (`status` says so); plain `enable` routing is unaffected.

---

## Podman

Same steps as Docker, with two differences: use `--http-proxy=false` instead
of scrubbing proxy env vars, and the `network inspect` gateway-lookup format
is different. A separate subnet (`10.91.0.0/24`) is suggested so the Docker
and Podman stacks can coexist on the same machine.

### 1. Build the gateway image

```bash
podman build -t tun-gw-xray:local \
  --build-arg XRAY_BASE_IMAGE=ghcr.io/xtls/xray-core:26.11.9 .
```

### 2. Create the network

```bash
podman network create --subnet 10.91.0.0/24 tun-gw-network
```

### 3. Start the gateway container

```bash
podman run -d --name tun-gw-xray \
  --network tun-gw-network --ip 10.91.0.2 \
  --cap-add NET_ADMIN --device /dev/net/tun --user 0 \
  --sysctl net.ipv4.conf.all.forwarding=1 \
  --http-proxy=false \
  -p 127.0.53.1:53:53/udp -p 127.0.53.1:53:53/tcp \
  -p 127.0.0.1:10808:10808/tcp \
  -v "$(pwd)/config.json:/usr/local/etc/xray/config.json:ro" \
  tun-gw-xray:local
```

- `--user 0`: same reason as Docker above.
- `-p 127.0.53.1:53:53/...`, `-p 127.0.0.1:10808:...`: same as Docker
  above (binding port 53 needs rootful Podman).
- `--http-proxy=false`: stops Podman from injecting your shell's own
  `HTTP_PROXY`/`HTTPS_PROXY` env vars into the container.

Check it came up correctly:

```bash
podman logs tun-gw-xray
# should end with: "[entrypoint] demoted engine-assigned default route via ... to metric 100"

podman run --rm --network container:tun-gw-xray --entrypoint ip \
  docker.io/nicolaka/netshoot:latest addr show tun0
```

### 4. Start a new container and attach it to the gateway

```bash
podman run -d --name my-app --network tun-gw-network --dns 10.91.0.2 \
  --http-proxy=false my-image
```

`--dns 10.91.0.2`: same reason as Docker above (not verified on Podman).

```bash
podman run --rm --network container:my-app --cap-add NET_ADMIN \
  --entrypoint ip docker.io/nicolaka/netshoot:latest \
  route replace default via 10.91.0.2
```

### 5. Verify the tunnel

```bash
podman exec my-app curl -s https://api.ipify.org
```

### 6. Detach a container (revert to the normal gateway)

```bash
GW="$(podman network inspect tun-gw-network --format '{{range .Subnets}}{{.Gateway}}{{end}}')"
podman run --rm --network container:my-app --cap-add NET_ADMIN \
  --entrypoint ip docker.io/nicolaka/netshoot:latest \
  route replace default via "$GW"
```

### 7. Gateway lifecycle

```bash
podman stop tun-gw-xray
podman start tun-gw-xray
podman restart tun-gw-xray
podman logs -f tun-gw-xray
podman rm -f tun-gw-xray
podman network rm tun-gw-network
```

---

## Routing the host's own traffic (optional, requires sudo)

Everything above redirects *other containers'* traffic without ever touching
host root, by borrowing their network namespace. The host itself isn't a
container -- it *is* the root network namespace -- so there is no namespace
to borrow: making the host's own traffic go through the gateway requires
changing the host's own routing policy, which needs `sudo`/`CAP_NET_ADMIN` on
the host. There's no way around that for this one piece.

`host-gateway.sh` does this with Linux policy routing (`ip rule`), scoped to
either specific users (so other users on a shared machine are never
affected) or everyone.

### Installing

A root-run, boot-time systemd unit should never execute a script a
non-root user can edit -- that's a straightforward local-privilege-escalation
path (compromise the user, rewrite the script, wait for the next reboot).
`/home/you/tun_proxy` is writable by `you`, so it's the wrong place for the
*deployed* copy to live, even though it's the right place to develop it.
Install a root-owned copy under `/opt` instead, and point everything --
manual invocations and the systemd unit alike -- at that copy from then on;
treat the git checkout as source to edit and re-install from, not something
to run directly as root:

```bash
sudo mkdir -p /opt/xray-tun-gateway
sudo install -o root -g root -m 0755 host-gateway.sh /opt/xray-tun-gateway/host-gateway.sh
```

Re-run that `install` line after editing the script to deploy the change.
Runtime state lives separately, under `/var/lib/xray-tun-gateway/`
(created automatically on first use) -- state is data the script produces,
not code, and per the FHS it doesn't belong alongside the script itself,
installed or not.

If you're deploying this on a machine other than the one it was built on,
the table number and `ip rule` priority range it reserves for itself
(`200`, and `50`/`100-199`) aren't guaranteed to be free there -- check
first, and override them if needed:

```bash
ip rule show | awk -F: '$1+0 == 50 || ($1+0 >= 100 && $1+0 <= 199)'
ip route show table 200
# if either prints anything, pick different numbers:
sudo cp xray-tun-gateway.conf.example /etc/default/xray-tun-gateway
sudo $EDITOR /etc/default/xray-tun-gateway
```

`host-gateway.sh` sources `/etc/default/xray-tun-gateway` (plain
`KEY=value`, like the state file) if it exists, before anything else --
see the comments in `xray-tun-gateway.conf.example` for what's overridable.

```bash
sudo /opt/xray-tun-gateway/host-gateway.sh enable alice bob   # only alice and bob
sudo /opt/xray-tun-gateway/host-gateway.sh enable all         # everyone, including root
sudo /opt/xray-tun-gateway/host-gateway.sh disable            # back to normal for everyone
/opt/xray-tun-gateway/host-gateway.sh status                  # what's active (no sudo needed)
```

By default it targets the Docker gateway's IP (`10.90.0.2`); pass `-g
10.91.0.2` (before the subcommand) to target the Podman one instead.

### How it avoids looping on itself

A naive version of this ("redirect everyone's non-local traffic to the
gateway") breaks in a specific way: the gateway container's *own* relay
traffic to the real VPS also transits back through the host as an ordinary
forwarded packet, and if the redirect is unconditional, that packet gets
sent right back to the gateway it just came from -- forever. This was
verified directly (`ip route get <dest> from <gw-ip> iif <bridge>`, no live
rule changes) before being fixed.

The fix is a rule that comes before everything else, matching purely on
*source address*, independent of which user (if any) the packet belongs to:

```
pref 50:        from <gateway-ip> lookup main
pref 100-199:   (one pair per enabled user, or one unconditional pair for "all")
                  pref N:   [uidrange U-U] lookup main suppress_prefixlength 0
                  pref N+1: [uidrange U-U] lookup 200
32766:          from all lookup main          (untouched, everyone else)
```

Forwarded/relay packets have no associated UID at all (that property only
exists for packets a local process actually created), so without pref 50 the
gateway's own return traffic would have nowhere to be exempted once the
`uidrange` scoping is dropped for "all" mode. Matching on the gateway's own
source address works regardless of UID, closing that gap. The `pref
100`/`101` pair reuses the exact `suppress_prefixlength 0` mechanism
explained earlier in this README: anyone's traffic to an address `main`
already has a specific route for (LAN, any docker/podman bridge) stays
local; only what would otherwise fall through to the plain default gets
redirected.

### Persisting across reboots

`ip rule`/`ip route` changes are in-memory only; a reboot clears them (which
doubles as a safety net if something's misconfigured). To have the last
`enable`/`disable` state reapplied automatically at boot:

```bash
sudo cp tun-gw-host-route.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now tun-gw-host-route.service
```

(Do this after the install step above -- the unit's `ExecStart` points at
`/opt/xray-tun-gateway/host-gateway.sh`, which needs to already exist.)

`host-gateway.sh` records the last `enable`/`disable` call in
`/var/lib/xray-tun-gateway/host-gateway.state`; the service's `ExecStart`
just replays that file's content (`host-gateway.sh reapply`) on boot, and
its `ExecStop` (`host-gateway.sh stop`) clears the rules when the unit is
stopped -- but, unlike `disable`, leaves the state file alone. That matters
because systemd stops the unit on every shutdown and as the first half of
every `restart`; if `ExecStop` wiped the state, there would never be
anything left to replay.
Switching between "specific users" and "all" (or disabling) takes effect
immediately when you next run `enable`/`disable` -- you don't need to
restart the systemd unit for that, only the state file's replay-at-boot
behavior depends on it.

### Controlling it via systemctl

Once the unit is installed, `systemctl` works as the day-to-day control
surface for *whatever is currently persisted* -- it replays or clears the
same state the script itself manages, it doesn't take a user list of its
own:

```bash
systemctl status tun-gw-host-route    # active/inactive, plus the log lines below
sudo systemctl restart tun-gw-host-route   # re-run reapply now, without retyping which users
sudo systemctl stop tun-gw-host-route      # clear the rules for now; state kept, next start/boot restores it
journalctl -u tun-gw-host-route            # full history
```

To change *which* users are covered, that still goes through the script
directly (`enable`/`disable` write the state `systemctl` later replays) --
`systemctl start`/`restart` re-apply that state, they don't ask who to
apply it to. Likewise, to turn the routing off *persistently* (so the next
boot doesn't bring it back), use `host-gateway.sh disable`, not `systemctl
stop`.

**Upgrading from an older checkout:** earlier versions of the unit used
`ExecStop=... disable`, which wiped the state on every shutdown/restart. After
reinstalling `host-gateway.sh` and the unit file (and `daemon-reload`), run
your `enable ...` command once more to re-record the state.

`reapply` (and `enable`) also ping the gateway's own IP right after applying
the rules and log the result either way, so `systemctl status` (which shows
the unit's most recent log lines) surfaces the mode, the users, and whether
the gateway actually answered -- without needing a separate `status` call:

```
$ systemctl status tun-gw-host-route
...
     Oct 19 02:10:03 host-gateway.sh[1234]: ==> replaying state: gateway=10.90.0.2, mode=users, users=alice bob
     Oct 19 02:10:03 host-gateway.sh[1234]: ==> gateway 10.90.0.2 is reachable
```

If the gateway container isn't up, that last line becomes an `!!` error
instead (still just logged, not fatal -- the configured intent stays
applied, since the container may come up moments later):

```
     Oct 19 02:10:03 host-gateway.sh[1234]: !! gateway 10.90.0.2 did not respond to ping -- rules are applied, but traffic routed through it will likely hang until the gateway container is up
```

This is a plain ICMP ping to the gateway's bridge-local address -- it only
confirms the container is up and answering on the bridge, not that
xray/`tun0` inside it is actually relaying traffic end-to-end.

### Verify

```bash
sudo /opt/xray-tun-gateway/host-gateway.sh enable alice
curl -s https://api.ipify.org          # as alice -> the VPS's IP
sudo -u root curl -s https://api.ipify.org   # uid 0, not in the enabled list
                                              # -> the real egress, unaffected
```

### Stopping DNS leaks (optional)

The `ip rule`s above route an enabled user's *connections* through the
gateway, but not their *DNS lookups*. glibc sends lookups to
`nameserver 127.0.0.53` -- systemd-resolved -- which then re-sends them
upstream as a brand-new packet under **its own** uid, out of `eth0`, in
plaintext. The per-uid rules never see it. (Domain-based routing still
works thanks to sniffing; what leaks is *which names you look up*, and
you can get poisoned answers back.)

`--dns` closes that, plus one more hole:

```
enabled user's app ── udp/tcp dport 53, to ANY address (127.0.0.53, 8.8.8.8, ...)
   │  nft nat/output: meta skuid <user> → dnat to 127.0.53.1:53
   ▼
docker-proxy on 127.0.53.1:53  (from `-p 127.0.53.1:53:53/...`)
   │  over the bridge, never eth0
   ▼
gateway: xray "dns-in" inbound → dns outbound → xray's DNS module
   (your config.json's dns.servers decide: DoH via proxy, CN domains direct, ...)
```

- **IPv6 guard**: table 200 is IPv4-only, so the same users' IPv6 to
  global unicast (`2000::/3`) is rejected outright, instead of silently
  bypassing the gateway if the host ever gets an IPv6 address. Their IPv6
  DNS to anything but `::1` is rejected too -- a router's `fd00::1` /
  `fe80::1` resolver isn't global unicast, and the IPv4-only DNAT can't
  catch it -- so glibc moves straight on to the next (IPv4) nameserver.
- **LAN / cloud-internal names** keep working through the gateway via the
  local DNS split `vless2config.py` generates from `/etc/resolv.conf` (see
  "Generating config.json" above).
- **Fails closed**: if the gateway is down, these users' lookups error out;
  they never fall back to resolved.
- **Other users are untouched**: they keep using resolved and `eth0`.
- **Why `127.0.53.1:53`**: a privileged port on a dedicated loopback
  address. On a high port (say `127.0.0.1:5335`), any local user could bind
  it while the gateway is stopped and read -- or forge -- the protected
  users' DNS.
- **Non-A/AAAA queries** (HTTPS/SVCB, MX, TXT, ...) are answered empty by
  xray's dns outbound itself, never forwarded anywhere (verified on xray
  26.10.10 and 26.11.9).

Requirements: the gateway container started with the `-p 127.0.53.1:53:53`
flags shown above, a `config.json` generated from a current template (it
needs the `dns-in` inbound and its routing rule), and `nft` on the host
(installed by default on Ubuntu).

```bash
sudo /opt/xray-tun-gateway/host-gateway.sh --dns enable alice
# or make it the default for every `enable`:
echo HIJACK_DNS=1 | sudo tee -a /etc/default/xray-tun-gateway
```

It's recorded in the state file, so `reapply` (and the systemd unit) restore
it at boot; `disable` removes the nft table along with everything else.

Verify -- in one terminal:

```bash
sudo tcpdump -ni eth0 port 53
```

then, as alice, each of these should resolve normally *and* print nothing in
tcpdump:

```bash
getent hosts www.google.com          # via the 127.0.0.53 stub
dig @<a resolver from 'resolvectl status'> www.google.com   # hardcoded resolver
dig www.google.com HTTPS             # non-A/AAAA query
```

while the same `getent hosts` as a user *not* enabled shows up in tcpdump
as usual.

Not covered: containers alice starts with (rootful) Docker -- they're
created by `dockerd`, live in their own network namespace, and none of the
host's per-uid rules apply to them (not just DNS: all their traffic). Attach
them to `tun-gw-network` as in "Start a new container and attach it to the
gateway" above.

### Coexisting with Tailscale

`tailscaled` in kernel/TUN mode (natively, or a `network_mode: host`
container) keeps its peer routes in table 52, looked up at pref 5270 --
*after* this script's redirect pairs. Left alone, an enabled user's traffic
to a 100.x peer, and the replies of any service that user runs when it is
reached over the tailnet, would go to the gateway instead of `tailscale0`.

`TAILNET_BYPASS=1` (the default) adds four rules ahead of the redirect:

```
90:	from all fwmark 0x80000/0xff0000 lookup main
91:	from all fwmark 0x80000/0xff0000 lookup default
92:	from all fwmark 0x80000/0xff0000 unreachable
93:	from all to 100.64.0.0/10 lookup 52
```

93 is the bypass itself. 90-92 repeat tailscaled's own 5210/5230/5250 rules
so they still apply ahead of 93 and the redirect: tailscaled marks its own
sockets (control, DERP, WireGuard), and those packets must never be routed
into `tailscale0` -- a peer endpoint that is itself a CGNAT 100.x address
would loop -- nor, in `enable all` mode, into the gateway. With tailscaled
stopped nothing carries the mark and table 52 is empty, so all four rules
fall through.

Limits:

- Userspace-networking tailscaled (`TS_USERSPACE=true`) has no
  `tailscale0` or table 52; run by an enabled user, its traffic still goes
  to the gateway. Use kernel mode.
- `--dns` still hijacks MagicDNS (`100.100.100.100`) by default. Setting
  `TAILNET_MAGICDNS=1` exempts it, but if tailscale's accept-dns also
  points `/etc/resolv.conf` at 100.100.100.100, every query those users
  make then goes through tailscaled, which forwards non-tailnet names
  upstream itself, unproxied -- a DNS leak. Prefer `--accept-dns=false` and
  tailnet IPs.
- Don't use `--exit-node` or `--accept-routes` on a host running this
  script: both put routes into table 52 that would take over traffic ahead
  of the redirect.

```bash
ip route get <peer 100.x> uid <enabled user>   # -> dev tailscale0
ip route get 1.1.1.1 uid <enabled user>        # -> via 10.90.0.2, unchanged
```

### `http_proxy`/`https_proxy`/`all_proxy` take priority over this

Those env vars work at the application layer: an app that reads them
doesn't connect to the real destination at all -- it connects to whatever
address *they* specify, and it's *that* connection the kernel-level rule
above sees and routes. If that address happens to fall inside an
already-locally-routed subnet (for example Docker's own `172.17.0.0/16`, a
common default for a local proxy tool), it gets matched as "local" and the
app's traffic never reaches the gateway at all, silently. Unset those
variables if you want this mechanism to actually apply to apps that would
otherwise use them.

## Troubleshooting

- **`tun0` never shows up / gateway unreachable**: check
  `docker logs tun-gw-xray` (or `podman logs`). A missing
  `"[entrypoint] demoted engine-assigned default route..."` line means the
  entrypoint never saw `tun0` come up within its 30s wait — check that
  `--device /dev/net/tun`, `--cap-add NET_ADMIN` and `--user 0` are all
  present on the `run` command.
- **`proxy/tun: failed to add interface address fc00::... > permission
  denied`**, container exits right away: a `config.json` from before the
  templates went IPv4-only, on a host with IPv6 disabled
  (`net.ipv6.conf.*.disable_ipv6=1`, which the container's netns inherits).
  The gateway's network is IPv4-only anyway, so regenerate `config.json`
  from a current template (or drop the `fc00::` gateway and `::/0` route
  from the `tun` inbound by hand).
- **`--sysctl net.ipv4.conf.all.forwarding=1` rejected** (rare, engine/kernel
  dependent): drop the flag from the `run` command, then apply it manually
  once the container is up:
  ```bash
  docker run --rm --network container:tun-gw-xray --cap-add NET_ADMIN \
    --entrypoint sysctl docker.io/nicolaka/netshoot:latest \
    -w net.ipv4.conf.all.forwarding=1
  ```
  Note this one does **not** survive a gateway restart (unlike the
  route-metric fix, which is baked into `entrypoint.sh`), so it needs to be
  re-run after every restart if you ever need this fallback.
- **A sibling container's egress doesn't change**: local/subnet traffic
  (container-to-container, DNS to peer names) is expected to keep working
  normally — only non-local traffic goes through the tunnel, by design
  (Linux's longest-prefix-match always prefers the directly-connected subnet
  route over the default route).

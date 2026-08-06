# Security model

Frigate has continuous video of the inside and outside of your home. The
question worth optimizing for is not "can someone get root on this laptop" but
**"can someone who is not you watch the footage."** Everything below is ordered
by how much it actually reduces that risk.

---

## The three things that matter most

Ranked. If you only do three things, do these.

### 1. Cameras must not reach the internet

Consumer IP cameras are the weakest component in any NVR setup by a wide
margin: default credentials, firmware that stops getting patched after a year
or two, hardcoded backdoor accounts found in shipping firmware on a regular
basis, and cloud/P2P features that punch outbound tunnels specifically so the
vendor's app can reach your camera from anywhere. That tunnel is also how
someone else reaches it.

Nothing in `docker-compose.yml` can fix this. It has to happen on your router.

- Put cameras on a **separate VLAN or guest network** with no internet access.
- Allow exactly one flow: this machine → camera, TCP 554 (RTSP).
- Block camera → internet entirely, and camera → the rest of your LAN.
- In each camera's own settings, **disable UPnP, P2P, cloud, and DDNS**.
- Change every default password.

If your router cannot do VLANs, the cheap approximation is a static DHCP lease
per camera plus an outbound-block firewall rule per camera IP. Less robust, far
better than nothing.

### 2. Never port-forward Frigate to the internet

Do not forward 8971, 5000, or 8554 on your router. An NVR reachable from the
internet is scanned within hours — Shodan indexes these continuously.

For remote access, use a VPN: WireGuard on your router, or Tailscale. Both give
you the LAN from anywhere without a single inbound port open.

### 3. Never publish port 5000

Frigate serves **two** ports with very different trust levels:

| Port | What it is | Published here? |
|------|-----------|------------------|
| 8971 | UI + API, **requires login**, TLS | Yes, LAN IP only |
| 5000 | UI + API, **no authentication at all** | **No** |
| 8554 | RTSP restream, unauthenticated by default | No |
| 8555 | WebRTC (two-way talk) | No |

Port 5000 exists for other containers on the same Docker network to integrate
with Frigate. Anyone who reaches it is a full admin — no password, no prompt.
Most "hacked Frigate" stories are someone mapping `5000:5000` because a forum
post told them to.

`scripts/preflight.sh` checks for this.

---

## What the compose file does, and why

### Capabilities: `cap_drop: ALL` plus six

Linux capabilities split root's powers into ~40 separate privileges. Docker
grants about 14 by default. This setup drops all of them and adds back only:

`CHOWN`, `DAC_OVERRIDE`, `FOWNER`, `SETGID`, `SETUID`, `KILL`

These are what s6-overlay (Frigate's init system) needs to fix file ownership
on startup and drop its services to an unprivileged user.

**This was tested empirically, not guessed at.** Dropping `FOWNER` as well
produces `chmod: changing permissions of '/dev/shm/logs/frigate': Operation not
permitted` and the container never becomes healthy. Six is the floor.

What this buys you: notably absent are `NET_ADMIN` and `NET_RAW` (a compromised
ffmpeg cannot sniff or spoof traffic on your network), `SYS_ADMIN` (cannot
mount filesystems), `SYS_PTRACE` (cannot inspect other processes), and `MKNOD`
(cannot create device nodes). ffmpeg parsing attacker-influenced video from an
internet-facing camera is the single most realistic code-execution path in this
whole stack, and this is what contains it.

Verified in the running container:

```
CapBnd:  00000000000000eb    # exactly the six above, nothing else
NoNewPrivs: 1
```

### `no-new-privileges:true`

A process inside the container can never gain more privilege than the one that
started it, regardless of setuid or file capabilities on any binary. Free.

### Port binding to one LAN address

```yaml
ports:
  - "${FRIGATE_BIND_ADDR}:8971:8971"
```

**This matters more than it looks.** Docker inserts its own iptables rules in
the `DOCKER` chain, which is evaluated *before* ufw's rules. A bare
`"8971:8971"` publishes on 0.0.0.0 and is reachable from every interface **even
with ufw denying that port** — this surprises people constantly. Binding to a
single host IP is enforced at the port-publish layer, so it holds regardless of
what ufw thinks.

Set `FRIGATE_BIND_ADDR` to one specific LAN IP. Never `0.0.0.0`.

If you want defense in depth at the firewall too, filter Docker traffic in the
`DOCKER-USER` chain, which *is* evaluated first:

```bash
sudo iptables -I DOCKER-USER -i wlo1 ! -s 192.168.1.0/24 -j DROP
```

### No Docker socket

`/var/run/docker.sock` is not mounted, and must never be. A container with the
Docker socket can start a privileged container mounting the host root
filesystem — that is host root, and it makes every other line in the compose
file decorative. Some Frigate tutorials mount it for auto-update tooling. Don't.

### Resource limits

`cpus: 10.0`, `mem_limit: 6g`, `pids_limit: 4096`.

A camera streaming corrupt or hostile data can send ffmpeg into a decode loop
that pins every core, or a respawn loop that forks until the host is unusable.
These caps mean the blast radius is Frigate, not the machine. Tuned for this
16-thread / 13GB host; raise if you add cameras.

### tmpfs for `/tmp/cache`, with `nosuid,nodev,noexec`

Recording segments are assembled in memory before being written to disk. Two
wins: it saves an enormous amount of SSD write wear on a 24/7 recorder, and
nothing dropped into a video buffer directory can ever be executed.

### Pinned image version

`0.17.2-tensorrt`, not `stable` or `latest`. An NVR that silently jumps a major
version overnight and fails to start is a security problem — you find out
because the cameras were not recording. Run `scripts/pin-digest.sh` to go
further and pin the immutable sha256 digest, which cannot be re-pointed even if
the registry account is compromised.

### Bounded logs

`max-size: 10m, max-file: 3`. An ffmpeg crash loop can generate gigabytes of
logs. Without this it fills the same disk your recordings live on, and you
silently stop recording.

---

## What the Frigate config does, and why

| Setting | Reasoning |
|---|---|
| `auth.enabled: true` | Login required on 8971. |
| `tls.enabled: true` | HTTPS on 8971 with a self-signed cert. Your browser warns once; accept and pin it. Self-signed still encrypts the login password and the video stream against anyone else on your Wi-Fi, which is the real LAN threat. |
| `auth.cookie_secure: true` | Session cookie is never sent over plaintext HTTP. |
| `auth.failed_login_rate_limit` | `1/second,5/minute,50/hour`. Caps password guessing at ~50/hour instead of millions. |
| `auth.session_length: 43200` | 12h instead of 24h. Limits how long a stolen cookie from an idle browser stays valid. Active sessions auto-refresh, so you will not notice. |
| `auth.hash_iterations: 600000` | OWASP-recommended PBKDF2-SHA256. Stated explicitly so an upstream default change cannot silently weaken it. |
| `auth.trusted_proxies: []` | Empty, so rate limiting keys off the real socket address instead of a client-supplied `X-Forwarded-For` header — which an attacker can rotate to bypass the limit. |
| `networking.ipv6.enabled: false` | One less listener, and it closes the case where your LAN-only IPv4 bind is bypassed by a globally-routable IPv6 address handed out by your ISP. |
| `input_args: preset-rtsp-generic` | RTSP over TCP. UDP RTSP is trivially spoofable by anything on the same segment. |
| `telemetry.stats.network_bandwidth: false` | Would require `NET_ADMIN` + `NET_RAW`, which are dropped. Must stay false. |
| `genai` unconfigured | No provider set, so no snapshot from inside your home is ever uploaded to OpenAI, Gemini, or an Ollama host. |
| `semantic_search` / `face_recognition` / `lpr` off | All run locally, but each builds a searchable index of the people and vehicles around your home. Enable deliberately, not by default. |

### Retention is a privacy control

```yaml
record:
  continuous:  { days: 0 }    # no blanket 24/7 recording
  motion:      { days: 14 }
  alerts:      { retain: { days: 30 } }
  detections:  { retain: { days: 14 } }
```

Footage you no longer hold cannot be stolen, leaked, or subpoenaed. Keep the
window as short as you can actually live with. Longer is not automatically
better when the camera points inside your home.

Tiers stack — the longest applicable retention wins for a given segment. A
segment containing a person is kept 30 days as an alert, not 14 as motion.

Measured on this deployment, not estimated: **97 KB per second of retained
footage**. At a typical 25% indoor activity level that is ~2.0 GB/camera/day,
so 14 days across two cameras is roughly 56 GB against ~263 GB free.

**Frigate expires footage by age, not by free space.** It will not stop
recording when the disk fills. If you raise retention or add cameras, watch
`du -sh storage/` — the failure mode is a full root filesystem, which takes
more than Frigate down with it.

---

## What I tried and rejected

**`read_only: true` (read-only root filesystem).** Does not work with Frigate
0.17.2. Tested: nginx templates its own config into `/usr/local/nginx/conf` at
startup and certsync creates `/etc/letsencrypt`, both of which fail on a
read-only rootfs and put the container in a crash loop. Backing those paths
with tmpfs does not help, because a tmpfs would hide the original config the
templating step reads from. Not achievable without an upstream change — this is
noted here so you do not spend an evening rediscovering it.

**`user:` remapping to a non-root UID.** Frigate's s6-overlay init must start
as root to fix ownership and then drop privileges itself. Forcing a non-root
UID breaks startup. The capability set above is the meaningful mitigation
instead.

---

## Things this setup does not do for you

- **Disk encryption.** The recordings on `storage/` are plaintext on disk. If
  this laptop is stolen, the footage goes with it. LUKS on the whole disk is the
  real answer; it is a host-level decision outside this compose file.
- **Off-site backup.** If someone breaks in and takes the laptop, they have
  taken the evidence too. Consider replicating `storage/` (or at least
  `config/`) somewhere else.
- **Physical security.** Anyone with hands on this machine has the recordings.
- **Patching.** Nothing here auto-updates. See below.

## Updates

Deliberate, not automatic. Automatic container updates on an NVR mean you find
out about a breaking change when you need footage and there is none.

```bash
# Check the changelog first: https://github.com/blakeblackshear/frigate/releases
# Then bump the tag in docker-compose.yml, and:
docker compose pull
docker compose up -d
docker compose logs -f
```

Back up `config/` before any upgrade — it holds `frigate.db`, which contains
your user accounts and the event index.

Also keep the **host** patched (`sudo apt update && sudo apt upgrade`) and the
**camera firmware** patched. Camera firmware is the one people forget, and it is
the component most likely to be exploited.

## Incident checklist

If you suspect the UI has been accessed by someone else:

```bash
docker compose logs frigate | grep -i "login\|auth\|401\|403"

# Force a password reset for the admin account
# (new password is printed in the logs on startup)
#   set auth.reset_admin_password: true in config/config.yml, then:
docker compose restart frigate
docker compose logs frigate | grep -i password
# then set it back to false

# Rotate camera credentials: change them on each camera, then
#   update FRIGATE_RTSP_PASSWORD in .env and
docker compose up -d
```

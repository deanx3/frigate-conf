# Frigate NVR — hardened home setup

Local-only home security camera recording. No footage leaves this machine.

- **Status:** deployed and running. Survives reboot.
- **Camera:** EZVIZ CS-C6N, isolated from the internet at the router
- **Detector:** CPU (~12 ms inference). The RTX 3050 was measured and
  deliberately not used — see [SETUP-NOTES.md](SETUP-NOTES.md).
- **Recording:** motion-triggered, 14 days (alerts 30 days)
- **Access:** LAN only, HTTPS + login. Nothing exposed to the internet.
- **Frigate version:** 0.17.2 (pinned)

Three docs, different jobs:

| | |
|---|---|
| [SECURITY.md](SECURITY.md) | Threat model and the reasoning behind each hardening choice |
| [SETUP-NOTES.md](SETUP-NOTES.md) | State of *this* deployment — camera quirks, measurements, what failed |
| README.md | Install and day-to-day operation |

The three things that matter most for security are in SECURITY.md's first
section, and they are about your router and your cameras — not this compose
file.

---

## Setup

> Already deployed. This section is for rebuilding from scratch, or setting up
> a second machine. For adding a camera, jump to step 4.

### 1. Bootstrap

```bash
./scripts/bootstrap.sh
```

Creates `.env` with a strong generated camera password (mode 600), creates
`storage/` and `config/` at mode 700.

### 2. Set up the cameras

On **each camera's own web interface or app**:

1. Change the admin password.
2. Create a **separate view-only / operator account** for Frigate if the camera
   supports one. Do not give Frigate the admin account — an RTSP URL leaked in a
   log or a screenshot would then be full control of the camera.
   *EZVIZ cannot do this: RTSP is always `admin` + the verification code. On
   those, network isolation is your only control.*
3. Disable **UPnP, P2P, cloud, and DDNS**.
4. Configure the **sub-stream**: 640x360 or larger, 5 fps, H.264. This is what
   object detection runs on. Smaller is cheaper but detects people at distance
   less reliably — 512x288 is about the practical floor.
5. **Check the image is the right way up.** An inverted image kills object
   detection entirely while motion detection keeps working, which is a
   genuinely confusing failure. See SETUP-NOTES.md.
6. Give each camera a **static DHCP lease** on your router so its IP is stable.
7. **Isolate it from the internet** — SECURITY.md §1. Do firmware updates
   *before* this, since you lose them afterwards.

Then find each RTSP URL — `./scripts/find-camera.sh <ip> <password>` will
discover them for you. Common paths:

| Brand | Main stream | Sub stream |
|---|---|---|
| Reolink | `/h264Preview_01_main` | `/h264Preview_01_sub` |
| Hikvision | `/Streaming/Channels/101` | `/Streaming/Channels/102` |
| Dahua / Amcrest | `/cam/realmonitor?channel=1&subtype=0` | `/cam/realmonitor?channel=1&subtype=1` |
| Tapo / TP-Link | `/stream1` | `/stream2` |
| ONVIF generic | check the camera's ONVIF/RTSP settings page | |

Confirm a URL actually works before putting it in the config:

```bash
ffprobe "rtsp://frigate_viewer:PASSWORD@192.168.1.101:554/h264Preview_01_sub"
```

### 3. Edit the config

Open `config/config.yml`. Camera 1 is already configured; commented-out
templates for camera 2 sit in both the `go2rtc:` and `cameras:` blocks.

- camera IPs and RTSP stream paths go in the `go2rtc:` block
- `detect.width` / `detect.height` must match that camera's **sub-stream**
  resolution **exactly** — verify with `ffprobe`, do not assume. Getting this
  wrong is silent: detection still runs, just at the wrong scale and much
  higher cost.
- stream names must match between the `go2rtc:` and `cameras:` blocks

Also set `FRIGATE_BIND_ADDR` in `.env` to this machine's LAN IP (currently
`192.168.1.12` on `wlo1`).

Validate before restarting:

```bash
docker compose exec frigate python3 -m frigate --validate-config
```

### 4. Detector model — only if using the GPU

**Not needed for the CPU detector**, which is what this deployment uses. The
CPU detector uses a bundled model.

If you switch to the GPU, Frigate ships no model for the ONNX/TensorRT detector
and it must be exported once. This runs entirely inside a throwaway Docker
build — nothing is installed on the host.

```bash
./scripts/export-model.sh          # yolov9-t at 320x320, a few minutes
MODEL_SIZE=s ./scripts/export-model.sh   # bigger, more accurate, slower
```

You would also need to fix the NVIDIA driver mismatch and install
nvidia-container-toolkit — `./scripts/preflight.sh` prints the commands.
See SETUP-NOTES.md for why the GPU was measured and rejected.

### 5. Preflight and start

```bash
./scripts/preflight.sh     # checks driver, toolkit, permissions, placeholders
docker compose up -d
docker compose logs -f
```

Startup is fast on the CPU detector. On the GPU, the first start takes 2–5
minutes while TensorRT compiles the model; that result is cached afterwards.

Open **https://192.168.1.12:8971**. Your browser will warn about the self-signed
certificate — that is expected; accept and pin the exception.

Log in as `admin`. The initial password is printed in the logs:

```bash
docker compose logs frigate | grep -i "password"
```

**Change it immediately** via Settings → Users — it sits in the container logs
in plaintext.

### 6. Optional: pin the image digest

```bash
./scripts/pin-digest.sh
```

Replaces the mutable tag with an immutable `sha256:` digest, so a re-pushed tag
can never change what you run. Re-run deliberately when you upgrade.

---

## Tuning after it is running

Do this in the UI, in this order — it is what turns a noisy setup into a useful one:

1. **Settings → Motion Tuner.** Watch each camera for a few minutes and raise
   the threshold until swaying curtains, shadows, and IR-mode switches stop
   triggering. Over-sensitive motion detection burns CPU, fills the disk, and
   buries real events in noise.
2. **Settings → Masks & Zones → Motion masks.** Paint out anything that moves
   but is never an event: a public road, a neighbour's driveway, a tree. This is
   also a privacy control — masked regions do not generate stored events.
3. **Zones.** Draw a zone over the area you actually care about so you can alert
   only on `person` entering it, rather than on every detection anywhere in
   frame.
4. **Object thresholds.** Current detections land at 0.74–0.82 against
   `threshold: 0.7`. If people get missed at distance, lower it to ~0.65 —
   at the cost of more false positives.
5. **Retention.** After a day of real use, `du -sh storage/` tells you your
   actual rate. Adjust `record:` in `config/config.yml` from that, not from a
   projection.

Paste the mask/zone coordinates the UI generates back into `config/config.yml`
so they survive a container rebuild.

### Where things appear in the UI

A common source of confusion:

| View | Shows |
|---|---|
| **Review** | Object events only (alerts, detections) |
| **Explore** | Search past object events |
| **Timeline scrubber** (on Review) | **All recorded footage, including motion-only** |

Most recorded footage is motion-only and never appears in Review. If Review
looks empty but `du -sh storage/` is growing, nothing is broken — use the
timeline.

## Daily operation

```bash
docker compose ps                  # status
docker compose logs -f frigate     # follow logs
docker compose restart frigate     # after a config edit
docker compose down                # stop
du -sh storage/                    # how much disk recordings are using

# validate config before restarting — catches typos without downtime
docker compose exec frigate python3 -m frigate --validate-config

# is detection actually working? motion high + objects 0 = something is wrong
docker compose exec frigate curl -s \
  http://127.0.0.1:5000/api/indoor/recordings/summary

# camera + detector health
docker compose exec frigate curl -s http://127.0.0.1:5000/api/stats

# camera reachable and still isolated?
./scripts/verify-isolation.sh
```

## Remote access

Nothing here is exposed to the internet, by design. **Do not port-forward.**
When you want access from outside the house, add Tailscale or WireGuard on the
host or router — you get the LAN from anywhere with zero inbound ports open.
Ask and I can add a Tailscale sidecar to the compose file.

## Layout

```
docker-compose.yml         hardened service definition
.env                       camera passwords, bind address (mode 600, gitignored)
.env.example               template
config/config.yml          Frigate configuration
config/                    also holds frigate.db, certs, model_cache at runtime
storage/                   recordings and snapshots (gitignored)
scripts/bootstrap.sh       one-time setup, generates password, sets permissions
scripts/preflight.sh       pre-start verification
scripts/find-camera.sh     LAN camera discovery + RTSP path brute-force
scripts/verify-isolation.sh  confirms camera reachable but internet-blocked
scripts/export-model.sh    builds the YOLOv9 ONNX model (GPU path only)
scripts/pin-digest.sh      pins the image to an immutable digest
SECURITY.md                threat model and rationale
SETUP-NOTES.md             state of this deployment, camera quirks, measurements
```

## Troubleshooting

| Symptom | Cause |
|---|---|
| **Recording works, but nothing is ever detected** | **Check the image is upright.** An inverted image kills object detection while motion keeps working. Signature: `motion` high, `objects` 0. |
| Review tab empty but disk is filling | Normal — Review shows object events only. Motion-only footage is on the timeline scrubber. |
| `Bus error` in logs, container restarts | `shm_size` too small — raise it in `docker-compose.yml` |
| Camera shows "No frames received" | Wrong RTSP path or credentials — test with `ffprobe` first |
| Detection slower than expected | `detect.width`/`height` do not match the actual sub-stream resolution |
| People missed at distance | Sub-stream resolution too low, or `threshold` too high |
| Browser certificate warning | Expected — self-signed cert. Accept and pin it. |
| Cannot reach the UI from another device | `FRIGATE_BIND_ADDR` is `127.0.0.1`; set it to the LAN IP and `docker compose up -d` |
| "could not select device driver ... gpu" | GPU path only — toolkit missing or Docker not restarted |
| RTSP stops after a camera firmware update | Re-enable in **EZVIZ Studio**, not the mobile app |

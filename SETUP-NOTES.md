# Setup notes — 2026-07-31

Working record of this deployment: what the hardware is, what the camera turned
out to be, what has been verified, and what is still outstanding.

For *why* each hardening choice was made, see [SECURITY.md](SECURITY.md).
For the step-by-step install, see [README.md](README.md).

---

## Status at a glance

| | |
|---|---|
| Frigate version | 0.17.2 (pinned) |
| Camera | EZVIZ CS-C6N @ `192.168.1.253` — **working** |
| Detector | **CPU** — GPU evaluated and deliberately rejected, see below |
| Recording | Motion-triggered, 14d (alerts 30d). Verified working. |
| Object detection | Working — person detected at 0.74–0.82 confidence |
| UI | `https://192.168.1.12:8971` — HTTPS + login |
| Internet exposure | None. LAN only. |
| Camera internet | **Blocked** at the router — see Isolation below |
| Running as | **The real compose stack.** Survives reboot. |

Deployed 2026-08-01 via `docker compose up -d`. `restart: unless-stopped` plus
`docker.service` enabled means it comes back after a reboot on its own.

---

## Host

Laptop, Ubuntu 24.04, kernel 6.8.0-88.

| | |
|---|---|
| CPU | 16 threads |
| RAM | 13 GB |
| Disk | 476 GB total, ~263 GB free |
| Network | `wlo1`, Wi-Fi, `192.168.1.12/24`, gateway `192.168.1.1` |
| GPU (discrete) | NVIDIA RTX 3050 Mobile (GA107M) |
| GPU (integrated) | AMD Cezanne / Radeon Vega |
| Docker | 29.7.1, Compose 5.3.1 |

Two caveats worth remembering:

- **Wi-Fi.** Fine for one camera. A wired connection is meaningfully more
  reliable for 24/7 recording — worth doing before adding cameras.
- **Laptop.** Sustained 24/7 encode/decode on laptop thermals is the reason
  `hwaccel_args: preset-nvidia` matters once the GPU is working.

### GPU: evaluated, rejected

The RTX 3050 is **not used**. Measured, not assumed:

| | CPU (measured) | GPU (projected) |
|---|---|---|
| Inference | 11.6–12.0 ms | ~4–6 ms |
| 1 camera, quiet scene | 33% of one core | ~20% |
| 1 camera, active motion | **66% of one core** | ~40% |
| ffmpeg decode | **2.1% of one core** | ~1% |

The decisive number is ffmpeg at 2.1%. Video decoding is what a GPU normally
rescues you from, and there is almost none here: the record stream is
**stream-copied, never decoded**, and the detect stream is only 512x288. NVDEC
would accelerate work that is not happening.

Net saving would be roughly a quarter of one core out of sixteen, in exchange
for a discrete GPU powered 24/7 on a laptop, plus driver-breakage risk on an
appliance that should just keep recording.

Detection load roughly doubles under sustained motion (`detect_fps` rises well
above the configured 5 when there is something to track). Two cameras during a
busy period ≈ 130% of one core. Still trivial on 16 threads.

**Revisit the GPU if:** more than ~4–5 cameras, a detect stream at 1080p or
high fps, `face_recognition` / `lpr` / `semantic_search` enabled, or a larger
model (yolov9-s/m at 640) for better accuracy at distance.

The GPU path is preserved as commented-out blocks in `config/config.yml` and
`docker-compose.yml`. Switching back means uncommenting both, restoring the
`-tensorrt` image, and running `scripts/export-model.sh`.

### GPU blockers (if you ever revisit)

1. **Driver mismatch.** Loaded kernel module is `580.95.05`; installed
   userspace is `580.173.02`. `nvidia-smi` fails. Both `nvidia-driver-575` and
   `nvidia-driver-580` are installed.
   ```bash
   sudo apt purge -y 'nvidia-*-575' && sudo apt autoremove -y && sudo reboot
   ```
2. **nvidia-container-toolkit not installed.** Without it Docker cannot pass
   the GPU through. Install commands are in README step 2, and
   `scripts/preflight.sh` prints them.

---

## The camera

### Identification

| | |
|---|---|
| Model | EZVIZ CS-C6N (indoor pan/tilt) |
| IP | `192.168.1.253` |
| MAC | `40:24:b2:31:02:09` |
| RTSP user | `admin` (fixed — cannot be changed) |
| RTSP password | The 6-letter verification code from the sticker. Stored in `.env` as `FRIGATE_RTSP_PASSWORD`. |

Identity was confirmed from the TLS certificate the device presents on port
8443, not guessed from the MAC:

```
O = Ezviz, OU = Ezviz, CN = Device, L = Hangzhou, ST = ZheJiang, C = CN
emailAddress = device_security@ezviz.com
```

The MAC OUI resolves to "Sichuan AI-Link Technology", which is misleading — it
is an ODM, not the brand.

### Working streams

Only these two paths are real:

| Role | Path | Resolution | FPS | Codec |
|---|---|---|---|---|
| Main (record) | `/Streaming/Channels/101` | 1920x1080 | 15 | H.264 + AAC |
| Sub (detect) | `/Streaming/Channels/102` | 512x288 | 8 | H.264 + AAC |

```
rtsp://admin:<CODE>@192.168.1.253:554/Streaming/Channels/101
rtsp://admin:<CODE>@192.168.1.253:554/Streaming/Channels/102
```

### Three quirks that cost real time

**1. RTSP is disabled by default, and the mobile app cannot enable it.**

A full 65,535-port scan showed only `8000, 8443, 9010, 9020` — all EZVIZ
proprietary protocols, none of which Frigate or go2rtc can consume. Port 554
was actively refusing connections (TCP RST, not a timeout — so not a firewall
or VLAN issue; the service simply was not running).

Toggling Image Encryption in the **mobile app** did not fix it. The fix was
**EZVIZ Studio (desktop)**, which exposes an RTSP enable that the phone app
hides on this firmware. Port 554 opened within 5 seconds of applying it.

> If RTSP ever stops working after a firmware update, go straight to Studio.

**2. The camera answers *any* RTSP path with the main stream.**

Probing 18 candidate paths returned 16 "successes" at 1920x1080. They were all
the same main stream. Only `/101` and `/102` are distinct.

This is a silent trap: putting a wrong-but-accepted path on the detect feed
gives you 1080p object detection instead of 512x288 — several times the load,
with no error anywhere. Always verify with `ffprobe` that the sub-stream
actually reports the small resolution.

**3. No web interface, and no static IP setting.**

Ports 80, 81, 88, 443, 8080, 8081 are all closed — the C6N has no local web UI,
and 8443 serves EZVIZ's binary protocol rather than HTML. There is no static IP
option in Studio or the app because these cameras are DHCP-only by design.

Consequence: you cannot null the camera's gateway to isolate it. Isolation has
to happen at the router. Do not spend time hunting for this setting.

**4. The image was upside down, and it silently killed object detection.**

After everything else was working, `objects: 0` and `events: 0` while
`motion: 14913` climbed steadily. Recording worked, motion worked, but nothing
was ever classified.

Cause: the camera image was inverted (the C6N is pan/tilt and can tilt past
vertical, which flips the sensor image; it can also be mounted upside down).
YOLO models are trained on upright images and essentially cannot see an
inverted person. Motion detection is orientation-blind, so it kept firing —
which is exactly what made it look like "recording works, detection is broken".

**Diagnostic signature:** `motion` high, `objects` zero.

    docker compose exec frigate curl -s http://127.0.0.1:5000/api/indoor/recordings/summary

**Tell-tale:** the timestamp overlay renders upright while the scene is
inverted. The OSD is drawn by the camera after the sensor read, so if the text
is readable but the room is upside down, it is physical orientation, not a
software flip.

**Fix:** enable Image Flip / Rotate 180 in the EZVIZ app or Studio, or tilt the
camera back below vertical. Fix it **camera-side, never in Frigate** — Frigate
has no rotate option, and an ffmpeg rotation filter would force re-encoding of
the record stream, destroying the stream-copy that keeps recording nearly free
(2.1% of a core).

After correcting it, person detection began immediately at scores 0.74–0.82.

**5. There is no way to create a view-only account.**

EZVIZ RTSP is `admin` + verification code, full stop. So the RTSP credential is
effectively **admin access to the camera**. The dedicated-viewer-account advice
in SECURITY.md cannot be applied here.

Consequence: **network isolation is the only meaningful control on this
camera.** That raises the importance of the VLAN step rather than lowering it.
The random password generated by `bootstrap.sh` is unused and can be ignored.

### Camera notes

- **512x288 sub-stream is small.** People far from the camera may not be
  detected. If EZVIZ Studio allows raising it to 640x360 or 640x480, do so —
  then update `detect.width`/`detect.height` in `config.yml` to match
  **exactly**, or bounding boxes will be misaligned.
- **Audio is deliberately not recorded.** Both streams carry AAC, but no
  `audio` role is assigned. Recording audio of people indoors carries legal
  weight in many jurisdictions that video does not. Add the role only as a
  deliberate decision.
- **2.4GHz only**, like most EZVIZ hardware.
- Give it a **static DHCP lease** so `192.168.1.253` does not move.

---

## Isolation — how the camera was cut off from the internet

**Done 2026-08-01. Verified working.**

### Router

Huawei **DG8245** ONT (ISP-supplied) at `192.168.1.1`. Model identified from
the login page markup.

| Setting | Value |
|---|---|
| Page | Security → IP Filter Configuration |
| IP version | IPv4 |
| Global enable | ON |
| Protocol | All |
| Direction | Bi-directional |
| LAN side start IP | `192.168.1.253` |
| LAN side end IP | `192.168.1.253` |
| WAN side IP | blank (any) |
| MAC condition | left blank — deliberately |

Plus a DHCP reservation: `40:24:b2:31:02:09 → 192.168.1.253`
(LAN → DHCP Static IP Configuration).

### The gotcha: the rule does nothing until the camera is power-cycled

After saving the rule, **the camera stayed connected to EZVIZ cloud.** The rule
looked inert. It was not.

EZVIZ cameras hold a long-lived outbound TCP connection to their cloud, and the
ONT's IP filter only evaluates **new** connections — the existing entry in the
connection-tracking table kept flowing untouched.

**Unplug the camera for 10 seconds and plug it back in.** It then has to build a
fresh connection, the filter evaluates it, and the block takes effect.

Anyone debugging "my firewall rule isn't working" on this gateway should try
this before touching anything else.

### Why IP Filter, not MAC Filter / Parental Control

Frigate (`192.168.1.12`) and the camera (`192.168.1.253`) share a subnet, so
their traffic is switched at layer 2 and never enters the router's IP
forwarding path. A WAN-direction IP filter therefore **cannot** break the RTSP
stream — confirmed, Frigate ran throughout at `skipped=0.0`.

MAC Filter and Parental Control act at layer 2, where the local traffic *does*
live. On some Huawei builds those break device-to-device LAN traffic as well.
Use them only as a fallback, and verify immediately.

The MAC field inside the IP Filter rule was left blank for the same reason —
adding it risks pulling the rule into layer-2 handling on some firmware.

### IPv6 was checked and is not a bypass

The LAN has **working global IPv6** (`2001:16a3:afc:1a00::/64`, IPv6 internet
reachable from the host). An IPv4-only filter would be bypassed by any device
that also has IPv6.

The camera does **not** have IPv6: it does not answer the `ff02::1` all-nodes
multicast probe that every IPv6-capable host must respond to, and has no entry
in the neighbour table. IPv4-only filtering is therefore sufficient.

> **Re-check this after any camera firmware update.** If IPv6 ever comes up on
> the camera, the IPv4 rule silently stops being complete.

### How to tell it is working

There is no signal on the Frigate side — a successful block is invisible from
the host, because the blocked traffic never crosses it. The distinguishing test
is which client can see the camera:

| Client | Path | After isolation |
|---|---|---|
| EZVIZ Studio (desktop, same LAN) | direct to `192.168.1.253` | **still works** |
| EZVIZ mobile app on mobile data | via EZVIZ cloud servers | **camera offline** |

Studio working while the phone app cannot see it is the confirmation.

The mobile test must be on **mobile data**. On home Wi-Fi the app can fall back
to LAN discovery and appear to work regardless.

### What was lost, and what was not

**Retained:** full local administration through EZVIZ Studio over the LAN —
including re-enabling RTSP if a factory reset ever turns it off. This is better
than expected; loss of manageability was the main risk of isolating.

**Lost:** remote viewing via EZVIZ, and firmware updates (these need cloud). If
a security fix ever ships for the C6N, internet has to be temporarily restored
to take it.

---

## Storage and retention

### Configured

| Tier | Setting | Keeps |
|---|---|---|
| Continuous | **0 days** | Off — footage without motion is discarded |
| Motion | **14 days** | Any segment where the motion detector fired |
| Detections | **14 days** | Segments with a tracked object, no alert rule matched |
| Alerts | **30 days** | Segments matching an alert rule — kept longest |
| Snapshots (jpg) | 14 days | Stills of detected objects |

Tiers **stack — longest applicable wins.** A segment containing a person is
kept 30 days as an alert, not 14 as motion.

Expired footage is swept hourly (`expire_interval: 60`).

### Measured cost

Not estimated — measured against real recorded data on this deployment:

```
97 KB per second of retained footage
```

| Activity level | Per camera/day | 14 days, 1 cam | 14 days, 2 cams |
|---|---|---|---|
| 100% motion (worst case) | 8.0 GB | 112 GB | 223 GB |
| 50% active | 4.0 GB | 56 GB | 112 GB |
| **25% typical indoor** | **2.0 GB** | **28 GB** | **56 GB** |
| 10% quiet room | 0.8 GB | 11 GB | 22 GB |

Free space: ~263 GB. Two cameras at typical activity fit comfortably.

> **Caveat on the measurement.** It was taken while someone sat in front of the
> camera, so 96% of the sampled uptime had motion — the worst-case row. Real
> steady state will fall toward the 10–25% rows once it is watching an empty
> room. After a day of normal use, `du -sh storage/` beats any projection here.

### Two things to know

**Frigate expires by age, not by free space.** It will not stop recording or
start pruning early when the disk fills. If you raise retention or add cameras,
watch `du -sh storage/`. A full root filesystem takes down more than Frigate.

**Retention is a privacy control, not just a capacity one.** This camera points
inside the home. Footage no longer held cannot leak, be stolen, or be
subpoenaed. Raise the window because you need it, not because there is room.

### To change it

```yaml
# config/config.yml
record:
  motion:
    days: 30        # then: docker compose restart frigate
```

---

## What has been verified

Not assumed — actually tested on this machine.

### Container hardening

- `cap_drop: ALL` plus exactly six capabilities (`CHOWN`, `DAC_OVERRIDE`,
  `FOWNER`, `SETGID`, `SETUID`, `KILL`) boots healthy. Confirmed inside the
  running container:
  ```
  CapBnd:     00000000000000eb    # exactly those six, nothing more
  NoNewPrivs: 1
  ```
- **Six is the floor.** Dropping `FOWNER` as well fails with
  `chmod: changing permissions of '/dev/shm/logs/frigate': Operation not permitted`
  and the container never becomes healthy.
- `read_only: true` **does not work** with Frigate 0.17.2 — nginx templates its
  own config into `/usr/local/nginx/conf` at startup and certsync needs
  `/etc/letsencrypt`. Crash loop. Backing those with tmpfs does not help,
  because the tmpfs hides the source config the templating step reads.
- Non-root `user:` remapping also fails; s6-overlay must start as root to drop
  privileges itself.

### Access control

| Check | Result |
|---|---|
| `https://.../` | `200` |
| `http://.../` on 8971 | `400` — TLS enforced |
| `/api/config` unauthenticated | `401` |
| Published ports | `8971` only. 5000 / 8554 / 8555 stay internal. |
| Bind address | `192.168.1.12` only, not `0.0.0.0` |

### Config and runtime

- `config/config.yml` passes `frigate --validate-config`.
- `docker compose config` resolves clean.
- Live camera performance on the **CPU** detector:
  ```
  indoor: camera_fps=5.0  process_fps=5.0  skipped=0.0
  detector cpu1: 11.7 ms inference
  mp4 segments written: yes
  ```
  `skipped=0.0` means Frigate is keeping up with every frame. One camera on CPU
  is comfortable — the GPU is a nice-to-have here, not a requirement.

---

## Outstanding

In rough priority order.

1. **Change the Frigate admin password.** The generated one is in the container
   logs in plaintext. Settings → Users.
2. **Tune motion** in the UI (Settings → Motion Tuner). The configured
   threshold is a starting guess, not a tuned value. Paste any masks and zones
   back into `config.yml` so they survive a container rebuild.
3. **Camera 2** — commented-out templates are already in place in both the
   `go2rtc:` and `cameras:` blocks of `config.yml`. Use
   `./scripts/find-camera.sh` to find its IP and working RTSP paths.
   Buy for **native RTSP**: Reolink wired, Amcrest/Dahua, or Tapo C210/C220.
   Avoid another EZVIZ. Prefer one with a *configurable* sub-stream — the
   C6N's fixed 512x288 is small for detecting people at distance.
4. Consider `scripts/pin-digest.sh` to pin the image by digest.
5. Consider wired networking before adding the second camera.

Done: camera internet isolation, DHCP reservation, retention tuning, permanent
CPU deployment.

### Starting the real stack

**Option A — CPU now, GPU later.** Edit `config/config.yml`:

```yaml
detectors:
  cpu1:
    type: cpu
```

Delete the `model:` block, set `ffmpeg.hwaccel_args: ""`, and in
`docker-compose.yml` change the image to `ghcr.io/blakeblackshear/frigate:0.17.2`
and remove the `deploy:` block. Then `docker compose up -d`.

**Option B — GPU.** Clear both blockers in the Host section, run
`./scripts/export-model.sh`, then `./scripts/preflight.sh`, then
`docker compose up -d`. The compose file and config are already written for
this path; nothing needs editing.

First GPU startup takes 2–5 minutes while TensorRT compiles the model. Cached
afterwards.

---

## Files

```
docker-compose.yml       hardened service definition (GPU path)
.env                     credentials + bind address — mode 600, gitignored
.env.example             template
config/config.yml        Frigate config, camera wired in
storage/                 recordings (gitignored)
scripts/bootstrap.sh     one-time setup, permissions, password generation
scripts/preflight.sh     pre-start verification
scripts/find-camera.sh   LAN camera discovery + RTSP path brute-force
scripts/export-model.sh  builds the YOLOv9 ONNX model
scripts/pin-digest.sh    pins image to an immutable digest
README.md                install and operation
SECURITY.md              threat model and rationale
SETUP-NOTES.md           this file
```

Credentials are **not** recorded in this file by design — they live in `.env`
(mode 600, gitignored). This file is not gitignored.

---

## Command reference

```bash
# Verification
./scripts/preflight.sh
docker compose config
docker compose exec frigate python3 -m frigate --validate-config

# Camera
./scripts/find-camera.sh                              # discover cameras on LAN
./scripts/find-camera.sh 192.168.1.253 <CODE>         # probe RTSP paths
ffprobe -rtsp_transport tcp "rtsp://admin:<CODE>@192.168.1.253:554/Streaming/Channels/102"

# Operation
docker compose up -d
docker compose ps
docker compose logs -f frigate
docker compose restart frigate
du -sh storage/

# Get the initial admin password (first start only)
docker compose logs frigate | grep -i password

# Tear down the temporary preview container
docker rm -f frigate-preview
```

### Troubleshooting

| Symptom | Cause |
|---|---|
| `Bus error`, container restarts | `shm_size` too small |
| `could not select device driver ... gpu` | nvidia-container-toolkit missing, or Docker not restarted |
| Camera "No frames received" | Wrong RTSP path or code — test with `ffprobe` first |
| Detection slower than expected | `detect.width/height` do not match the sub-stream exactly |
| High CPU despite GPU | `preset-nvidia` not taking effect; check logs for a decoder error |
| Browser certificate warning | Expected — self-signed. Accept and pin. |
| UI unreachable from other devices | `FRIGATE_BIND_ADDR` is `127.0.0.1`; set to the LAN IP |
| RTSP stops after a firmware update | Re-enable in **EZVIZ Studio**, not the mobile app |

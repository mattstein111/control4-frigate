# Control4 Frigate Driver

**Bring your Frigate NVR cameras into Control4 — with auto-discovery, live video on every navigator, real-time AI detection events, push-notification snapshots, and full Composer Pro programming.**

![Control4](https://img.shields.io/badge/Control4-OS%203.3%2B-ff6600)
![Frigate](https://img.shields.io/badge/Frigate-0.14%2B-blue)
![Cameras](https://img.shields.io/badge/Cameras-Unlimited-brightgreen)
![Events](https://img.shields.io/badge/Events-29%20Types-purple)
![Variables](https://img.shields.io/badge/Variables-27-cyan)
![License](https://img.shields.io/badge/License-MIT-green)

---

## What This Does

This driver connects [Frigate NVR](https://frigate.video) — the popular open-source NVR with AI-powered object detection — to Control4. Once installed, your customers get:

- **Every Frigate camera** on T3/T4 touchscreens, the Control4 app, and on-screen navigators
- **AI detection events** (person, car, package, dog, cat, motion, sounds) for Composer Pro programming
- **Event history** in the Control4 app — *Person Detected* on the Front Door camera, with a timestamp
- **Push notifications with the right picture** — Frigate's snapshot of the detection, with a box around what was detected
- **Composer variables** for conditional logic — "if `PERSON_COUNT` on Driveway is greater than 0, then…"
- **Zone and loitering events** per camera

It is a free community driver. It is not made, endorsed or supported by Control4, Snap One or the Frigate project — see [Support](#support).

## Contents

- [Quick Start for Dealers](#quick-start-for-dealers)
- [How It Works](#how-it-works)
- [Requirements](#requirements)
- [Preparing Frigate](#preparing-frigate)
- [Installation Guide](#installation-guide)
- [What the Customer Sees](#what-the-customer-sees)
- [Push Notifications](#push-notifications)
- [Detection Events](#detection-events)
- [Programming Examples](#programming-examples)
- [Reference](#reference)
- [Auto Update](#auto-update)
- [Upgrading](#upgrading)
- [Troubleshooting](#troubleshooting)
- [Known Limitations](#known-limitations)
- [Frequently Asked Questions](#frequently-asked-questions)
- [Support](#support)
- [Building from Source](#building-from-source)

---

## Quick Start for Dealers

If the site's Frigate is already set up the usual way, installation takes about ten minutes.

1. Load `frigate-nvr.c4z` and `frigate-camera.c4z` from the [latest release](https://github.com/mattstein111/control4-frigate/releases/latest) (**Driver → Add or Update Driver or Agent**).
2. Add **Frigate NVR** to the project and set **Frigate Host**.
3. Confirm **Frigate Status** is `Online` and **MQTT Status** is `Connected`.
4. Run **Create / Relink Cameras**, move the cameras to their rooms, then run **Synchronize Cameras with Frigate**.
5. Make sure the project has the **History** and **Navigation** agents.
6. Check live video on a touchscreen and on a phone.

```mermaid
flowchart LR
    A["Load both<br/>.c4z files"] --> B["Add Frigate NVR<br/>set Frigate Host"]
    B --> C{"Frigate Online?<br/>MQTT Connected?"}
    C -->|No| T["Troubleshooting"]
    C -->|Yes| D["Create / Relink<br/>Cameras"]
    D --> E["Move cameras<br/>to rooms"]
    E --> F["Synchronize<br/>to rename"]
    F --> G["Test video,<br/>program events"]

    style A fill:#f97316,color:#fff
    style B fill:#f97316,color:#fff
    style D fill:#f97316,color:#fff
    style E fill:#f97316,color:#fff
    style F fill:#f97316,color:#fff
    style G fill:#10b981,color:#fff
    style T fill:#6b7280,color:#fff
```

### What to ask the homeowner first

| Question | Why it matters |
|----------|----------------|
| What is the Frigate server's IP address? Is it fixed? | The driver stores the IP. Reserve it in DHCP. |
| What is the MQTT broker's IP address? Does it need a login? | Events, history and variables all come over MQTT. |
| Is Frigate's port 5000 reachable on the LAN? | The driver and the navigators use Frigate's unauthenticated port. See [Preparing Frigate](#preparing-frigate). |
| Do the cameras stream through go2rtc, with sub-streams named `<camera>_sub`? | Needed for video in the Control4 app. |
| Are the sub-streams H.264? | Control4 does not decode H.265. |
| Are the Control4 touchscreens and phones on the same network as Frigate? | Navigators fetch video straight from Frigate. See [Network](#network). |

---

## How It Works

```mermaid
graph LR
    subgraph FS["Frigate server"]
        F["Frigate API<br/>port 5000"]
        G["go2rtc<br/>RTSP 8554, API 1984"]
    end

    M["MQTT broker<br/>port 1883"]

    subgraph C4["Control4 controller"]
        NVR["Frigate NVR driver<br/><i>one per project</i>"]
        CAM["Frigate Camera drivers<br/><i>one per camera</i>"]
    end

    subgraph NAV["Navigators"]
        TS["Touchscreens,<br/>on-screen"]
        APP["Control4 app"]
    end

    F -->|publishes detections| M
    NVR -->|reads camera list| F
    NVR -->|checks sub-streams| G
    NVR -->|subscribes| M
    NVR -->|creates, configures,<br/>routes events| CAM
    CAM -.->|hands out<br/>stream addresses| TS
    CAM -.-> APP
    TS -->|MJPEG, snapshots| F
    APP -->|RTSP H.264| G
    APP -->|snapshots| F

    style F fill:#3b82f6,color:#fff
    style G fill:#3b82f6,color:#fff
    style M fill:#3b82f6,color:#fff
    style NVR fill:#f97316,color:#fff
    style CAM fill:#f97316,color:#fff
    style TS fill:#8b5cf6,color:#fff
    style APP fill:#8b5cf6,color:#fff
```

Arrows point from the device that opens the connection. Video never passes through the controller: the camera driver tells each navigator where the stream is, and the navigator fetches it from Frigate itself.

Two drivers work together:

| Driver | Purpose |
|--------|---------|
| **Frigate NVR** | Connects to Frigate. Finds cameras. Subscribes to MQTT for detection events and routes them. Creates and manages camera drivers. Keeps both drivers up to date if Auto Update is on. *Add one per project.* |
| **Frigate Camera** | Standard Control4 camera. Provides the video and snapshot addresses. Fires events, sets variables, records history, supplies notification images. *Created by the NVR driver — one per camera.* |

---

## Requirements

| Requirement | Details |
|-------------|---------|
| **Control4 OS** | 3.3.0 or newer (needed for `C4:MQTT` and `C4:AddDevice`). Developed and tested on OS 3.4.3. Sound in the app needs 3.4.2 or newer. |
| **Frigate NVR** | 0.14 or newer, with go2rtc (bundled with Frigate) |
| **MQTT broker** | Mosquitto or similar, reachable from the controller, without TLS |
| **Composer Pro** | To load the drivers and program events |
| **Control4 agents** | **History** and **Navigation** for app history. **Push Notification** for notifications. |

### Network

Two kinds of device talk to Frigate, and they need different things.

| From | To | Port | Used for |
|------|----|:----:|----------|
| Controller | Frigate | 5000 | Finding cameras, status checks |
| Controller | Frigate (go2rtc API) | 1984 | Finding out which cameras have a sub-stream |
| Controller | MQTT broker | 1883 | Detection events |
| Touchscreens, on-screen navigators | Frigate | 5000 | MJPEG video, snapshots |
| Phones and tablets (Control4 app) | Frigate (go2rtc) | 8554 | RTSP video |
| Phones and tablets (Control4 app) | Frigate | 5000 | Snapshots, notification images |
| Controller | `api.github.com`, GitHub's download servers | 443 | [Auto Update](#auto-update) only |

> **Important for sites with VLANs:** it is not enough for the controller to reach Frigate. Every touchscreen and phone that shows a camera needs its own route to the Frigate server on ports 5000 and 8554.

If port 1984 is blocked, the driver still works but cannot tell which cameras lack a sub-stream. It assumes they all have one, and single-stream cameras show no video in the app until you set **Use Sub Stream** to **No** on them by hand.

The video ports (5000 and 8554) are fixed in this release.

---

## Preparing Frigate

Most Docker-based Frigate installs already meet these. Check all four before going to site.

### 1. Port 5000 must be reachable

The driver and the navigators use Frigate's **unauthenticated** API port, 5000. Since Frigate 0.14 the port with a login page is 8971; the driver does not support it. In Docker, port 5000 must be published in the container's port list — recent Frigate examples leave it out.

To check, open `http://<frigate-ip>:5000/api/version` from a computer on the Control4 network. You should see a version number.

> Port 5000 has no login. Anyone on that network can view the cameras. Keep it on a trusted LAN and never forward it to the internet.

### 2. MQTT must be enabled

Frigate must be connected to an MQTT broker, using its default topic prefix (`frigate`). No other MQTT configuration is needed; Frigate publishes everything the driver uses by default.

### 3. Cameras must stream through go2rtc, with the expected names

The Control4 app plays `rtsp://<frigate-ip>:8554/<name>`, where `<name>` is:

- `<frigate camera name>_sub` when **Use Sub Stream** is **Yes** (the default)
- `<frigate camera name>` when it is **No**

So go2rtc needs streams with exactly those names, and Frigate must pull its camera feeds **through go2rtc** so those streams stay active:

```yaml
go2rtc:
  streams:
    front_door:                       # same name as the Frigate camera
      - rtsp://user:pass@192.168.1.100:554/main
    front_door_sub:                   # same name plus _sub
      - rtsp://user:pass@192.168.1.100:554/sub

cameras:
  front_door:
    ffmpeg:
      inputs:
        - path: rtsp://127.0.0.1:8554/front_door_sub   # through go2rtc
          roles: [detect]
        - path: rtsp://127.0.0.1:8554/front_door       # through go2rtc
          roles: [record]
```

**Not this:**

```yaml
# Frigate pulls straight from the camera. go2rtc has no active source,
# so its RTSP server answers 404 and the Control4 app shows no video.
cameras:
  front_door:
    ffmpeg:
      inputs:
        - path: rtsp://user:pass@192.168.1.100:554/sub
          roles: [detect]
```

If your go2rtc streams use other names (`front_door_main`, `front_door_low`), add streams with the names above. Touchscreens are unaffected either way: their MJPEG video and all snapshots come from Frigate's API, not go2rtc.

<details>
<summary>Cameras with non-standard RTSP authentication</summary>

Some devices (for example Speco NVRs, which use an MD5-uppercase digest) are rejected by go2rtc's built-in RTSP client. The workaround is go2rtc's `ffmpeg:` source with `#video=copy#audio=copy`, which passes the stream through without re-encoding. Put `ffmpeg:rtsp://...#video=copy#audio=copy` sources in a `go2rtc_overrides.yml` file, and add a wrapper script at `/config/go2rtc` that appends `-config=/config/go2rtc_overrides.yml` so it loads after Frigate's generated config.

</details>

### 4. Use H.264 sub-streams

Control4 navigators show at most 720p and **cannot decode H.265**. A 720p H.264 sub-stream per camera avoids any transcoding. Set this in the camera's own web interface.

### Optional, for particular features

| Feature | Frigate setting needed |
|---------|------------------------|
| Detection snapshots in push notifications | `snapshots: enabled: true` for the camera |
| `Audio: …` events | `audio: enabled: true`, with the sounds you want under `listen` |
| Zone and loitering events | Zones defined on the camera; `loitering_time` set on the zone for loitering |
| Events for a label | The label listed under `objects: track` |

---

## Installation Guide

### Step 1 — Load the Drivers

1. Download the two `.c4z` driver files from the [latest release](https://github.com/mattstein111/control4-frigate/releases/latest) on GitHub:
   - `frigate-nvr.c4z`
   - `frigate-camera.c4z`

   > Test builds (`-beta`, `-rc`) are published as GitHub **prereleases** and are visible only on the [full releases page](https://github.com/mattstein111/control4-frigate/releases). `Latest` always points at the most recent stable build.

2. In Composer Pro, go to **Driver → Add or Update Driver or Agent**
3. Browse to each `.c4z` file and add it. Repeat for both files.

> **Important:** Both files must be loaded before creating cameras. The NVR driver creates camera devices from the camera driver file.

### Step 2 — Add the NVR Driver

1. In the **Search** tab on the right side of System Design, search for **Frigate**
2. You should see two results: **Frigate NVR** and **Frigate Camera**
3. Double-click **Frigate NVR** to add it to your project (any room — the equipment room is typical)
4. Select the driver in the project tree and set these properties:

| Property | What to Enter |
|----------|---------------|
| **Frigate Host** | IP address of the Frigate server (e.g., `10.0.1.50`) |
| **Frigate Port** | Leave at `5000` |
| **Frigate Username / Password** | Leave blank. See [NVR driver properties](#nvr-driver-properties) for the one case where they apply. |
| **MQTT Broker** | Filled in from Frigate's own configuration as soon as Frigate Host is set. **Check it** — see the note below. |
| **MQTT Port** | Usually `1883` |
| **MQTT Username / Password** | Only if the broker requires a login |
| **Use Sub Streams** | **Yes** (recommended). Set to No only if no camera has a `_sub` stream. |

> **Check the MQTT Broker value.** The driver copies whatever address Frigate itself uses for the broker. When Frigate and the broker run on the same machine that is often a Docker name such as `mosquitto`, or `127.0.0.1`, which means nothing to the controller. If you see anything other than a LAN IP address, replace it with the broker's IP.

> The NVR driver is a combo driver, so there is no Camera Properties panel. Everything is in the driver's own property list.

5. Check the read-only status properties:
   - **Frigate Status** shows `Online — Frigate X.X.X`
   - **MQTT Status** shows `Connected`
   - **Cameras in Frigate** shows a number (e.g., `13`)

If either status is wrong, see [Status values](#status-values) and [Troubleshooting](#troubleshooting).

### Step 3 — Create the Cameras

1. On the driver's **Actions** tab, click **Create / Relink Cameras**
2. The driver asks Frigate for its cameras and creates a camera driver for each
3. The cameras appear in the project tree in the same room as the NVR driver, named `Frigate — Front Door`, `Frigate — Driveway` and so on
4. **Cameras in Control4** and **Managed Cameras** update to match
5. Cameras with no `_sub` stream in go2rtc (e.g., single-stream door stations) are set to use the main stream

> **Safe to re-run.** It adds only cameras that are missing and refreshes the settings of the rest. It never creates duplicates.

### Step 4 — Assign Cameras to Rooms

Drag each camera to the room where it is installed. Each camera is an independent device and can live in any room.

### Step 5 — Rename the Cameras

Click **Synchronize Cameras with Frigate**. Every camera is renamed to its Frigate name in title case, dropping the `Frigate —` prefix:

| Frigate name | Name in Control4 |
|--------------|------------------|
| `front_door` | **Front Door** |
| `driveway_to_gate` | **Driveway To Gate** |
| `garage_internal` | **Garage Internal** |

If you would rather choose the names yourself, skip this step and rename each camera in Composer.

> **Synchronize renames every camera, every time.** If you have given a camera your own name in Composer, running Synchronize later puts the Frigate name back. To refresh camera settings without renaming, use **Create / Relink Cameras** instead.

### Step 6 — Add the Agents

In **Agents**, add any of these the project does not already have:

| Agent | Needed for |
|-------|------------|
| **History** | Event history. Without it, history records are discarded and nothing warns you. |
| **Navigation** | Opening the camera from a history entry or notification. |
| **Push Notification** | [Push notifications](#push-notifications). |

### Step 7 — Verify Video

1. Select any camera driver in the project tree
2. Go to the **Camera Test** tab in Properties
3. Click **Get Snapshot URL** then **Test** — should pass
4. Click **Get MJPEG URL** then **Test** — should pass
5. Open the camera on a touchscreen **and** in the Control4 app on a phone. They use different streams, so check both.

> **RTSP Camera Test** may fail for cameras with HEVC (H.265) sub-streams — this is expected. The Control4 test tool only validates H.264 RTSP. Video will still work in the mobile app via MJPEG fallback. For full RTSP support, configure your cameras' sub-streams as H.264.

### Step 8 — Program Events

Detection events are already flowing. Select a camera in **Programming** to see its events. See [Detection Events](#detection-events) and [Programming Examples](#programming-examples).

---

## What the Customer Sees

### Live video

- Each camera appears under **Security → Cameras** in the room it is assigned to, in the standard Control4 camera viewer
- Touchscreens and on-screen navigators show MJPEG video
- The Control4 app shows RTSP H.264 video
- There are no pan, tilt or zoom controls

### History

Each detection is recorded against the camera and appears in the Control4 app's history and in the History agent:

- *Person Detected* / *Person Left*, and the same for cars and packages
- *Dog Detected*, *Cat Detected*
- *Motion Detected* / *Motion Stopped*
- *Zone Entered* / *Zone Exited*
- *Loitering Detected*
- *Audio: Speech*, *Audio: Bark* and the other sounds
- *Camera Online* / *Camera Offline*
- *Detection Enabled* / *Disabled*, *Recording Enabled* / *Disabled*
- Anything else Frigate tracks, under its own name — *Bicycle Detected*, *Truck Left*

An entry shows the event name, the camera and the time. It does not show the zone name or a picture.

Loitering, Camera Offline, Detection Disabled and Recording Disabled are recorded as warnings. Everything else is informational.

A busy camera produces a lot of motion entries. That is Frigate's motion detection, and it is tuned in Frigate (motion masks and sensitivity), not in the driver.

### Push notifications

When you program one, the customer receives a notification with Frigate's snapshot of the detection. See [Push Notifications](#push-notifications).

### Audio — Working, With a Caveat

**In-stream audio plays in the Control4 app** when the camera's audio reaches Control4 as **G.711 μ-law (PCMU) at 8 kHz**. Control4 OS 3.4.2 or newer is required. G.711 A-law (PCMA) and AAC are not supported — per Control4's Camera Agent specification.

**The important detail: pass PCMU through, don't transcode it.** Audio works when the camera itself emits PCMU and go2rtc copies the stream (`-c:a copy`). It did **not** work when go2rtc transcoded some other codec to PCMU via an `#audio=pcmu` source directive — Navigator showed the audio icon but played no sound.

So if you have no audio:

1. **Configure the camera to output G.711 μ-law natively**, if it supports it. Many cameras offer PCMU/G.711u as an audio option in their web UI, sometimes on a secondary stream profile.
2. **Let go2rtc pass it through** rather than re-encoding. Avoid `#audio=pcmu` on a source whose audio is already something else — that path produced silence.
3. **Confirm what is actually being served** before blaming Control4:
   ```sh
   ffprobe -rtsp_transport tcp rtsp://<frigate-host>:8554/<camera>
   ```
   You want `Audio: pcm_mulaw, 8000 Hz`.

**Note on payload types.** go2rtc advertises PCMU on dynamic RTP payload type 97 (`a=rtpmap:97 PCMU/8000`) rather than the RFC 3551 static type 0. This was previously suspected of being the blocker; it is not — audio plays with PT 97. If audio is failing for you, look at whether the stream is transcoded rather than at the payload type.

Audio-detection events (Speech / Bark / Scream, etc.) are entirely separate — they flow via MQTT and work regardless of whether live audio plays.

### Away from home

Viewing cameras in the Control4 app away from home has been validated with this driver. It depends on the Control4 system's own remote access being set up and working, as it does for any other camera.

---

## Push Notifications

### Setting one up

1. Add the **Push Notification** agent if the project does not have it. The customer needs an active Control4 subscription that includes notifications.
2. In the agent, create a notification — for example *Person at the front door* — and choose the Front Door camera as its attachment.
3. In **Programming**, select the camera's `Person Detected` event and add the agent's action that sends that notification.

### Which picture is attached

The driver attaches Frigate's snapshot of the most recent detection on that camera — the full frame at the moment of detection, with a box around what was detected. Without this, the picture would be the live view at the moment the notification is built, by which time the subject has usually left the frame.

```mermaid
flowchart TD
    A["Programming sends a notification<br/>with this camera attached"] --> B{"Freshness property<br/>set to Off?"}
    B -->|Yes| L["Live view, right now"]
    B -->|No| C{"A detection on this camera<br/>within the freshness window?"}
    C -->|No| L
    C -->|Yes| D{"Did Frigate save<br/>a snapshot for it?"}
    D -->|No| L
    D -->|Yes| E["Frigate's snapshot of that detection,<br/>with bounding box"]

    style E fill:#10b981,color:#fff
    style L fill:#6b7280,color:#fff
    style A fill:#f97316,color:#fff
```

The window is set per camera, with the **camera** driver's **Notification Image Freshness (seconds)** property:

| Setting | Effect |
|---------|--------|
| `60` (default) | Use the detection snapshot when the detection is at most 60 seconds old |
| `30` / `120` / `300` | The same, with a shorter or longer window |
| `Off` | Always use the live view |

Things to know:

- **The picture is the camera's latest detection, not necessarily the event you programmed.** Control4 does not tell the driver which event triggered a notification. A motion or sound notification sent shortly after a person was detected shows the person.
- **Older detections are never used.** Outside the window the picture is the live view, so a motion notification never shows someone from twenty minutes ago.
- **Frigate must be saving snapshots** for the camera (`snapshots: enabled: true`), or the live view is used.
- After the camera driver restarts, the live view is used until the next detection.
- The picture's address points at the Frigate server on the LAN, exactly as the live snapshot's always has. Whether pictures load in notifications received away from home is unchanged by this feature.

---

## Detection Events

```mermaid
graph LR
    CAM["IP camera"] -->|video| FR["Frigate<br/>AI detection"]
    FR -->|counts, motion,<br/>sounds, events| MQTT["MQTT broker"]
    MQTT --> NVR["NVR driver"]
    NVR -->|routes by<br/>camera name| CAMERA["Camera driver"]
    CAMERA --> E["Fires event<br/><i>Composer programming</i>"]
    CAMERA --> V["Sets variable<br/><i>conditionals</i>"]
    CAMERA --> H["Records history<br/><i>Control4 app</i>"]
    CAMERA --> N["Remembers event id<br/><i>notification picture</i>"]

    style CAM fill:#6b7280,color:#fff
    style FR fill:#3b82f6,color:#fff
    style MQTT fill:#3b82f6,color:#fff
    style NVR fill:#f97316,color:#fff
    style CAMERA fill:#f97316,color:#fff
    style E fill:#10b981,color:#fff
    style H fill:#10b981,color:#fff
    style V fill:#10b981,color:#fff
    style N fill:#10b981,color:#fff
```

### Programmable Events

These appear in Composer Pro's **Programming** view under each camera:

| Event | When It Fires |
|-------|---------------|
| **Person Detected** | The camera's person count goes from zero to one or more |
| **Person Left** | The person count returns to zero |
| **Car Detected** | A car appears |
| **Car Left** | All cars have left |
| **Dog Detected** | A dog appears |
| **Cat Detected** | A cat appears |
| **Package Detected** | A package appears |
| **Package Left** | The package is no longer there |
| **Object Detected** | Any tracked object appears. Fires alongside the specific events above, and on its own for labels without one (bicycle, truck…) |
| **Object Left** | Any object type's count returns to zero. This is the "left" event for dogs and cats. |
| **Motion Detected** | Frigate reports motion |
| **Motion Stopped** | Motion ends |
| **Zone Entered** | An object is counted in **any** zone on this camera |
| **Zone Exited** | An object type's count in **any** zone on this camera returns to zero |
| **Loitering Detected** | Frigate flags an object as loitering in **any** zone on this camera |
| **Camera Online** | The **Frigate server** comes online. Fires on every camera. |
| **Camera Offline** | The **Frigate server** shuts down. Fires on every camera. |
| **Audio: Speech** | Frigate hears speech |
| **Audio: Bark** | A dog bark |
| **Audio: Scream** | A scream |
| **Audio: Yell** | A yell |
| **Audio: Fire Alarm** | A fire alarm |
| **Audio: Glass Breaking** | Breaking glass (Frigate's `glass` and `shatter` labels) |
| **Audio: Car Alarm** | A car alarm |
| **Audio Detected** | Any sound Frigate detects, including ones without an event of their own |
| **Detection Enabled** | Object detection is switched on for this camera in Frigate |
| **Detection Disabled** | Object detection is switched off |
| **Recording Enabled** | Recording is switched on for this camera in Frigate |
| **Recording Disabled** | Recording is switched off |

> **Two things to know before you program.**
>
> **Zone and loitering events do not say which zone, or what kind of object.** There is one `Zone Entered` event per camera, shared by all of its zones. You can program "something entered a zone on the Driveway camera", but not "a car entered the No Parking zone" if that camera has a second zone. Where it matters, give the zone its own camera in Frigate, or keep one zone per camera.
>
> **`Camera Offline` is about Frigate, not the individual camera.** It fires on all cameras together when the Frigate server announces it is going down. A single camera losing power or network does not fire it.

### Composer Variables

Available under each camera for conditional programming:

| Variable | Type | Value / example use |
|----------|------|---------------------|
| `PERSON_DETECTED` | Boolean | True while a person is in view. "If person detected, turn on lights" |
| `CAR_DETECTED` | Boolean | True while a car is in view |
| `DOG_DETECTED` | Boolean | True while a dog is in view |
| `CAT_DETECTED` | Boolean | True while a cat is in view |
| `PACKAGE_DETECTED` | Boolean | True while a package is in view. "If a package is still there at 9 pm, send a reminder" |
| `MOTION_DETECTED` | Boolean | True while Frigate reports motion |
| `LOITERING_DETECTED` | Boolean | True from a loitering event until a zone on this camera empties |
| `CAMERA_ONLINE` | Boolean | False while the Frigate server is down |
| `DETECTION_ENABLED` | Boolean | Frigate's detect switch for this camera |
| `RECORDING_ENABLED` | Boolean | Frigate's record switch for this camera |
| `PERSON_COUNT` | Number | People in view now. "If person count > 2, alert homeowner" |
| `CAR_COUNT` | Number | Cars in view now |
| `PERSON_LAST_SEEN` | String | When a person was last seen |
| `CAR_LAST_SEEN` | String | When a car was last seen |
| `DOG_LAST_SEEN` | String | When a dog was last seen |
| `CAT_LAST_SEEN` | String | When a cat was last seen |
| `PACKAGE_LAST_SEEN` | String | When a package was last seen |
| `MOTION_LAST_SEEN` | String | When motion was last detected |
| `LOITERING_LAST_SEEN` | String | When loitering was last flagged |
| `AUDIO_LAST_HEARD` | String | When any sound was last detected |
| `SPEECH_LAST_HEARD` | String | When speech was last heard |
| `BARK_LAST_HEARD` | String | When a bark was last heard |
| `SCREAM_LAST_HEARD` | String | When a scream was last heard |
| `YELL_LAST_HEARD` | String | When a yell was last heard |
| `FIRE_ALARM_LAST_HEARD` | String | When a fire alarm was last heard |
| `GLASS_BREAKING_LAST_HEARD` | String | When breaking glass was last heard |
| `CAR_ALARM_LAST_HEARD` | String | When a car alarm was last heard |

Timestamps are text in the form `2026-12-01 18:42:07`, in the controller's local time. They are useful on a touchscreen or in a notification; Composer cannot do date arithmetic on them.

### Which detections reach Control4

The driver listens for exactly the labels your Frigate is configured to produce. It reads `objects.track` and `audio.listen` from Frigate's own configuration — including per-camera overrides — whenever it reads the camera list.

- Labels with their own event — `person`, `car`, `dog`, `cat`, `package`, and the sounds in the table above — fire that event.
- Any other label fires the generic `Object Detected` / `Audio Detected` event and is recorded in history under its own name, so nothing is lost.

**After adding a label in Frigate** (say `package` on a porch camera), restart Frigate, then run **Create / Relink Cameras**. That re-reads the configuration and tells each camera which labels it now has. With the NVR driver's **Log Level** at `3 - Info`, the driver prints what it resolved:

```
Subscribed to objects: car, package, person | audio: bark, car_alarm, fire_alarm, glass, scream, shatter, speech, yell
```

If Frigate's configuration cannot be read, the driver falls back to a built-in label list and logs a warning.

---

## Programming Examples

### Turn on the porch light when a person is detected

| Field | Value |
|-------|-------|
| **Event** | `Person Detected` on the **Front Door** camera |
| **Action** | Turn On → **Porch Light** |

### Turn on driveway lights when a car arrives at night

| Field | Value |
|-------|-------|
| **Event** | `Car Detected` on the **Driveway** camera |
| **Conditional** | Time is between Sunset and Sunrise |
| **Action** | Turn On → **Driveway Lights**, then turn off after 5 minutes |

### Notify when a package arrives

| Field | Value |
|-------|-------|
| **Event** | `Package Detected` on the **Front Door** camera |
| **Action** | Send Push Notification → "Package delivered", with the Front Door camera attached |

### Notify on loitering

| Field | Value |
|-------|-------|
| **Event** | `Loitering Detected` on the **Street** camera |
| **Action** | Send Push Notification → "Someone is loitering at the street" |

### Only act when someone is actually there

| Field | Value |
|-------|-------|
| **Event** | `Motion Detected` on the **Patio** camera |
| **Conditional** | `PERSON_DETECTED` on the **Patio** camera is True |
| **Action** | Turn On → **Patio Lights** |

### Alert when Frigate goes down

| Field | Value |
|-------|-------|
| **Event** | `Camera Offline` on **one** camera (it fires on all of them together, so program it once) |
| **Action** | Send Push Notification → "Camera system offline" |

---

## Reference

### NVR driver properties

| Property | Default | Description |
|----------|---------|-------------|
| **Frigate Host** | *required* | IP address of the Frigate server |
| **Frigate Port** | `5000` | Port for the NVR driver's own API calls. Camera video and snapshots always use port 5000, whatever is set here. |
| **Frigate Username**, **Frigate Password** | blank | Sent as HTTP Basic auth on the NVR driver's API calls only — for a Frigate reached through a reverse proxy that asks for it. They are not Frigate's own login, and camera video is never authenticated. Leave blank for a normal install. |
| **MQTT Broker** | from Frigate | Broker IP address. Filled in from Frigate's configuration while blank. |
| **MQTT Port** | `1883` | Broker port |
| **MQTT Username**, **MQTT Password** | blank | Only if the broker requires a login |
| **Use Sub Streams** | Yes | Default for new cameras. Cameras with no `_sub` stream are switched to the main stream automatically. |
| **Auto Update** | Off | `Off`, `Release` or `Beta`. See [Auto Update](#auto-update). |
| **Log Level**, **Log Mode** | `2 - Warning`, `Off` | See [Debugging](#debugging) |

Read-only:

| Property | Shows |
|----------|-------|
| **Driver Version** | The driver's internal build number (e.g. `51`) |
| **Driver Release** | The installed release (e.g. `v1.0.0`). Quote this when asking for help. |
| **Frigate Status**, **MQTT Status** | See [Status values](#status-values) |
| **Cameras in Frigate** | Number of cameras in Frigate's configuration |
| **Cameras in Control4** | Number of camera drivers this NVR driver manages |
| **Managed Cameras** | Frigate names of the managed cameras |
| **Unmatched Cameras** | Names seen on MQTT that have no camera driver. For a real camera, run **Create / Relink Cameras**. Frigate zone names can also show up here; they are harmless ([#46](https://github.com/mattstein111/control4-frigate/issues/46)). |
| **Latest Available Version** | Newest release on the selected update channel |
| **Update Download URL** | Release page, when an update is waiting |

### Camera driver properties

| Property | Default | Description |
|----------|---------|-------------|
| **Frigate Host** | set by the NVR driver | IP address of the Frigate server |
| **Camera Name** | set by the NVR driver | The camera's name in Frigate (`front_door`). This is not the name the customer sees; rename the device in Composer for that. |
| **Use Sub Stream** | Yes | **Yes**: the app plays `<camera>_sub`. **No**: it plays `<camera>`. |
| **Notification Image Freshness (seconds)** | `60` | See [Push Notifications](#push-notifications) |
| **Log Level**, **Log Mode** | `2 - Warning`, `Off` | See [Debugging](#debugging) |

Read-only:

| Property | Shows |
|----------|-------|
| **Driver Version** | The driver's internal build number (e.g. `46`) |
| **Camera Status** | `Online — <camera>` when the controller can fetch a snapshot; `Offline — <camera> (reason)` when it cannot; `Offline` while Frigate is down; `Not Configured` when Frigate Host or Camera Name is blank |
| **Last Event** | The most recent detection and when it happened |
| **Last Motion** | When motion was last detected |

### NVR driver actions

| Action | Description |
|--------|-------------|
| **Create / Relink Cameras** | Reads the camera list from Frigate. Adopts Frigate Camera drivers already in the project that this NVR driver is not tracking, then creates drivers for cameras that have none. Existing cameras are sent the current host, sub-stream setting and detection labels. Never creates duplicates. |
| **Synchronize Cameras with Frigate** | Everything Create / Relink does, then renames **every** managed camera to its Frigate name. Replaces names you set by hand. |
| **Reconnect MQTT** | Drops and re-opens the MQTT connection. Use if detection events stop. |
| **Check Frigate Status** | Tests the Frigate API and shows the Frigate version. Also reconnects MQTT if it is down. |
| **Check for Updates Now** | Checks GitHub for a newer release. With Auto Update `Off` it only reports. With a channel selected it also installs. |
| **Remove All Cameras** | Clears the NVR driver's list of cameras. The camera drivers stay in the project; delete them in Composer. Any left behind are adopted again when the NVR driver next starts or Create / Relink Cameras is run. |

What runs without being asked:

- **When the NVR driver starts:** tracking for deleted cameras is dropped, untracked camera drivers are adopted, and MQTT connects. It does **not** create cameras; run **Create / Relink Cameras** after adding a camera to Frigate.
- **Every 60 seconds:** Frigate Status is refreshed, and MQTT is reconnected if it is down.
- **Every 30 seconds while MQTT is down:** a reconnect attempt.
- **Every 24 hours:** an update check, if Auto Update is not `Off`.

### Status values

| Property | Value | Meaning |
|----------|-------|---------|
| Frigate Status | `Online — Frigate X.X.X` | Normal |
| Frigate Status | `Not Configured — set Frigate Host` | Frigate Host is blank |
| Frigate Status | `Offline — <reason>` | The controller cannot reach Frigate's API |
| Frigate Status | `API Error: <reason>` | Frigate answered with an error. `HTTP 401` means that port wants a login — use port 5000. |
| Frigate Status | `Frigate unavailable (MQTT)` | Frigate announced it is shutting down. Clears within a minute of Frigate returning. |
| Frigate Status | `Discovering...`, `Discovery complete — N added, M existing`, `Renamed N cameras`, `Cleared tracking of N cameras…` | Result of the last action. Returns to `Online` within a minute. |
| MQTT Status | `Connected` | Normal |
| MQTT Status | `Not Configured — set MQTT Broker` | MQTT Broker is blank |
| MQTT Status | `Connecting...` | If it stays here, the broker address or port is wrong or blocked |
| MQTT Status | `Connect failed: <reason>` | The broker refused the connection — usually the login. Retries every 30 seconds. |
| MQTT Status | `Disconnected` | Connection lost. Retries every 30 seconds. |
| MQTT Status | `Error: C4:MQTT() not available` | The controller's OS is older than 3.3.0 |

### Streams

| Stream | Port | Address | Used by | Notes |
|--------|:----:|---------|---------|-------|
| **MJPEG** | 5000 | `http://<host>:5000/api/<camera>` | Touchscreens, on-screen | Works with every Frigate camera. Only active while someone is watching. |
| **RTSP** | 8554 | `rtsp://<host>:8554/<camera>_sub` | Control4 app | Must be H.264. Needs the go2rtc stream names in [Preparing Frigate](#preparing-frigate). |
| **Snapshot** | 5000 | `http://<host>:5000/api/<camera>/latest.jpg` | All navigators | Frigate's latest frame |
| **Event snapshot** | 5000 | `http://<host>:5000/api/events/<id>/snapshot.jpg` | Push notifications | See [Push Notifications](#push-notifications) |

### MQTT topics

The NVR driver subscribes to these. Nothing needs configuring in Frigate; they are published by default.

| Topic | What it provides |
|-------|------------------|
| `frigate/available` | Frigate server online / offline |
| `frigate/events` | Loitering, and the event id used for notification pictures |
| `frigate/+/motion` | Motion `ON` / `OFF` per camera |
| `frigate/+/detect/state`, `frigate/+/recordings/state` | Detection and recording switched on or off |
| `frigate/+/<label>` | Object count per camera — one subscription per label Frigate tracks |
| `frigate/+/+/<label>` | Object count per zone |
| `frigate/+/audio/<label>` | Sound detections — one subscription per label Frigate listens for |

---

## Auto Update

The NVR driver can install future releases itself, straight from GitHub. The first install is always done in Composer; after that, setting **Auto Update** to a channel lets the driver check for, download and load new versions of both drivers on its own.

### Channels

| Value | What it does |
|-------|--------------|
| **Off** (default) | Never contacts GitHub on its own and never installs anything. Update by loading new files in Composer. |
| **Release** | Installs new stable releases. |
| **Beta** | Installs the newest release of any kind — test builds (`-beta`, `-rc`) and stable releases. |

### What happens

```mermaid
sequenceDiagram
    participant N as Frigate NVR driver
    participant G as GitHub Releases
    participant D as Director on the controller

    Note over N: Once a day, and when<br/>Auto Update is changed
    N->>G: What is the newest release on my channel?
    G-->>N: v1.x.y
    Note over N: Stops here unless it is<br/>newer than Driver Release
    N->>G: Download frigate-camera.c4z and frigate-nvr.c4z
    Note over N: Checks both are real .c4z files,<br/>saves both, then installs
    N->>D: Reload the camera driver
    N->>D: Reload the NVR driver
    D-->>N: Both drivers restart on the new version
```

### What to expect on site

- **Both drivers restart.** Detection events pause for a few seconds while MQTT reconnects.
- **Nothing in the project changes.** Rooms, names, properties and programming are kept.
- **Nobody is asked.** A new release installs within a day of being published, with no one on site approving it. If a release changes or removes an event, programming that used it changes with it. Breaking changes are called out in the [CHANGELOG](CHANGELOG.md) and release notes, but only a person reads those.
- **`Off` is the safe choice for a client system** you do not check regularly. `Release` suits systems where staying current matters more than choosing the moment. `Beta` is for your own test system.
- **The driver is not signed by Control4.** Updates are code published by this project's maintainer on GitHub. Decide whether that suits the site.

### Read-only properties

- **Driver Release** — the release installed now (e.g. `v1.0.0`)
- **Latest Available Version** — the newest release on the selected channel
- **Update Download URL** — the release page, when an update is waiting

### `Check for Updates Now` action

With **Auto Update** `Off`, it looks at the `Release` channel and reports what is available **without installing**. With a channel selected, it does what the daily check does — and installs a newer release if there is one.

### Safety

- **Both files or neither.** If a release does not contain both `.c4z` files, or either download fails, nothing is installed.
- **Download check.** A download is only saved if the server answered successfully and the file starts with the zip signature.
- **No install loops.** If the driver starts within 5 minutes of an install attempt, it skips its start-up check, so a release that fails to install cannot retry forever.

### Requirements

- The controller needs outbound HTTPS to `api.github.com` and GitHub's download servers.
- Both drivers must already be installed through Composer.

---

## Upgrading

### By hand

1. Download both `.c4z` files from the [release](https://github.com/mattstein111/control4-frigate/releases).
2. In Composer Pro, **Driver → Add or Update Driver or Agent**, and select each file.
3. The drivers in the project update in place. Check **Driver Release** on the NVR driver shows the new version.

You do **not** need to delete and re-add either driver. Rooms, names, properties and programming are kept.

### Coming to 1.0 from 0.8.x

1. **Check programming for removed events.** `Audio: Siren`, `Audio: Car Horn` and `Audio: Music` no longer exist, nor do `SIREN_LAST_HEARD`, `CAR_HORN_LAST_HEARD` and `MUSIC_LAST_HEARD`. Programming attached to them stops firing. Use `Audio Detected` instead.
2. **Run Create / Relink Cameras once.** This sends each camera the list of labels its Frigate camera produces. Until you do, detections of labels without their own event (bicycle, truck, Frigate+ labels) fire and are recorded, but may not appear in the Control4 app's history.
3. **Expect different notification pictures.** Notifications now carry the detection snapshot rather than the live view. To keep the old behaviour, set **Notification Image Freshness (seconds)** to `Off` on each camera.
4. **Expect new history entries.** Package, glass-breaking and car-alarm detections that were silently dropped before now arrive.

The full list is in the [CHANGELOG](CHANGELOG.md).

### Going back to an older version

Set **Auto Update** to `Off` first, or the driver will update itself again. Then load the older `.c4z` files the same way. Rolling back has not been tested by the maintainer; if Composer keeps the newer version, [open an issue](https://github.com/mattstein111/control4-frigate/issues).

### Removing the driver

Delete the camera drivers and the NVR driver from the project in Composer. Nothing is installed on, or changed in, Frigate.

---

## Troubleshooting

### Connection

| Symptom | Likely Cause | Fix |
|---------|-------------|-----|
| **Frigate Status: "Not Configured"** | Frigate Host is blank | Enter the Frigate server IP |
| **Frigate Status: "Offline"** | The controller can't reach Frigate's API | Open `http://<ip>:5000/api/version` from a computer on the controller's network. In Docker, check port 5000 is published. Check firewall rules. |
| **Frigate Status: "API Error: HTTP 401"** | The port in use requires a login | Set Frigate Port to `5000`, the unauthenticated port. Port 8971 is not supported. |
| **Frigate Status: "Frigate unavailable (MQTT)"** | Frigate restarted, or its "back online" message was missed | Wait up to 60 seconds; the driver re-checks by itself. Or click **Check Frigate Status**. |
| **MQTT Status: "Not Configured"** | MQTT Broker is blank and Frigate's config had no usable broker | Enter the broker IP |
| **MQTT Status stays "Connecting..."** | Wrong or unreachable broker address | If MQTT Broker shows a name like `mosquitto`, or `127.0.0.1`, replace it with the broker's LAN IP. Check the port and firewall. |
| **MQTT Status: "Connect failed"** | The broker refused the login | Enter MQTT Username and Password |
| **MQTT Status: "Disconnected"** | Broker restarted or unreachable | It retries every 30 seconds. Try **Reconnect MQTT**. |

### Cameras

| Symptom | Likely Cause | Fix |
|---------|-------------|-----|
| **Create / Relink finds 0 cameras** | Frigate has no cameras, or the config couldn't be read | `http://<ip>:5000/api/config` should list the cameras |
| **Create / Relink creates nothing** | `frigate-camera.c4z` isn't loaded on the controller | Load it (Step 1), then run the action again |
| **A camera added to Frigate doesn't appear** | Cameras aren't created automatically | Run **Create / Relink Cameras** |
| **Camera Status: "Not Configured"** | Frigate Host or Camera Name is blank | Run **Create / Relink Cameras**, or enter them by hand |
| **Camera Status: "Offline — …"** | The controller can't fetch the camera's snapshot | Check Camera Name matches Frigate exactly |
| **Cameras are named "Frigate — …"** | Synchronize hasn't been run | Run **Synchronize Cameras with Frigate**, or rename them in Composer |
| **My camera names were replaced** | Synchronize renames every camera | Rename them again; afterwards use **Create / Relink Cameras** rather than Synchronize |

### Video

| Symptom | Likely Cause | Fix |
|---------|-------------|-----|
| **No video on a touchscreen** | The touchscreen can't reach Frigate on port 5000 | From a computer on the touchscreen's network, open `http://<frigate-ip>:5000/api/<camera_name>` |
| **Video on touchscreens but not in the app** | go2rtc has no stream of the expected name, or no active source | Open `rtsp://<frigate-ip>:8554/<camera_name>_sub` in VLC. If it fails, see [Preparing Frigate](#preparing-frigate). |
| **Plays in VLC but not in the app** | The stream is H.265 | Set the camera's sub-stream to H.264 |
| **Door station / single-stream camera has no video in the app** | It has no `_sub` stream | Run **Create / Relink Cameras** (needs port 1984), or set **Use Sub Stream** to **No** on that camera |
| **Video at home but not away** | The Control4 system's remote access | Remote viewing works with this driver. Check that other remote features of the system work from the same phone. |
| **RTSP Camera Test fails** | H.265 sub-stream, or go2rtc stream inactive | Expected for H.265. For RTSP, use H.264 sub-streams. |
| **No sound in the app** | Audio isn't G.711 μ-law passed straight through | See [Audio](#audio--working-with-a-caveat) |

### Events, history and notifications

| Symptom | Likely Cause | Fix |
|---------|-------------|-----|
| **No detection events at all** | MQTT isn't connected | MQTT Status must be `Connected` |
| **No events on one camera** | The NVR driver isn't tracking it | Its Frigate name should be in **Managed Cameras**. If it's in **Unmatched Cameras**, run **Create / Relink Cameras**. |
| **Unmatched Cameras lists names that aren't cameras** | Frigate zone names | Harmless; ignore them ([#46](https://github.com/mattstein111/control4-frigate/issues/46)) |
| **A detection type never arrives** | Frigate isn't tracking that label on that camera, or the driver hasn't re-read the config | Add the label in Frigate, restart Frigate, run **Create / Relink Cameras** |
| **`Last Event` updates but programming doesn't run** | Programming is on a different event or camera | Check the event name. Dogs and cats have no "Left" event; use `Object Left`. |
| **Events fire but the app shows no history** | History or Navigation agent missing | Add both agents |
| **Some labels are missing from the app's history** | The camera hasn't been told its labels | Run **Create / Relink Cameras** |
| **No loitering events** | No `loitering_time` on the zone in Frigate | Set it in Frigate |
| **Notification shows an empty scene** | Detection older than the freshness window, or Frigate isn't saving snapshots | Lengthen the window; enable snapshots in Frigate |
| **Notification has no picture** | The camera isn't attached to the notification, or the phone can't reach Frigate | Attach the camera in the Push Notification agent |

If history is still missing, set the camera driver's **Log Mode** to `Print and Log` and **Log Level** to `4 - Debug`. The driver logs each history record's id when it is stored, and the specific failure when it is not.

### Debugging

Both drivers have **Log Mode** and **Log Level** properties:

| Property | Setting | Effect |
|----------|---------|--------|
| **Log Mode** | `Print` | Output appears in the **Lua** tab in Composer |
| **Log Mode** | `Log` | Output goes to the controller's system log |
| **Log Mode** | `Print and Log` | Both |
| **Log Level** | `3 - Info` | Connections, discovery, subscribed labels |
| **Log Level** | `4 - Debug` | MQTT routing, event firing, API calls, camera config |
| **Log Level** | `5 - Trace` | Every MQTT message (verbose) |

Set Log Mode back to `Off` when done — logging adds overhead.

> **Tip:** To follow one event end to end, turn on Debug + Print on both the NVR driver and the camera driver. The NVR's Lua tab shows the message arriving and being routed; the camera's shows the event firing.

---

## Known Limitations

- **One Frigate server per Control4 project.** A second NVR driver would take over the first one's cameras ([#45](https://github.com/mattstein111/control4-frigate/issues/45)).
- **Zone and loitering events do not identify the zone or the object.** One event per camera covers all its zones.
- **Camera Online / Offline reflect the Frigate server**, not each camera's own connection.
- **No pan, tilt or zoom** ([#32](https://github.com/mattstein111/control4-frigate/issues/32)).
- **No playback** of Frigate recordings or clips in Control4. History entries have no picture.
- **No two-way audio.**
- **No H.265.** Control4 navigators do not decode it.
- **Fixed ports for video:** 5000 and 8554. Frigate's authenticated port (8971) is not supported.
- **Fixed MQTT topic prefix:** `frigate`. No MQTT over TLS.
- **Fixed go2rtc stream names:** `<camera>` and `<camera>_sub`.
- **Notification pictures show the camera's latest detection**, not necessarily the event that triggered the notification.

---

## Frequently Asked Questions

**Does this require Docker?**
No. The driver uses Frigate's standard HTTP and MQTT interfaces and works with Docker, bare-metal or VM installs. Bare-metal installs are more likely to need the go2rtc changes in [Preparing Frigate](#preparing-frigate).

**Does it need a licence or a DriverCentral account?**
No. It is free and MIT licensed.

**Can I add cameras from multiple Frigate servers?**
Not in this release. Use one Frigate server per Control4 project ([#45](https://github.com/mattstein111/control4-frigate/issues/45)).

**What happens when a new camera is added to Frigate?**
Run **Create / Relink Cameras**. It adds the new camera and leaves the others as they are. Then move it to its room and rename it.

**What happens when a camera is removed from Frigate?**
Its driver stays in the project and shows no video. Delete it in Composer.

**What if the Frigate server's IP address changes?**
Change **Frigate Host** on the NVR driver, then run **Create / Relink Cameras** to pass the new address to every camera.

**Do I need to configure anything in Frigate?**
See [Preparing Frigate](#preparing-frigate). In short: port 5000 reachable, MQTT enabled, cameras routed through go2rtc with `<camera>` and `<camera>_sub` streams, H.264 sub-streams.

**What if the homeowner doesn't have an MQTT broker?**
Live video still works on every navigator. Events, history, variables and detection snapshots all need MQTT. Mosquitto is easy to set up and often runs on the same server as Frigate.

**Will this slow down the Frigate server?**
Negligibly. MJPEG streams run only while someone is watching. RTSP is passed through. Snapshots are ones Frigate already makes. The MQTT subscription is light.

**Why is the NVR driver a combo driver?**
So it appears in Composer's driver search without showing a Camera Properties panel it doesn't need.

**My door station / single-stream camera doesn't show video in the app.**
The driver looks for a go2rtc stream named `<camera>_sub`. If there isn't one, run **Create / Relink Cameras** — it notices and switches that camera to the main stream. Or set **Use Sub Stream** to **No** on that camera yourself.

**Can I update the driver without losing room assignments and programming?**
Yes. Load the new `.c4z` files and the drivers update in place — see [Upgrading](#upgrading). If you ever do delete and re-add the NVR driver, the existing camera drivers are adopted by the new one with their rooms and programming intact; you only need to re-enter the NVR driver's properties.

**How do I enable debug logging?**
See [Debugging](#debugging).

---

## Support

This is a community driver, written and maintained by one person and released under the MIT licence, with no warranty.

- It is **not** made, endorsed or supported by Control4 or Snap One, and is not signed or distributed through DriverCentral. Control4 technical support will not help with it.
- It is not part of the Frigate project.
- It is developed and tested on Control4 OS 3.4.3 against one live Frigate system. Other versions are expected to work within the [Requirements](#requirements), and reports are welcome.

For help, [open an issue](https://github.com/mattstein111/control4-frigate/issues/new?template=bug_report.md). Include the NVR driver's **Driver Release**, your Control4 OS version, your Frigate version and how Frigate is installed, and debug output from the Lua tab if you can.

Changes in each version are in the [CHANGELOG](CHANGELOG.md). To contribute, see [CONTRIBUTING](CONTRIBUTING.md).

---

## Building from Source

```bash
git clone https://github.com/mattstein111/control4-frigate.git
cd control4-frigate
./build.sh all
```

Output in `dist/`:
- `frigate-camera.c4z`
- `frigate-nvr.c4z` (larger — it carries the Navigator icon set)

A `.c4z` is a ZIP file containing the driver XML, Lua, and documentation.

To run the tests (they need LuaJIT, which matches the Control4 runtime):

```bash
luajit test/driver_test.lua camera-driver/driver.lua
luajit test/nvr_test.lua nvr-driver/driver.lua
```

### Project Structure

```
control4-frigate/
├── README.md
├── CHANGELOG.md
├── CONTRIBUTING.md
├── LICENSE
├── build.sh                    # Packages .c4z driver files
├── .github/workflows/
│   ├── build.yml               # Build .c4z and run tests on every push / PR
│   └── release.yml             # Attach .c4z to tagged releases (auto-prerelease for -beta/-rc/-alpha)
├── camera-driver/
│   ├── driver.xml              # Camera proxy manifest (events, properties, capabilities)
│   ├── driver.lua              # Streams, detection event handling, history, variables
│   └── www/documentation.html  # Help page shown in Composer Pro
├── nvr-driver/
│   ├── driver.xml              # NVR controller manifest (actions, properties)
│   ├── driver.lua              # Discovery, MQTT client, event routing, auto update
│   └── www/
│       ├── documentation.html  # Help page shown in Composer Pro
│       └── icons/              # device_sm/lg + experience_* ladder + logo.svg
├── test/
│   ├── driver_test.lua         # Camera driver regression tests
│   └── nvr_test.lua            # NVR driver regression tests
└── dist/                       # Built .c4z files (gitignored)
```

---

## Related Projects

- [Frigate NVR](https://frigate.video) — open-source NVR with AI object detection
- [go2rtc](https://github.com/AlexxIT/go2rtc) — camera restreaming server (bundled with Frigate)
- [DriverWorks SDK](https://control4.github.io/docs-driverworks-introduction/) — Control4 driver development documentation
- [Annex4 Generic Camera](https://github.com/annex4-inc/control4-generic-camera) — reference open-source Control4 camera driver

## License

MIT License — see [LICENSE](LICENSE).

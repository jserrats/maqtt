# callstatus

![](image.png)

A tiny macOS background service that detects when you're **in a work call** — i.e. when
any app is using your **microphone or camera** — and mirrors it into **Home Assistant**
over MQTT as two entities under one device (named after your Mac):

- a **binary sensor** — on when you're in a call;
- a **sensor** — the name of the app using the mic/camera (e.g. `zoom.us`,
  `Google Chrome`, or `Camera` for camera-only apps we can't name; `None` when idle).

Use it to trigger automations: turn on an "on air" light, set Do Not Disturb, pause the
living-room speaker, etc.

## How it works

- **Microphone:** reads the per-process CoreAudio property
  `kAudioProcessPropertyIsRunningInput` to see whether any *app* is capturing input.
  (This is more reliable than the per-device flag, which some USB audio gadgets leave
  stuck "on" even when idle.)
- **Camera:** reads CoreMediaIO's `kCMIODevicePropertyDeviceIsRunningSomewhere`.
- Both are property reads and never capture, so **the service does not require — or
  prompt for — camera/microphone permission**.
- The **app name** comes from the mic-using process's PID (resolved via
  `NSRunningApplication`). macOS exposes no per-app camera API, so an app using *only* the
  camera is reported generically as `Camera`.
- It's event-driven: property listeners fire the moment a device starts/stops, so the
  sensor flips within about a second. A lightweight 2-second reconcile re-reads the true
  state as a backstop, since some apps (notably Chrome, via its helper processes) don't
  always deliver a "stopped" notification when a call ends.
- State is published to Home Assistant using the [MQTT discovery](https://www.home-assistant.io/integrations/mqtt/#mqtt-discovery)
  protocol, so the sensor appears automatically — no YAML editing in HA.
- A Last Will marks the sensor **unavailable** if the Mac sleeps or the service stops.

The Home Assistant **device is named after your Mac's hostname**, and all topics/ids are
derived from it, so several Macs can share one broker without colliding.

## Requirements

- macOS 14+ (uses the per-process CoreAudio API) and the Swift toolchain (`swift --version`).
- An MQTT broker reachable from the Mac (e.g. the Home Assistant Mosquitto add-on) with
  the MQTT integration enabled in HA.

## Setup

```sh
./install.sh
```

On the first run (when no config exists yet) the installer **prompts you** for your MQTT
broker host, port, username/password, and a few optional settings, writes them to
`~/.config/callstatus/config.json` (mode 600), then builds a release binary into
`~/.local/bin/callstatus`, installs a LaunchAgent (`com.jserrats.callstatus`), and starts
it (restarting at login and on crash).

On later runs it uses the existing config and just rebuilds/reloads. To reconfigure from
scratch, delete `~/.config/callstatus/config.json` and run `./install.sh` again (or edit
the file directly — see the table below).

### Configuration

Only `mqtt.host` is required; everything else has a default.

| Key               | Default          | Notes                                             |
|-------------------|------------------|---------------------------------------------------|
| `mqtt.host`       | —                | Broker hostname/IP (required)                     |
| `mqtt.port`       | `1883`           |                                                   |
| `mqtt.username`   | —                | Broker credentials (optional)                     |
| `mqtt.password`   | —                |                                                   |
| `mqtt.clientId`   | `callstatus-<slug>` |                                                |
| `topicPrefix`     | `mac`            | Root of the state/availability topics             |
| `discoveryPrefix` | `homeassistant`  | Must match HA's MQTT discovery prefix             |
| `sensorName`      | `Work Call`      | Entity name within the HA device                  |
| `deviceClass`     | `running`        | Any HA binary_sensor device_class                 |

## Run manually (for testing)

```sh
swift build
.build/debug/callstatus          # reads ~/.config/callstatus/config.json
# or point at a specific file:
CALLSTATUS_CONFIG=./my.json .build/debug/callstatus
```

### Probe mode (no MQTT)

To just watch detection on the terminal — handy for diagnosing false positives — run:

```sh
.build/debug/callstatus --probe
```

It prints which processes are capturing the mic and each camera's state, then logs every
`free` ↔ `IN CALL` transition. No config or broker needed.

### Watching MQTT

Watch the MQTT traffic from another shell:

```sh
mosquitto_sub -h <broker> -u <user> -P <pass> -v \
  -t 'mac/#' -t 'homeassistant/binary_sensor/#' -t 'homeassistant/sensor/#'
```

You should see the two retained discovery configs and, under your hostname slug, an `OFF`
state plus a `None` app. Join a call (or open Photo Booth / start dictation) and the state
flips to `ON` and the app sensor shows the responsible app.

## Managing the service

```sh
launchctl print  gui/$(id -u)/com.jserrats.callstatus   # status
launchctl bootout gui/$(id -u)/com.jserrats.callstatus  # stop & unload
tail -f ~/Library/Logs/callstatus.log                   # logs
```

## Notes / limitations

- "Mic in use" counts **any** app capturing the mic, not just calls — dictation or Voice
  Memos will also flip it on. Use `--probe` to see exactly which app is responsible.
- Secrets live in `~/.config/callstatus/config.json` (outside git). `config.json` is
  gitignored.

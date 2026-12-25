# maqtt

![](image.png)

A tiny macOS background service that bridges your Mac and **Home Assistant** over MQTT,
in both directions:

- **Call status → HA.** Detects when you're **in a work call** — i.e. when any app is
  using your **microphone or camera** — and publishes it as:
  - a **binary sensor** — on when you're in a call;
  - a **sensor** — the name of the app using the mic/camera (e.g. `zoom.us`,
    `Google Chrome`, or `Camera` for camera-only apps we can't name; `None` when idle).
- **Notifications HA → Mac.** Anything sent to the **notify entity** (or published to the
  notify topic) pops up as a native macOS notification — optionally with a **link** opened
  on click, **action buttons** that open links, and an **image** (e.g. a camera snapshot).

All entities live under one HA device named after your Mac, and appear automatically via
[MQTT discovery](https://www.home-assistant.io/integrations/mqtt/#mqtt-discovery) — no
YAML editing in HA.

Use it to trigger automations (turn on an "on air" light, pause the living-room speaker
when you join a call) and to get doorbell snapshots, alerts and reminders on your desktop.

## How it works

### Call status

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

### Notifications

- maqtt subscribes to `maqtt/<slug>/notify` and shows each message through the macOS
  notification center (`UserNotifications`).
- That API only works for real apps, so maqtt is installed as a minimal, ad-hoc signed
  **`~/Applications/maqtt.app`** (no Dock icon). On first start macOS asks you to **allow
  notifications from maqtt**; you can change this later in System Settings › Notifications.
- Images are downloaded and attached to the notification. Paths like
  `/api/camera_proxy/camera.front_door` are fetched from Home Assistant using the
  configured URL and long-lived access token; absolute `http(s)` URLs are fetched as-is.

### MQTT

| Topic                                                    | Purpose                          |
|----------------------------------------------------------|----------------------------------|
| `maqtt/<slug>/status`                                    | Call status + connectivity, as JSON (retained, Last Will) |
| `maqtt/<slug>/notify`                                    | Incoming notifications           |
| `homeassistant/{binary_sensor,sensor,notify}/<slug>_maqtt_*/config` | Discovery (retained)  |

`<slug>` is your Mac's name, lowercased (e.g. `jaumes_macbook_pro`), so several Macs can
share one broker without colliding.

The status payload looks like `{"availability": "online", "call": "ON", "app": "zoom.us"}`.
If the Mac powers off or sleeps, or the service stops, a Last Will resets it to
`{"availability": "offline", "call": "OFF", "app": "None"}`: the call sensors read **off** /
`None` rather than unavailable, and only the notify entity becomes **unavailable**.

## Requirements

- macOS 14+ (uses the per-process CoreAudio API) and the Swift toolchain (`swift --version`).
- An MQTT broker reachable from the Mac (e.g. the Home Assistant Mosquitto add-on) with
  the MQTT integration enabled in HA (2024.5+ for the notify entity).
- Optional: a Home Assistant [long-lived access token](https://www.home-assistant.io/docs/authentication/#your-account-profile)
  (Profile › Security) for HA-hosted notification images.

## Setup

```sh
./install.sh
```

On the first run (when no config exists yet) the installer **prompts you** for your MQTT
broker, the optional HA URL + token, and a few optional settings, and writes them to
`~/.config/maqtt/config.json` (mode 600). It then builds a release binary, assembles and
signs `~/Applications/maqtt.app`, installs a LaunchAgent (`com.jserrats.maqtt`) and starts
it (restarting at login and on crash).

On later runs it uses the existing config and just rebuilds/reloads. To reconfigure from
scratch, delete `~/.config/maqtt/config.json` and run `./install.sh` again (or edit the
file directly — see the table below).

### Configuration

Only `mqtt.host` is required; everything else has a default.

| Key                   | Default          | Notes                                              |
|-----------------------|------------------|----------------------------------------------------|
| `mqtt.host`           | —                | Broker hostname/IP (required)                      |
| `mqtt.port`           | `1883`           |                                                    |
| `mqtt.username`       | —                | Broker credentials (optional)                      |
| `mqtt.password`       | —                |                                                    |
| `mqtt.clientId`       | `maqtt-<slug>`   |                                                    |
| `homeassistant.url`   | —                | e.g. `http://homeassistant.local:8123`; needed for `/api/...` image paths |
| `homeassistant.token` | —                | Long-lived access token, sent only to `homeassistant.url` |
| `topicPrefix`         | `maqtt`          | Root of the state/availability/notify topics       |
| `discoveryPrefix`     | `homeassistant`  | Must match HA's MQTT discovery prefix              |
| `sensorName`          | `Work Call`      | Call sensor name within the HA device              |
| `deviceClass`         | `running`        | Any HA binary_sensor device_class                  |
| `notifyName`          | `Desktop`        | Notify entity name within the HA device            |

## Sending notifications from Home Assistant

**Plain text** — use the notify entity:

```yaml
action: notify.send_message
target:
  entity_id: notify.jaumes_macbook_pro_desktop
data:
  message: "The washing machine has finished"
```

**Rich** — publish a JSON payload to the notify topic. Only `message` is required:

| Field      | Description                                                         |
|------------|---------------------------------------------------------------------|
| `message`  | Body text                                                           |
| `title`    | Title (default `Home Assistant`)                                    |
| `subtitle` | Subtitle                                                            |
| `url`      | Opened when the notification is clicked                             |
| `image`    | HA path (`/api/camera_proxy/camera.x`, `/local/x.png`) or absolute URL |
| `actions`  | List of `{title, url}` buttons                                      |
| `timeout`  | Seconds after which the notification is dismissed automatically     |

```yaml
action: mqtt.publish
data:
  topic: maqtt/jaumes_macbook_pro/notify
  payload: >-
    {{ {
      "title": "Doorbell",
      "message": "Someone is at the front door",
      "image": "/api/camera_proxy/camera.front_door",
      "url": "http://homeassistant.local:8123/dashboard-cameras",
      "actions": [
        {"title": "Open camera", "url": "http://homeassistant.local:8123/dashboard-cameras"},
        {"title": "Unlock", "url": "http://homeassistant.local:8123/dashboard-door"}
      ],
      "timeout": 300
    } | tojson }}
```

A payload that isn't JSON is shown as-is as the message.

## Run manually (for testing)

```sh
swift build
.build/debug/maqtt          # reads ~/.config/maqtt/config.json
# or point at a specific file:
MAQTT_CONFIG=./my.json .build/debug/maqtt
```

Running the bare binary works for call status, but **notifications are disabled** outside
the app bundle (it logs a warning). To test notifications, use the installed bundle.

### Probe mode (no MQTT)

To just watch call detection on the terminal — handy for diagnosing false positives — run:

```sh
.build/debug/maqtt --probe
```

It prints which processes are capturing the mic and each camera's state, then logs every
`free` ↔ `IN CALL` transition. No config or broker needed.

### Test a notification (no MQTT)

```sh
~/Applications/maqtt.app/Contents/MacOS/maqtt --notify \
  '{"title": "Test", "message": "Hello", "url": "https://example.com",
    "actions": [{"title": "Home Assistant", "url": "http://homeassistant.local:8123"}]}'
```

It stays running (Ctrl-C to stop) so clicks are handled. If the service is also running,
a click may be handled by either process; both open the same link.

### Watching MQTT

With your broker credentials in env vars:

```sh
mosquitto_sub -h <broker> -u "$MQTT_USER" -P "$MQTT_PASS" -v \
  -t 'maqtt/#' -t 'homeassistant/+/+/config'
```

You should see the three retained discovery configs and, under your hostname slug, a
`status` message with `call` `OFF` and `app` `None`. Join a call (or open Photo Booth /
start dictation) and `call` flips to `ON` and `app` shows the responsible app. Publish to
`maqtt/<slug>/notify` to trigger a notification.

## Managing the service

```sh
launchctl print  gui/$(id -u)/com.jserrats.maqtt   # status
launchctl bootout gui/$(id -u)/com.jserrats.maqtt  # stop & unload
tail -f ~/Library/Logs/maqtt.log                   # logs
```

## Upgrading from callstatus

maqtt replaces the earlier `callstatus` service, with new topics and entity ids.
`install.sh` stops and removes the old `com.jserrats.callstatus` LaunchAgent and binary,
and pre-fills its prompts from `~/.config/callstatus/config.json` (left in place; delete it
once you're happy).

The old HA entities stay behind as unavailable. Delete the old device in HA
(Settings › Devices) and clear its retained discovery configs:

```sh
for t in binary_sensor/<slug>_call sensor/<slug>_call_app; do
  mosquitto_pub -h <broker> -u "$MQTT_USER" -P "$MQTT_PASS" -r -n -t "homeassistant/$t/config"
done
```

Then update any automations to use the new entities.

## Notes / limitations

- "Mic in use" counts **any** app capturing the mic, not just calls — dictation or Voice
  Memos will also flip it on. Use `--probe` to see exactly which app is responsible.
- If notifications arrive (the log shows `notification: …`) but nothing appears, they're
  not allowed: macOS only asks once, so a dismissed prompt counts as "no". Turn on
  **Allow notifications** for maqtt in System Settings › Notifications.
- Notification images must be PNG, JPEG or GIF and download within 10 seconds; if the
  download fails, the notification is shown without the image.
- Secrets (MQTT password, HA token) live in `~/.config/maqtt/config.json` (outside git,
  mode 600). `config.json` is gitignored.

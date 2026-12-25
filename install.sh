#!/usr/bin/env bash
#
# Build maqtt in release mode, wrap it in a minimal maqtt.app bundle (required for
# desktop notifications), and load it as a LaunchAgent so it starts at login and stays
# running. On first run it interactively prompts for the config.
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="com.jserrats.maqtt"
APP_DIR="${MAQTT_APP_DIR:-$HOME/Applications}/maqtt.app"
BIN_PATH="$APP_DIR/Contents/MacOS/maqtt"
CONFIG_DIR="$HOME/.config/maqtt"
CONFIG_PATH="$CONFIG_DIR/config.json"
LOG_PATH="$HOME/Library/Logs/maqtt.log"
PLIST_DEST="$HOME/Library/LaunchAgents/$LABEL.plist"

# Pre-rename install, cleaned up below; its config pre-fills the prompts.
LEGACY_LABEL="com.jserrats.callstatus"
LEGACY_CONFIG="$HOME/.config/callstatus/config.json"

# Escape a value for safe inclusion inside a JSON string.
json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "$s"
}

# Read a key path (e.g. mqtt.host) from the legacy config, else print the fallback.
legacy() {
    local v=""
    [[ -f "$LEGACY_CONFIG" ]] && v=$(plutil -extract "$1" raw -o - "$LEGACY_CONFIG" 2>/dev/null || true)
    printf '%s' "${v:-${2:-}}"
}

# Prompt with a default: ask VAR "Question" "default"
ask() {
    local __var=$1 prompt=$2 default=$3 reply
    if [[ -n "$default" ]]; then
        read -r -p "$prompt [$default]: " reply
    else
        read -r -p "$prompt: " reply
    fi
    printf -v "$__var" '%s' "${reply:-$default}"
}

# Interactively create the config file.
setup_config() {
    echo "==> No config found — let's set it up."
    echo "    (stored at $CONFIG_PATH, mode 600)"
    [[ -f "$LEGACY_CONFIG" ]] && echo "    (defaults pre-filled from $LEGACY_CONFIG)"
    echo

    local host=""
    while [[ -z "$host" ]]; do
        ask host "MQTT broker host (e.g. homeassistant.local)" "$(legacy mqtt.host)"
    done

    local port
    ask port "MQTT port" "$(legacy mqtt.port "1883")"
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        echo "    Invalid port '$port', using 1883." >&2
        port=1883
    fi

    local user
    ask user "MQTT username (leave blank for none)" "$(legacy mqtt.username)"

    local pass=""
    if [[ -n "$user" ]]; then
        local legacy_pass
        legacy_pass=$(legacy mqtt.password)
        if [[ -n "$legacy_pass" ]]; then
            read -r -s -p "MQTT password (leave blank to keep the existing one): " pass
            pass=${pass:-$legacy_pass}
        else
            read -r -s -p "MQTT password (leave blank for none): " pass
        fi
        echo
    fi

    local client
    ask client "MQTT client id" "maqtt-$(scutil --get LocalHostName 2>/dev/null || hostname -s)"

    echo
    echo "    Notification images given as HA paths (e.g. /api/camera_proxy/camera.door)"
    echo "    are fetched from Home Assistant with a long-lived access token."
    local ha_url
    ask ha_url "Home Assistant URL (e.g. http://homeassistant.local:8123, blank to skip)" ""

    local ha_token=""
    if [[ -n "$ha_url" ]]; then
        read -r -s -p "HA long-lived access token: " ha_token
        echo
    fi

    local sensor
    ask sensor "Call sensor name" "$(legacy sensorName "Work Call")"

    local devclass
    ask devclass "Binary sensor device_class" "$(legacy deviceClass "running")"

    local notify
    ask notify "Notify entity name" "Desktop"

    local disc
    ask disc "HA discovery prefix" "$(legacy discoveryPrefix "homeassistant")"

    local topic
    ask topic "Topic prefix" "maqtt"

    mkdir -p "$CONFIG_DIR"
    (
        umask 077
        {
            echo "{"
            echo "  \"mqtt\": {"
            echo "    \"host\": \"$(json_escape "$host")\","
            echo "    \"port\": $port,"
            [[ -n "$user" ]] && echo "    \"username\": \"$(json_escape "$user")\","
            [[ -n "$pass" ]] && echo "    \"password\": \"$(json_escape "$pass")\","
            echo "    \"clientId\": \"$(json_escape "$client")\""
            echo "  },"
            if [[ -n "$ha_url" ]]; then
                echo "  \"homeassistant\": {"
                [[ -n "$ha_token" ]] && echo "    \"token\": \"$(json_escape "$ha_token")\","
                echo "    \"url\": \"$(json_escape "$ha_url")\""
                echo "  },"
            fi
            echo "  \"topicPrefix\": \"$(json_escape "$topic")\","
            echo "  \"discoveryPrefix\": \"$(json_escape "$disc")\","
            echo "  \"sensorName\": \"$(json_escape "$sensor")\","
            echo "  \"deviceClass\": \"$(json_escape "$devclass")\","
            echo "  \"notifyName\": \"$(json_escape "$notify")\""
            echo "}"
        } > "$CONFIG_PATH"
    )
    chmod 600 "$CONFIG_PATH"

    echo
    echo "    Wrote $CONFIG_PATH"
}

# --- Config ---
if [[ ! -f "$CONFIG_PATH" ]]; then
    if [[ -t 0 ]]; then
        setup_config
    else
        # Non-interactive: fall back to the template and stop, since it has placeholders.
        mkdir -p "$CONFIG_DIR"
        cp "$REPO_DIR/config.example.json" "$CONFIG_PATH"
        chmod 600 "$CONFIG_PATH"
        echo "==> Created $CONFIG_PATH from template (no TTY to prompt)."
        echo "    Edit it with your MQTT details, then re-run ./install.sh."
        exit 0
    fi
fi

# --- Legacy (callstatus) cleanup ---
if [[ -f "$HOME/Library/LaunchAgents/$LEGACY_LABEL.plist" ]]; then
    echo "==> Removing legacy $LEGACY_LABEL service"
    launchctl bootout "gui/$(id -u)/$LEGACY_LABEL" 2>/dev/null || true
    rm -f "$HOME/Library/LaunchAgents/$LEGACY_LABEL.plist" "$HOME/.local/bin/callstatus"
fi

# --- Build ---
echo "==> Building (release)"
swift build -c release --package-path "$REPO_DIR"

echo "==> Assembling $APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
cp -f "$REPO_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
cp -f "$REPO_DIR/.build/release/maqtt" "$BIN_PATH"
codesign --force --sign - "$APP_DIR"
# Notification Center only accepts apps LaunchServices knows about (and ignores bundles
# under /tmp), so register it explicitly.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$APP_DIR"

# --- LaunchAgent ---
echo "==> Writing LaunchAgent to $PLIST_DEST"
mkdir -p "$HOME/Library/LaunchAgents"
sed -e "s|__BINARY_PATH__|$BIN_PATH|g" \
    -e "s|__LOG_PATH__|$LOG_PATH|g" \
    "$REPO_DIR/$LABEL.plist" > "$PLIST_DEST"

echo "==> (Re)loading service"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# bootout can return before the old instance is fully unloaded, and bootstrapping too early
# fails with "5: Input/output error" (leaving the service stopped), so retry for ~10s.
for attempt in {1..20}; do
    if bootstrap_error="$(launchctl bootstrap "gui/$(id -u)" "$PLIST_DEST" 2>&1)"; then
        break
    elif [[ $attempt -eq 20 ]]; then
        echo "error: could not load $LABEL: $bootstrap_error" >&2
        exit 1
    fi
    sleep 0.5
done
launchctl enable "gui/$(id -u)/$LABEL"

echo
echo "Done. maqtt is running as $LABEL."
echo "  On first start macOS asks to allow notifications from maqtt — allow them."
echo "  Logs:    $LOG_PATH"
echo "  Config:  $CONFIG_PATH  (re-run with a fresh config by deleting this file)"
echo "  Status:  launchctl print gui/$(id -u)/$LABEL"
echo "  Stop:    launchctl bootout gui/$(id -u)/$LABEL"

#!/usr/bin/env bash
#
# Build callstatus in release mode, install the binary, and load it as a LaunchAgent
# so it starts at login and stays running. On first run it interactively prompts for the
# MQTT config.
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="com.jserrats.callstatus"
BIN_DIR="${CALLSTATUS_BIN_DIR:-$HOME/.local/bin}"
BIN_PATH="$BIN_DIR/callstatus"
CONFIG_DIR="$HOME/.config/callstatus"
CONFIG_PATH="$CONFIG_DIR/config.json"
LOG_PATH="$HOME/Library/Logs/callstatus.log"
PLIST_DEST="$HOME/Library/LaunchAgents/$LABEL.plist"

# Escape a value for safe inclusion inside a JSON string.
json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    printf '%s' "$s"
}

# Interactively create the config file.
setup_config() {
    echo "==> No config found — let's set it up."
    echo "    (stored at $CONFIG_PATH, mode 600)"
    echo

    local host=""
    while [[ -z "$host" ]]; do
        read -r -p "MQTT broker host (e.g. homeassistant.local): " host
    done

    local port
    read -r -p "MQTT port [1883]: " port
    port=${port:-1883}
    if ! [[ "$port" =~ ^[0-9]+$ ]]; then
        echo "    Invalid port '$port', using 1883." >&2
        port=1883
    fi

    local user
    read -r -p "MQTT username (leave blank for none): " user

    local pass=""
    if [[ -n "$user" ]]; then
        read -r -s -p "MQTT password (leave blank for none): " pass
        echo
    fi

    local default_client="callstatus-$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
    local client
    read -r -p "MQTT client id [$default_client]: " client
    client=${client:-$default_client}

    local sensor
    read -r -p "Sensor name [Work Call]: " sensor
    sensor=${sensor:-Work Call}

    local devclass
    read -r -p "Binary sensor device_class [running]: " devclass
    devclass=${devclass:-running}

    local disc
    read -r -p "HA discovery prefix [homeassistant]: " disc
    disc=${disc:-homeassistant}

    local topic
    read -r -p "Topic prefix [mac]: " topic
    topic=${topic:-mac}

    mkdir -p "$CONFIG_DIR"
    {
        echo "{"
        echo "  \"mqtt\": {"
        echo "    \"host\": \"$(json_escape "$host")\","
        echo "    \"port\": $port,"
        [[ -n "$user" ]] && echo "    \"username\": \"$(json_escape "$user")\","
        [[ -n "$pass" ]] && echo "    \"password\": \"$(json_escape "$pass")\","
        echo "    \"clientId\": \"$(json_escape "$client")\""
        echo "  },"
        echo "  \"topicPrefix\": \"$(json_escape "$topic")\","
        echo "  \"discoveryPrefix\": \"$(json_escape "$disc")\","
        echo "  \"sensorName\": \"$(json_escape "$sensor")\","
        echo "  \"deviceClass\": \"$(json_escape "$devclass")\""
        echo "}"
    } > "$CONFIG_PATH"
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

# --- Build ---
echo "==> Building (release)"
swift build -c release --package-path "$REPO_DIR"

echo "==> Installing binary to $BIN_PATH"
mkdir -p "$BIN_DIR"
cp -f "$REPO_DIR/.build/release/callstatus" "$BIN_PATH"

# --- LaunchAgent ---
echo "==> Writing LaunchAgent to $PLIST_DEST"
mkdir -p "$HOME/Library/LaunchAgents"
sed -e "s|__BINARY_PATH__|$BIN_PATH|g" \
    -e "s|__LOG_PATH__|$LOG_PATH|g" \
    "$REPO_DIR/$LABEL.plist" > "$PLIST_DEST"

echo "==> (Re)loading service"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_DEST"
launchctl enable "gui/$(id -u)/$LABEL"

echo
echo "Done. callstatus is running as $LABEL."
echo "  Logs:    $LOG_PATH"
echo "  Config:  $CONFIG_PATH  (re-run with a fresh config by deleting this file)"
echo "  Status:  launchctl print gui/$(id -u)/$LABEL"
echo "  Stop:    launchctl bootout gui/$(id -u)/$LABEL"

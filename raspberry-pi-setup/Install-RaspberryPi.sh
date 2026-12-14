#!/usr/bin/env bash
#
# Master Raspberry Pi setup with independently selectable components.
# Only required dependencies are added automatically: Home Assistant requires
# Docker; dashboard resources and SchneiderXW configuration require Home Assistant.
# Tailscale, Docker, Samba, and CUPS removal are independent.
#
set -Eeuo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    printf 'ERROR: Run this script as root: sudo bash ./%s\n' "$(basename "$0")" >&2
    exit 1
fi

LOG="/var/log/install-raspberrypi.log"
install -d -m 0755 "$(dirname "$LOG")"
touch "$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1
trap 'rc=$?; printf "\nERROR: Master installer failed at line %s (exit %s). See %s\n" "$LINENO" "$rc" "$LOG"; exit "$rc"' ERR

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

[[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]] ||
    die "Run this script with sudo from the normal user account."
TARGET_USER="$SUDO_USER"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
[[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] || die "Could not determine the home directory for $TARGET_USER."
TARGET_GROUP="$(id -gn "$TARGET_USER")"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CUPS_INSTALLER="$SCRIPT_DIR/Remove-Cups.sh"
TAILSCALE_INSTALLER="$SCRIPT_DIR/Install-Tailscale.sh"
DOCKER_INSTALLER="$SCRIPT_DIR/Install-Docker.sh"
HA_INSTALLER="$SCRIPT_DIR/Install-HomeAssistant.sh"
SCHNEIDER_INSTALLER="$SCRIPT_DIR/Configure-SchneiderXW.sh"

[[ -t 0 ]] || die "The component-selection menu requires an interactive terminal."

printf '\nRaspberry Pi component selection\n'
printf '  1) Tailscale (independent)\n'
printf '  2) Docker (independent; also required by Home Assistant)\n'
printf '  3) Home Assistant (automatically includes Docker)\n'
printf '  4) Samba share (independent)\n'
printf '  5) Dashboard resources (requires Home Assistant and Docker)\n'
printf '  6) SchneiderXW configuration (requires Home Assistant and Docker)\n'
printf '  7) Remove CUPS / printing services (independent; optional, destructive)\n'
printf '\nEnter one or more numbers separated by commas.\n'
read -r -p "Components [1,2,3,4,5,6]: " COMPONENT_SELECTION
COMPONENT_SELECTION="${COMPONENT_SELECTION:-1,2,3,4,5,6}"

INSTALL_TAILSCALE=0
INSTALL_DOCKER=0
INSTALL_HOME_ASSISTANT=0
INSTALL_SAMBA=0
INSTALL_DASHBOARD=0
INSTALL_SCHNEIDER=0
INSTALL_CUPS=0

IFS=',' read -r -a SELECTED_COMPONENTS <<< "$COMPONENT_SELECTION"
for component in "${SELECTED_COMPONENTS[@]}"; do
    component="${component//[[:space:]]/}"
    case "$component" in
        1) INSTALL_TAILSCALE=1 ;;
        2) INSTALL_DOCKER=1 ;;
        3) INSTALL_HOME_ASSISTANT=1 ;;
        4) INSTALL_SAMBA=1 ;;
        5) INSTALL_DASHBOARD=1 ;;
        6) INSTALL_SCHNEIDER=1 ;;
        7) INSTALL_CUPS=1 ;;
        *) die "Invalid component selection: '$component'. Enter numbers 1 through 7 separated by commas." ;;
    esac
done

# Only true dependencies are added automatically.
if ((INSTALL_DASHBOARD || INSTALL_SCHNEIDER)); then
    INSTALL_HOME_ASSISTANT=1
fi
if ((INSTALL_HOME_ASSISTANT)); then
    INSTALL_DOCKER=1
fi

if ((INSTALL_CUPS)); then
    printf '\nCUPS removal will uninstall printing services and printer-driver packages.\n'
    read -r -p "Confirm removal of CUPS? [y/N]: " REMOVE_CUPS_ANSWER
    [[ "$REMOVE_CUPS_ANSWER" =~ ^[Yy]$ ]] || INSTALL_CUPS=0
fi

REQUIRED_SCRIPTS=()
if ((INSTALL_TAILSCALE)); then REQUIRED_SCRIPTS+=("$TAILSCALE_INSTALLER"); fi
if ((INSTALL_DOCKER)); then REQUIRED_SCRIPTS+=("$DOCKER_INSTALLER"); fi
if ((INSTALL_HOME_ASSISTANT)); then REQUIRED_SCRIPTS+=("$HA_INSTALLER"); fi
if ((INSTALL_SCHNEIDER)); then REQUIRED_SCRIPTS+=("$SCHNEIDER_INSTALLER"); fi
if ((INSTALL_CUPS)); then REQUIRED_SCRIPTS+=("$CUPS_INSTALLER"); fi
for required_script in "${REQUIRED_SCRIPTS[@]}"; do
    [[ -f "$required_script" ]] || die "Required companion script is missing: $required_script"
done

log "Selected components: Tailscale=$INSTALL_TAILSCALE, Docker=$INSTALL_DOCKER, Home Assistant=$INSTALL_HOME_ASSISTANT, Samba=$INSTALL_SAMBA, Dashboard=$INSTALL_DASHBOARD, SchneiderXW=$INSTALL_SCHNEIDER, CUPS removal=$INSTALL_CUPS."

. /etc/os-release
case "${ID:-}" in raspbian|debian) ;; *) die "Expected Raspberry Pi OS or Debian; detected ID=${ID:-unknown}.";; esac
case "$(dpkg --print-architecture)" in arm64|armhf) ;; *) die "Unsupported CPU architecture: $(dpkg --print-architecture).";; esac
case "${VERSION_CODENAME:-}" in bookworm|trixie) ;; *) die "This installer currently supports Bookworm and Trixie only; detected ${VERSION_CODENAME:-unknown}.";; esac

HA_DIR="$TARGET_HOME/homeassistant"
CONFIG_DIR="$HA_DIR/config"
WWW_DIR="$CONFIG_DIR/www"
COMPOSE_FILE="$HA_DIR/compose.yaml"

log "Starting Raspberry Pi setup for user $TARGET_USER."
log "Configuration-template downloads are intentionally deferred."

# CUPS removal was selected separately in the component menu and explicitly confirmed.
if ((INSTALL_CUPS)); then
    log "Running the CUPS removal script."
    bash "$CUPS_INSTALLER"
fi

if ((INSTALL_TAILSCALE)); then
# Step 2: Configure Tailscale. The installer skips the key prompt when
# this device is already authenticated; otherwise it securely prompts once.
log "Configuring Tailscale."
SUDO_USER="$TARGET_USER" bash "$TAILSCALE_INSTALLER"


fi

ready=0
if ((INSTALL_DOCKER)); then
    log "Installing Docker."
    SUDO_USER="$TARGET_USER" bash "$DOCKER_INSTALLER"
fi

if ((INSTALL_HOME_ASSISTANT)); then
# Install Home Assistant and pause for first-run onboarding.
log "Installing Home Assistant."
SUDO_USER="$TARGET_USER" bash "$HA_INSTALLER"
[[ -d "$CONFIG_DIR" && -f "$COMPOSE_FILE" ]] || die "Home Assistant configuration directory or Compose file is missing after installation."

CONFIG_YAML="$CONFIG_DIR/configuration.yaml"
for ((attempt=1; attempt<=60; attempt++)); do
    [[ -f "$CONFIG_YAML" ]] && break
    sleep 2
done
[[ -f "$CONFIG_YAML" ]] || die "Home Assistant did not create $CONFIG_YAML."

RESOURCE_URLS=(
    /local/bubble-card.js
    /local/gauge-card-pro.js
    /local/kiosk-mode.js
    /local/layout-card.js
    /local/mushroom.js
    /local/plotly-graph-card/plotly-graph-card.js
    /local/power-flow-card-plus.js
    /local/wallpanel.js
)
if ((INSTALL_DASHBOARD)); then
# Do not silently change existing dashboard resource mode or discard storage resources.
if grep -Eq '^lovelace:' "$CONFIG_YAML"; then
    if ! grep -Eq '^[[:space:]]{2}resource_mode:[[:space:]]*yaml([[:space:]]|$)' "$CONFIG_YAML"; then
        die "An existing lovelace: section does not already use resource_mode: yaml. The installer will not change existing dashboard/resource mode automatically."
    fi
    for resource_url in "${RESOURCE_URLS[@]}"; do
        grep -Fq -- "- url: $resource_url" "$CONFIG_YAML" ||
            die "Existing lovelace YAML resources are incomplete ($resource_url is missing). Back up and merge the missing entries manually, then rerun."
    done
fi
fi

LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
[[ -n "$LAN_IP" ]] || LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$LAN_IP" ]] || die "Could not determine the Raspberry Pi LAN IPv4 address."
HA_URL="http://$LAN_IP:8123"
log "Waiting up to 180 seconds for Home Assistant to respond for first-run onboarding."
ready=0
for ((attempt=1; attempt<=60; attempt++)); do
    if curl -fsS --max-time 3 "$HA_URL/" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 3
done
((ready)) || die "Home Assistant did not respond at $HA_URL. Inspect: cd \"$HA_DIR\" && docker compose logs --tail=100 homeassistant"
printf '\nHome Assistant is available at: %s\n' "$HA_URL"
if [[ -t 0 ]]; then
    read -r -p "Complete Home Assistant onboarding in your browser, then press Enter to continue with the selected components: " _
else
    die "Non-interactive run cannot pause for onboarding. Complete onboarding at $HA_URL, then rerun the master installer."
fi

fi

if ((INSTALL_SAMBA)); then
# Samba is independent of Home Assistant. Create the shared directory if it does not exist.
log "Installing Samba and configuring the private share."
LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
[[ -n "$LAN_IP" ]] || LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
[[ -n "$LAN_IP" ]] || die "Could not determine the Raspberry Pi LAN IPv4 address."
log "Installing prerequisites for Samba and GitHub repository pulls."
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y git curl python3 samba samba-common-bin acl

# Configure a private authenticated share. Never make the Home Assistant tree world-writable.
log "Configuring the private Samba share."
if ! pdbedit -L -u "$TARGET_USER" >/dev/null 2>&1; then
    printf '\nA Samba password is required for Windows network-drive access.\n'
    while true; do
        read -r -s -p "Enter a new Samba password for $TARGET_USER: " SMB_PASSWORD
        printf '\n'
        read -r -s -p "Confirm Samba password: " SMB_PASSWORD_CONFIRM
        printf '\n'
        [[ -n "$SMB_PASSWORD" ]] || { printf 'Password cannot be empty.\n'; continue; }
        [[ "$SMB_PASSWORD" == "$SMB_PASSWORD_CONFIRM" ]] && break
        printf 'Passwords did not match. Try again.\n'
    done
    printf '%s\n%s\n' "$SMB_PASSWORD" "$SMB_PASSWORD" | smbpasswd -s -a "$TARGET_USER"
    unset SMB_PASSWORD SMB_PASSWORD_CONFIRM
else
    log "Samba account already exists for $TARGET_USER; keeping its existing password."
fi

# The HomeAssistant share can be provisioned before Home Assistant itself.
install -d -o "$TARGET_USER" -g "$TARGET_GROUP" -m 0770 "$HA_DIR"
setfacl -m "u:$TARGET_USER:rwx" "$HA_DIR"
setfacl -d -m "u:$TARGET_USER:rwx" "$HA_DIR"
if [[ -d "$CONFIG_DIR" ]]; then
    setfacl -R -m "u:$TARGET_USER:rwX" "$CONFIG_DIR"
    while IFS= read -r -d '' directory; do
        setfacl -d -m "u:$TARGET_USER:rwx" "$directory"
    done < <(find "$CONFIG_DIR" -type d -print0)
fi

SMB_CONF="/etc/samba/smb.conf"
[[ -f "$SMB_CONF" ]] || die "$SMB_CONF was not found."
SMB_BACKUP="$SMB_CONF.backup.$(date +%Y%m%d-%H%M%S)"
cp -a "$SMB_CONF" "$SMB_BACKUP"

BEGIN_MARKER="# BEGIN MANAGED HOME ASSISTANT SHARE"
END_MARKER="# END MANAGED HOME ASSISTANT SHARE"
TEMP_SMB="$(mktemp)"
awk -v begin="$BEGIN_MARKER" -v end="$END_MARKER" '
    $0 == begin { skip=1; next }
    $0 == end { skip=0; next }
    !skip { print }
' "$SMB_CONF" > "$TEMP_SMB"
if awk '{
    line = tolower($0)
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
    if (line == "[homeassistant]") found = 1
} END { exit !found }' "$TEMP_SMB"; then
    rm -f "$TEMP_SMB"
    die "An unmanaged [HomeAssistant] Samba share already exists in $SMB_CONF. It was not overwritten; resolve that share before rerunning."
fi
cat >> "$TEMP_SMB" <<SHARE

$BEGIN_MARKER
[HomeAssistant]
   path = $HA_DIR
   browseable = yes
   read only = no
   guest ok = no
   valid users = $TARGET_USER
   force user = $TARGET_USER
   force group = $TARGET_GROUP
   create mask = 0660
   directory mask = 2770
$END_MARKER
SHARE
install -o root -g root -m 0644 "$TEMP_SMB" "$SMB_CONF"
rm -f "$TEMP_SMB"

if ! testparm -s >/dev/null; then
    cp -a "$SMB_BACKUP" "$SMB_CONF"
    die "Samba configuration validation failed. The previous smb.conf was restored from $SMB_BACKUP."
fi
systemctl enable --now smbd
systemctl restart smbd
systemctl is-active --quiet smbd || die "Samba service is not active."


fi

if ((INSTALL_DASHBOARD)); then
# Step 6: Pre-load dashboard resources.
log "Pre-loading dashboard resources."
# Stage all eight repositories and validate every artifact before changing config/www.
log "Cloning the eight Home Assistant dashboard-card repositories."
WORK_DIR="$(mktemp -d /tmp/ha-cards.XXXXXX)"
STAGE_DIR="$WORK_DIR/stage"
mkdir -p "$STAGE_DIR"
cleanup() { rm -rf "$WORK_DIR"; }
trap 'rc=$?; cleanup; if ((rc != 0)); then printf "\nERROR: Master installer failed at line %s (exit %s). See %s\n" "$LINENO" "$rc" "$LOG"; fi; exit "$rc"' ERR
trap cleanup EXIT

install_card() {
    local repo="$1"
    local filename="$2"
    local destination="$3"
    local repo_dir="$WORK_DIR/${repo##*/}"
    local source_file=""

    git clone --depth 1 "https://github.com/$repo.git" "$repo_dir"

    source_file="$(find "$repo_dir" -type f -name "$filename" -print -quit || true)"
    if [[ -z "$source_file" ]]; then
        log "Artifact $filename not present in the cloned working tree; checking the latest GitHub release."
        local release_json="$WORK_DIR/${repo##*/}-release.json"
        curl -fsSL -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/$repo/releases/latest" -o "$release_json"
        local asset_url
        asset_url="$(python3 - "$release_json" "$filename" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    release = json.load(stream)
for asset in release.get("assets", []):
    if asset.get("name") == sys.argv[2]:
        print(asset.get("browser_download_url", ""))
        break
PY
)"
        [[ -n "$asset_url" ]] || die "Could not find $filename in $repo or its latest release."
        source_file="$WORK_DIR/$filename"
        curl -fsSL "$asset_url" -o "$source_file"
    fi

    [[ -s "$source_file" ]] || die "Downloaded artifact is empty: $repo/$filename"
    install -D -m 0644 "$source_file" "$STAGE_DIR/$destination"
    log "Staged $destination from $repo."
}

install_card "Clooos/Bubble-Card" "bubble-card.js" "bubble-card.js"
install_card "benjamin-dcs/gauge-card-pro" "gauge-card-pro.js" "gauge-card-pro.js"
install_card "NemesisRE/kiosk-mode" "kiosk-mode.js" "kiosk-mode.js"
install_card "thomasloven/lovelace-layout-card" "layout-card.js" "layout-card.js"
install_card "piitaya/lovelace-mushroom" "mushroom.js" "mushroom.js"
install_card "dbuezas/lovelace-plotly-graph-card" "plotly-graph-card.js" "plotly-graph-card/plotly-graph-card.js"
install_card "flixlix/power-flow-card-plus" "power-flow-card-plus.js" "power-flow-card-plus.js"
install_card "j-a-n/lovelace-wallpanel" "wallpanel.js" "wallpanel.js"

# Preserve replaced files before installing the staged set.
BACKUP_DIR="/var/backups/homeassistant-custom-cards-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$WWW_DIR"
backup_count=0
while IFS= read -r -d '' staged_file; do
    relative_path="${staged_file#"$STAGE_DIR"/}"
    target_file="$WWW_DIR/$relative_path"
    if [[ -e "$target_file" ]]; then
        install -D -m 0644 "$target_file" "$BACKUP_DIR/$relative_path"
        backup_count=$((backup_count + 1))
    fi
done < <(find "$STAGE_DIR" -type f -print0)

while IFS= read -r -d '' staged_file; do
    relative_path="${staged_file#"$STAGE_DIR"/}"
    install -D -m 0644 "$staged_file" "$WWW_DIR/$relative_path"
    log "Installed /local/$relative_path"
done < <(find "$STAGE_DIR" -type f -print0)

if ((backup_count > 0)); then
    log "$backup_count existing card file(s) were backed up to $BACKUP_DIR before replacement."
fi

# Register custom cards in configuration.yaml using YAML resource mode.
# If a Lovelace section already exists, only accept a complete prior registration;
# do not silently switch storage-mode resources or rewrite user dashboard settings.
if grep -Eq '^lovelace:' "$CONFIG_YAML"; then
    log "All eight JavaScript resources are already registered in configuration.yaml."
else
    CONFIG_BACKUP="$CONFIG_YAML.backup.$(date +%Y%m%d-%H%M%S)"
    cp -a "$CONFIG_YAML" "$CONFIG_BACKUP"
    {
        printf '\n# Home Assistant dashboard resources managed by Install-RaspberryPi.sh\n'
        printf 'lovelace:\n'
        printf '  resource_mode: yaml\n'
        printf '  resources:\n'
        for resource_url in "${RESOURCE_URLS[@]}"; do
            printf '    - url: %s\n      type: module\n' "$resource_url"
        done
    } >> "$CONFIG_YAML"
    log "Added all eight dashboard resources to configuration.yaml (backup: $CONFIG_BACKUP)."
    if ! docker compose -f "$COMPOSE_FILE" exec -T homeassistant python -m homeassistant --script check_config --config /config; then
        cp -a "$CONFIG_BACKUP" "$CONFIG_YAML"
        die "Home Assistant configuration validation failed. The original configuration.yaml was restored."
    fi
fi

fi

if ((INSTALL_SCHNEIDER)); then
# Step 7: Configure SchneiderXW YAML folders and wait for the user's file-download confirmation.
log "Configuring SchneiderXW Home Assistant YAML folders."
MASTER_INSTALLER=1 SUDO_USER="$TARGET_USER" bash "$SCHNEIDER_INSTALLER"

fi

if ((INSTALL_DASHBOARD || INSTALL_SCHNEIDER)); then
# Restart Home Assistant once to load dashboard resources and SchneiderXW configuration.
log "Restarting Home Assistant."
cd "$HA_DIR"
docker compose restart homeassistant

fi

if ((INSTALL_DASHBOARD || INSTALL_SCHNEIDER)); then
LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
if [[ -z "$LAN_IP" ]]; then
    LAN_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
fi
[[ -n "$LAN_IP" ]] || die "Could not determine the Raspberry Pi LAN IPv4 address."
HA_URL="http://$LAN_IP:8123"

log "Waiting up to 180 seconds for Home Assistant to respond."
ready=0
for ((attempt=1; attempt<=60; attempt++)); do
    if curl -fsS --max-time 3 "$HA_URL/" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 3
done

fi

printf '\n============================================================\n'
printf 'RASPBERRY PI SETUP FINISHED\n'
printf '============================================================\n'
if ((INSTALL_DOCKER)); then
    printf 'Docker: installed/configured.\n'
fi
if ((INSTALL_HOME_ASSISTANT)); then
    printf 'Home Assistant: %s\n' "$HA_URL"
    printf 'Home Assistant files: %s\n' "$HA_DIR"
fi
if ((INSTALL_SAMBA)); then
    printf 'Windows network share: \\\\%s\\HomeAssistant\n' "$LAN_IP"
fi
if ((INSTALL_DASHBOARD)); then
    printf 'Dashboard JavaScript files: %s\n' "$WWW_DIR"
    printf 'The eight dashboard resources are configured in configuration.yaml using resource_mode: yaml.\n'
fi
if ((INSTALL_TAILSCALE)); then
    printf 'Tailscale: configured (approve the advertised subnet route in the Tailscale admin console if required).\n'
fi
if ((INSTALL_SCHNEIDER)); then
    printf 'SchneiderXW configuration: configured and validated.\n'
fi
printf 'Master log: %s\n' "$LOG"
if ((INSTALL_HOME_ASSISTANT)); then
    if ((ready)); then
        printf '\nHome Assistant is responding.\n'
    else
        printf '\nHome Assistant did not respond within 180 seconds. Check: cd "%s" && docker compose logs --tail=100 homeassistant\n' "$HA_DIR"
    fi
fi
printf '\nNo reboot was performed.\n'
log "Setup complete. No reboot was performed."

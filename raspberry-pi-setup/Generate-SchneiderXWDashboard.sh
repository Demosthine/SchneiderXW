#!/usr/bin/env bash
#
# Standalone SchneiderXW Home Assistant dashboard generator.
# It is intentionally not called by the Raspberry Pi master installer.
#
set -Eeuo pipefail

if [[ "$EUID" -ne 0 ]]; then
    printf 'ERROR: Run with sudo: sudo bash ./%s\n' "$(basename "$0")" >&2
    exit 1
fi

LOG="/var/log/generate-schneiderxw-dashboard.log"
install -d -m 0755 "$(dirname "$LOG")"
touch "$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1
trap 'rc=$?; printf "\nERROR: Dashboard generation failed at line %s (exit %s). See %s\n" "$LINENO" "$rc" "$LOG"; exit "$rc"' ERR

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

TARGET_USER="$(printenv SUDO_USER || true)"
[[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]] || die "Run this script with sudo from the normal user account."
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
[[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] || die "Could not determine the home directory for $TARGET_USER."

for command_name in docker python3; do
    command -v "$command_name" >/dev/null 2>&1 || die "Required command is unavailable: $command_name"
done

HA_DIR="$TARGET_HOME/homeassistant"
CONFIG_DIR="$HA_DIR/config"
COMPOSE_FILE="$HA_DIR/compose.yaml"
CONFIG_YAML="$CONFIG_DIR/configuration.yaml"
DASHBOARD_DIR="$CONFIG_DIR/dashboards"
DASHBOARD_FILE="$DASHBOARD_DIR/schneiderxw-overview.yaml"
[[ -f "$COMPOSE_FILE" && -f "$CONFIG_YAML" ]] || die "Home Assistant installation was not found. Run the Raspberry Pi installer first."
cd "$HA_DIR"
docker compose config --services | grep -Fxq homeassistant || die "Compose service 'homeassistant' was not found."
docker compose ps --status running --services | grep -Fxq homeassistant || die "Home Assistant is not running."

log "Reading ModBus503 definitions and Home Assistant entity registry."
docker compose exec -T homeassistant python - <<'PY'
import json
import re
from pathlib import Path
import yaml

config = Path("/config")
modbus_dir = config / "ModBus503"
if not modbus_dir.is_dir():
    raise SystemExit("ERROR: /config/ModBus503 does not exist.")

def walk(value):
    if isinstance(value, dict):
        yield value
        for child in value.values():
            yield from walk(child)
    elif isinstance(value, list):
        for child in value:
            yield from walk(child)

sensor_defs = []
switch_defs = []
for path in sorted(list(modbus_dir.glob("*.yaml")) + list(modbus_dir.glob("*.yml"))):
    try:
        docs = list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
    except Exception as exc:
        raise SystemExit(f"ERROR: Could not parse {path.name}: {exc}")
    for doc in docs:
        for item in walk(doc):
            if isinstance(item.get("sensors"), list):
                sensor_defs.extend(x for x in item["sensors"] if isinstance(x, dict) and x.get("name"))
            if isinstance(item.get("switches"), list):
                switch_defs.extend(x for x in item["switches"] if isinstance(x, dict) and x.get("name"))

if not sensor_defs:
    raise SystemExit("ERROR: No Modbus sensor definitions were found in /config/ModBus503.")

def number(value):
    if isinstance(value, int):
        return value
    if isinstance(value, str):
        return int(value, 0)
    return None

def slug(value):
    value = str(value).lower().strip()
    value = re.sub(r"[^a-z0-9]+", "_", value)
    return re.sub(r"_+", "_", value).strip("_")

registry_by_name = {}
registry_file = config / ".storage" / "core.entity_registry"
if registry_file.is_file():
    try:
        registry = json.loads(registry_file.read_text(encoding="utf-8"))
        for entry in registry.get("data", {}).get("entities", []):
            domain = entry.get("entity_id", "").split(".", 1)[0]
            original = entry.get("original_name") or entry.get("name")
            if original:
                registry_by_name[(domain, original)] = entry.get("entity_id")
    except Exception as exc:
        raise SystemExit(f"ERROR: Could not read Home Assistant entity registry: {exc}")

def entity_id(domain, definition):
    name = definition["name"]
    return registry_by_name.get((domain, name)) or f"{domain}.{slug(name)}"

gateway = {}
for item in sensor_defs:
    if number(item.get("slave")) != 1:
        continue
    address = number(item.get("address"))
    if address is not None:
        gateway.setdefault(address, []).append(item)

required = {
    "battery_voltage": 0x009C,
    "load_power": 0x005E,
    "load_frequency": 0x006A,
    "grid_power": 0x0054,
    "grid_frequency": 0x004E,
    "generator_power": 0x005C,
    "generator_frequency": 0x015E,
    "pv_power": 0x0090,
    "grid_input": 0x0052,
    "grid_output": 0x0058,
    "generator_flow": 0x005C,
    "load_in_out": 0x005E,
    "dc_charging": 0x0046,
    "dc_inverting": 0x004A,
    "today_consumption": 0x0104,
    "today_grid": 0x00D4,
    "today_generator": 0x011C,
    "today_pv": 0x0134,
}
resolved = {}
missing = []
for key, address in required.items():
    matches = gateway.get(address, [])
    if len(matches) != 1:
        missing.append(f"{key} at Gateway slave 1 register 0x{address:04X} (found {len(matches)})")
    else:
        resolved[key] = entity_id("sensor", matches[0])
if missing:
    raise SystemExit("ERROR: Required Gateway registers are missing or ambiguous:\n  - " + "\n  - ".join(missing))

device_state = {}
controller_slaves = set()
for item in sensor_defs:
    slave = number(item.get("slave"))
    if slave is None or slave == 1:
        continue
    name = str(item.get("name", "")).lower()
    if any(term in name for term in ("mppt", "charge controller", "solar charger")):
        controller_slaves.add(slave)
    if number(item.get("address")) == 0x0040 and "device state" in name:
        device_state[slave] = name

inverter_slaves = set()
for slave, name in device_state.items():
    if slave not in controller_slaves:
        inverter_slaves.add(slave)
for item in sensor_defs:
    slave = number(item.get("slave"))
    name = str(item.get("name", "")).lower()
    if slave not in (None, 1) and any(term in name for term in ("inverter", "master")):
        if slave not in controller_slaves:
            inverter_slaves.add(slave)

if not inverter_slaves:
    raise SystemExit("ERROR: Could not identify any inverter slave from ModBus503 sensor definitions.")
number_of_inverters = len(inverter_slaves)
number_of_charge_controllers = len(controller_slaves)
power_max = number_of_inverters * 6800
# The Gateway can expose aggregate MPPT PV power even when individual
# charge-controller devices are not present in ModBus503. Keep the PV gauge
# usable with a one-controller display scale in that case.
pv_max = max(number_of_charge_controllers, 1) * 6000
daily_power_max = (number_of_inverters + 1) * 6800
daily_pv_max = (number_of_charge_controllers + 1) * 6000

def segments(maximum):
    return [
        {"from": 0, "color": "green"},
        {"from": round(maximum * 0.60), "color": "yellow"},
        {"from": round(maximum * 0.80), "color": "red"},
    ]

def gauge(title, entity, maximum, segment_list, entity2=None, minimum=0):
    card = {
        "type": "custom:gauge-card-pro",
        "header": title,
        "entity": entity,
        "min": minimum,
        "max": maximum,
        "segments": segment_list,
        "needle": True,
        "gradient": True,
    }
    if entity2:
        card["entity2"] = entity2
    return card

cards = [
    gauge("Battery Voltage", resolved["battery_voltage"], 58,
          [{"from": 0, "color": "red"}, {"from": 48, "color": "orange"},
           {"from": 49, "color": "yellow"}, {"from": 53, "color": "green"}], minimum=45),
    gauge("Load Power", resolved["load_power"], power_max, segments(power_max), resolved["load_frequency"]),
    gauge("Grid Power", resolved["grid_power"], power_max, segments(power_max), resolved["grid_frequency"]),
    gauge("Generator Power", resolved["generator_power"], power_max, segments(power_max), resolved["generator_frequency"]),
    gauge("MPPT PV Power", resolved["pv_power"], pv_max, segments(pv_max)),
    {
        "type": "custom:power-flow-card-plus",
        "title": "Power Flow",
        "max_expected_power": power_max,
        "entities": {
            "grid": {"entity": {"consumption": resolved["grid_input"], "production": resolved["grid_output"]}},
            "solar": {"entity": resolved["pv_power"], "name": "Solar"},
            "battery": {"entity": {"consumption": resolved["dc_inverting"], "production": resolved["dc_charging"]}},
            "fossil_fuel_percentage": {
                "entity": resolved["generator_flow"], "name": "Generator",
                "icon": "mdi:engine", "state_type": "power", "display_zero": True
            },
            "home": {"entity": resolved["load_in_out"], "name": "Home", "override_state": True},
        },
    },
]

switch_cards = []
hub_prefix = ""
for item in sensor_defs:
    name = str(item.get("name", ""))
    if " Gateway " in name:
        hub_prefix = name.split(" Gateway ", 1)[0]
        break
for item in switch_defs:
    name = str(item["name"])
    display_name = name
    if hub_prefix and display_name.startswith(hub_prefix + " "):
        display_name = display_name[len(hub_prefix) + 1:]
    display_name = re.sub(r"\s+", " ", display_name).strip()
    low = display_name.lower()
    if any(word in low for word in ("grid", "generator", "ac", "charger")):
        icon = "mdi:transmission-tower"
    elif any(word in low for word in ("inverter", "operating", "identify")):
        icon = "mdi:solar-power"
    else:
        icon = "mdi:toggle-switch"
    entity = entity_id("switch", item)
    style = "$" + "{subButtonIcon[0].setAttribute('icon', hass.states['" + entity + "']?.state === 'off' ? 'mdi:toggle-switch-off-outline' : 'mdi:toggle-switch-outline')}"
    switch_cards.append({
        "type": "custom:bubble-card",
        "card_type": "separator",
        "name": display_name,
        "icon": icon,
        "sub_button": [{"entity": entity, "show_name": False, "show_state": False, "show_icon": True,
                        "tap_action": {"action": "toggle"}}],
        "styles": style,
    })

if not switch_cards:
    raise SystemExit("ERROR: No system switches were found in ModBus503.")

footer = [
    gauge("Today's Consumption", resolved["today_consumption"], daily_power_max, segments(daily_power_max)),
    gauge("Today's Grid Input", resolved["today_grid"], daily_power_max, segments(daily_power_max)),
    gauge("Today's Generator Input", resolved["today_generator"], daily_power_max, segments(daily_power_max)),
    gauge("Today's PV Production", resolved["today_pv"], daily_pv_max, segments(daily_pv_max)),
]

dashboard = {
    "title": "Overview",
    "views": [{
        "title": "Overview",
        "path": "overview",
        "icon": "mdi:solar-power-variant",
        "type": "sections",
        "max_columns": 3,
        "sections": [
            {"title": "Live System", "type": "grid", "cards": cards},
            {"title": "System Controls", "type": "grid", "cards": switch_cards},
            {"title": "Today's Energy", "type": "grid", "cards": footer},
        ],
    }],
}

dash_dir = config / "dashboards"
dash_dir.mkdir(parents=True, exist_ok=True)
dashboard_file = dash_dir / "schneiderxw-overview.yaml"
if dashboard_file.exists():
    backup = dashboard_file.with_name(dashboard_file.name + ".backup")
    if backup.exists():
        raise SystemExit(f"ERROR: Backup already exists: {backup}; refusing to overwrite.")
    backup.write_bytes(dashboard_file.read_bytes())
dashboard_file.write_text(yaml.safe_dump(dashboard, sort_keys=False, allow_unicode=True), encoding="utf-8")

config_file = config / "configuration.yaml"
text = config_file.read_text(encoding="utf-8")
if re.search(r"(?m)^lovelace\s*:", text) is None:
    raise SystemExit("ERROR: configuration.yaml has no top-level lovelace: section. No registration was added.")
if re.search(r"(?m)^\s{2}dashboards\s*:", text):
    if re.search(r"(?m)^\s{4}schneiderxw-overview\s*:", text):
        raise SystemExit("ERROR: schneiderxw-overview is already registered. Review the existing dashboard entry before rerunning.")
    match = re.search(r"(?m)^(\s{2}dashboards\s*:\s*\n)", text)
    if not match:
        raise SystemExit("ERROR: Could not safely locate the existing lovelace dashboards section.")
    insert_at = match.end()
    addition = (
        "    schneiderxw-overview:\n"
        "      mode: yaml\n"
        "      filename: dashboards/schneiderxw-overview.yaml\n"
        "      title: Overview\n"
        "      icon: mdi:solar-power-variant\n"
        "      show_in_sidebar: true\n"
    )
    text = text[:insert_at] + addition + text[insert_at:]
else:
    match = re.search(r"(?m)^lovelace\s*:\s*(?:#.*)?(?:\r?\n)", text)
    if not match:
        raise SystemExit("ERROR: Could not safely locate lovelace: section.")
    start = match.end()
    next_top = re.search(r"(?m)^[A-Za-z_][A-Za-z0-9_]*\s*:", text[start:])
    end = start + next_top.start() if next_top else len(text)
    addition = (
        "  dashboards:\n"
        "    schneiderxw-overview:\n"
        "      mode: yaml\n"
        "      filename: dashboards/schneiderxw-overview.yaml\n"
        "      title: Overview\n"
        "      icon: mdi:solar-power-variant\n"
        "      show_in_sidebar: true\n"
    )
    text = text[:end] + addition + text[end:]

config_backup = config_file.with_name("configuration.yaml.backup.schneiderxw-dashboard")
if config_backup.exists():
    raise SystemExit(f"ERROR: Configuration backup already exists: {config_backup}; refusing to overwrite.")
config_backup.write_bytes(config_file.read_bytes())
config_file.write_text(text, encoding="utf-8")

print(f"Created {dashboard_file}")
print("Registered dashboard key: schneiderxw-overview")
print(f"Discovered inverters: {number_of_inverters} (slaves {sorted(inverter_slaves)})")
print(f"Discovered charge controllers: {number_of_charge_controllers} (slaves {sorted(controller_slaves)})")
print(f"Load Power maximum: {power_max} W; PV maximum: {pv_max} W")
print(f"Daily gauge maxima: {daily_power_max} W and {daily_pv_max} W")
print(f"Discovered {len(switch_cards)} system switches.")
PY

log "Validating Home Assistant configuration."
if ! docker compose exec -T homeassistant python -m homeassistant --script check_config --config /config; then
    log "ERROR: Home Assistant validation failed. Restoring configuration.yaml backup."
    cp -a "$CONFIG_DIR/configuration.yaml.backup.schneiderxw-dashboard" "$CONFIG_YAML"
    die "Dashboard configuration was not validated. Dashboard YAML remains for inspection; no restart was performed."
fi

chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$DASHBOARD_DIR" "$DASHBOARD_FILE"
chmod 0755 "$DASHBOARD_DIR"
chmod 0644 "$DASHBOARD_FILE"
log "Home Assistant configuration validation succeeded."
log "Dashboard generated at $DASHBOARD_FILE."
log "Home Assistant was not restarted."
log "After restarting Home Assistant, open Settings > Dashboards and set 'Overview' as the default dashboard. Personal dashboard preferences can override the system default."

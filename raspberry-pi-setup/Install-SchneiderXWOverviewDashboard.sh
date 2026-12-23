#!/usr/bin/env bash
#
# Generate a multi-system SchneiderXW Home Assistant Overview dashboard.
# Run with: sudo bash ./Install-SchneiderXWOverviewDashboard.sh
#
set -Eeuo pipefail

if [[ "$EUID" -ne 0 ]]; then
    printf 'ERROR: Run with sudo: sudo bash ./%s\n' "$(basename "$0")" >&2
    exit 1
fi

LOG="/var/log/install-schneiderxw-overview-dashboard.log"
install -d -m 0755 "$(dirname "$LOG")"
touch "$LOG"
chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1
trap 'rc=$?; printf "\nERROR: Installation failed at line %s (exit %s). See %s\n" "$LINENO" "$rc" "$LOG"; exit "$rc"' ERR

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

TARGET_USER="$(printenv SUDO_USER || true)"
[[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]] || die "Run with sudo from the normal Home Assistant user account."
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
[[ -n "$TARGET_HOME" && -d "$TARGET_HOME" ]] || die "Could not determine the home directory for $TARGET_USER."

for command_name in docker python3; do
    command -v "$command_name" >/dev/null 2>&1 || die "Required command is unavailable: $command_name"
done

HA_DIR="$TARGET_HOME/homeassistant"
CONFIG_DIR="$HA_DIR/config"
COMPOSE_FILE="$HA_DIR/compose.yaml"
CONFIG_YAML="$CONFIG_DIR/configuration.yaml"
DASHBOARD_DIR="$CONFIG_DIR/Dashboards"
DASHBOARD_FILE="$DASHBOARD_DIR/SchneiderXW-MultiSystem-Overview.yaml"

[[ -f "$COMPOSE_FILE" && -f "$CONFIG_YAML" ]] || die "Home Assistant installation was not found. Run the Raspberry Pi installer first."
cd "$HA_DIR"
docker compose config --services | grep -Fxq homeassistant || die "Compose service 'homeassistant' was not found."
docker compose ps --status running --services | grep -Fxq homeassistant || die "Home Assistant is not running."

OVERWRITE=0
if grep -Eq '^[[:space:]]{4}schneiderxw-multisystem-overview:[[:space:]]*(#.*)?$' "$CONFIG_YAML"; then
    printf '\nDashboard registration "schneiderxw-multisystem-overview" already exists.\n'
    read -r -p "Overwrite the existing registration and dashboard file? [y/N]: " answer
    case "$answer" in
        [Yy]|[Yy][Ee][Ss]) OVERWRITE=1 ;;
        *) log "User declined overwrite. No files were changed."; exit 0 ;;
    esac
fi
export OVERWRITE

log "Discovering ModBus503 systems and generating the dashboard."
docker compose exec -T -e OVERWRITE="$OVERWRITE" homeassistant python - <<'PY'
import ipaddress
import json
import os
import re
from datetime import datetime
from pathlib import Path

import yaml

config = Path("/config")
modbus_dir = config / "ModBus503"
if not modbus_dir.is_dir():
    raise SystemExit("ERROR: /config/ModBus503 does not exist.")

files = sorted(set(modbus_dir.glob("*.yaml")) | set(modbus_dir.glob("*.yml")))
if not files:
    raise SystemExit("ERROR: No .yaml or .yml files were found in /config/ModBus503.")

def walk(value):
    if isinstance(value, dict):
        yield value
        for child in value.values():
            yield from walk(child)
    elif isinstance(value, list):
        for child in value:
            yield from walk(child)

def as_number(value):
    if isinstance(value, int):
        return value
    if isinstance(value, str):
        try:
            return int(value, 0)
        except ValueError:
            return None
    return None

def slug(value):
    value = str(value).lower().strip()
    value = re.sub(r"[^a-z0-9]+", "_", value)
    return re.sub(r"_+", "_", value).strip("_")

def first_system_name(document):
    if isinstance(document, list):
        for item in document:
            if isinstance(item, dict) and isinstance(item.get("name"), str) and item["name"].strip():
                return item["name"].strip()
    if isinstance(document, dict):
        for key in ("name", "system_name"):
            value = document.get(key)
            if isinstance(value, str) and value.strip():
                return value.strip()
    return None

def find_ips(text, documents):
    found = set()
    for candidate in re.findall(r"(?<![\d.])(?:\d{1,3}\.){3}\d{1,3}(?![\d.])", text):
        try:
            found.add(str(ipaddress.IPv4Address(candidate)))
        except ipaddress.AddressValueError:
            pass
    for node in walk(documents):
        for key in ("host", "ip", "ip_address", "host_ip", "server", "address"):
            value = node.get(key)
            if isinstance(value, str):
                try:
                    found.add(str(ipaddress.IPv4Address(value.strip())))
                except ipaddress.AddressValueError:
                    pass
    return sorted(found)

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

def entity_id(definition):
    name = str(definition["name"]).strip()
    return registry_by_name.get(("sensor", name)) or f"sensor.{slug(name)}"

REGISTER = {
    "dc_voltage": 0x009C, "load_power": 0x005E, "load_frequency": 0x006A,
    "grid_power": 0x0054, "grid_frequency": 0x004E, "discharge_power": 0x004A,
    "generator_power": 0x005C, "generator_frequency": 0x015E,
    "mppt_pv_power": 0x0090,
}
ALIASES = {
    "dc_voltage": ("battery voltage", "dc voltage"),
    "load_power": ("load power",), "load_frequency": ("load frequency",),
    "grid_power": ("grid power",), "grid_frequency": ("grid frequency",),
    "generator_power": ("generator power", "gen power"),
    "generator_frequency": ("generator frequency", "gen frequency"),
    "charging_power": ("charging power", "charge power", "battery charge power"),
    "discharge_power": ("discharge power", "battery discharge power", "dc inverting power", "inverting power"),
    "mppt_pv_power": ("mppt pv power", "pv power", "solar power"),
}

def normalized(value):
    return re.sub(r"[^a-z0-9]+", " ", str(value).lower()).strip()

def select_sensor(sensors, key, slave=1):
    wanted = REGISTER.get(key)
    if wanted is not None:
        matches = [s for s in sensors if as_number(s.get("slave")) == slave
                   and as_number(s.get("address")) == wanted]
        if len(matches) == 1:
            return matches[0]
        if len(matches) > 1:
            raise ValueError(f"More than one sensor matches {key} at register 0x{wanted:04X}.")
    terms = ALIASES[key]
    matches = [s for s in sensors
               if (slave is None or as_number(s.get("slave")) == slave)
               and any(term in normalized(s.get("name", "")) for term in terms)]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        matches.sort(key=lambda s: len(str(s.get("name", ""))))
        if len(str(matches[0].get("name", ""))) < len(str(matches[1].get("name", ""))):
            return matches[0]
    return None

def system_icon(title):
    value = title.lower()
    rules = (
        (("home", "house", "residence"), "mdi:home"),
        (("shed", "workshop", "shop"), "mdi:warehouse"),
        (("office", "business"), "mdi:office-building"),
        (("rv", "trailer", "camper"), "mdi:rv-truck"),
        (("farm", "ranch"), "mdi:barn"),
        (("garage",), "mdi:garage"),
        (("remote", "outbuilding"), "mdi:solar-power-variant"),
    )
    for terms, icon in rules:
        if any(term in value for term in terms):
            return icon
    return "mdi:solar-power-variant"

systems = []
errors = []
for path in files:
    raw = path.read_text(encoding="utf-8")
    try:
        documents = list(yaml.safe_load_all(raw))
    except Exception as exc:
        errors.append(f"{path.name}: YAML parse error: {exc}")
        continue

    names = [first_system_name(doc) for doc in documents]
    names = [name for name in names if name]
    if not names:
        errors.append(f"{path.name}: could not determine a system name from the top-level YAML.")
        continue
    if len(set(names)) != 1:
        errors.append(f"{path.name}: multiple different system names were found: {', '.join(sorted(set(names)))}")
        continue
    system_name = names[0]
    ips = find_ips(raw, documents)
    if len(ips) != 1:
        errors.append(f"{path.name} ({system_name}): expected exactly one system IP address, found {len(ips)}: {ips}")
        continue

    sensors = []
    for doc in documents:
        for node in walk(doc):
            if isinstance(node.get("sensors"), list):
                sensors.extend(x for x in node["sensors"] if isinstance(x, dict) and x.get("name"))
    if not sensors:
        errors.append(f"{path.name} ({system_name}): no sensor definitions were found.")
        continue

    selected = {}
    for key in ("dc_voltage", "load_power", "load_frequency", "grid_power",
                "grid_frequency", "generator_power", "generator_frequency",
                "charging_power", "discharge_power"):
        selected[key] = select_sensor(
            sensors, key, slave=(10 if key == "grid_power" else (None if key == "charging_power" else 1))
        )
        if selected[key] is None:
            errors.append(f"{path.name} ({system_name}): required sensor '{key}' was not found.")
    pv = select_sensor(sensors, "mppt_pv_power")
    if any(selected[key] is None for key in selected):
        continue

    display = re.sub(r"^SchneiderXW\s+", "", system_name, flags=re.IGNORECASE).strip()
    cards = [{
        "type": "heading", "heading": display, "icon": system_icon(display),
        "heading_style": "title",
        "tap_action": {"action": "url", "url_path": f"http://{ips[0]}/"},
    }]

    def gauge(title, sensor, maximum, inner=None, minimum=0, segments=None):
        result = {
            "type": "custom:gauge-card-pro", "entity": entity_id(sensor),
            "titles": {"primary": {"value": title}}, "min": minimum, "max": maximum,
            "needle": True, "gradient": True,
            "segments": segments or [
                {"from": 0, "color": "green"},
                {"from": round(maximum * 0.60), "color": "yellow"},
                {"from": round(maximum * 0.80), "color": "red"},
            ],
        }
        if inner:
            result["entity2"] = entity_id(inner)
        return result

    cards.append(gauge(
        "DC Voltage", selected["dc_voltage"], 58, minimum=45,
        segments=[
            {"from": 0, "color": "red"}, {"from": 48, "color": "orange"},
            {"from": 49, "color": "yellow"}, {"from": 53, "color": "green"},
        ],
    ))

    inverter_slaves = set()
    controller_slaves = set()
    for sensor in sensors:
        slave = as_number(sensor.get("slave"))
        if slave in (None, 1):
            continue
        name = normalized(sensor.get("name", ""))
        if any(term in name for term in ("mppt", "charge controller", "solar charger")):
            controller_slaves.add(slave)
        if as_number(sensor.get("address")) == 0x0040 and "device state" in name and slave not in controller_slaves:
            inverter_slaves.add(slave)
        elif any(term in name for term in ("inverter", "master")) and slave not in controller_slaves:
            inverter_slaves.add(slave)
    power_max = max(len(inverter_slaves), 1) * 6800

    cards.extend([
        gauge("Load Power", selected["load_power"], power_max, selected["load_frequency"]),
        gauge("Grid Power", selected["grid_power"], power_max, selected["grid_frequency"]),
        gauge("Generator Power", selected["generator_power"], power_max, selected["generator_frequency"]),
        gauge("Charging Power", selected["charging_power"], power_max),
        gauge("Discharge Power", selected["discharge_power"], power_max),
    ])
    if pv is not None:
        pv_max = max(len(controller_slaves), 1) * 6000
        cards.append(gauge("MPPT PV Power", pv, pv_max))

    systems.append({
        "name": system_name, "display": display, "ip": ips[0], "file": path.name,
        "card": {"type": "vertical-stack", "cards": cards},
    })

if errors:
    raise SystemExit("ERROR: ModBus503 discovery/validation failed:\n  - " + "\n  - ".join(errors))
if not systems:
    raise SystemExit("ERROR: No usable systems were discovered.")
if len({s["name"] for s in systems}) != len(systems):
    raise SystemExit("ERROR: Duplicate system names were found across ModBus503 files.")

systems.sort(key=lambda s: s["display"].casefold())
column_count = len(systems)
dashboard = {
    "title": "Multi-System Overview",
    "views": [{
        "title": "Overview", "path": "overview", "icon": "mdi:view-dashboard",
        "cards": [{
            "type": "custom:layout-card", "layout_type": "custom:grid-layout",
            "layout": {
                "grid-template-columns": f"repeat({column_count}, minmax(280px, 1fr))",
                "grid-auto-flow": "row", "grid-gap": "12px", "align-items": "start",
            },
            "cards": [s["card"] for s in systems],
        }],
    }],
}

dash_dir = config / "Dashboards"
dash_dir.mkdir(parents=True, exist_ok=True)
dashboard_file = dash_dir / "SchneiderXW-MultiSystem-Overview.yaml"
if dashboard_file.exists():
    if os.environ.get("OVERWRITE") != "1":
        raise SystemExit("ERROR: Dashboard file already exists and overwrite was not approved.")
    backup = dashboard_file.with_name(
        dashboard_file.name + ".backup." + datetime.now().strftime("%Y%m%d-%H%M%S")
    )
    backup.write_bytes(dashboard_file.read_bytes())
dashboard_file.write_text(yaml.safe_dump(dashboard, sort_keys=False, allow_unicode=True), encoding="utf-8")

config_file = config / "configuration.yaml"
text = config_file.read_text(encoding="utf-8")
if not re.search(r"(?m)^lovelace\s*:", text):
    raise SystemExit("ERROR: configuration.yaml has no top-level lovelace: section.")

key = "schneiderxw-multisystem-overview"
registration = (
    f"    {key}:\n"
    "      mode: yaml\n"
    "      filename: Dashboards/SchneiderXW-MultiSystem-Overview.yaml\n"
    "      title: Multi-System Overview\n"
    "      icon: mdi:view-dashboard\n"
    "      show_in_sidebar: true\n"
)
entry = re.search(rf"(?m)^    {re.escape(key)}\s*:", text)
if entry:
    if os.environ.get("OVERWRITE") != "1":
        raise SystemExit("ERROR: Dashboard registration exists but overwrite was not approved.")
    start = entry.start()
    end = len(text)
    for match in re.finditer(r"(?m)^", text[entry.end():]):
        pos = entry.end() + match.start()
        line_end = text.find("\n", pos)
        if line_end < 0:
            line_end = len(text)
        line = text[pos:line_end]
        if re.match(r"^    [A-Za-z0-9_-]+\s*:", line) or (line.strip() and not line.startswith("      ")):
            end = pos
            break
    text = text[:start] + registration + text[end:]
elif re.search(r"(?m)^  dashboards\s*:", text):
    match = re.search(r"(?m)^(  dashboards\s*:\s*\n)", text)
    if not match:
        raise SystemExit("ERROR: Could not safely locate lovelace dashboards section.")
    text = text[:match.end()] + registration + text[match.end():]
else:
    match = re.search(r"(?m)^lovelace\s*:\s*(?:#.*)?(?:\r?\n)", text)
    if not match:
        raise SystemExit("ERROR: Could not safely locate lovelace section.")
    start = match.end()
    next_top = re.search(r"(?m)^[A-Za-z_][A-Za-z0-9_]*\s*:", text[start:])
    end = start + next_top.start() if next_top else len(text)
    text = text[:end] + "  dashboards:\n" + registration + text[end:]

config_backup = config_file.with_name("configuration.yaml.backup.schneiderxw-multisystem-dashboard")
config_backup.write_bytes(config_file.read_bytes())
config_file.write_text(text, encoding="utf-8")

print(f"Created: {dashboard_file}")
print(f"Registered dashboard: {key}")
print(f"Systems discovered: {column_count}")
for system in systems:
    print(f"  - {system['display']}: {system['ip']} ({system['file']}); {len(system['card']['cards']) - 1} gauges")
print("Home Assistant was not restarted.")
PY

log "Validating Home Assistant configuration."
if ! docker compose exec -T homeassistant python -m homeassistant --script check_config --config /config; then
    log "ERROR: Home Assistant validation failed. Restoring configuration.yaml backup."
    cp -a "$CONFIG_DIR/configuration.yaml.backup.schneiderxw-multisystem-dashboard" "$CONFIG_YAML"
    die "Validation failed. Inspect $DASHBOARD_FILE; no restart was performed."
fi

chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$DASHBOARD_DIR" "$DASHBOARD_FILE"
chmod 0755 "$DASHBOARD_DIR"
chmod 0644 "$DASHBOARD_FILE"
log "Home Assistant configuration validation succeeded."
log "Dashboard generated at $DASHBOARD_FILE."
log "Home Assistant was not restarted."
log "After restarting Home Assistant, open the Multi-System Overview dashboard from the sidebar."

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
DASHBOARD_DIR="$CONFIG_DIR/Dashboards"
DASHBOARD_FILE="$DASHBOARD_DIR/SchneiderXW-Overview.yaml"
[[ -f "$COMPOSE_FILE" && -f "$CONFIG_YAML" ]] || die "Home Assistant installation was not found. Run the Raspberry Pi installer first."
cd "$HA_DIR"
docker compose config --services | grep -Fxq homeassistant || die "Compose service 'homeassistant' was not found."
docker compose ps --status running --services | grep -Fxq homeassistant || die "Home Assistant is not running."

OVERWRITE_DASHBOARD=0
if grep -Eq '^[[:space:]]{4}schneiderxw-overview:[[:space:]]*(#.*)?$' "$CONFIG_YAML"; then
    printf '\nDashboard registration "schneiderxw-overview" already exists.\n'
    read -r -p "Overwrite the existing dashboard registration and Dashboards/SchneiderXW-Overview.yaml? [y/N]: " answer
    case "$answer" in
        [Yy]|[Yy][Ee][Ss])
            OVERWRITE_DASHBOARD=1
            log "User selected overwrite of the existing dashboard."
            ;;
        *)
            log "User declined overwrite. No dashboard or configuration files were changed."
            exit 0
            ;;
    esac
fi
export OVERWRITE_DASHBOARD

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
system_name_prefixes = set()
for path in sorted(list(modbus_dir.glob("*.yaml")) + list(modbus_dir.glob("*.yml"))):
    try:
        docs = list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
    except Exception as exc:
        raise SystemExit(f"ERROR: Could not parse {path.name}: {exc}")
    for doc in docs:
        # The first named item in a ModBus503 document identifies the system.
        # Its name is a prefix on the device sensor/switch names, not part of
        # the individual control or sensor label.
        if isinstance(doc, list) and doc and isinstance(doc[0], dict):
            prefix = doc[0].get("name")
            if isinstance(prefix, str) and prefix.strip():
                system_name_prefixes.add(prefix.strip())
        for item in walk(doc):
            if isinstance(item.get("sensors"), list):
                sensor_defs.extend(x for x in item["sensors"] if isinstance(x, dict) and x.get("name"))
            if isinstance(item.get("switches"), list):
                switch_defs.extend(x for x in item["switches"] if isinstance(x, dict) and x.get("name"))

if len(system_name_prefixes) > 1:
    raise SystemExit(
        "ERROR: Multiple system-name prefixes were found in ModBus503: "
        + ", ".join(sorted(system_name_prefixes))
    )
system_name_prefix = next(iter(system_name_prefixes), "")

def display_name(name):
    name = str(name).strip()
    if system_name_prefix and name.startswith(system_name_prefix):
        name = name[len(system_name_prefix):].strip()
    return name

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
        "entity": entity,
        "titles": {"primary": {"value": title}},
        "min": minimum,
        "max": maximum,
        "segments": segment_list,
        "needle": True,
        "gradient": True,
    }
    if entity2:
        card["entity2"] = entity2
    return card

battery_card = gauge(
    "Battery Voltage", resolved["battery_voltage"], 58,
    [{"from": 0, "color": "red"}, {"from": 48, "color": "orange"},
     {"from": 49, "color": "yellow"}, {"from": 53, "color": "green"}],
    minimum=45
)
power_cards = {
    "type": "grid",
    "columns": 2,
    "square": False,
    "cards": [
        gauge("Load Power", resolved["load_power"], power_max, segments(power_max), resolved["load_frequency"]),
        gauge("MPPT Power", resolved["pv_power"], pv_max, segments(pv_max)),
        gauge("Grid Power", resolved["grid_power"], power_max, segments(power_max), resolved["grid_frequency"]),
        gauge("Generator Power", resolved["generator_power"], power_max, segments(power_max), resolved["generator_frequency"]),
    ],
}

# Power Flow Card Plus uses the existing Gateway sensors. The generator is
# intentionally assigned to fossil_fuel_percentage (in power units), not
# auxiliary. No battery-power sensor is inferred from battery voltage.
power_flow_card = {
    "type": "custom:power-flow-card-plus",
    "entities": {
        "grid": {
            "entity": resolved["grid_power"],
            "name": display_name(next(item["name"] for item in sensor_defs if number(item.get("slave")) == 1 and number(item.get("address")) == required["grid_power"])),
        },
        "solar": {
            "entity": resolved["pv_power"],
            "name": display_name(next(item["name"] for item in sensor_defs if number(item.get("slave")) == 1 and number(item.get("address")) == required["pv_power"])),
        },
        "home": {
            "entity": resolved["load_power"],
            "name": display_name(next(item["name"] for item in sensor_defs if number(item.get("slave")) == 1 and number(item.get("address")) == required["load_power"])),
        },
        "fossil_fuel_percentage": {
            "entity": resolved["generator_power"],
            "display_zero": True,
            "state_type": "power",
            "name": "Generator",
        },
    },
}

templates_dir = config / "Templates"
if not templates_dir.is_dir():
    raise SystemExit("ERROR: /config/Templates does not exist; system-wide template controls cannot be discovered.")

template_entities = {"switch": {}, "select": {}}

def collect_template_definitions(value, domain):
    if isinstance(value, dict):
        name = value.get("name")
        if isinstance(name, str) and name.strip():
            template_entities[domain][name.strip()] = value
        for child in value.values():
            collect_template_definitions(child, domain)
    elif isinstance(value, list):
        for child in value:
            collect_template_definitions(child, domain)

for path in sorted(list(templates_dir.rglob("*.yaml")) + list(templates_dir.rglob("*.yml"))):
    try:
        docs = list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
    except Exception as exc:
        raise SystemExit(f"ERROR: Could not parse template file {path.relative_to(templates_dir)}: {exc}")
    for doc in docs:
        for node in walk(doc):
            for domain in ("switch", "select"):
                if isinstance(node, dict) and domain in node:
                    collect_template_definitions(node[domain], domain)

def resolve_template_entities(domain):
    entities = []
    for name in sorted(template_entities[domain], key=str.casefold):
        entity = registry_by_name.get((domain, name))
        if not entity:
            candidate = f"{domain}.{slug(name)}"
            entity = candidate
        entities.append({"entity": entity, "name": name})
    return entities

system_switches = resolve_template_entities("switch")
system_selects = resolve_template_entities("select")

control_cards = []

def control_icon(definition, default_icon):
    icon = definition.get("icon")
    return icon if isinstance(icon, str) and icon.startswith("mdi:") else default_icon

for item in system_switches:
    definition = template_entities["switch"][item["name"]]
    entity = item["entity"]
    control_cards.append({
        "type": "custom:bubble-card",
        "card_type": "separator",
        "name": display_name(item["name"]),
        "icon": control_icon(definition, "mdi:toggle-switch"),
        "sub_button": {
            "main": [{
                "entity": entity,
                "scrolling_effect": False,
                "icon": "mdi:toggle-switch-off-outline",
                "tap_action": {"action": "toggle"},
            }],
            "bottom": [],
        },
        "styles": (
            "${ subButtonIcon[0].setAttribute(\"icon\", "
            "hass.states['" + entity + "'].state === 'off' "
            "? 'mdi:toggle-switch-off-outline' : 'mdi:toggle-switch-outline') }"
        ),
    })

for item in system_selects:
    definition = template_entities["select"][item["name"]]
    control_cards.append({
        "type": "custom:bubble-card",
        "card_type": "separator",
        "name": display_name(item["name"]),
        "icon": control_icon(definition, "mdi:form-dropdown"),
        "sub_button": {
            "main": [{
                "entity": item["entity"],
                "name": display_name(item["name"]),
                "icon": control_icon(definition, "mdi:form-dropdown"),
                "sub_button_type": "select",
                "show_state": True,
                "scrolling_effect": False,
            }],
            "bottom": [],
        },
    })

if not system_switches:
    control_cards.append({
        "type": "markdown",
        "content": "No system-wide template switches were found in /config/Templates.",
    })
if not system_selects:
    control_cards.append({
        "type": "markdown",
        "content": "No system-wide template selects were found in /config/Templates.",
    })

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
        "dense_section_placement": False,
        "sections": [
            {
                "type": "grid",
                "cards": [battery_card, power_cards, power_flow_card],
            },
            {
                "type": "grid",
                "cards": [],
            },
            {
                "type": "grid",
                "cards": control_cards,
            },
        ],
        "footer": {
            "max_width": 600,
            "card": {
                "type": "grid",
                "columns": 4,
                "square": False,
                "cards": footer,
            },
        },
    }],
}

dash_dir = config / "Dashboards"
dash_dir.mkdir(parents=True, exist_ok=True)
dashboard_file = dash_dir / "SchneiderXW-Overview.yaml"
if dashboard_file.exists():
    backup = dashboard_file.with_name(dashboard_file.name + ".backup." + __import__("datetime").datetime.now().strftime("%Y%m%d-%H%M%S"))
    backup.write_bytes(dashboard_file.read_bytes())
dashboard_file.write_text(yaml.safe_dump(dashboard, sort_keys=False, allow_unicode=True), encoding="utf-8")

config_file = config / "configuration.yaml"
text = config_file.read_text(encoding="utf-8")
if re.search(r"(?m)^lovelace\s*:", text) is None:
    raise SystemExit("ERROR: configuration.yaml has no top-level lovelace: section. No registration was added.")

registration = (
    "    schneiderxw-overview:\n"
    "      mode: yaml\n"
    "      filename: Dashboards/SchneiderXW-Overview.yaml\n"
    "      title: Overview\n"
    "      icon: mdi:solar-power-variant\n"
    "      show_in_sidebar: true\n"
)
entry_match = re.search(r"(?m)^    schneiderxw-overview\s*:", text)
if entry_match:
    if __import__("os").environ.get("OVERWRITE_DASHBOARD") != "1":
        raise SystemExit("ERROR: Dashboard registration exists but overwrite was not approved.")
    # Replace only this dashboard's mapping, stopping at the next sibling
    # dashboard key or the end of the dashboards section.
    start_offset = entry_match.start()
    end_offset = len(text)
    for line_match in re.finditer(r"(?m)^", text[entry_match.end():]):
        absolute = entry_match.end() + line_match.start()
        line_end = text.find("\n", absolute)
        if line_end < 0:
            line_end = len(text)
        line = text[absolute:line_end]
        if re.match(r"^    [A-Za-z0-9_-]+\s*:", line) or (line.strip() and not line.startswith("      ")):
            end_offset = absolute
            break
    text = text[:start_offset] + registration + text[end_offset:]
elif re.search(r"(?m)^  dashboards\s*:", text):
    match = re.search(r"(?m)^(  dashboards\s*:\s*\n)", text)
    if not match:
        raise SystemExit("ERROR: Could not safely locate the existing lovelace dashboards section.")
    insert_at = match.end()
    text = text[:insert_at] + registration + text[insert_at:]
else:
    match = re.search(r"(?m)^lovelace\s*:\s*(?:#.*)?(?:\r?\n)", text)
    if not match:
        raise SystemExit("ERROR: Could not safely locate lovelace: section.")
    start = match.end()
    next_top = re.search(r"(?m)^[A-Za-z_][A-Za-z0-9_]*\s*:", text[start:])
    end = start + next_top.start() if next_top else len(text)
    text = text[:end] + "  dashboards:\n" + registration + text[end:]

config_backup = config_file.with_name("configuration.yaml.backup.schneiderxw-dashboard")
config_backup.write_bytes(config_file.read_bytes())
config_file.write_text(text, encoding="utf-8")

print(f"Created {dashboard_file}")
print("Registered dashboard key: schneiderxw-overview")
print(f"Discovered inverters: {number_of_inverters} (slaves {sorted(inverter_slaves)})")
print(f"Discovered charge controllers: {number_of_charge_controllers} (slaves {sorted(controller_slaves)})")
print(f"Load Power maximum: {power_max} W; PV maximum: {pv_max} W")
print(f"Daily gauge maxima: {daily_power_max} W and {daily_pv_max} W")
print(f"Discovered {len(system_switches)} system-wide template switches.")
print(f"Discovered {len(system_selects)} system-wide template selects.")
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
 "$CONFIG_YAML"; then
    printf '\nDashboard registration "schneiderxw-overview" already exists.\n'
    read -r -p "Overwrite the existing dashboard registration and Dashboards/SchneiderXW-Overview.yaml? [y/N]: " answer
    case "$answer" in
        [Yy]|[Yy][Ee][Ss])
            OVERWRITE_DASHBOARD=1
            log "User selected overwrite of the existing dashboard."
            ;;
        *)
            log "User declined overwrite. No dashboard or configuration files were changed."
            exit 0
            ;;
    esac
fi
export OVERWRITE_DASHBOARD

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
system_name_prefixes = set()
for path in sorted(list(modbus_dir.glob("*.yaml")) + list(modbus_dir.glob("*.yml"))):
    try:
        docs = list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
    except Exception as exc:
        raise SystemExit(f"ERROR: Could not parse {path.name}: {exc}")
    for doc in docs:
        # The first named item in a ModBus503 document identifies the system.
        # Its name is a prefix on the device sensor/switch names, not part of
        # the individual control or sensor label.
        if isinstance(doc, list) and doc and isinstance(doc[0], dict):
            prefix = doc[0].get("name")
            if isinstance(prefix, str) and prefix.strip():
                system_name_prefixes.add(prefix.strip())
        for item in walk(doc):
            if isinstance(item.get("sensors"), list):
                sensor_defs.extend(x for x in item["sensors"] if isinstance(x, dict) and x.get("name"))
            if isinstance(item.get("switches"), list):
                switch_defs.extend(x for x in item["switches"] if isinstance(x, dict) and x.get("name"))

if len(system_name_prefixes) > 1:
    raise SystemExit(
        "ERROR: Multiple system-name prefixes were found in ModBus503: "
        + ", ".join(sorted(system_name_prefixes))
    )
system_name_prefix = next(iter(system_name_prefixes), "")

def display_name(name):
    name = str(name).strip()
    if system_name_prefix and name.startswith(system_name_prefix):
        name = name[len(system_name_prefix):].strip()
    return name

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
        "entity": entity,
        "titles": {"primary": {"value": title}},
        "min": minimum,
        "max": maximum,
        "segments": segment_list,
        "needle": True,
        "gradient": True,
    }
    if entity2:
        card["entity2"] = entity2
    return card

battery_card = gauge(
    "Battery Voltage", resolved["battery_voltage"], 58,
    [{"from": 0, "color": "red"}, {"from": 48, "color": "orange"},
     {"from": 49, "color": "yellow"}, {"from": 53, "color": "green"}],
    minimum=45
)
power_cards = {
    "type": "grid",
    "columns": 2,
    "square": False,
    "cards": [
        gauge("Load Power", resolved["load_power"], power_max, segments(power_max), resolved["load_frequency"]),
        gauge("MPPT Power", resolved["pv_power"], pv_max, segments(pv_max)),
        gauge("Grid Power", resolved["grid_power"], power_max, segments(power_max), resolved["grid_frequency"]),
        gauge("Generator Power", resolved["generator_power"], power_max, segments(power_max), resolved["generator_frequency"]),
    ],
}

# Power Flow Card Plus uses the existing Gateway sensors. The generator is
# intentionally assigned to fossil_fuel_percentage (in power units), not
# auxiliary. No battery-power sensor is inferred from battery voltage.
power_flow_card = {
    "type": "custom:power-flow-card-plus",
    "entities": {
        "grid": {
            "entity": resolved["grid_power"],
            "name": display_name(next(item["name"] for item in sensor_defs if number(item.get("slave")) == 1 and number(item.get("address")) == required["grid_power"])),
        },
        "solar": {
            "entity": resolved["pv_power"],
            "name": display_name(next(item["name"] for item in sensor_defs if number(item.get("slave")) == 1 and number(item.get("address")) == required["pv_power"])),
        },
        "home": {
            "entity": resolved["load_power"],
            "name": display_name(next(item["name"] for item in sensor_defs if number(item.get("slave")) == 1 and number(item.get("address")) == required["load_power"])),
        },
        "fossil_fuel_percentage": {
            "entity": resolved["generator_power"],
            "display_zero": True,
            "state_type": "power",
            "name": "Generator",
        },
    },
}

templates_dir = config / "Templates"
if not templates_dir.is_dir():
    raise SystemExit("ERROR: /config/Templates does not exist; system-wide template controls cannot be discovered.")

template_entities = {"switch": {}, "select": {}}

def collect_template_definitions(value, domain):
    if isinstance(value, dict):
        name = value.get("name")
        if isinstance(name, str) and name.strip():
            template_entities[domain][name.strip()] = value
        for child in value.values():
            collect_template_definitions(child, domain)
    elif isinstance(value, list):
        for child in value:
            collect_template_definitions(child, domain)

for path in sorted(list(templates_dir.rglob("*.yaml")) + list(templates_dir.rglob("*.yml"))):
    try:
        docs = list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
    except Exception as exc:
        raise SystemExit(f"ERROR: Could not parse template file {path.relative_to(templates_dir)}: {exc}")
    for doc in docs:
        for node in walk(doc):
            for domain in ("switch", "select"):
                if isinstance(node, dict) and domain in node:
                    collect_template_definitions(node[domain], domain)

def resolve_template_entities(domain):
    entities = []
    for name in sorted(template_entities[domain], key=str.casefold):
        entity = registry_by_name.get((domain, name))
        if not entity:
            candidate = f"{domain}.{slug(name)}"
            entity = candidate
        entities.append({"entity": entity, "name": name})
    return entities

system_switches = resolve_template_entities("switch")
system_selects = resolve_template_entities("select")

control_cards = []

def control_icon(definition, default_icon):
    icon = definition.get("icon")
    return icon if isinstance(icon, str) and icon.startswith("mdi:") else default_icon

for item in system_switches:
    definition = template_entities["switch"][item["name"]]
    entity = item["entity"]
    control_cards.append({
        "type": "custom:bubble-card",
        "card_type": "separator",
        "name": display_name(item["name"]),
        "icon": control_icon(definition, "mdi:toggle-switch"),
        "sub_button": {
            "main": [{
                "entity": entity,
                "scrolling_effect": False,
                "icon": "mdi:toggle-switch-off-outline",
                "tap_action": {"action": "toggle"},
            }],
            "bottom": [],
        },
        "styles": (
            "${ subButtonIcon[0].setAttribute(\"icon\", "
            "hass.states['" + entity + "'].state === 'off' "
            "? 'mdi:toggle-switch-off-outline' : 'mdi:toggle-switch-outline') }"
        ),
    })

for item in system_selects:
    definition = template_entities["select"][item["name"]]
    control_cards.append({
        "type": "custom:bubble-card",
        "card_type": "separator",
        "name": display_name(item["name"]),
        "icon": control_icon(definition, "mdi:form-dropdown"),
        "sub_button": {
            "main": [{
                "entity": item["entity"],
                "name": display_name(item["name"]),
                "icon": control_icon(definition, "mdi:form-dropdown"),
                "sub_button_type": "select",
                "show_state": True,
                "scrolling_effect": False,
            }],
            "bottom": [],
        },
    })

if not system_switches:
    control_cards.append({
        "type": "markdown",
        "content": "No system-wide template switches were found in /config/Templates.",
    })
if not system_selects:
    control_cards.append({
        "type": "markdown",
        "content": "No system-wide template selects were found in /config/Templates.",
    })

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
        "dense_section_placement": False,
        "sections": [
            {
                "type": "grid",
                "cards": [battery_card, power_cards, power_flow_card],
            },
            {
                "type": "grid",
                "cards": [],
            },
            {
                "type": "grid",
                "cards": control_cards,
            },
        ],
        "footer": {
            "max_width": 600,
            "card": {
                "type": "grid",
                "columns": 4,
                "square": False,
                "cards": footer,
            },
        },
    }],
}

dash_dir = config / "dashboards"
dash_dir.mkdir(parents=True, exist_ok=True)
dashboard_file = dash_dir / "schneiderxw-overview.yaml"
if dashboard_file.exists():
    backup = dashboard_file.with_name(dashboard_file.name + ".backup." + __import__("datetime").datetime.now().strftime("%Y%m%d-%H%M%S"))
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
config_backup.write_bytes(config_file.read_bytes())
config_file.write_text(text, encoding="utf-8")

print(f"Created {dashboard_file}")
print("Registered dashboard key: schneiderxw-overview")
print(f"Discovered inverters: {number_of_inverters} (slaves {sorted(inverter_slaves)})")
print(f"Discovered charge controllers: {number_of_charge_controllers} (slaves {sorted(controller_slaves)})")
print(f"Load Power maximum: {power_max} W; PV maximum: {pv_max} W")
print(f"Daily gauge maxima: {daily_power_max} W and {daily_pv_max} W")
print(f"Discovered {len(system_switches)} system-wide template switches.")
print(f"Discovered {len(system_selects)} system-wide template selects.")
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

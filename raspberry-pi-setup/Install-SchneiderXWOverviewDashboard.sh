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

# Reuse the generator for both read-only checks and the actual install so
# the existence check, system menu, and writer use the same discovery rules.
GENERATOR="$(cat <<'PY'
import ipaddress
import json
import os
import re
import sys
from pathlib import Path

import yaml

config = Path(sys.argv[1])
config_file = config / "configuration.yaml"
dash_dir = config / "Dashboards"
dashboard_file = dash_dir / "SchneiderXW-MultiSystem-Overview.yaml"
DASHBOARD_KEY = "schneiderxw-multisystem-overview"

def entries(node, label):
    # compose() inspects source locations without resolving HA !include,
    # !secret or other custom tags. Only edit ordinary inline mappings.
    if not isinstance(node, yaml.MappingNode) or node.tag != "tag:yaml.org,2002:map" or node.flow_style:
        raise SystemExit(f"ERROR: {label} must be an inline block mapping. No files were written.")
    result = {}
    for name, value in node.value:
        if not isinstance(name, yaml.ScalarNode) or name.value in result:
            raise SystemExit(f"ERROR: Non-scalar or duplicate key in {label}. No files were written.")
        result[name.value] = (name, value)
    return result

def read_lovelace(text):
    root = entries(yaml.compose(text), "configuration.yaml")
    if "lovelace" not in root:
        raise SystemExit("ERROR: configuration.yaml has no top-level lovelace: section.")
    lovelace = root["lovelace"][1]
    lovelace_entries = entries(lovelace, "lovelace")
    dashboard_entries = {}
    if "dashboards" in lovelace_entries:
        dashboards = lovelace_entries["dashboards"][1]
        if not (isinstance(dashboards, yaml.MappingNode) and not dashboards.value):
            dashboard_entries = entries(dashboards, "lovelace.dashboards")
    return lovelace, lovelace_entries, dashboard_entries

if config_file.is_symlink() or dashboard_file.is_symlink() or dash_dir.is_symlink():
    raise SystemExit("ERROR: Refusing to replace symlinked configuration or dashboard paths.")
if dashboard_file.exists() and not dashboard_file.is_file():
    raise SystemExit("ERROR: The dashboard path exists but is not a regular file.")
text = config_file.read_text(encoding="utf-8")
lovelace, lovelace_entries, dashboard_entries = read_lovelace(text)
file_exists = dashboard_file.is_file()
registration_exists = DASHBOARD_KEY in dashboard_entries
mode = sys.argv[2] if len(sys.argv) > 2 else "generate"
if mode == "check-existing":
    print("both" if file_exists and registration_exists else
          "file" if file_exists else "registration" if registration_exists else "none")
    sys.exit(0)
if mode not in ("list-systems", "generate"):
    raise SystemExit(f"ERROR: Unknown generator mode: {mode}")
overwrite = os.environ.get("OVERWRITE") == "1"
if mode == "generate" and (file_exists or registration_exists) and not overwrite:
    raise SystemExit("ERROR: Existing dashboard file or registration; overwrite was not approved.")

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
    if type(value) is int:
        return value
    if isinstance(value, str):
        try:
            return int(value, 0)
        except ValueError:
            try:
                return int(value, 10)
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

def find_ips(documents):
    # Read actual hub settings, never example/old IPs left in YAML comments
    # or register addresses from nested sensor definitions.
    found = set()
    for document in documents:
        hubs = document if isinstance(document, list) else [document]
        for hub in hubs:
            if not isinstance(hub, dict):
                continue
            for key in ("host", "ip", "ip_address", "host_ip", "server", "address"):
                value = hub.get(key)
                if isinstance(value, str):
                    try:
                        found.add(str(ipaddress.IPv4Address(value.strip())))
                    except ipaddress.AddressValueError:
                        pass
    return sorted(found)

registry_by_name = {}
registry_by_unique_id = {}
registry_file = config / ".storage" / "core.entity_registry"
if registry_file.is_file():
    try:
        registry = json.loads(registry_file.read_text(encoding="utf-8"))
        for entry in registry.get("data", {}).get("entities", []):
            entity = entry.get("entity_id", "")
            if not entity.startswith("sensor.") or entry.get("platform") not in (None, "modbus"):
                continue
            for name in {entry.get("original_name"), entry.get("name")} - {None, ""}:
                registry_by_name.setdefault(name, set()).add(entity)
            if entry.get("unique_id"):
                registry_by_unique_id.setdefault(str(entry["unique_id"]), set()).add(entity)
    except Exception as exc:
        raise SystemExit(f"ERROR: Could not read Home Assistant entity registry: {exc}")

def entity_id(definition):
    name = str(definition["name"]).strip()
    unique_id = definition.get("unique_id")
    matches = registry_by_unique_id.get(str(unique_id), set()) if unique_id is not None else set()
    if not matches:
        matches = registry_by_name.get(name, set())
    if len(matches) > 1:
        raise ValueError(f"Ambiguous Home Assistant entity for {name!r}: {', '.join(sorted(matches))}")
    if matches:
        return next(iter(matches))
    return f"sensor.{slug(name)}"

REGISTER = {
    "dc_voltage": 0x009C, "load_power": 0x005E, "load_frequency": 0x006A,
    "grid_power": 0x0052, "grid_frequency": 0x004E, "discharge_power": 0x004A,
    "generator_power": 0x005C, "generator_frequency": 0x015E,
    "mppt_pv_power": 0x0090,
}
ALIASES = {
    "dc_voltage": ("battery voltage", "dc voltage"),
    "load_power": ("load power",), "load_frequency": ("load frequency",),
    "grid_power": ("grid power", "grid input power"), "grid_frequency": ("grid frequency",),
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
               and any(f" {term} " in f" {normalized(s.get('name', ''))} " for term in terms)]
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise ValueError(f"Ambiguous sensor for {key}: " + ", ".join(str(s["name"]) for s in matches))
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
    ips = find_ips(documents)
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
    prefix = f"{path.name} ({system_name})"
    for key in ("dc_voltage", "load_power", "load_frequency", "grid_power",
                "grid_frequency", "generator_power", "generator_frequency",
                "charging_power", "discharge_power", "mppt_pv_power"):
        try:
            selected[key] = select_sensor(
                sensors, key, slave=(None if key == "charging_power" else 1)
            )
            if selected[key] is None and key != "mppt_pv_power":
                errors.append(f"{prefix}: required sensor '{key}' was not found.")
        except ValueError as exc:
            errors.append(f"{prefix}: {exc}")
            selected[key] = None
    pv = selected["mppt_pv_power"]
    if any(selected[key] is None for key in selected if key != "mppt_pv_power"):
        continue
    try:
        resolved = {key: entity_id(sensor) for key, sensor in selected.items() if sensor}
        if len(set(resolved.values())) != len(resolved):
            raise ValueError("Multiple overview metrics resolved to the same sensor entity.")
    except ValueError as exc:
        errors.append(f"{prefix}: {exc}")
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
            # With a gradient, pos places the specified color exactly at
            # the requested value rather than the midpoint of a from-segment.
            "segments": segments or [
                {"pos": 0, "color": "green"},
                {"pos": maximum * 3 // 5, "color": "yellow"},
                {"pos": maximum * 4 // 5, "color": "red"},
            ],
        }
        if inner:
            result["entity2"] = entity_id(inner)
        return result

    cards.append(gauge(
        "DC Voltage", selected["dc_voltage"], 58, minimum=45,
        segments=[
            {"pos": 0, "color": "red"}, {"pos": 48, "color": "orange"},
            {"pos": 49, "color": "yellow"}, {"pos": 53, "color": "green"},
        ],
    ))

    controller_slaves = set()
    for sensor in sensors:
        slave = as_number(sensor.get("slave"))
        if slave not in (None, 1) and any(
            term in normalized(sensor.get("name", ""))
            for term in ("mppt", "charge controller", "solar charger")
        ):
            controller_slaves.add(slave)
    inverter_slaves = set()
    for sensor in sensors:
        slave = as_number(sensor.get("slave"))
        if slave in (None, 1) or slave in controller_slaves:
            continue
        name = normalized(sensor.get("name", ""))
        if (as_number(sensor.get("address")) == 0x0040 and "device state" in name
                or any(term in name for term in ("inverter", "master"))):
            inverter_slaves.add(slave)
    # Count unique device slaves independently for each system. Keep the
    # existing single-device fallback for aggregate-only Gateway definitions
    # so a configured gauge never has an invalid 0..0 range.
    inverter_count = len(inverter_slaves)
    controller_count = len(controller_slaves)
    power_max = max(inverter_count, 1) * 6800
    charging_inverting_max = max(inverter_count, 1) * 3000

    cards.extend([
        gauge("Load Power", selected["load_power"], power_max, selected["load_frequency"]),
        gauge("Grid Power", selected["grid_power"], power_max, selected["grid_frequency"]),
        gauge("Generator Power", selected["generator_power"], power_max, selected["generator_frequency"]),
        gauge("Charging Power", selected["charging_power"], charging_inverting_max),
        # The existing Discharge Power gauge represents DC Inverting Power.
        gauge("Discharge Power", selected["discharge_power"], charging_inverting_max),
    ])
    if pv is not None:
        pv_max = max(controller_count, 1) * 6000
        cards.append(gauge("MPPT PV Power", pv, pv_max))

    systems.append({
        "name": system_name, "display": display, "ip": ips[0], "file": path.name,
        "resolved": resolved,
        "inverter_count": inverter_count, "controller_count": controller_count,
        "card": {"type": "vertical-stack", "cards": cards},
    })

if errors:
    raise SystemExit("ERROR: ModBus503 discovery/validation failed:\n  - " + "\n  - ".join(errors))
if not systems:
    raise SystemExit("ERROR: No usable systems were discovered.")
if len({s["name"] for s in systems}) != len(systems):
    raise SystemExit("ERROR: Duplicate system names were found across ModBus503 files.")

owners = {}
for system in systems:
    for entity in system["resolved"].values():
        previous = owners.setdefault(entity, system["name"])
        if previous != system["name"]:
            raise SystemExit(
                f"ERROR: Sensor {entity} resolves to both {previous!r} and {system['name']!r}. "
                "Check the ModBus503 names and Home Assistant entity registry."
            )

systems.sort(key=lambda s: (s["display"].casefold(), s["name"]))
if mode == "list-systems":
    # Only emit JSON to stdout; the host displays the menu and reads stdin.
    print(json.dumps([{k: system[k] for k in ("name", "display", "ip", "file")}
                      for system in systems]))
    sys.exit(0)

# Accept stable system names rather than menu positions. If the ModBus503
# system set changed after the user made a choice, do not remap silently.
if "SYSTEM_ORDER_JSON" in os.environ:
    by_name = {system["name"]: system for system in systems}
    try:
        order = json.loads(os.environ["SYSTEM_ORDER_JSON"])
    except ValueError:
        raise SystemExit("ERROR: Invalid system order. No files were written.")
    if (not isinstance(order, list) or
            any(not isinstance(name, str) for name in order) or
            len(order) != len(by_name) or set(order) != set(by_name)):
        raise SystemExit("ERROR: System order does not match the discovered systems. "
                         "The system set may have changed; rerun the installer. No files were written.")
    systems = [by_name[name] for name in order]

column_count = len(systems)
dashboard = {
    "title": "Multi-System Overview",
    "views": [{
        "title": "Overview", "path": "overview", "icon": "mdi:view-dashboard",
        # A panel view gives its one grid card the full dashboard width.
        "type": "panel",
        "cards": [{
            "type": "grid",
            "columns": column_count,
            "square": False,
            "cards": [s["card"] for s in systems],
        }],
    }],
}

def last_line(node):
    # A block collection's end mark may point at the next sibling or its
    # leading comments. Use its last content node to preserve those lines.
    if isinstance(node, (yaml.MappingNode, yaml.SequenceNode)) and not node.flow_style:
        if isinstance(node, yaml.MappingNode) and node.value:
            return max(last_line(child) for pair in node.value[-1:] for child in pair)
        if isinstance(node, yaml.SequenceNode) and node.value:
            return last_line(node.value[-1])
    return node.end_mark.line + (node.end_mark.column > 0)

def registration(indent):
    data = {
        DASHBOARD_KEY: {
            "mode": "yaml", "filename": "Dashboards/SchneiderXW-MultiSystem-Overview.yaml",
            "title": "Multi-System Overview", "icon": "mdi:view-dashboard",
            "show_in_sidebar": True,
        },
    }
    return [(" " * indent) + line for line in yaml.safe_dump(data, sort_keys=False).splitlines(keepends=True)]

lines = text.splitlines(keepends=True)
if lines and not lines[-1].endswith("\n"):
    lines[-1] += "\n"

if "dashboards" in lovelace_entries:
    dashboards_key, dashboards = lovelace_entries["dashboards"]
    if isinstance(dashboards, yaml.MappingNode) and not dashboards.value:
        # Replace an explicit empty mapping (dashboards: {}) with a block.
        idx = dashboards_key.start_mark.line
        indent = dashboards_key.start_mark.column
        lines[idx:last_line(dashboards)] = [" " * indent + "dashboards:\n"] + registration(indent + 2)
    else:
        if DASHBOARD_KEY in dashboard_entries:
            old_key, old_value = dashboard_entries[DASHBOARD_KEY]
            lines[old_key.start_mark.line:max(last_line(old_key), last_line(old_value))] = registration(old_key.start_mark.column)
        else:
            idx = last_line(dashboards)
            lines[idx:idx] = registration(dashboards.value[0][0].start_mark.column)
else:
    idx = last_line(lovelace)
    indent = lovelace.value[0][0].start_mark.column
    lines[idx:idx] = [" " * indent + "dashboards:\n"] + registration(indent + 2)
updated = "".join(lines)
# Parse the exact candidate again; do not write malformed or misplaced YAML.
new_root = entries(yaml.compose(updated), "updated configuration.yaml")
new_lovelace = entries(new_root["lovelace"][1], "updated lovelace")
new_dashboards = entries(new_lovelace["dashboards"][1], "updated lovelace.dashboards")
if DASHBOARD_KEY not in new_dashboards:
    raise SystemExit("ERROR: Overview registration could not be verified.")
# All discovery and registration checks passed. The shell retains snapshots
# of both files and restores them if either write or check_config fails.
dash_dir.mkdir(parents=True, exist_ok=True)
dashboard_file.write_text(yaml.safe_dump(dashboard, sort_keys=False, allow_unicode=True), encoding="utf-8")
config_file.write_text(updated, encoding="utf-8")

print(f"Created: {dashboard_file}")
print(f"Registered dashboard: {DASHBOARD_KEY}")
print(f"Systems discovered: {column_count} (in left-to-right dashboard order)")
for system in systems:
    print(f"  - {system['display']}: {system['ip']} ({system['file']}); {len(system['card']['cards']) - 1} gauges")
    print(f"      Detected devices: {system['inverter_count']} inverter(s), "
          f"{system['controller_count']} charge controller(s)")
    if system["inverter_count"] == 0:
        print("      WARNING: No individual inverter definitions found; using one-inverter gauge scales.")
    if system["controller_count"] == 0 and "mppt_pv_power" in system["resolved"]:
        print("      WARNING: No individual charge-controller definitions found; using one-controller PV gauge scale.")
    for metric, entity in system["resolved"].items():
        print(f"      {metric}: {entity}")
    if "mppt_pv_power" not in system["resolved"]:
        print("      MPPT PV Power not configured; gauge omitted.")
print("Home Assistant was not restarted.")
PY
)"

log "Checking whether Multi-System Overview already exists."
if ! EXISTING="$(docker compose exec -T homeassistant python - /config check-existing <<< "$GENERATOR")"; then
    die "Could not safely determine existing dashboard status. No dashboard files were changed."
fi
OVERWRITE=0
case "$EXISTING" in
    none) log "No existing dashboard file or Lovelace registration was found." ;;
    both|file|registration)
        case "$EXISTING" in
            both) log "Existing dashboard YAML file and Lovelace registration found." ;;
            file) log "Existing dashboard YAML file found; Lovelace registration is missing." ;;
            registration) log "Existing Lovelace registration found; dashboard YAML file is missing." ;;
        esac
        answer=""
        printf "%s" "Overwrite the existing Multi-System Overview dashboard and registration? [y/N]: " >&2
        read -r answer || true
        case "$answer" in
            [Yy]|[Yy][Ee][Ss])
                OVERWRITE=1
                log "User approved overwrite."
                ;;
            *)
                log "Overwrite not approved. No dashboard or configuration files were changed."
                exit 0
                ;;
        esac
        ;;
    *) die "Unexpected dashboard existence-check result: $EXISTING" ;;
esac

# Discover and validate the same set of systems that will populate the grid.
# This step and the selection prompt happen before backups or file writes.
log "Discovering systems for the left-to-right dashboard order."
if ! SYSTEMS_JSON="$(docker compose exec -T homeassistant python - /config list-systems <<< "$GENERATOR")"; then
    die "Could not discover the systems. No dashboard files were changed."
fi

# Run the menu on the host so Docker's stdin remains dedicated to the Python
# generator. Human-readable prompts go to stderr; stdout carries ordered names.
SELECT_ORDER="$(cat <<'SELECTOR'
import json
import re
import sys

systems = json.loads(sys.argv[1])
count = len(systems)
if not count:
    raise SystemExit("ERROR: No systems discovered.")

print("\nDetected systems (alphabetical default):", file=sys.stderr)
for i, system in enumerate(systems, 1):
    print(f"  {i}. {system['display']} ({system['ip']}) - {system['file']}", file=sys.stderr)

order = list(range(1, count + 1))
if count > 1:
    invalid_attempt = False
    while True:
        print("\nEnter system numbers in desired left-to-right order "
              f"(e.g. {', '.join(map(str, reversed(order)))}) "
              "[Enter = alphabetical, q = cancel]: ", end="", file=sys.stderr, flush=True)
        try:
            choice = input().strip()
        except EOFError:
            if invalid_attempt:
                sys.exit(2)
            choice = ""
        if not choice:
            break
        if choice.lower() == "q":
            sys.exit(2)
        if re.fullmatch(r"[0-9]+(?:(?:\s*,\s*|\s+)[0-9]+)*", choice):
            try:
                proposed = [int(value) for value in re.split(r"[\s,]+", choice)]
            except ValueError:
                proposed = []
            if len(proposed) == count and set(proposed) == set(order):
                order = proposed
                break
        invalid_attempt = True
        print(f"Invalid order. Enter each number 1 through {count} exactly once.",
              file=sys.stderr)

selected = [systems[i - 1] for i in order]
print("Selected dashboard order (left to right): " +
      " -> ".join(system["display"] for system in selected), file=sys.stderr)
print(json.dumps([system["name"] for system in selected]))
SELECTOR
)"
if SYSTEM_ORDER_JSON="$(python3 -c "$SELECT_ORDER" "$SYSTEMS_JSON")"; then
    :
else
    rc=$?
    if [[ "$rc" == 2 ]]; then
        log "System order selection cancelled. No dashboard or configuration files were changed."
        exit 0
    fi
    die "Could not select the system order. No dashboard files were changed."
fi

# Keep a complete before-image of both files until generation and HA validation
# succeed. Unique backup directories also prevent same-second backup collisions.
BACKUP_DIR="$(mktemp -d "$CONFIG_DIR/.schneiderxw-overview-backup.XXXXXXXX")"
cp -a "$CONFIG_YAML" "$BACKUP_DIR/configuration.yaml"
HAD_DASHBOARD_DIR=0
HAD_DASHBOARD=0
[[ ! -d "$DASHBOARD_DIR" ]] || HAD_DASHBOARD_DIR=1
if [[ -e "$DASHBOARD_FILE" ]]; then
    cp -a "$DASHBOARD_FILE" "$BACKUP_DIR/SchneiderXW-MultiSystem-Overview.yaml"
    HAD_DASHBOARD=1
fi
log "Saved pre-install backup to $BACKUP_DIR."
rollback() {
    local rc=$?
    if (( rc == 0 )); then return; fi
    trap - EXIT
    log "Installation did not complete; restoring both original files."
    local failed=0
    cp -a --remove-destination "$BACKUP_DIR/configuration.yaml" "$CONFIG_YAML" || failed=1
    if (( HAD_DASHBOARD )); then
        cp -a --remove-destination "$BACKUP_DIR/SchneiderXW-MultiSystem-Overview.yaml" "$DASHBOARD_FILE" || failed=1
    else
        rm -f "$DASHBOARD_FILE" || failed=1
        if (( ! HAD_DASHBOARD_DIR )) && [[ -d "$DASHBOARD_DIR" ]]; then
            rmdir "$DASHBOARD_DIR" || true
        fi
    fi
    if (( failed )); then
        log "ERROR: Automatic rollback was incomplete. Recover original files from $BACKUP_DIR."
    else
        log "Rollback complete. Home Assistant was not restarted."
    fi
    exit "$rc"
}
trap rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

log "Generating the dashboard in the selected system order."
docker compose exec -T -e OVERWRITE="$OVERWRITE" -e SYSTEM_ORDER_JSON="$SYSTEM_ORDER_JSON" \
    homeassistant python - /config generate <<< "$GENERATOR"

log "Validating Home Assistant configuration."
if ! docker compose exec -T homeassistant python -m homeassistant --script check_config --config /config; then
    die "Home Assistant configuration validation failed."
fi

chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$DASHBOARD_DIR" "$DASHBOARD_FILE"
chmod 0755 "$DASHBOARD_DIR"
chmod 0644 "$DASHBOARD_FILE"
trap - EXIT INT TERM
log "Home Assistant configuration validation succeeded."
log "Original files retained in $BACKUP_DIR."
log "Dashboard generated at $DASHBOARD_FILE."
log "Home Assistant was not restarted."
log "After restarting Home Assistant, open the Multi-System Overview dashboard from the sidebar."

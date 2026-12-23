"""Regression tests for the standalone multi-system overview installer.

Run with python3 -m unittest discover -s raspberry-pi-setup/tests -v.
Requires PyYAML; does not require a Raspberry Pi or Home Assistant.
"""
import json
import os
import getpass
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml


SCRIPT = Path(__file__).resolve().parents[1] / "Install-SchneiderXWOverviewDashboard.sh"
GENERATOR = SCRIPT.read_text().split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]
KEY = "schneiderxw-multisystem-overview"
FILE = "SchneiderXW-MultiSystem-Overview.yaml"

CONFIG = """# Keep this comment.
default_config:
modbus: !include_dir_merge_list ModBus503/
lovelace:
  resource_mode: yaml
  resources:
    - url: /local/layout-card.js
      type: module
    - url: /local/gauge-card-pro.js
      type: module
# Unrelated integration below Lovelace must be preserved.
automation: !include automations.yaml
"""

# Synthetic fixtures model the register assignments in the current repository.
# The name at 0x0054 deliberately also contains "Grid Power" to prove that the
# current 0x0052 register takes precedence over a similar name.
def fixture(name, host, *, pv=True, controllers=0, inverters=1):
    def sensor(label, address, slave=1):
        return {"name": f"{name} {label}", "address": address, "slave": slave}

    sensors = [
        sensor("Battery Voltage", 0x009C),
        sensor("Load Power", 0x005E),
        sensor("Load Frequency", 0x006A),
        sensor("Grid Input Power", 0x0052),
        sensor("Grid Power Other", 0x0054),
        sensor("Grid Frequency", 0x004E),
        sensor("Generator Power", 0x005C),
        sensor("Generator Frequency", 0x015E),
        sensor("DC Inverting Power", 0x004A),
        sensor("Charging Power", 0x0080),  # fixture-only address; matched by name
    ]
    if pv:
        sensors.append(sensor("MPPT PV Power", 0x0090))
    for i in range(inverters):
        sensors.append(sensor(f"Inverter {i + 1} Device State", 0x0040, 10 + i))
    for i in range(controllers):
        # Device State precedes the identifying MPPT sensor on purpose.
        sensors.append(sensor(f"Controller {i + 1} Device State", 0x0040, 20 + i))
        sensors.append(sensor(f"MPPT {i + 1} PV Power", 0x0041, 20 + i))
    return [{"name": f"SchneiderXW {name}", "host": host, "type": "tcp", "port": 503, "sensors": sensors}]


class OverviewTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.config = Path(self.tmp.name)
        self.modbus = self.config / "ModBus503"
        self.modbus.mkdir()
        self.config_file = self.config / "configuration.yaml"
        self.config_file.write_text(CONFIG)
        self.dashboard = self.config / "Dashboards" / FILE

    def write_system(self, filename, hubs):
        (self.modbus / filename).write_text(yaml.safe_dump(hubs) + "# Old IP: 192.0.2.99\n")

    def generate(self, overwrite=False, mode="generate", order_json=None):
        env = {**os.environ, "OVERWRITE": str(int(overwrite))}
        env.pop("SYSTEM_ORDER_JSON", None)
        if order_json is not None:
            env["SYSTEM_ORDER_JSON"] = order_json
        return subprocess.run(
            [sys.executable, "-", str(self.config), mode],
            input=GENERATOR, encoding="utf-8", capture_output=True, env=env,
        )

    def test_existence_preflight_all_four_states_and_no_writes(self):
        # No Modbus data is needed just to answer the overwrite question.
        def status(expected):
            result = self.generate(mode="check-existing")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), expected)
        status("none")
        self.dashboard.parent.mkdir()
        self.dashboard.write_text("untouched")
        status("file")
        self.assertEqual(self.config_file.read_text(), CONFIG)
        self.assertEqual(self.dashboard.read_text(), "untouched")
        # Quoted registration keys and nonstandard indentation are still detected.
        registered = (f"lovelace:\n    dashboards:\n        '{KEY}':\n"
                      f"            filename: Dashboards/{FILE}\n")
        self.config_file.write_text(registered)
        status("both")
        self.dashboard.unlink()
        status("registration")
        self.assertEqual(self.config_file.read_text(), registered)
        self.assertFalse(self.dashboard.exists())

    def test_unrelated_dashboard_key_does_not_trigger_overwrite(self):
        self.config_file.write_text(
            f"other:\n  dashboards:\n    {KEY}: {{}}\nlovelace:\n  resource_mode: yaml\n"
        )
        result = self.generate(mode="check-existing")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "none")

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return yaml.safe_load(self.dashboard.read_text())

    def assert_failed(self, result, message):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertFalse(self.dashboard.exists(), "Failed preflight wrote a dashboard")

    def cards(self, dashboard):
        return dashboard["views"][0]["cards"][0]["cards"]

    def test_multiple_systems_layout_registers_and_scaling(self):
        self.write_system("z-shop.yaml", fixture("Shop", "192.0.2.2", pv=False))
        self.write_system("a-home.yml", fixture("Home", "192.0.2.1", controllers=2, inverters=2))
        dashboard = self.assert_success(self.generate())
        view = dashboard["views"][0]
        self.assertEqual(view["type"], "panel")
        self.assertEqual(len(view["cards"]), 1)
        layout = view["cards"][0]
        self.assertEqual(layout["type"], "grid")
        self.assertEqual(layout["columns"], 2)
        self.assertIs(layout["square"], False)
        self.assertNotIn("layout_type", layout)
        self.assertNotIn("layout", layout)
        home, shop = self.cards(dashboard)
        home = home["cards"]
        shop = shop["cards"]
        self.assertEqual([home[0]["heading"], shop[0]["heading"]], ["Home", "Shop"])
        self.assertEqual(home[0]["tap_action"]["url_path"], "http://192.0.2.1/")
        self.assertEqual(shop[0]["tap_action"]["url_path"], "http://192.0.2.2/")
        by_title = {card["titles"]["primary"]["value"]: card for card in home[1:]}
        self.assertEqual(by_title["Grid Power"]["entity"], "sensor.home_grid_input_power")
        self.assertEqual(by_title["Grid Power"]["entity2"], "sensor.home_grid_frequency")
        self.assertEqual(by_title["Discharge Power"]["entity"], "sensor.home_dc_inverting_power")
        self.assertEqual(by_title["Charging Power"]["entity"], "sensor.home_charging_power")
        self.assertEqual(by_title["Load Power"]["max"], 13600)
        self.assertEqual(by_title["MPPT PV Power"]["max"], 12000)
        self.assertEqual(len(shop), 7)
        self.assertIn("automation: !include automations.yaml", self.config_file.read_text())
        self.assertIn("# Unrelated integration below Lovelace", self.config_file.read_text())

    def test_per_system_gauge_defaults(self):
        # Unequal device counts prove that scales are not shared across systems.
        self.write_system("home.yaml", fixture("Home", "192.0.2.1", controllers=2, inverters=3))
        self.write_system("shop.yaml", fixture("Shop", "192.0.2.2", controllers=1, inverters=1))
        dashboard = self.assert_success(self.generate())
        for stack, name, inverter_count, controller_count in zip(
            self.cards(dashboard), ("home", "shop"), (3, 1), (2, 1)
        ):
            with self.subTest(system=name):
                gauges = stack["cards"][1:]
                titles = [g["titles"]["primary"]["value"] for g in gauges]
                self.assertEqual(titles, [
                    "DC Voltage", "Load Power", "Grid Power", "Generator Power",
                    "Charging Power", "Discharge Power", "MPPT PV Power",
                ])
                self.assertTrue(all(g["type"] == "custom:gauge-card-pro" for g in gauges))
                battery = gauges[0]
                self.assertEqual((battery["min"], battery["max"]), (45, 58))
                self.assertEqual(battery["entity"], f"sensor.{name}_battery_voltage")
                self.assertEqual(battery["segments"], [
                    {"pos": 0, "color": "red"},
                    {"pos": 48, "color": "orange"},
                    {"pos": 49, "color": "yellow"},
                    {"pos": 53, "color": "green"},
                ])
                self.assertNotIn("entity2", battery)
                specs = (
                    ("load_power", "load_frequency", inverter_count * 6800),
                    ("grid_input_power", "grid_frequency", inverter_count * 6800),
                    ("generator_power", "generator_frequency", inverter_count * 6800),
                    ("charging_power", None, inverter_count * 3000),
                    ("dc_inverting_power", None, inverter_count * 3000),
                    ("mppt_pv_power", None, controller_count * 6000),
                )
                for gauge, (entity, frequency, max_value) in zip(gauges[1:], specs):
                    self.assertEqual(gauge["entity"], f"sensor.{name}_{entity}")
                    self.assertEqual((gauge["min"], gauge["max"]), (0, max_value))
                    self.assertEqual(gauge["segments"], [
                        {"pos": 0, "color": "green"},
                        {"pos": max_value * 3 // 5, "color": "yellow"},
                        {"pos": max_value * 4 // 5, "color": "red"},
                    ])
                    if frequency:
                        self.assertEqual(gauge["entity2"], f"sensor.{name}_{frequency}")
                    else:
                        self.assertNotIn("entity2", gauge)
                self.assertTrue(all(g["needle"] and g["gradient"] for g in gauges))

    def test_aggregate_only_device_count_fallback_is_logged(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1", controllers=0, inverters=0))
        result = self.generate()
        dashboard = self.assert_success(result)
        gauges = {g["titles"]["primary"]["value"]: g
                  for g in self.cards(dashboard)[0]["cards"][1:]}
        self.assertEqual(gauges["Load Power"]["max"], 6800)
        self.assertEqual(gauges["MPPT PV Power"]["max"], 6000)
        self.assertEqual(gauges["Charging Power"]["max"], 3000)
        self.assertEqual(gauges["Discharge Power"]["max"], 3000)
        self.assertIn("using one-inverter gauge scales", result.stdout)
        self.assertIn("using one-controller PV gauge scale", result.stdout)

    def test_native_grid_one_column_per_system(self):
        for count in range(1, 5):
            with self.subTest(systems=count):
                name = f"System {chr(64 + count)}"
                self.write_system(f"{count}.yaml", fixture(name, f"192.0.2.{count}"))
                dashboard = self.assert_success(self.generate(overwrite=count > 1))
                view = dashboard["views"][0]
                self.assertEqual(view["type"], "panel")
                self.assertEqual(len(view["cards"]), 1)
                grid = view["cards"][0]
                self.assertEqual(set(grid), {"type", "columns", "square", "cards"})
                self.assertEqual(grid["type"], "grid")
                self.assertEqual(grid["columns"], count)
                self.assertIs(grid["square"], False)
                self.assertEqual(len(grid["cards"]), count)
                for index, stack in enumerate(grid["cards"], start=1):
                    self.assertEqual(stack["type"], "vertical-stack")
                    heading = stack["cards"][0]
                    self.assertEqual(heading["type"], "heading")
                    self.assertEqual(heading["heading_style"], "title")
                    self.assertEqual(heading["heading"], f"System {chr(64 + index)}")
                    self.assertGreater(len(stack["cards"]), 1)

    def test_system_discovery_is_alphabetical_and_read_only(self):
        self.write_system("a-shop.yaml", fixture("Shop", "192.0.2.2"))
        self.write_system("z-main.yaml", fixture("Main House", "192.0.2.1"))
        result = self.generate(mode="list-systems")
        self.assertEqual(result.returncode, 0, result.stderr)
        menu = json.loads(result.stdout)
        self.assertEqual([entry["display"] for entry in menu], ["Main House", "Shop"])
        self.assertEqual(menu[0]["name"], "SchneiderXW Main House")
        self.assertEqual(menu[0]["ip"], "192.0.2.1")
        self.assertEqual(menu[0]["file"], "z-main.yaml")
        self.assertFalse(self.dashboard.exists())
        self.assertEqual(self.config_file.read_text(), CONFIG)

    def test_explicit_order_moves_entire_system_stack(self):
        self.write_system("house.yaml", fixture("Main House", "192.0.2.1"))
        self.write_system("shop.yaml", fixture("Shop", "192.0.2.2"))
        order = json.dumps(["SchneiderXW Shop", "SchneiderXW Main House"])
        dashboard = self.assert_success(self.generate(order_json=order))
        grid = dashboard["views"][0]["cards"][0]
        self.assertEqual(grid["columns"], 2)
        self.assertIs(grid["square"], False)
        stacks = grid["cards"]
        self.assertEqual([s["cards"][0]["heading"] for s in stacks], ["Shop", "Main House"])
        self.assertEqual(stacks[0]["cards"][0]["tap_action"]["url_path"], "http://192.0.2.2/")
        self.assertEqual(stacks[0]["cards"][1]["entity"], "sensor.shop_battery_voltage")
        self.assertEqual(stacks[1]["cards"][1]["entity"], "sensor.main_house_battery_voltage")

    def test_stale_invalid_or_duplicate_order_does_not_write(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1"))
        self.write_system("shop.yaml", fixture("Shop", "192.0.2.2"))
        for order in (
            ["SchneiderXW Home"],
            ["SchneiderXW Home", "SchneiderXW Home"],
            ["SchneiderXW Home", "SchneiderXW Missing"],
            [1, 2],
            {"SchneiderXW Home": 1, "SchneiderXW Shop": 2},
        ):
            with self.subTest(order=order):
                self.assert_failed(self.generate(order_json=json.dumps(order)), "does not match")
                self.assertEqual(self.config_file.read_text(), CONFIG)
        self.assert_failed(self.generate(order_json="invalid JSON"), "Invalid system order")

    def test_registry_unique_id_resolves_renamed_entity(self):
        hubs = fixture("Home", "192.0.2.1")
        hubs[0]["sensors"][3]["unique_id"] = "home_grid"
        self.write_system("home.yaml", hubs)
        storage = self.config / ".storage"
        storage.mkdir()
        registry = {"data": {"entities": [
            {"entity_id": "sensor.custom_grid", "original_name": "Previous name", "platform": "modbus", "unique_id": "home_grid"},
            {"entity_id": "sensor.unrelated_grid", "original_name": "Home Grid Input Power", "platform": "template"},
        ]}}
        (storage / "core.entity_registry").write_text(json.dumps(registry))
        dashboard = self.assert_success(self.generate())
        card = self.cards(dashboard)[0]["cards"][3]
        self.assertEqual(card["entity"], "sensor.custom_grid")

    def test_alias_charging_does_not_match_discharge(self):
        hubs = fixture("Home", "192.0.2.1")
        sensors = hubs[0]["sensors"]
        next(s for s in sensors if "DC Inverting Power" in s["name"])["name"] = "Home Battery Discharge Power"
        self.write_system("home.yaml", hubs)
        dashboard = self.assert_success(self.generate())
        by_title = {card["titles"]["primary"]["value"]: card
                    for card in self.cards(dashboard)[0]["cards"][1:]}
        self.assertEqual(by_title["Charging Power"]["entity"], "sensor.home_charging_power")
        self.assertEqual(by_title["Discharge Power"]["entity"], "sensor.home_battery_discharge_power")

    def test_duplicate_sensor_register_fails_before_writing(self):
        hubs = fixture("Home", "192.0.2.1")
        hubs[0]["sensors"].append({"name": "Another Grid Power", "slave": 1, "address": 0x0052})
        self.write_system("home.yaml", hubs)
        self.assert_failed(self.generate(), "More than one sensor matches grid_power")
        self.assertEqual(self.config_file.read_text(), CONFIG)

    def test_cross_system_entity_collision_fails_before_writing(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1"))
        hubs = fixture("Shop", "192.0.2.2")
        hubs[0]["sensors"][0]["name"] = "Home Battery Voltage"
        self.write_system("shop.yml", hubs)
        self.assert_failed(self.generate(), "resolves to both")
        self.assertEqual(self.config_file.read_text(), CONFIG)

    def test_registration_stays_inside_lovelace(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1"))
        original = """other:
  dashboards:
    keep:
      title: Unrelated
lovelace:
  resource_mode: yaml
  dashboards:
    existing-dashboard:
      title: Keep
# Keep trailing comment
sensor: !include sensors.yaml
"""
        self.config_file.write_text(original)
        self.assert_success(self.generate())
        updated = self.config_file.read_text()
        self.assertEqual(updated.split("lovelace:")[0], original.split("lovelace:")[0])
        self.assertIn("    existing-dashboard:\n      title: Keep", updated)
        self.assertIn("# Keep trailing comment\nsensor: !include sensors.yaml", updated)
        self.assertEqual(updated.count(KEY + ":"), 1)

    def test_explicit_empty_dashboards_mapping(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1"))
        self.config_file.write_text("lovelace:\n  resource_mode: yaml\n  dashboards: {}")
        self.assert_success(self.generate())
        config = yaml.safe_load(self.config_file.read_text())
        self.assertEqual(config["lovelace"]["dashboards"][KEY]["filename"], f"Dashboards/{FILE}")

    def test_included_lovelace_does_not_write_dashboard(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1"))
        original = "lovelace: !include lovelace.yaml\n"
        self.config_file.write_text(original)
        self.assert_failed(self.generate(), "lovelace must be an inline block mapping")
        self.assertEqual(self.config_file.read_text(), original)

    def test_existing_file_and_registration_require_approval(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1"))
        self.assert_success(self.generate())
        original_config = self.config_file.read_bytes()
        self.dashboard.write_text("existing dashboard\n")
        result = self.generate()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.config_file.read_bytes(), original_config)
        self.assertEqual(self.dashboard.read_text(), "existing dashboard\n")
        self.assert_success(self.generate(overwrite=True))
        self.assertEqual(self.config_file.read_bytes(), original_config)

    def test_orphan_dashboard_requires_approval(self):
        self.write_system("home.yaml", fixture("Home", "192.0.2.1"))
        self.dashboard.parent.mkdir()
        self.dashboard.write_text("existing dashboard\n")
        result = self.generate()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.dashboard.read_text(), "existing dashboard\n")
        self.assertEqual(self.config_file.read_text(), CONFIG)
        self.assert_success(self.generate(overwrite=True))


class InstallerFlowTests(unittest.TestCase):
    """Exercise the actual shell confirmation, backup and rollback code.

    Run against an isolated fake Docker service, never the host's HA config.
    The test copy only redirects the root check, home lookup and log path.
    """
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.config = self.home / "homeassistant" / "config"
        self.modbus = self.config / "ModBus503"
        self.modbus.mkdir(parents=True)
        self.config_file = self.config / "configuration.yaml"
        self.config_file.write_text(CONFIG)
        self.dashboard = self.config / "Dashboards" / FILE
        (self.config.parent / "compose.yaml").touch()
        (self.modbus / "home.yaml").write_text(yaml.safe_dump(fixture("Home", "192.0.2.1")))
        bin_dir = self.home / "bin"
        bin_dir.mkdir()
        self.script = self.home / SCRIPT.name
        source = SCRIPT.read_text().replace('if [[ "$EUID" -ne 0 ]]; then', 'if false; then', 1)
        source = source.replace('LOG="/var/log/install-schneiderxw-overview-dashboard.log"', 'LOG="$TEST_HOME/install.log"', 1)
        source = source.replace('TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"', 'TARGET_HOME="$TEST_HOME"', 1)
        self.script.write_text(source)
        docker = bin_dir / "docker"
        docker.write_text("""#!/usr/bin/env python3
import os
import sys
args = sys.argv[1:]
if args[:2] in (["compose", "config"], ["compose", "ps"]):
    print("homeassistant")
elif args[:2] == ["compose", "exec"]:
    if "check_config" in args:
        sys.exit(int(os.environ["TEST_CHECK_CONFIG"]))
    for i, arg in enumerate(args):
        if arg == "-e":
            name, value = args[i + 1].split("=", 1)
            os.environ[name] = value
    os.execv(sys.executable, [sys.executable, "-", os.environ["TEST_CONFIG"], args[-1]])
else:
    sys.exit(2)
""")
        docker.chmod(0o755)
        # Ownership is not under test, and cannot require root.
        chown = bin_dir / "chown"
        chown.write_text("#!/bin/sh\nexit 0\n")
        chown.chmod(0o755)
        self.env = {**os.environ, "SUDO_USER": getpass.getuser() if getpass.getuser() != "root" else "nobody",
                    "TEST_HOME": str(self.home), "TEST_CONFIG": str(self.config),
                    "PATH": str(bin_dir) + os.pathsep + os.environ["PATH"]}

    def install(self, answer="", check_config=0):
        result = subprocess.run(["bash", str(self.script)], input=answer,
                                capture_output=True, encoding="utf-8", timeout=15,
                                env={**self.env, "TEST_CHECK_CONFIG": str(check_config)})
        return result

    def backups(self):
        return list(self.config.glob(".schneiderxw-overview-backup.*"))

    def test_first_install_without_prompt(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.dashboard.is_file())
        self.assertIn("No existing dashboard file or Lovelace registration", result.stdout)
        self.assertNotIn("[y/N]", result.stdout + result.stderr)
        self.assertNotIn("Enter system numbers", result.stdout + result.stderr)
        self.assertIn("Selected dashboard order (left to right): Home", result.stdout + result.stderr)
        self.assertEqual(len(self.backups()), 1)

    def add_systems(self):
        (self.modbus / "shop.yml").write_text(yaml.safe_dump(fixture("Shop", "192.0.2.2")))
        (self.modbus / "trailer.yaml").write_text(yaml.safe_dump(fixture("Trailer", "192.0.2.3")))

    def headings(self):
        grid = yaml.safe_load(self.dashboard.read_text())["views"][0]["cards"][0]
        self.assertEqual(grid["columns"], 3)
        self.assertIs(grid["square"], False)
        return [stack["cards"][0]["heading"] for stack in grid["cards"]]

    def test_choose_custom_order_during_first_install(self):
        self.add_systems()
        result = self.install("3, 1, 2\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        output = result.stdout + result.stderr
        self.assertIn("1. Home", output)
        self.assertIn("2. Shop", output)
        self.assertIn("3. Trailer", output)
        self.assertIn("Selected dashboard order (left to right): Trailer -> Home -> Shop", output)
        self.assertEqual(self.headings(), ["Trailer", "Home", "Shop"])

    def test_reprompt_invalid_orders_until_valid_selection(self):
        self.add_systems()
        result = self.install("1,1,3\n1,2\n1,2,4\n1,,2,3\nabc\n2 3 1\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((result.stdout + result.stderr).count("Invalid order."), 5)
        self.assertEqual(self.headings(), ["Shop", "Trailer", "Home"])

    def test_enter_default_order(self):
        self.add_systems()
        result = self.install("\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.headings(), ["Home", "Shop", "Trailer"])

    def test_eof_default_order_for_unattended_first_install(self):
        self.add_systems()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.headings(), ["Home", "Shop", "Trailer"])

    def test_cancel_or_invalid_then_eof_before_writes(self):
        self.add_systems()
        for answer in ("q\n", "1,1,3\n"):
            with self.subTest(answer=answer):
                result = self.install(answer)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("selection cancelled", result.stdout)
                self.assertFalse(self.dashboard.exists())
                self.assertFalse(self.backups())
                self.assertEqual(self.config_file.read_text(), CONFIG)

    def test_overwrite_approval_precedes_order_prompt_and_can_reorder(self):
        self.add_systems()
        self.assertEqual(self.install("3,2,1\n").returncode, 0)
        original = self.dashboard.read_bytes()
        config = self.config_file.read_bytes()
        refused = self.install("n\n2,1,3\n")
        self.assertEqual(refused.returncode, 0, refused.stdout + refused.stderr)
        self.assertNotIn("Detected systems", refused.stdout + refused.stderr)
        self.assertEqual(self.dashboard.read_bytes(), original)
        cancelled = self.install("y\nq\n")
        self.assertEqual(cancelled.returncode, 0, cancelled.stdout + cancelled.stderr)
        self.assertIn("selection cancelled", cancelled.stdout)
        self.assertEqual(self.dashboard.read_bytes(), original)
        self.assertEqual(self.config_file.read_bytes(), config)
        self.assertEqual(len(self.backups()), 1)
        approved = self.install("y\n2,1,3\n")
        self.assertEqual(approved.returncode, 0, approved.stdout + approved.stderr)
        self.assertEqual(self.headings(), ["Shop", "Home", "Trailer"])
        self.assertIn(original, [d.joinpath(FILE).read_bytes() for d in self.backups() if d.joinpath(FILE).exists()])

    def test_failed_validation_after_custom_order_restores_previous_order(self):
        self.add_systems()
        self.assertEqual(self.install("3,2,1\n").returncode, 0)
        original = self.dashboard.read_bytes()
        config = self.config_file.read_bytes()
        result = self.install("y\n1 2 3\n", check_config=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rollback complete", result.stdout)
        self.assertEqual(self.dashboard.read_bytes(), original)
        self.assertEqual(self.config_file.read_bytes(), config)
        self.assertEqual(self.headings(), ["Trailer", "Shop", "Home"])

    def test_decline_and_end_of_input_leave_existing_files_untouched(self):
        self.assertEqual(self.install().returncode, 0)
        original = self.config_file.read_bytes()
        self.dashboard.write_text("old dashboard")
        for answer in ("n\n", "\n", ""):
            result = self.install(answer)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Overwrite not approved", result.stdout)
            self.assertIn("[y/N]", result.stdout + result.stderr)
            self.assertEqual(self.config_file.read_bytes(), original)
            self.assertEqual(self.dashboard.read_text(), "old dashboard")
            self.assertEqual(len(self.backups()), 1)

    def test_file_only_overwrite_requires_confirmation(self):
        self.dashboard.parent.mkdir()
        self.dashboard.write_text("orphan")
        denied = self.install("n\n")
        self.assertEqual(denied.returncode, 0, denied.stdout + denied.stderr)
        self.assertEqual(self.dashboard.read_text(), "orphan")
        self.assertFalse(self.backups())
        approved = self.install("YES\n")
        self.assertEqual(approved.returncode, 0, approved.stdout + approved.stderr)
        self.assertIn("User approved overwrite", approved.stdout)
        self.assertEqual(self.backups()[0].joinpath(FILE).read_text(), "orphan")
        self.assertIn("Multi-System Overview", self.dashboard.read_text())

    def test_registration_only_overwrite_requires_confirmation(self):
        self.assertEqual(self.install().returncode, 0)
        self.dashboard.unlink()
        original = self.config_file.read_bytes()
        denied = self.install("n\n")
        self.assertEqual(denied.returncode, 0, denied.stdout + denied.stderr)
        self.assertFalse(self.dashboard.exists())
        self.assertEqual(self.config_file.read_bytes(), original)
        approved = self.install("y\n")
        self.assertEqual(approved.returncode, 0, approved.stdout + approved.stderr)
        self.assertTrue(self.dashboard.exists())
        self.assertEqual(self.config_file.read_bytes(), original)

    def test_failed_first_install_restores_configuration_and_removes_new_file(self):
        original = self.config_file.read_bytes()
        result = self.install(check_config=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rollback complete", result.stdout)
        self.assertFalse(self.dashboard.exists())
        self.assertEqual(self.config_file.read_bytes(), original)

    def test_failed_overwrite_restores_both_original_files(self):
        self.assertEqual(self.install().returncode, 0)
        original = self.config_file.read_bytes()
        self.dashboard.write_text("old dashboard")
        result = self.install("yes\n", check_config=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Rollback complete", result.stdout)
        self.assertEqual(self.dashboard.read_text(), "old dashboard")
        self.assertEqual(self.config_file.read_bytes(), original)


if __name__ == "__main__":
    unittest.main()

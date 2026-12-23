# Raspberry Pi Setup Scripts

Bash setup and maintenance scripts for Raspberry Pi OS. Scripts display output in the terminal and append it to protected log files. They do not automatically reboot the Pi.

## Scripts

| Script | Purpose | Log |
|---|---|---|
| `Install-RaspberryPi.sh` | Master workflow with selectable Tailscale, Docker, Home Assistant/onboarding, Samba, dashboard resources, SchneiderXW configuration, and CUPS removal | `/var/log/install-raspberrypi.log` |
| `Remove-Cups.sh` | Stop and remove CUPS services and installed CUPS/printer-driver packages | `/var/log/remove-cups.log` |
| `Install-Tailscale.sh` | Configure the Pi as a Tailscale IPv4 /24 subnet router | `/var/log/install-tailscale.log` |
| `Install-Docker.sh` | Install Docker Engine, containerd, and Docker Compose | `/var/log/install-docker.log` |
| `Install-HomeAssistant.sh` | Deploy Home Assistant Container using the installed Docker Engine | `/var/log/install-homeassistant.log` |
| `Install-HADashboardResources.sh` | Independently install and validate the eight dashboard resources, including the complete pinned Plotly bundle | `/var/log/install-ha-dashboard-resources.log` |
| `Install-SchneiderXWOverviewDashboard.sh` | Generate and safely register a multi-system Overview dashboard | `/var/log/install-schneiderxw-overview-dashboard.log` |
| `Install-PlotlyGraphCard.sh` | Independently install all JavaScript assets from Plotly Graph Card release `v4.0.2` and register its Lovelace resource | No persistent log file |
| `Configure-SchneiderXW.sh` | Create SchneiderXW YAML folders, migrate existing configuration, set Recorder options, and validate downloaded configuration files | `/var/log/configure-schneiderxw.log` |

## Master installation

On a fresh Raspberry Pi, clone the authorized repository and run:

```bash
git clone https://github.com/Demosthine/SchneiderXW.git
cd SchneiderXW/raspberry-pi-setup
bash -n Install-RaspberryPi.sh
sudo bash ./Install-RaspberryPi.sh
```

The master installer presents a component-selection menu. Enter one or more numbers separated by commas; pressing Enter accepts the default full installation (all components except CUPS removal).

| Menu | Component | Dependency / behavior |
|---|---|---|
| 1 | Tailscale | Independent. Configures the Pi as an IPv4 /24 subnet router. |
| 2 | Docker | Independent. Also installed automatically when Home Assistant is selected. |
| 3 | Home Assistant | Requires Docker; Docker is automatically selected if not already selected. Pauses for first-run onboarding. |
| 4 | Samba | Independent. Installs Samba and creates the authenticated `HomeAssistant` share directory if it does not exist. |
| 5 | Dashboard resources | Requires Home Assistant; Home Assistant and Docker are automatically selected if needed. |
| 6 | SchneiderXW configuration | Requires Home Assistant; Home Assistant and Docker are automatically selected if needed. |
| 7 | Remove CUPS | Independent and destructive to printing functionality. A second confirmation is required. Not selected by default. |

Only required dependencies are selected automatically. Selecting Home Assistant adds Docker. Selecting Dashboard Resources or SchneiderXW configuration adds Home Assistant and Docker. Selecting Samba does **not** add Home Assistant or Docker; it provisions the share directory independently. Tailscale, Docker, Samba, and CUPS removal can each be selected on their own.

Examples: `1` installs Tailscale only; `2` installs Docker only; `3` installs Docker and Home Assistant; `4` installs Samba only; `5` installs Docker, Home Assistant, and dashboard resources; `1,3,4,5,6` installs the selected components and required dependencies, without CUPS removal.

The installer runs selected components in dependency order: CUPS removal (if selected), Tailscale, Docker, Home Assistant and onboarding, Samba, dashboard resources, and SchneiderXW configuration. Unselected independent components are skipped. It validates the Raspberry Pi OS / Debian release and architecture, writes logs under `/var/log`, and does not automatically reboot the Pi.

Configuration-template downloads remain deferred. The installer does not silently switch an existing Lovelace storage configuration to YAML mode. An existing root-level YAML Lovelace section must use `resource_mode: yaml` and satisfy the dashboard resource checks before the dashboard resources are installed.

### SchneiderXW Home Assistant configuration

The master installer runs `Configure-SchneiderXW.sh` after the dashboard resources are staged. The standalone script can also be run with:

```bash
sudo bash ./Configure-SchneiderXW.sh
```

It creates these directories under `~/homeassistant/config/`:

- `Automations/`
- `InputBooleans/`
- `InputSelects/`
- `ModBus503/`
- `Scripts/`
- `Templates/`

It configures the corresponding Home Assistant sections using directory includes:

| Configuration key | Include directive | Folder |
|---|---|---|
| `automation` | `!include_dir_merge_list` | `Automations/` |
| `input_boolean` | `!include_dir_merge_named` | `InputBooleans/` |
| `input_select` | `!include_dir_merge_named` | `InputSelects/` |
| `modbus` | `!include_dir_merge_list` | `ModBus503/` |
| `script` | `!include_dir_merge_named` | `Scripts/` |
| `template` | `!include_dir_merge_list` | `Templates/` |

The Recorder settings are set to:

```yaml
recorder:
  purge_keep_days: 7
  commit_interval: 5
```

Existing inline configuration and supported single-file `!include` references for these six sections are migrated into the corresponding directory. Conventional `automations.yaml` and `scripts.yaml` files are also moved when their root section is absent. The original `configuration.yaml` is backed up before editing. Existing files are not overwritten; conflicting files or unsupported directory includes cause the script to stop for manual review.

**Download step:** Open [Demosthine Schneider configuration files](https://www.demosthine.com/Schneider). Download the appropriate Home Assistant YAML files and place each in its matching folder listed above. The script waits for confirmation that you have downloaded and placed the files needed for your installation. Any of the six folders may remain empty; the script does not require a YAML file in every folder. It does not download the configuration files automatically. If validation fails, Home Assistant is not restarted; review the error and the configuration backup path printed in the log.

The script log is `/var/log/configure-schneiderxw.log`.

### CUPS safety

CUPS removal is destructive to printing functionality. The master installer asks before running it. The standalone script can also be run separately.

The CUPS script purges installed CUPS/printer-driver packages, stops and disables CUPS services, removes CUPS configuration/log/cache directories, and verifies removal. It deliberately does **not** run `apt autoremove`, because that operation can remove unrelated packages APT considers unused. It does not remove `/var/spool/cups`, which may contain print queue data.

### Tailscale setup

Before running the installer, create a **one-time** authentication key in the Tailscale admin console under **Settings → Keys**: https://login.tailscale.com/admin/settings/keys

Recommended key settings for this Raspberry Pi:

- **Reusable:** Off (one-time use).
- **Ephemeral:** Off. This is a persistent server, not a short-lived workload.
- **Pre-approved:** On if your tailnet requires device approval.
- **Expiration:** A short validity window, such as one day. The one-time key is revoked after successful use; the device remains authenticated using its own node identity.

**Identity and access:** An untagged auth key registers the Pi as the user who generated the key, so that user's tailnet access rules apply. Generate it from the intended account. Only add a device tag if your tailnet's tag ownership and access-control policy are already configured for it.

When the master installer reaches the Tailscale step, paste the key at the hidden terminal prompt. The key is not echoed, logged, committed to GitHub, or saved as a persistent file. The installer writes it briefly to a root-only temporary file under `/run` and deletes that file immediately after successful enrollment; an exit cleanup also removes it if setup fails.

If the Pi is already authenticated with Tailscale, no key is requested. The script simply configures the advertised LAN route. The standalone installer follows the same behavior. It detects the default IPv4 interface and LAN subnet, and stops unless the subnet is /24. It enables IPv4/IPv6 forwarding and configures Tailscale to advertise the LAN route.

**Manual step:** Approve the advertised subnet route in the Tailscale admin console unless your tailnet policy automatically approves it: https://login.tailscale.com/admin/machines

Do not put authentication keys in the repository, script source, shell command line, or a permanent file.

### Dashboard resources in configuration.yaml

The installer installs these files:

| Resource URL | Installed file |
|---|---|
| `/local/bubble-card.js` | `www/bubble-card.js` |
| `/local/gauge-card-pro.js` | `www/gauge-card-pro.js` |
| `/local/kiosk-mode.js` | `www/kiosk-mode.js` |
| `/local/layout-card.js` | `www/layout-card.js` |
| `/local/mushroom.js` | `www/mushroom.js` |
| `/local/plotly-graph-card/plotly-graph-card.js` | `www/plotly-graph-card/plotly-graph-card.js` |
| `/local/power-flow-card-plus.js` | `www/power-flow-card-plus.js` |
| `/local/wallpanel.js` | `www/wallpanel.js` |

It adds the following structure to `configuration.yaml` when no top-level `lovelace:` section already exists:

```yaml
lovelace:
  resource_mode: yaml
  resources:
    - url: /local/bubble-card.js
      type: module
    - url: /local/gauge-card-pro.js
      type: module
    - url: /local/kiosk-mode.js
      type: module
    - url: /local/layout-card.js
      type: module
    - url: /local/mushroom.js
      type: module
    - url: /local/plotly-graph-card/plotly-graph-card.js
      type: module
    - url: /local/power-flow-card-plus.js
      type: module
    - url: /local/wallpanel.js
      type: module
```

**Existing Lovelace configuration:** The installer will not silently convert an existing storage-mode dashboard or merge into an incompatible included Lovelace configuration. An existing root-level YAML Lovelace section must use `resource_mode: yaml` and already contain the seven non-Plotly dashboard resources. The installer adds the Plotly URL only when it is missing, and stops if the arrangement is incompatible or the Plotly URL is duplicated. This preserves all existing resource entries.

Home Assistant's current documentation confirms that YAML-managed resources require `resource_mode: yaml`; the resources are loaded as JavaScript modules. After editing YAML, reload dashboard resources or restart Home Assistant. See [Home Assistant dashboard resources](https://www.home-assistant.io/dashboards/dashboards/) and [reload dashboard resources](https://www.home-assistant.io/actions/lovelace.reload_resources/).

### Samba access from Windows

Use the UNC path printed by the installer, in this form:

```text
\\<raspberry-pi-ip>\HomeAssistant
```

Sign in with the Linux username that ran the installer and the Samba password. The share is private and authenticated. ACLs and Samba masks are used; the installer does not apply world-writable `777` permissions.

## Individual scripts

Run scripts with Bash, not `sh`. The standalone dependency order is:

```bash
sudo bash ./Remove-Cups.sh
sudo bash ./Install-Tailscale.sh
sudo bash ./Install-Docker.sh
sudo bash ./Install-HomeAssistant.sh
```

The master installer offers Tailscale, Docker, Home Assistant, Samba, dashboard resources, SchneiderXW configuration, and CUPS removal as independently selectable components, adding only required dependencies.

### Standalone dashboard resource installation

To install or refresh the eight dashboard resources after Home Assistant has already been installed and onboarded, run:

```bash
cd ~/SchneiderXW/raspberry-pi-setup
bash -n PlotlyGraphCard.sh
bash -n Install-PlotlyGraphCard.sh
bash -n Install-HADashboardResources.sh
sudo bash ./Install-HADashboardResources.sh
```

The dashboard installer does not reinstall Docker, reconfigure Tailscale, modify Samba, or restart Home Assistant. It stages the seven other card resources and the complete Plotly `v4.0.2` JavaScript release bundle before installation. The Plotly bundle is downloaded and validated through the shared `PlotlyGraphCard.sh` helper, which is also used by the standalone Plotly installer. Existing Plotly JavaScript files are refreshed as a bundle; unrelated files in the Plotly directory are preserved. Replaced files are backed up, and Home Assistant configuration validation is run before completion. The log is `/var/log/install-ha-dashboard-resources.log`.

### Standalone multi-system Overview dashboard

After Home Assistant, the dashboard resources, and the system ModBus503 YAML definitions are installed, run:

```bash
cd ~/SchneiderXW/raspberry-pi-setup
bash -n Install-SchneiderXWOverviewDashboard.sh
sudo bash ./Install-SchneiderXWOverviewDashboard.sh
```

The installer reads one named system per `ModBus503/*.yaml` or `*.yml` file in the Home Assistant configuration directory and generates `Dashboards/SchneiderXW-MultiSystem-Overview.yaml`. Its sidebar registration is `lovelace.dashboards.schneiderxw-multisystem-overview`. The dashboard displays system-specific voltage, load, grid, generator, charging and discharging gauges, plus MPPT PV power when that sensor is configured. The Overview view uses a full-width Home Assistant panel containing a native grid card with one column per discovered system, each holding a vertical stack of gauges. Render as square is disabled (`square: false`), and the grid does not require the custom layout-card resource. Columns are fixed to the system count and may be narrow on small screens. The system heading links to the configured Gateway IPv4 address.

Before generating anything, the installer checks both the dashboard file and the scoped Lovelace registration:

| Existing YAML file | Existing registration | Installer action |
| --- | --- | --- |
| No | No | Generate and register without an overwrite prompt. |
| Yes | Yes | Ask for overwrite approval. |
| Yes | No | Ask before replacing the existing file and creating the registration. |
| No | Yes | Ask before regenerating the missing file and replacing the registration. |

Only an explicit `y` or `yes` (case insensitive) authorizes overwrite. Enter, EOF or any other response cancels without modifying either file.

After any required overwrite approval, the installer lists the validated systems in alphabetical order, with their Gateway IP addresses and ModBus503 filenames. Enter the numbered sequence in the desired left-to-right order. For example:

```text
Detected systems (alphabetical default):
  1. Home (192.0.2.1) - home.yaml
  2. Shop (192.0.2.2) - shop.yaml
  3. Trailer (192.0.2.3) - trailer.yaml

Enter system numbers in desired left-to-right order: 3, 1, 2
Selected dashboard order (left to right): Trailer -> Home -> Shop
```

Use commas or spaces between numbers; every system must appear exactly once. Enter alone (or EOF before an invalid selection) keeps the alphabetical default, and `q` cancels before any files or backups are written. Invalid selections are rejected and re-prompted; EOF after an invalid selection cancels. With only one system there is no order prompt. The selected order is recorded in the generated dashboard YAML. Rerun the installer and approve overwrite to choose a new order. If the system set changes after discovery, generation stops rather than applying the choices to different systems.

After selection, the installer retains a uniquely named backup directory (`.schneiderxw-overview-backup.*` under the HA configuration directory) with original copies. A failed generation or Home Assistant configuration check restores the previous registration and dashboard, or removes the newly created dashboard when none existed. Other dashboard registrations and Home Assistant include tags are preserved. Lovelace and its dashboards must use inline YAML mappings rather than external includes; an unsupported structure stops the installer.

The current Gateway slave 1 Grid Power (0x0052) and Discharge Power (DC inverting, 0x004A) mappings are retained. The log lists detected device counts and resolved entity IDs by system so they can be checked against the live entity registry. Ambiguous sensor definitions and cross-system entity collisions stop generation rather than silently choosing a different sensor.

Gauge Card Pro defaults are calculated separately for each discovered system. Existing gauge names and vertical order are unchanged. Let N be the number of unique detected inverter slaves, and C the number of unique detected charge-controller slaves.

| Gauge | Min | Max | Secondary entity | Color positions |
| --- | ---: | ---: | --- | --- |
| DC Voltage (battery voltage) | 45 V | 58 V | — | 0 red, 48 orange, 49 yellow, 53 green |
| Load Power | 0 | N × 6,800 W | Load Frequency | 0 green, 60% yellow, 80% red |
| Grid Power | 0 | N × 6,800 W | Grid Frequency | 0 green, 60% yellow, 80% red |
| Generator Power | 0 | N × 6,800 W | Generator Frequency | 0 green, 60% yellow, 80% red |
| Charging Power | 0 | N × 3,000 W | — | 0 green, 60% yellow, 80% red |
| Discharge Power (DC inverting power) | 0 | N × 3,000 W | — | 0 green, 60% yellow, 80% red |
| MPPT PV Power | 0 | C × 6,000 W | — | 0 green, 60% yellow, 80% red |

Color positions use Gauge Card Pro's numeric `pos` values (percentages in the table are calculated from each gauge's maximum). The existing needle and gradient presentation is retained. If the aggregate Gateway definition has no individually discoverable devices, the installer warns and uses the existing one-device display fallback instead of a zero-width range. The MPPT gauge is omitted when no PV power sensor exists. These nominal gauge scales are display assumptions, not equipment ratings or protection settings.

The script does not restart Home Assistant. After validation succeeds, restart Home Assistant at a convenient time and open **Multi-System Overview** in the sidebar. Review the gauges against the actual devices before relying on the display.

For isolated regression tests (requires Python 3 and PyYAML; no Home Assistant installation is required):

```bash
cd ~/SchneiderXW
python3 -m unittest discover -s raspberry-pi-setup/tests -v
```

### Standalone Plotly Graph Card installation

To install or refresh only Plotly Graph Card, without running the other seven dashboard installers, run as the normal Home Assistant Linux account:

```bash
cd ~/SchneiderXW/raspberry-pi-setup
bash -n PlotlyGraphCard.sh
bash -n Install-PlotlyGraphCard.sh
./Install-PlotlyGraphCard.sh
```

The installer retrieves the GitHub release metadata for `dbuezas/lovelace-plotly-graph-card` tag `v4.0.2`, downloads every `.js` release asset, validates the entry point and relative imports, and installs the bundle into `~/homeassistant/config/www/plotly-graph-card/`. It preserves non-JavaScript files in that directory, replaces the JavaScript bundle as a directory-level transaction, and registers `/local/plotly-graph-card/plotly-graph-card.js` as a Lovelace module without duplicating an existing registration. It does not require root when run by the Home Assistant directory owner, does not restart Home Assistant, and does not run a Home Assistant configuration check. If the existing Lovelace configuration uses an include or another unsupported arrangement, it stops and reports that a manual adjustment is required.

Both installers use `PlotlyGraphCard.sh` for the pinned release download, import validation, and Lovelace resource handling. Update `PLOTLY_GRAPH_CARD_VERSION` in that shared helper deliberately when adopting a newer release.

### Install Docker and Home Assistant

`Install-Docker.sh` updates OS packages, installs Docker Engine and Compose from Docker's Debian APT repository, enables Docker/containerd, and adds the invoking user to the docker group. It does not deploy Home Assistant.

`Install-HomeAssistant.sh` requires Docker and the Compose plugin to be installed and active. It creates `~/homeassistant/compose.yaml` only if absent, then pulls and starts Home Assistant Container. The service uses host networking, privileged mode, read-only localtime and D-Bus mounts, the stable Home Assistant image, restart unless-stopped, and the `America/Phoenix` timezone.

**Security:** Membership in the docker group effectively grants root-level control of the host. Add only trusted users. Log out and back in before expecting new group membership to apply.

The Docker installer does not automatically remove conflicting Docker/containerd packages. Both installers support Bookworm and Trixie, on arm64 or armhf, and stop on other detected releases or architectures.

## Connect from Windows for validation

The simplest validation path is SSH from Windows Terminal or PowerShell. Keep the Pi and Windows PC on the same LAN for the initial connection.

### 1. Find the Raspberry Pi's IP address

Use one of these methods:

- Check the router's DHCP/client list for the Pi hostname.
- If mDNS is available on the network, try `ping raspberrypi.local` or the hostname configured in Raspberry Pi Imager.
- If you have a monitor and keyboard attached to the Pi, sign in locally and run:

```bash
hostname -I
ip -4 -br address
```

Use the Pi's LAN IPv4 address, not the router address.

### 2. Ensure SSH is enabled

For a new SD card, use Raspberry Pi Imager's OS customisation settings to set a username/password, hostname, network settings, and enable SSH before writing the card.

For an already-running Pi with a local monitor/keyboard, enable SSH:

```bash
sudo systemctl enable --now ssh
sudo systemctl status ssh --no-pager
```

If the `ssh` service is not installed, install the Raspberry Pi OS OpenSSH server package first:

```bash
sudo apt update
sudo apt install -y openssh-server
sudo systemctl enable --now ssh
```

### 3. Connect from Windows

Open **Windows Terminal** or **PowerShell**:

```powershell
Test-NetConnection <PI-IP-ADDRESS> -Port 22
ssh <LINUX-USERNAME>@<PI-IP-ADDRESS>
```

Replace both placeholders. On the first connection, verify the host fingerprint and type `yes`; then enter the Linux account password. The password is not displayed as you type.

If Windows reports that `ssh` is not recognized, install the Windows OpenSSH Client from **Settings → System → Optional features → View features**, or run PowerShell as Administrator:

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0
```

### 4. Validate the installation on the Pi

Run these commands in the SSH session:

```bash
hostnamectl
cat /etc/os-release
dpkg --print-architecture
ip -4 -br address

sudo systemctl is-active docker
sudo systemctl is-active containerd
sudo systemctl is-active smbd

sudo docker compose -f ~/homeassistant/compose.yaml ps
sudo docker compose -f ~/homeassistant/compose.yaml logs --tail=100 homeassistant

sudo testparm -s
sudo pdbedit -L
ls -lh ~/homeassistant/config/www
grep -n -A22 '^lovelace:' ~/homeassistant/config/configuration.yaml
```

If Tailscale was configured, also run:

```bash
sudo tailscale status
sudo tailscale ip -4
```

Tailscale should be active after the installer configures it. If setup was not run or authentication was declined, inspect `/var/log/install-tailscale.log` and rerun `sudo bash ./Install-Tailscale.sh` from an interactive terminal.

### 5. Test Home Assistant and Samba from Windows

In PowerShell, check the two application ports:

```powershell
Test-NetConnection <PI-IP-ADDRESS> -Port 8123
Test-NetConnection <PI-IP-ADDRESS> -Port 445
```

Then open `http://<PI-IP-ADDRESS>:8123` in a browser. Complete the Home Assistant onboarding if this is a new installation.

In File Explorer, enter the share path:

```text
\\<PI-IP-ADDRESS>\HomeAssistant
```

Sign in with the Pi's Linux username and the Samba password created by the installer. Create a small test file, confirm it appears in `/home/<LINUX-USERNAME>/homeassistant/`, then delete the test file. Do not use Windows' saved credentials for a different username if authentication fails; remove the stale entry from **Credential Manager → Windows Credentials** and reconnect.

### 6. Validate the YAML resources

The installer registers the eight JavaScript modules in `configuration.yaml` and runs Home Assistant's configuration check before restarting when it creates that section. Confirm that all eight URLs are present:

```bash
grep -n -A22 '^lovelace:' ~/homeassistant/config/configuration.yaml
```

After Home Assistant is running, use a browser hard refresh (`Ctrl+Shift+R`) to clear cached JavaScript. If a card fails to load, inspect the browser developer console and Home Assistant logs; a file existing in `www/` alone does not prove the frontend successfully loaded it.

## Validation and logs

- Supported OS: Raspberry Pi OS or Debian Bookworm/Trixie, arm64 or armhf.
- Requires sudo access and internet access during installation.
- Logs are stored under `/var/log` with mode 600.
- No script automatically reboots the Pi.
- The scripts have not been integration-tested on physical Raspberry Pi hardware as part of this update.

Check shell syntax before execution:

```bash
bash -n Install-RaspberryPi.sh
bash -n Remove-Cups.sh
bash -n Install-Tailscale.sh
bash -n Install-Docker.sh
bash -n Install-HomeAssistant.sh
bash -n Install-HADashboardResources.sh
bash -n Configure-SchneiderXW.sh
```

A successful `bash -n` check verifies shell syntax only. It does not verify package installation, Docker deployment, Tailscale route approval, Samba access, or Home Assistant startup.

## Official references

- [Home Assistant dashboard resources](https://www.home-assistant.io/dashboards/dashboards/)
- [Home Assistant reload dashboard resources](https://www.home-assistant.io/actions/lovelace.reload_resources/)
- [Home Assistant configuration.yaml](https://www.home-assistant.io/docs/configuration/)
- [Tailscale up command](https://tailscale.com/docs/reference/tailscale-cli/up)
- [Tailscale subnet routers](https://tailscale.com/docs/features/subnet-routers)
- [Docker Engine installation on Debian](https://docs.docker.com/engine/install/debian/)
- [Docker Engine installation on Raspberry Pi OS](https://docs.docker.com/engine/install/raspberry-pi-os/)
- [Home Assistant Container installation](https://www.home-assistant.io/installation/linux/)

# Phomemo M08F AirPrint for Home Assistant

A Home Assistant add-on that exposes the **Phomemo M08F** portable thermal printer as a native **AirPrint / IPP Everywhere** printer on your local network. Print from an iPhone, iPad, or any IPP client — no vendor app, no cloud, no hacks: everything runs through the official Home Assistant Supervisor.

```
+-------------+   AirPrint (mDNS + IPPS)   +-------------------------------------------+
|   iPhone    | -------------------------> |  Home Assistant box (this add-on)         |
|  / any IPP  |      ipp://host:8000       |                                           |
|   client    |                           |  +----------------+    /run/phomemo/       |
+-------------+                           |  | pappl IPP      |<------- bridge.sock ---+|
                                          |  | server :8000   |                       ||
                                          |  +----------------+                       ||
                                          |  | TLS: /etc/cups/ssl/...                ||
                                          |  +----------------+                       ||
                                          |  | avahi (mDNS)   |                       ||
                                          |  +-------+--------+                       ||
                                          +----------|--------------------------------++|
                                                     | D-Bus (host, BlueZ)           ||
                                                     v                                v
                                          +----------------+              +----------------+
                                          |  BlueZ stack   | -- BLE -- -->|  Phomemo M08F  |
                                          +----------------+              +----------------+
```

## How it works

The add-on bundles four cooperating components inside a single container:

1. **`phomemo-printer-app`** — an [IPP Everywhere](https://www.pwg.org/ipp/everywhere.html) print server built on [PAPPL](https://github.com/michaelrsweet/pappl) (via [phomemo-driver](https://github.com/PassionateBytes/phomemo-driver)). It accepts jobs from any IPP client (iOS uses `ipps://`, IPP over TLS), rasterizes them, and forwards them to the printer.
2. **`phomemo-bridge`** — the BLE bridge from phomemo-driver. It talks to the printer over Bluetooth Low Energy through the host's BlueZ stack (via D-Bus) and exposes a local Unix socket that the print server uses as its device backend.
3. **`avahi-daemon`** — announces the printer over mDNS/DNS-SD (`_ipp._tcp`, `_ipps._tcp`, `_universal` subtypes) so that iPhones and other AirPrint clients discover it automatically. It runs against a **private, container-local D-Bus** so it never touches or conflicts with the add-on ecosystem on the host bus.
4. A self-signed **TLS certificate** — generated at startup in `/etc/cups/ssl/` with the exact hostname PAPPL/CUPS expects. Without it, iOS opens an `ipps://` connection and immediately gives up (the printer appears, then disappears, and nothing prints).

Startup sequence (`run.sh`): local D-Bus → Bluetooth power-on (host bus) → TLS certificate generation → IPP server start → printer creation (`phomemo-printer-app add`) → Avahi start → BLE bridge → AirPrint verification loop. The verification loop re-checks every 15 s that the `_ipp._tcp` service is visible and logs diagnostics; PAPPL itself retries its DNS-SD registration until Avahi is up.

## Requirements

- Home Assistant OS or Supervised, **amd64**
- A Bluetooth adapter accessible from the host (the add-on uses the host D-Bus for BlueZ)
- The printer must have been **paired at least once** so BlueZ knows its MAC; Bluetooth must be enabled on the box
- The printer and the HA box on the same LAN as your iOS devices (mDNS does not cross subnets/VLANs with multicast filtering)

## Installation

1. Settings → Add-ons → Add-on Store → ⋮ → **Repositories**, add:
   ```
   https://github.com/teflux77/ha-addon-phomemo
   ```
2. Find **Phomemo M08F AirPrint** in the store and click **Install** (the image is built locally on your box, first build takes a few minutes).
3. Configure the options (see below), then **Start** the add-on.
4. On your iPhone: open any document → **Share → Print → Select Printer** → **Phomemo M08F** should appear within ~2 minutes. Print.

The printer's web interface (status, jobs, supplies) is available at `http://<HA-host-ip>:8000/`.

## Configuration

| Option | Type | Default | Description |
|---|---|---|---|
| `printer_mac` | string | `60:6E:41:F3:77:C7` | MAC address of the M08F (as seen by BlueZ). Found via the Bluetooth integration in HA or `bluetoothctl` on the box. |
| `printer_name` | string | `Phomemo M08F` | Display name announced over AirPrint. Also used as the IPP path (spaces become underscores). |
| `debug` | boolean | `true` | Verbose logging of the IPP server, bridge, and startup diagnostics. Turn off once everything works to keep logs clean. |

## Security

The add-on is intentionally conservative in what it touches:

- **No elevated privileges.** The container runs with no extra Linux capabilities (no `NET_ADMIN`, no `SYS_ADMIN`).
- **AppArmor enabled** (`apparmor: true` in the add-on config). On hosts whose OS Agent supports add-on AppArmor profiles, the Supervisor generates a dedicated profile; otherwise the standard container profile applies.
- **HTTP watchdog** (`http://[HOST]:8000/`): the Supervisor polls the print server's web interface and restarts the add-on if it stops answering.
- **Private D-Bus instance** for Avahi inside the container; the host bus is used only for BlueZ (Bluetooth).
- **`host_network` and `host_dbus` are required** for the add-on to work: mDNS/AirPrint must be visible on the LAN, and BLE must go through the host's BlueZ. These two flags are why the Supervisor security rating caps at 4/6.
- The IPP server has **no authentication** (AirPrint clients expect none on a LAN). Treat your LAN as the trust boundary; the printer port (8000) should not be forwarded outside your network.
- The TLS certificate is **self-signed**, regenerated if missing, with a 10-year validity. iOS accepts self-signed certificates for AirPrint.

## Troubleshooting

Read the add-on **Journal** (log). Lines starting with `[phomemo-m08f]` are the startup/health log; `AVERR` marks failures.

| Symptom | Cause / fix |
|---|---|
| Printer appears then disappears on iOS; jobs never arrive | The TLS certificate step failed (`AVERR openssl` in the log). The add-on generates it in `/etc/cups/ssl/`; check the Journal after start. |
| Printer not visible at all in AirPrint | Wait ~2 min after start (PAPPL retries DNS-SD registration until Avahi is up), then check the `Verification annonce AirPrint` diagnostics lines. Make sure the phone is on the same LAN/VLAN with multicast allowed. |
| Print job accepted but nothing prints | The BLE bridge did not reach the printer. Check the bridge log lines (`Printer not answering; reconnecting`, `Printer connected`). Make sure the printer is on, not connected to the vendor app via BLE, and in range of the HA box. |
| `AVERR D-Bus local ne repond pas` | Should self-heal via retries; if persistent, restart the add-on. |
| Add-on keeps restarting | The watchdog restarts the app if `http://<host>:8000/` fails; open the web interface manually to see if the IPP server is alive, and inspect the Journal. |

### Printing from non-Apple clients

Any IPP client works: Linux (CUPS `ipp://<host>:8000/ipp/print/Phomemo_M08F`), Windows 10/11 ("Add device" → it should be discovered via WSD/mDNS, or add it manually as an IPP printer), Android 8+ (Default Print Service).

## Repository layout

```
phomemo_m08f/
├── Dockerfile    # Debian trixie base, builds phomemo-driver, installs pappl/avahi/bluez/openssl
├── build.yaml    # deprecated build params (kept for Supervisor compatibility)
├── config.yaml   # add-on manifest (options, security flags)
├── run.sh        # startup orchestration (documented inline)
├── icon.png
└── logo.png
```

## Credits & license

Built on top of:

- [PassionateBytes/phomemo-driver](https://github.com/PassionateBytes/phomemo-driver) — the M08F driver, pappl printer app and BLE bridge
- [michaelrsweet/pappl](https://github.com/michaelrsweet/pappl) — the IPP Everywhere server framework
- [Avahi](https://github.com/avahi/avahi) — mDNS/DNS-SD

Use freely in accordance with the licenses of the projects above.

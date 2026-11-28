# Changelog

## 0.2.27

- Security hardening: removed `NET_ADMIN`/`SYS_ADMIN` privileges and the unused `share` mapping; Supervisor security rating 3 → 4.
- `apparmor: true` and HTTP watchdog `http://[HOST]:8000/` (Supervisor restarts the add-on if the print server stops answering).

## 0.2.26

- Generate a self-signed TLS certificate at startup (`/etc/cups/ssl/<hostname>.local.{crt,key}`, 10-year validity). Fixes AirPrint from iOS: iPhone connects via `ipps://` and previously failed with "Unable to create server credentials", causing the printer to appear, disappear, and never print.
- Removed the static Avahi service file (wrong port, and redundant: PAPPL registers itself with proper AirPrint subtypes once Avahi is up).

## 0.2.23–0.2.25

- Startup order changed: printer is created before Avahi starts, so PAPPL's DNS-SD registration succeeds on retry and the printer is announced with full AirPrint TXT records (URF, pdl, TLS version, Mopria).
- Static Avahi service experiments fixed along the way (Avahi 0.8 XML format: `<subtype>` element, no attributes on `<name>`); ultimately superseded by 0.2.26.

## 0.2.17–0.2.22

- D-Bus policy injected via a drop-in file (`/etc/dbus-1/system.d/zz-phomemo-avahi.conf`) instead of patching `system.conf`; local bus built from the Debian default config (fully generated configs hang dbus-daemon).
- Avahi started against the container-local bus; IPv6 disabled.
- Printer creation runs in a supervised loop with real AirPrint-visibility checks (avahi-browse on `_ipp._tcp`/`_universal`), removing the false positive of the old model-template grep.

## 0.2.15 and earlier

- Initial working add-on: local D-Bus, Avahi, pappl server, BLE bridge, printer creation, mDNS diagnostics.

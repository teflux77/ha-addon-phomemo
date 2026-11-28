#!/usr/bin/env bash
set -e

log() { echo "[phomemo-m08f] $*"; }

log "Version 0.2.14"

PRINTER_MAC="$(jq -r '.printer_mac' /data/options.json)"
PRINTER_NAME="$(jq -r '.printer_name' /data/options.json)"
DEBUG="$(jq -r '.debug' /data/options.json)"

HOST_BUS="unix:path=/var/run/dbus/system_bus_socket"
LOCAL_BUS="unix:path=/var/run/dbus-local/socket"

log "1/5 D-Bus local (pour Avahi + serveur IPP)..."
mkdir -p /var/run/dbus-local /var/run/avahi-daemon
rm -f /var/run/dbus-local/socket /var/run/avahi-daemon/pid
cat > /etc/dbus-1/local-system.conf << 'DBUSEOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>system</type>
  <auth>EXTERNAL</auth>
  <listen>unix:path=/var/run/dbus-local/socket</listen>
  <pidfile>/var/run/dbus-local/pid</pidfile>
  <policy context="default">
    <allow send_destination="org.freedesktop.DBus"/>
    <allow send_destination="org.freedesktop.Avahi"/>
    <allow send_destination="org.freedesktop.Avahi.Server"/>
    <allow send_destination="org.freedesktop.Avahi.Client"/>
    <allow own="org.freedesktop.Avahi"/>
    <allow own="org.freedesktop.Avahi.Server"/>
    <allow own="org.freedesktop.Avahi.Client"/>
  </policy>
</busconfig>
DBUSEOF
log "Config D-Bus local genere : $(grep -c 'allow own' /etc/dbus-1/local-system.conf) regles own"
nohup dbus-daemon --config-file=/etc/dbus-1/local-system.conf --fork > /var/log/dbus-local.log 2>&1 || true
sleep 1
if [ -S /var/run/dbus-local/socket ]; then
    log "D-Bus local demarre"
else
    log "AVERR D-Bus local ne demarre pas : $(tail -3 /var/log/dbus-local.log 2>/dev/null | tr '\n' ' ')"
fi
if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" dbus-send --system --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.ListNames >/tmp/dbus-test.log 2>&1; then
    log "D-Bus local repond : $(grep -c string /tmp/dbus-test.log) noms"
else
    log "AVERR D-Bus local ne repond pas : $(tail -2 /tmp/dbus-test.log 2>/dev/null | tr '\n' ' ')"
fi

log "2/5 Bluetooth (bus hote, pour BlueZ)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" bluetoothctl power on 2>/dev/null \
    || DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" hciconfig hci0 up 2>/dev/null || true

log "3/5 Avahi (bus local)..."
sed -i 's/^use-ipv6=yes/use-ipv6=no/' /etc/avahi/avahi-daemon.conf 2>/dev/null || true
rm -f /var/log/avahi.log
DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup avahi-daemon > /var/log/avahi.log 2>&1 &
sleep 3
if grep -q "Server startup complete" /var/log/avahi.log 2>/dev/null; then
    log "Avahi OK : $(grep -o 'dropping root privileges' /var/log/avahi.log | head -1 || true)"
else
    log "AVERR Avahi ne demarre pas : $(tail -5 /var/log/avahi.log 2>/dev/null | tr '\n' ' ')"
fi

log "4/5 Bridge BLE (bus hote)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" nohup phomemo-bridge server > /var/log/phomemo-bridge.log 2>&1 &
sleep 3

log "5/5 Serveur IPP (bus local)..."
if [ "${DEBUG}" = "true" ]; then
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- -o log-level=debug > /var/log/printer-app.log 2>&1 &
else
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- > /var/log/printer-app.log 2>&1 &
fi
SERVER_PID=$!
sleep 5

if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    MAC_DASHES=$(echo "${PRINTER_MAC}" | tr ':' '-')
    (
        while true; do
            if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" phomemo-printer-app printers 2>/dev/null | grep -qi "m08f"; then
                echo "[phomemo-m08f] Imprimante enregistree et annoncee : ${PRINTER_NAME} (${PRINTER_MAC})"
                break
            fi
            DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" phomemo-printer-app add -d "${PRINTER_NAME}" -m m08f \
                -v "phomemo://${MAC_DASHES}?model=m08f" >/dev/null 2>&1 || true
            sleep 30
        done
    ) &
fi

log "Serveur pret."
log "=== Avahi startup log ==="
sed -n '1,15p' /var/log/avahi.log 2>/dev/null || true
log "=== Dump mDNS LAN (15 s) ==="
DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 15 avahi-browse -ar 2>/dev/null | grep -E "_ipp|_universal|phomemo|Phomemo|_printer|_pdl" || echo "(aucun service IPP vu sur le LAN)"
log "=== Fin dump mDNS ==="

if [ "${DEBUG}" = "true" ]; then
    tail -f /var/log/phomemo-bridge.log /var/log/printer-app.log &
fi

wait "${SERVER_PID}"

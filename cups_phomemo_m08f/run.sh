#!/usr/bin/env bash
set -e

PRINTER_MAC="$(jq -r '.printer_mac' /data/options.json)"
PRINTER_NAME="$(jq -r '.printer_name' /data/options.json)"
DEBUG="$(jq -r '.debug' /data/options.json)"

export DBUS_SYSTEM_BUS_ADDRESS="unix:path=/var/run/dbus/system_bus_socket"

log() { echo "[phomemo-m08f] $*"; }

log "1/4 DBus..."
if [ ! -S /var/run/dbus/system_bus_socket ]; then
    mkdir -p /var/run/dbus
    dbus-daemon --system --fork 2>/dev/null || true
    sleep 1
fi

log "2/4 Bluetooth..."
bluetoothctl power on 2>/dev/null || hciconfig hci0 up 2>/dev/null || true

log "3/4 Avahi (annonce AirPrint)..."
mkdir -p /var/run/avahi-daemon
rm -f /var/run/avahi-daemon/pid
avahi-daemon --daemonize 2>/dev/null || true

log "4/4 Bridge BLE + serveur IPP..."
nohup phomemo-bridge server > /var/log/phomemo-bridge.log 2>&1 &
sleep 3

# Enregistre l'imprimante si elle n'est pas déjà connue
if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    MAC_DASHES=$(echo "${PRINTER_MAC}" | tr ':' '-')
    phomemo-printer-app add -d "${PRINTER_NAME}" -m m08f \
        -v "phomemo://${MAC_DASHES}?model=m08f" 2>/dev/null \
      && log "Imprimante enregistree : ${PRINTER_NAME} (${PRINTER_MAC})" \
      || log "Enregistrement saute (deja connue ou hors portee)"
fi

log "Demarrage du serveur IPP (AirPrint)..."
if [ "${DEBUG}" = "true" ]; then
    exec phomemo-printer-app server -o log-file=- -o log-level=debug
else
    exec phomemo-printer-app server -o log-file=-
fi

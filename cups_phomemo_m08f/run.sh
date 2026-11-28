#!/usr/bin/env bash
set -e

PRINTER_MAC="$(jq -r '.printer_mac' /data/options.json)"
PRINTER_NAME="$(jq -r '.printer_name' /data/options.json)"
DEBUG="$(jq -r '.debug' /data/options.json)"

export DBUS_SYSTEM_BUS_ADDRESS="unix:path=/var/run/dbus/system_bus_socket"

log() { echo "[phomemo-m08f] $*"; }

log "1/5 DBus..."
if [ ! -S /var/run/dbus/system_bus_socket ]; then
    mkdir -p /var/run/dbus
    dbus-daemon --system --fork 2>/dev/null || true
    sleep 1
fi

log "2/5 Bluetooth..."
bluetoothctl power on 2>/dev/null || hciconfig hci0 up 2>/dev/null || true

log "3/5 Avahi (annonce AirPrint)..."
mkdir -p /var/run/avahi-daemon
rm -f /var/run/avahi-daemon/pid /var/run/avahi-daemon/socket
# IPv6 off pour eviter tout conflit de port mDNS avec le service multicast de HA OS
sed -i 's/^use-ipv6=yes/use-ipv6=no/' /etc/avahi/avahi-daemon.conf 2>/dev/null || true
AVAHI_ERR=""
for i in 1 2 3 4 5; do
    AVAHI_ERR="$(avahi-daemon --daemonize 2>&1 || true)"
    if [ -S /var/run/avahi-daemon/socket ]; then
        log "Avahi OK (essai ${i})"
        break
    fi
    log "Avahi essai ${i} echoue: ${AVAHI_ERR}"
    sleep 2
done
if [ ! -S /var/run/avahi-daemon/socket ]; then
    log "AVERR Avahi refuse de demarrer: ${AVAHI_ERR}"
fi

log "4/5 Bridge BLE..."
nohup phomemo-bridge server > /var/log/phomemo-bridge.log 2>&1 &
sleep 3

log "5/5 Serveur IPP..."
if [ "${DEBUG}" = "true" ]; then
    nohup phomemo-printer-app server -o log-file=- -o log-level=debug > /var/log/printer-app.log 2>&1 &
else
    nohup phomemo-printer-app server -o log-file=- > /var/log/printer-app.log 2>&1 &
fi
SERVER_PID=$!
sleep 5

# Surveillance : enregistre l'imprimante des qu'elle est vue, meme si elle
# etait eteinte au demarrage. Boucle sans fin, silencieuse une fois reussie.
if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    MAC_DASHES=$(echo "${PRINTER_MAC}" | tr ':' '-')
    (
        while true; do
            if phomemo-printer-app printers 2>/dev/null | grep -qi "m08f"; then
                echo "[phomemo-m08f] Imprimante enregistree et annoncee : ${PRINTER_NAME} (${PRINTER_MAC})"
                break
            fi
            phomemo-printer-app add -d "${PRINTER_NAME}" -m m08f \
                -v "phomemo://${MAC_DASHES}?model=m08f" >/dev/null 2>&1 || true
            sleep 30
        done
    ) &
fi

log "Serveur pret."
if [ "${DEBUG}" = "true" ]; then
    tail -f /var/log/phomemo-bridge.log /var/log/printer-app.log &
fi

wait "${SERVER_PID}"

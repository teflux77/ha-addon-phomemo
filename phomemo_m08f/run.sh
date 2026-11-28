#!/usr/bin/env bash
set -e

log() { echo "[phomemo-m08f] $*"; }

log "Version 0.2.18"

PRINTER_MAC="$(jq -r '.printer_mac' /data/options.json)"
PRINTER_NAME="$(jq -r '.printer_name' /data/options.json)"
DEBUG="$(jq -r '.debug' /data/options.json)"

HOST_BUS="unix:path=/var/run/dbus/system_bus_socket"
LOCAL_BUS="unix:path=/var/run/dbus-local/socket"

log "1/5 D-Bus local (base system.conf Debian + drop-in politique)..."
mkdir -p /var/run/dbus-local /var/run/avahi-daemon
rm -f /var/run/dbus-local/socket /var/run/dbus-local/pid /var/run/avahi-daemon/pid
cp /usr/share/dbus-1/system.conf /etc/dbus-1/local-system.conf
sed -i 's|<listen>.*</listen>|<listen>unix:path=/var/run/dbus-local/socket</listen>|' /etc/dbus-1/local-system.conf
sed -i 's|<pidfile>.*</pidfile>|<pidfile>/var/run/dbus-local/pid</pidfile>|' /etc/dbus-1/local-system.conf 2>/dev/null || true
cat > /etc/dbus-1/system.d/zz-phomemo-avahi.conf <<'XEOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <policy user="root">
    <allow own="org.freedesktop.Avahi"/>
    <allow own="org.freedesktop.Avahi.Server"/>
    <allow own="org.freedesktop.Avahi.Client"/>
    <allow send_destination="org.freedesktop.Avahi"/>
    <allow send_destination="org.freedesktop.Avahi.Server"/>
    <allow send_destination="org.freedesktop.Avahi.Client"/>
  </policy>
  <policy user="avahi">
    <allow own="org.freedesktop.Avahi"/>
    <allow own="org.freedesktop.Avahi.Server"/>
    <allow own="org.freedesktop.Avahi.Client"/>
    <allow send_destination="org.freedesktop.Avahi"/>
    <allow send_destination="org.freedesktop.Avahi.Server"/>
    <allow send_destination="org.freedesktop.Avahi.Client"/>
  </policy>
</busconfig>
XEOF
log "Injection politique : $(grep -c 'allow own' /etc/dbus-1/system.d/zz-phomemo-avahi.conf) regles own dans le drop-in (attendu: 6)"
nohup dbus-daemon --config-file=/etc/dbus-1/local-system.conf --fork > /var/log/dbus-local.log 2>&1 || true

BUS_OK=0
for i in $(seq 1 18); do
    if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 5 dbus-send --system --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.ListNames >/tmp/dbus-test.log 2>&1; then
        BUS_OK=1
        log "D-Bus local pret (probe ${i}) : $(grep -c string /tmp/dbus-test.log) noms"
        break
    fi
    sleep 2
done
if [ "${BUS_OK}" != "1" ]; then
    log "AVERR D-Bus local ne repond pas. Log daemon : $(tail -5 /var/log/dbus-local.log 2>/dev/null | paste -sd ' ' -)"
fi

log "2/5 Bluetooth (bus hote, pour BlueZ)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" bluetoothctl power on 2>/dev/null \
    || DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" hciconfig hci0 up 2>/dev/null || true

log "3/5 Avahi (bus local)..."
sed -i 's/^use-ipv6=yes/use-ipv6=no/' /etc/avahi/avahi-daemon.conf 2>/dev/null || true
AVAHI_OK=0
for attempt in 1 2 3; do
    rm -f /var/log/avahi.log /var/run/avahi-daemon/pid
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup avahi-daemon > /var/log/avahi.log 2>&1 &
    for i in $(seq 1 8); do
        if grep -q "Server startup complete" /var/log/avahi.log 2>/dev/null; then
            AVAHI_OK=1
            break
        fi
        sleep 2
    done
    if [ "${AVAHI_OK}" = "1" ]; then break; fi
    log "AVERR Avahi tentative ${attempt} : $(tail -3 /var/log/avahi.log 2>/dev/null | paste -sd ' ' -)"
done
if [ "${AVAHI_OK}" = "1" ]; then
    log "Avahi OK"
else
    log "AVERR Avahi ne demarre pas apres 3 tentatives. Processus avahi : $(ps aux | grep -c '[a]vahi-daemon')"
fi

log "4/5 Bridge BLE (bus hote)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" nohup phomemo-bridge server > /var/log/phomemo-bridge.log 2>&1 &
sleep 3

log "5/5 Serveur IPP (bus local)..."
rm -f /var/log/printer-app.log
if [ "${DEBUG}" = "true" ]; then
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- -o log-level=debug > /var/log/printer-app.log 2>&1 &
else
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- > /var/log/printer-app.log 2>&1 &
fi
SERVER_PID=$!
sleep 5

log "Sonde serveur : pid ${SERVER_PID} vivant=$(ps -p ${SERVER_PID} > /dev/null 2>&1 && echo oui || echo NON)"
log "Processus printer-app (tous) : $(ps aux | grep '[p]homemo-printer-app' | wc -l)"
log "Ports 631/8000 : $(ss -tlnp 2>/dev/null | grep -E ':631 |:8000 ' | paste -sd ' ' -)"
log "Sockets pappl : $(ls /run /run/user 2>/dev/null | grep -i -E 'phomemo|sock' | paste -sd ' ' -)"
log "=== 30 premieres lignes du log du serveur ==="
head -30 /var/log/printer-app.log 2>/dev/null | sed 's/^/[phomemo-m08f] SRV /' || true
log "=== fin log serveur ==="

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
log "Verification annonce AirPrint _ipp._tcp (jusqu'a 90 s)..."
DNSSD_OK=0
for i in $(seq 1 9); do
    if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 6 avahi-browse -b _ipp._tcp 2>/dev/null | grep -qi "phomemo"; then
        DNSSD_OK=1
        log "Annonce _ipp._tcp Phomemo vue par Avahi (essai ${i})"
        break
    fi
    sleep 4
done
if [ "${DNSSD_OK}" != "1" ]; then
    log "AVERR pas d annonce _ipp._tcp. Dernieres lignes du log serveur :"
    tail -25 /var/log/printer-app.log 2>/dev/null | sed 's/^/[phomemo-m08f] TAIL /' | head -c 2500
    echo ""
    log "Fin log serveur."
fi

log "=== Avahi startup log ==="
sed -n '1,15p' /var/log/avahi.log 2>/dev/null || true
log "=== Dump mDNS LAN (15 s) ==="
DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 15 avahi-browse -ar 2>/dev/null | grep -E "_ipp|_universal|phomemo|Phomemo|_printer|_pdl" || echo "(aucun service IPP vu sur le LAN)"
log "=== Fin dump mDNS ==="

if [ "${DEBUG}" = "true" ]; then
    tail -f /var/log/phomemo-bridge.log /var/log/printer-app.log &
fi

wait "${SERVER_PID}"

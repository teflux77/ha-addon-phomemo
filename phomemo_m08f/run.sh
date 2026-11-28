#!/usr/bin/env bash
set -e

log() { echo "[phomemo-m08f] $*"; }

log "Version 0.2.22"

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
    log "AVERR Avahi ne demarre pas apres 3 tentatives."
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

log "Creation/verification imprimante (veritable signature AirPrint)..."
if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    MAC_DASHES=$(echo "${PRINTER_MAC}" | tr ':' '-')
PRINTER_NAME_U="$(echo "${PRINTER_NAME}" | tr ' ' '_')"
    (
        n=0
        while true; do
            n=$((n+1))
            if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 6 avahi-browse -b _ipp._tcp 2>/dev/null | grep -qi phomemo; then
                echo "[phomemo-m08f] Imprimante annoncee en AirPrint (_ipp._tcp vue par Avahi, cycle ${n})"
                break
            fi
            if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 6 avahi-browse -b _universal._sub._ipp._tcp 2>/dev/null | grep -qi phomemo; then
                echo "[phomemo-m08f] Imprimante annoncee en AirPrint (_universal vue par Avahi, cycle ${n})"
                break
            fi
            DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" phomemo-printer-app add -d "${PRINTER_NAME}" -m m08f \
                -v "phomemo://${MAC_DASHES}?model=m08f" > /tmp/add.log 2>&1 || true
            # Publication statique AirPrint via fichier de service Avahi
            # (le pappl installe n enregistre pas le DNS-SD de l imprimante creee a chaud)
            if [ ! -f /etc/avahi/services/airprint-phomemo.service ]; then
                PORT=$(ss -tlnp 2>/dev/null | grep phomemo-printer-app | head -1 | sed -n 's/.*:\([0-9][0-9]*\) .*/\1/p')
                [ -z "${PORT}" ] && PORT=631
                IP=$(hostname -I 2>/dev/null | awk '{print $1}')
                mkdir -p /etc/avahi/services
                cat > /etc/avahi/services/airprint-phomemo.service <<EOF
<?xml version="1.0" standalone='no'?>
<!DOCTYPE service-group SYSTEM "avahi-service.dtd">
<service-group>
  <name replace-legal="true">Phomemo M08F</name>
  <service>
    <type>_ipp._tcp</type>
    <subtype-name>_universal._sub._ipp._tcp</subtype-name>
    <port>${PORT}</port>
    <txt-record>rp=ipp/print/${PRINTER_NAME_U}</txt-record>
    <txt-record>ty=Phomemo M08F</txt-record>
    <txt-record>note=Phomemo M08F AirPrint</txt-record>
    <txt-record>pdl=application/pdf,image/jpeg,image/pwg-raster,image/urf</txt-record>
    <txt-record>URF=CP1,PWG1</txt-record>
    <txt-record>adminurl=http://${IP}:${PORT}/</txt-record>
    <txt-record>qtotal=1</txt-record>
    <txt-record>txtvers=1</txt-record>
  </service>
  <service>
    <type>_ipps._tcp</type>
    <subtype-name>_universal._sub._ipps._tcp</subtype-name>
    <port>${PORT}</port>
    <txt-record>rp=ipp/print/${PRINTER_NAME_U}</txt-record>
    <txt-record>ty=Phomemo M08F</txt-record>
    <txt-record>pdl=application/pdf,image/jpeg,image/pwg-raster,image/urf</txt-record>
    <txt-record>URF=CP1,PWG1</txt-record>
    <txt-record>qtotal=1</txt-record>
    <txt-record>txtvers=1</txt-record>
  </service>
</service-group>
EOF
                echo "[phomemo-m08f] Service AirPrint statique publie : port ${PORT}, ip ${IP}"
                # Redemarrage complet d Avahi : un demarrage charge toujours /etc/avahi/services
                killall avahi-daemon 2>/dev/null || true
                sleep 2
                rm -f /var/log/avahi.log /var/run/avahi-daemon/pid
                AVAHI2_OK=0
                for i in 1 2 3 4 5 6 7 8 9 10; do
                    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup avahi-daemon > /var/log/avahi.log 2>&1 &
                    sleep 1
                    if grep -q "Server startup complete" /var/log/avahi.log 2>/dev/null; then
                        AVAHI2_OK=1
                        break
                    fi
                    killall avahi-daemon 2>/dev/null || true
                    sleep 1
                done
                if [ "${AVAHI2_OK}" = "1" ]; then
                    echo "[phomemo-m08f] Avahi relance (tentative ${i}) et pret. Journal avahi :"
                    tail -12 /var/log/avahi.log 2>/dev/null | sed 's/^/[phomemo-m08f] avahi> /'
                else
                    echo "[phomemo-m08f] AVERR Avahi ne redemarre pas : $(tail -6 /var/log/avahi.log 2>/dev/null | paste -sd ' ' - | head -c 400)"
                fi
            fi
            if [ "${n}" = "1" ] || [ "${n}" = "3" ] || [ "${n}" = "6" ]; then
                echo "[phomemo-m08f] add (cycle ${n}) : $(tail -2 /tmp/add.log 2>/dev/null | paste -sd ' ' - | head -c 300)"
                echo "[phomemo-m08f] serveur (cycle ${n}) : $(grep -iE 'unable|error|dnssd|dns-sd|register|printer' /var/log/printer-app.log 2>/dev/null | tail -4 | paste -sd ' ' - | head -c 400)"
            fi
            sleep 15
        done
    ) &
else
    log "AVERR printer_mac non defini dans les options de l app."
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

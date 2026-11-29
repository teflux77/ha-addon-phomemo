#!/usr/bin/env bash
set -e

log() { echo "[phomemo-m08f] $*"; }

log "Version 0.2.49"

PRINTER_MAC="$(jq -r '.printer_mac' /data/options.json)"
PRINTER_NAME="$(jq -r '.printer_name' /data/options.json)"
DEBUG="$(jq -r '.debug' /data/options.json)"

HOST_BUS="unix:path=/var/run/dbus/system_bus_socket"
LOCAL_BUS="unix:path=/var/run/dbus-local/socket"

# Crash diagnostics (0.2.41): core dumps enabled in case the process
# segfaults again (exit 139 seen on 0.2.37/0.2.40). Best effort: on HAOS the
# core_pattern is often a systemd-coredump pipe that cannot be changed from
# the container, so we log the current value for reference.
ulimit -c unlimited 2>/dev/null || true
mkdir -p /data/cores 2>/dev/null || true
if [ -w /proc/sys/kernel/core_pattern ]; then
    if echo '/data/cores/core.%p' > /proc/sys/kernel/core_pattern 2>/dev/null; then
        log "Core dumps enabled: /data/cores"
    else
        log "ERROR cannot write core_pattern"
    fi
else
    log "Info core_pattern not writable: $(cat /proc/sys/kernel/core_pattern 2>/dev/null)"
fi

log "1/7 Local D-Bus (Debian system.conf base + policy drop-in)..."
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
log "Policy injection: $(grep -c 'allow own' /etc/dbus-1/system.d/zz-phomemo-avahi.conf) own rules in drop-in (expected: 6)"
nohup dbus-daemon --config-file=/etc/dbus-1/local-system.conf --fork > /var/log/dbus-local.log 2>&1 || true

BUS_OK=0
for i in $(seq 1 18); do
    if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 5 dbus-send --system --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.ListNames >/tmp/dbus-test.log 2>&1; then
        BUS_OK=1
        log "Local D-Bus ready (probe ${i}): $(grep -c string /tmp/dbus-test.log) names"
        break
    fi
    sleep 2
done
if [ "${BUS_OK}" != "1" ]; then
    log "ERROR local D-Bus not responding. Daemon log: $(tail -5 /var/log/dbus-local.log 2>/dev/null | paste -sd ' ' -)"
fi

log "2/7 Bluetooth (host bus, for BlueZ)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" bluetoothctl power on 2>/dev/null \
    || DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" hciconfig hci0 up 2>/dev/null || true

log "3/7 TLS certificate for AirPrint (ipps)..."
# pappl/CUPS looks for the certificate in /etc/cups/ssl/<hostname>.crt/.key
# (without it: "Unable to encrypt connection" and the iPhone gives up)
mkdir -p /etc/cups/ssl /data/ssl
CN1="$(hostname).local"
CN2="$(hostname)"
TLS_OK=0
# The certificate persists in /data/ssl: without it, every restart generates a
# new key and iOS shows "the printer does not seem to match the one used before".
for CN in "${CN1}" "${CN2}"; do
    if [ -f "/etc/cups/ssl/${CN}.crt" ] && [ -f "/etc/cups/ssl/${CN}.key" ]; then
        log "TLS certificate already present for ${CN}"
        TLS_OK=1
        continue
    fi
    if [ -f "/data/ssl/${CN}.crt" ] && [ -f "/data/ssl/${CN}.key" ]; then
        cp "/data/ssl/${CN}.crt" "/etc/cups/ssl/${CN}.crt"
        cp "/data/ssl/${CN}.key" "/etc/cups/ssl/${CN}.key"
        chmod 600 "/etc/cups/ssl/${CN}.key"
        log "TLS certificate restored from /data/ssl for ${CN}"
        TLS_OK=1
        continue
    fi
    if openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 3650 \
        -keyout "/etc/cups/ssl/${CN}.key" -out "/etc/cups/ssl/${CN}.crt" \
        -subj "/CN=${CN}" \
        -addext "subjectAltName=DNS:${CN},DNS:localhost,IP:127.0.0.1" >/tmp/openssl.log 2>&1; then
        chmod 600 "/etc/cups/ssl/${CN}.key"
        cp "/etc/cups/ssl/${CN}.crt" "/data/ssl/${CN}.crt"
        cp "/etc/cups/ssl/${CN}.key" "/data/ssl/${CN}.key"
        log "TLS certificate generated: /etc/cups/ssl/${CN}.crt (persisted in /data/ssl)"
        TLS_OK=1
    else
        log "ERROR openssl for ${CN}: $(tail -2 /tmp/openssl.log 2>/dev/null | paste -sd ' ' -)"
    fi
done
if [ "${TLS_OK}" != "1" ]; then
    log "ERROR no TLS certificate generated"
fi

log "4/7 IPP server (local bus)..."
if [ "${DEBUG}" = "true" ]; then
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- -o log-level=debug > /var/log/printer-app.log 2>&1 &
else
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- > /var/log/printer-app.log 2>&1 &
fi
SERVER_PID=$!
sleep 5

# Internal watchdog (0.2.41): if pappl (port 8000) stops answering two
# consecutive probes, kill it: run.sh waits on SERVER_PID, so the container
# exits and the Supervisor restarts it. A frozen process does not die on its
# own and the Supervisor HTTP watchdog can keep seeing the socket answer.
(
    fails=0
    sleep 90
    while true; do
        CODE=$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:8000/ 2>/dev/null || echo 000)
        if [ "${CODE}" = "000" ]; then
            fails=$((fails+1))
            echo "[phomemo-m08f] ERROR pappl probe: no response (attempt ${fails}/2)"
            if [ "${fails}" -ge 2 ]; then
                echo "[phomemo-m08f] ERROR pappl frozen, forcing restart (core dump if possible)"
                mkdir -p /data/stats 2>/dev/null || true
                W=$(cat /data/stats/watchdog_restarts 2>/dev/null || echo 0)
                echo $((W+1)) > /data/stats/watchdog_restarts 2>/dev/null || true
                kill -9 "${SERVER_PID}" 2>/dev/null || true
                exit 0
            fi
            sleep 30
        else
            fails=0
            sleep 60
        fi
    done
) &

# Create the printer before Avahi starts (pappl keeps retrying the DNS-SD
# registration until Avahi is ready, then announces it with its AirPrint sub-types)
if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    MAC_DASHES=$(echo "${PRINTER_MAC}" | tr ':' '-')
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" phomemo-printer-app add -d "${PRINTER_NAME}" -m m08f \
        -v "phomemo://${MAC_DASHES}?model=m08f" > /tmp/add.log 2>&1 || true
    log "Printer creation: $(tail -2 /tmp/add.log 2>/dev/null | paste -sd ' ' - | head -c 300)"
else
    log "ERROR printer_mac not set in the add-on options."
fi

log "5/7 HA ingress (nginx + pappl web UI path rewriting)..."
# set -e is active: any failing curl (connection refused, missing DNS) would
# kill the script here. Disable it for the Supervisor API probe, re-enable after.
set +e

# Fetch this add-on's ingress entry point through the official Supervisor API
INGRESS_ENTRY=""
if [ -n "${SUPERVISOR_SOCKET}" ] && [ -S "${SUPERVISOR_SOCKET}" ]; then
    INGRESS_ENTRY=$(curl -s --max-time 10 --unix-socket "${SUPERVISOR_SOCKET}" http://localhost/apps/self/info 2>/dev/null | jq -r '.data.ingress_entry // empty')
    [ -z "${INGRESS_ENTRY}" ] && INGRESS_ENTRY=$(curl -s --max-time 10 --unix-socket "${SUPERVISOR_SOCKET}" http://localhost/addons/self/info 2>/dev/null | jq -r '.data.ingress_entry // empty')
fi
if [ -z "${INGRESS_ENTRY}" ] && [ -n "${SUPERVISOR_TOKEN}" ]; then
    # host_network: the "supervisor" hostname does not always resolve, so try the known
    # Supervisor API bases and log each failure (HTTP code + body) for diagnosis.
    for SUP_BASE in http://172.30.32.2 http://172.30.32.2:80 http://supervisor; do
        for SUP_PATH in apps/self/info addons/self/info; do
            [ -n "${INGRESS_ENTRY}" ] && break
            SUP_RESP=$(curl -sL --max-time 5 -w "\n%{http_code}" -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" "${SUP_BASE}/${SUP_PATH}" 2>/dev/null)
            SUP_CODE="${SUP_RESP##*$'\n'}"
            SUP_BODY="${SUP_RESP%$'\n'*}"
            INGRESS_ENTRY=$(printf "%s" "${SUP_BODY}" | jq -r '.data.ingress_entry // empty' 2>/dev/null)
            if [ -z "${INGRESS_ENTRY}" ]; then
                log "ERROR API ${SUP_BASE}/${SUP_PATH} -> HTTP ${SUP_CODE}: $(printf "%s" "${SUP_BODY}" | head -c 160)"
            fi
        done
        [ -n "${INGRESS_ENTRY}" ] && break
    done
else
    [ -z "${INGRESS_ENTRY}" ] && [ -z "${SUPERVISOR_TOKEN}" ] && log "ERROR no Supervisor token (hassio_api?)"
fi
set -e
if [ -n "${INGRESS_ENTRY}" ]; then
    rm -f /etc/nginx/sites-enabled/default /etc/nginx/sites-enabled/*default*
    cat > /etc/nginx/conf.d/phomemo-ingress.conf <<XNGXEOF
server {
    listen 8099;
    location / {
        allow 172.30.32.2;
        allow 127.0.0.1;
        deny all;
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host \$host;
        proxy_hide_header X-Frame-Options;
        proxy_hide_header Content-Security-Policy;
        proxy_redirect / ${INGRESS_ENTRY}/;
        sub_filter 'href="/' 'href="${INGRESS_ENTRY}/';
        sub_filter 'src="/' 'src="${INGRESS_ENTRY}/';
        sub_filter 'action="/' 'action="${INGRESS_ENTRY}/';
        sub_filter 'url("/' 'url("${INGRESS_ENTRY}/';
        sub_filter 'fetch("/' 'fetch("${INGRESS_ENTRY}/';
        sub_filter_once off;
        sub_filter_types text/html text/css application/javascript;
    }
}
XNGXEOF
    if nginx -t >/tmp/nginx-test.log 2>&1; then
        nohup nginx >/var/log/nginx-start.log 2>&1
        sleep 2
        CODE=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:8099/ 2>/dev/null || echo "000")
        if [ "${CODE}" = "200" ]; then
            log "Ingress nginx ready: port 8099 -> pappl 8000 (entry ${INGRESS_ENTRY})"
        else
            log "ERROR ingress nginx responds ${CODE}"
        fi
    else
        log "ERROR invalid nginx config: $(tail -2 /tmp/nginx-test.log 2>/dev/null | paste -sd ' ' -)"
    fi
else
    log "ERROR ingress entry point not found (socket: ${SUPERVISOR_SOCKET:-missing}, token: ${SUPERVISOR_TOKEN:+present})"
fi

log "6/7 Avahi (local bus)..."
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
    log "ERROR Avahi attempt ${attempt}: $(tail -3 /var/log/avahi.log 2>/dev/null | paste -sd ' ' -)"
done
if [ "${AVAHI_OK}" = "1" ]; then
    log "Avahi OK"
else
    log "ERROR Avahi does not start after 3 attempts."
fi

log "7/7 BLE bridge (host bus)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" nohup phomemo-bridge server > /var/log/phomemo-bridge.log 2>&1 &

# Passive BLE monitor: listens to the printer's advertisements and reports its
# state to HA (binary_sensor.phomemo_m08f_ble). No BLE connection, no interference.
if [ -f /context/ble-monitor.sh ]; then
    chmod a+x /context/ble-monitor.sh
    DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" nohup bash /context/ble-monitor.sh "${PRINTER_MAC}" &
    log "Passive BLE monitor started (HA sensor binary_sensor.phomemo_m08f_ble)"
fi

# IPP metrics collector (0.2.42): jobs/pages/queue/watchdog -> HA sensors
# sensor.phomemo_m08f_jobs_total / _pages_total / _queue_pending / _watchdog_restarts
if [ -f /context/stats-monitor.py ]; then
    nohup python3 /context/stats-monitor.py "${PRINTER_NAME}" &
    log "IPP metrics collector started (local pappl probe, sensors sensor.phomemo_m08f_*)"
fi
sleep 3

log "Checking AirPrint announcement (pappl registration can take ~90 s)..."
if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    (
        n=0
        while true; do
            n=$((n+1))
            if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 6 avahi-browse -b _ipp._tcp 2>/dev/null | grep -qi phomemo; then
                echo "[phomemo-m08f] Printer announced as AirPrint (_ipp._tcp seen by Avahi, cycle ${n})"
                break
            fi
            if [ "${n}" = "2" ] || [ "${n}" = "5" ] || [ "${n}" = "10" ]; then
                echo "[phomemo-m08f] diag (cycle ${n}) : $(grep -iE 'register|dns' /var/log/printer-app.log 2>/dev/null | tail -2 | paste -sd ' ' - | head -c 300)"
            fi
            sleep 15
        done
    ) &
fi

log "Server ready."
log "=== Avahi startup log ==="
sed -n '1,15p' /var/log/avahi.log 2>/dev/null || true
log "=== LAN mDNS dump (15 s) ==="
DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 15 avahi-browse -ar 2>/dev/null | grep -E "_ipp|_universal|phomemo|Phomemo|_printer|_pdl" || echo "(no IPP service seen on the LAN)"
log "=== End mDNS dump ==="

if [ "${DEBUG}" = "true" ]; then
    tail -f /var/log/phomemo-bridge.log /var/log/printer-app.log &
fi

wait "${SERVER_PID}"

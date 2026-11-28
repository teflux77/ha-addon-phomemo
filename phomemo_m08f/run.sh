#!/usr/bin/env bash
set -e

log() { echo "[phomemo-m08f] $*"; }

log "Version 0.2.43"

PRINTER_MAC="$(jq -r '.printer_mac' /data/options.json)"
PRINTER_NAME="$(jq -r '.printer_name' /data/options.json)"
DEBUG="$(jq -r '.debug' /data/options.json)"

HOST_BUS="unix:path=/var/run/dbus/system_bus_socket"
LOCAL_BUS="unix:path=/var/run/dbus-local/socket"

# Diagnostics plantage (0.2.41) : core dumps actives au cas ou le process
# resegfaulte (exit 139 vu sur 0.2.37/0.2.40). Best effort : sur HAOS le
# core_pattern est souvent une pipe systemd-coredump non modifiable depuis
# le conteneur, on le journalise pour savoir ou en est.
ulimit -c unlimited 2>/dev/null || true
mkdir -p /data/cores 2>/dev/null || true
if [ -w /proc/sys/kernel/core_pattern ]; then
    if echo '/data/cores/core.%p' > /proc/sys/kernel/core_pattern 2>/dev/null; then
        log "Core dumps actifs : /data/cores"
    else
        log "AVERR ecriture core_pattern impossible"
    fi
else
    log "Info core_pattern non modifiable : $(cat /proc/sys/kernel/core_pattern 2>/dev/null)"
fi

log "1/7 D-Bus local (base system.conf Debian + drop-in politique)..."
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

log "2/7 Bluetooth (bus hote, pour BlueZ)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" bluetoothctl power on 2>/dev/null \
    || DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" hciconfig hci0 up 2>/dev/null || true

log "3/7 Certificat TLS pour AirPrint (ipps)..."
# pappl/CUPS cherche le certificat dans /etc/cups/ssl/<hostname>.crt/.key
# (sans lui : "Unable to encrypt connection" et l iPhone abandonne)
mkdir -p /etc/cups/ssl /data/ssl
CN1="$(hostname).local"
CN2="$(hostname)"
TLS_OK=0
# Certificat persiste dans /data/ssl : sans lui, chaque redemarrage regenere une nouvelle
# cle et iOS affiche "l imprimante ne semble pas correspondre a celle utilisee precedemment".
for CN in "${CN1}" "${CN2}"; do
    if [ -f "/etc/cups/ssl/${CN}.crt" ] && [ -f "/etc/cups/ssl/${CN}.key" ]; then
        log "Certificat TLS deja present pour ${CN}"
        TLS_OK=1
        continue
    fi
    if [ -f "/data/ssl/${CN}.crt" ] && [ -f "/data/ssl/${CN}.key" ]; then
        cp "/data/ssl/${CN}.crt" "/etc/cups/ssl/${CN}.crt"
        cp "/data/ssl/${CN}.key" "/etc/cups/ssl/${CN}.key"
        chmod 600 "/etc/cups/ssl/${CN}.key"
        log "Certificat TLS restaure depuis /data/ssl pour ${CN}"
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
        log "Certificat TLS genere : /etc/cups/ssl/${CN}.crt (persiste dans /data/ssl)"
        TLS_OK=1
    else
        log "AVERR openssl pour ${CN} : $(tail -2 /tmp/openssl.log 2>/dev/null | paste -sd ' ' -)"
    fi
done
if [ "${TLS_OK}" != "1" ]; then
    log "AVERR aucun certificat TLS genere"
fi

log "4/7 Serveur IPP (bus local)..."
if [ "${DEBUG}" = "true" ]; then
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- -o log-level=debug > /var/log/printer-app.log 2>&1 &
else
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" nohup phomemo-printer-app server -o log-file=- > /var/log/printer-app.log 2>&1 &
fi
SERVER_PID=$!
sleep 5

# Watchdog interne (0.2.41) : si pappl (port 8000) ne repond plus a deux sondes
# consecutives, on le tue : run.sh attend SERVER_PID, donc le conteneur s arrete
# et le Supervisor le relance. Un process fige ne meurt pas tout seul et le
# watchdog HTTP du Supervisor peut continuer a voir la socket repondre.
(
    fails=0
    sleep 90
    while true; do
        CODE=$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' http://127.0.0.1:8000/ 2>/dev/null || echo 000)
        if [ "${CODE}" = "000" ]; then
            fails=$((fails+1))
            echo "[phomemo-m08f] AVERR sonde pappl : pas de reponse (essai ${fails}/2)"
            if [ "${fails}" -ge 2 ]; then
                echo "[phomemo-m08f] AVERR pappl fige, redemarrage force (core dump si possible)"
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

# Creation de l imprimante avant le demarrage d Avahi (pappl reessaie l enregistrement
# DNS-SD tant qu Avahi n est pas pret, puis l annonce avec ses sous-types AirPrint)
if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    MAC_DASHES=$(echo "${PRINTER_MAC}" | tr ':' '-')
    DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" phomemo-printer-app add -d "${PRINTER_NAME}" -m m08f \
        -v "phomemo://${MAC_DASHES}?model=m08f" > /tmp/add.log 2>&1 || true
    log "Creation imprimante : $(tail -2 /tmp/add.log 2>/dev/null | paste -sd ' ' - | head -c 300)"
else
    log "AVERR printer_mac non defini dans les options de l app."
fi

log "5/7 Ingress HA (nginx + reecriture des chemins de l interface web pappl)..."
# set -e est actif : tout curl qui echoue (connexion refusee, DNS absent) tuerait le
# script ici. On desactive le temps de la sonde API Supervisor, on reactive ensuite.
set +e

# Recuperation du point d entree ingress de cette app via l API Supervisor officielle
INGRESS_ENTRY=""
if [ -n "${SUPERVISOR_SOCKET}" ] && [ -S "${SUPERVISOR_SOCKET}" ]; then
    INGRESS_ENTRY=$(curl -s --max-time 10 --unix-socket "${SUPERVISOR_SOCKET}" http://localhost/apps/self/info 2>/dev/null | jq -r '.data.ingress_entry // empty')
    [ -z "${INGRESS_ENTRY}" ] && INGRESS_ENTRY=$(curl -s --max-time 10 --unix-socket "${SUPERVISOR_SOCKET}" http://localhost/addons/self/info 2>/dev/null | jq -r '.data.ingress_entry // empty')
fi
if [ -z "${INGRESS_ENTRY}" ] && [ -n "${SUPERVISOR_TOKEN}" ]; then
    # host_network : le nom "supervisor" ne resout pas toujours, on teste les bases connues
    # de l API Supervisor et on journalise chaque echec (code HTTP + corps) pour diagnostiquer.
    for SUP_BASE in http://172.30.32.2 http://172.30.32.2:80 http://supervisor; do
        for SUP_PATH in apps/self/info addons/self/info; do
            [ -n "${INGRESS_ENTRY}" ] && break
            SUP_RESP=$(curl -sL --max-time 5 -w "\n%{http_code}" -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" "${SUP_BASE}/${SUP_PATH}" 2>/dev/null)
            SUP_CODE="${SUP_RESP##*$'\n'}"
            SUP_BODY="${SUP_RESP%$'\n'*}"
            INGRESS_ENTRY=$(printf "%s" "${SUP_BODY}" | jq -r '.data.ingress_entry // empty' 2>/dev/null)
            if [ -z "${INGRESS_ENTRY}" ]; then
                log "AVERR API ${SUP_BASE}/${SUP_PATH} -> HTTP ${SUP_CODE} : $(printf "%s" "${SUP_BODY}" | head -c 160)"
            fi
        done
        [ -n "${INGRESS_ENTRY}" ] && break
    done
else
    [ -z "${INGRESS_ENTRY}" ] && [ -z "${SUPERVISOR_TOKEN}" ] && log "AVERR pas de token Supervisor (hassio_api ?)"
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
            log "Ingress nginx pret : port 8099 -> pappl 8000 (entree ${INGRESS_ENTRY})"
        else
            log "AVERR ingress nginx repond ${CODE}"
        fi
    else
        log "AVERR config nginx invalide : $(tail -2 /tmp/nginx-test.log 2>/dev/null | paste -sd ' ' -)"
    fi
else
    log "AVERR point d entree ingress introuvable (socket: ${SUPERVISOR_SOCKET:-absent}, token: ${SUPERVISOR_TOKEN:+present})"
fi

log "6/7 Avahi (bus local)..."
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

log "7/7 Bridge BLE (bus hote)..."
DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" nohup phomemo-bridge server > /var/log/phomemo-bridge.log 2>&1 &

# Monitor BLE passif : ecoute les publicites de l imprimante et remonte son etat
# dans HA (binary_sensor.phomemo_m08f_ble). Aucune connexion BLE, aucune interference.
if [ -f /context/ble-monitor.sh ]; then
    chmod a+x /context/ble-monitor.sh
    DBUS_SYSTEM_BUS_ADDRESS="${HOST_BUS}" nohup bash /context/ble-monitor.sh "${PRINTER_MAC}" &
    log "Monitor BLE passif lance (capteur HA binary_sensor.phomemo_m08f_ble)"
fi

# Collecteur de metriques IPP (0.2.42) : jobs/pages/file/watchdog -> capteurs HA
# sensor.phomemo_m08f_jobs_total / _pages_total / _queue_pending / _watchdog_restarts
if [ -f /context/stats-monitor.py ]; then
    nohup python3 /context/stats-monitor.py "${PRINTER_NAME}" > /var/log/stats-monitor.log 2>&1 &
    log "Collecteur de metriques IPP lance (sonde locale pappl, capteurs sensor.phomemo_m08f_*)"
fi
sleep 3

log "Verification annonce AirPrint (l enregistrement pappl peut prendre ~90 s)..."
if [ -n "${PRINTER_MAC}" ] && [ "${PRINTER_MAC}" != "null" ]; then
    (
        n=0
        while true; do
            n=$((n+1))
            if DBUS_SYSTEM_BUS_ADDRESS="${LOCAL_BUS}" timeout 6 avahi-browse -b _ipp._tcp 2>/dev/null | grep -qi phomemo; then
                echo "[phomemo-m08f] Imprimante annoncee en AirPrint (_ipp._tcp vue par Avahi, cycle ${n})"
                break
            fi
            if [ "${n}" = "2" ] || [ "${n}" = "5" ] || [ "${n}" = "10" ]; then
                echo "[phomemo-m08f] diag (cycle ${n}) : $(grep -iE 'register|dns' /var/log/printer-app.log 2>/dev/null | tail -2 | paste -sd ' ' - | head -c 300)"
            fi
            sleep 15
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

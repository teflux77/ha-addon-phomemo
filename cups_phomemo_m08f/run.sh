#!/usr/bin/env bash
set -e
PRINTER_MAC="$(jq -r '.printer_mac' /data/options.json)"
PRINTER_NAME="$(jq -r '.printer_name' /data/options.json)"
CUPS_PASSWORD="$(jq -r '.cups_password' /data/options.json)"
DEBUG="$(jq -r '.debug' /data/options.json)"
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=/var/run/dbus/system_bus_socket"
log() { echo "[cups-phomemo-m08f] $*"; }
[ -S /var/run/dbus/system_bus_socket ] || { mkdir -p /var/run/dbus; dbus-daemon --system --fork || true; sleep 1; }
log "Activation Bluetooth..."
bluetoothctl power on 2>/dev/null || hciconfig hci0 up 2>/dev/null || true
bluetoothctl --timeout 10 scan on 2>/dev/null || true
log "Demarrage Avahi..."
mkdir -p /var/run/avahi-daemon /etc/avahi/services
rm -f /var/run/avahi-daemon/pid
avahi-daemon --daemonize 2>/dev/null || true
log "Demarrage CUPS..."
grep -q "Allow @LOCAL" /etc/cups/cupsd.conf || sed -i 's|<Location />|<Location />\n  Order allow,deny\n  Allow @LOCAL|' /etc/cups/cupsd.conf
(echo "${CUPS_PASSWORD}"; echo "${CUPS_PASSWORD}") | passwd 2>/dev/null || true
cupsd
log "Connexion au M08F (${PRINTER_MAC})..."
nohup phomemo-bridge --device "${PRINTER_MAC}" > /var/log/phomemo-bridge.log 2>&1 &
sleep 5
lpstat -p 2>/dev/null | grep -q "${PRINTER_NAME}" || {
  log "Creation de la file '${PRINTER_NAME}'..."
  lpadmin -p "${PRINTER_NAME}" -E -v "phomemo://${PRINTER_MAC}" -m everywhere \
    || lpadmin -p "${PRINTER_NAME}" -E -v "ipp://127.0.0.1:8000/ipp/print" -m everywhere \
    || true
  cupsenable "${PRINTER_NAME}" || true
  cupsaccept "${PRINTER_NAME}" || true
}
IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')
[ -z "${IP}" ] && IP="127.0.0.1"
RP=$(echo "${PRINTER_NAME}" | sed 's/ /%20/g')
cat > /etc/avahi/services/airprint-m08f.service <<EOS
<?xml version="1.0" standalone='no'?>
<!DOCTYPE service-group SYSTEM "avahi-service.dtd">
<service-group>
  <name replace-wildcards="yes">AirPrint ${PRINTER_NAME} @ %h</name>
  <service>
    <type>_ipp._tcp</type>
    <subtype>_universal._sub._ipp._tcp</subtype>
    <port>631</port>
    <txt-record>txtvers=1</txt-record>
    <txt-record>qtotal=1</txt-record>
    <txt-record>Transparent=T</txt-record>
    <txt-record>URF=none</txt-record>
    <txt-record>rp=printers/${RP}</txt-record>
    <txt-record>note=Phomemo M08F via Home Assistant</txt-record>
    <txt-record>printer-state=3</txt-record>
    <txt-record>printer-accepting-jobs=true</txt-record>
    <txt-record>pdl=application/pdf,image/urf,image/png,image/pwg-raster</txt-record>
  </service>
</service-group>
EOS
kill -HUP "$(pgrep avahi-daemon)" 2>/dev/null || true
log "Pret. ${PRINTER_NAME} (${PRINTER_MAC}) - CUPS: http://${IP}:631"
if [ "${DEBUG}" = "true" ]; then
  tail -f /var/log/phomemo-bridge.log /var/log/cups/error_log
else
  while true; do sleep 60; done
fi

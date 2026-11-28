#!/usr/bin/env bash
# Monitor passif de l'imprimante Phomemo M08F.
# Ecoute UNIQUEMENT les publicites BLE (aucune connexion : le M08F n'accepte
# qu'un seul client a la fois, se connecter ici bloquerait l'impression).
# Remonte l'etat dans Home Assistant via l'API Supervisor officielle :
#   binary_sensor.phomemo_m08f_ble (on = imprimante reveillee et a portee)

PRINTER_MAC="${1:-60:6E:41:F3:77:C7}"
STATE_FILE="/run/phomemo/printer-online"
mkdir -p /run/phomemo 2>/dev/null

log() { echo "[phomemo-m08f] $*"; }

push_state() {
    local st="$1" rssi="$2" body code body_out try
    [ -n "${SUPERVISOR_TOKEN}" ] || return 0
    if [ "${st}" = "online" ]; then
        body="{\"state\":\"on\",\"attributes\":{\"device_class\":\"connectivity\",\"friendly_name\":\"Imprimante Phomemo M08F (BLE)\",\"rssi\":\"${rssi}\",\"source\":\"phomemo_m08f add-on\"}}"
    else
        body="{\"state\":\"off\",\"attributes\":{\"device_class\":\"connectivity\",\"friendly_name\":\"Imprimante Phomemo M08F (BLE)\",\"source\":\"phomemo_m08f add-on\"}}"
    fi
    # http://172.30.32.2 : base de l API Supervisor validee au demarrage (0.2.33)
    for try in 1 2 3; do
        # -o corps dans un fichier temporaire, -w uniquement le code HTTP :
        # le code est donc toujours un token isole (plus de parsing fragile).
        code=$(curl -s --max-time 5 -X POST \
            -H "Authorization: Bearer ${SUPERVISOR_TOKEN}" \
            -H "Content-Type: application/json" \
            -d "${body}" \
            -o /tmp/phomemo-push-body.$$ -w '%{http_code}' \
            "http://172.30.32.2/core/api/states/binary_sensor.phomemo_m08f_ble" 2>/dev/null)
        body_out=$(cat /tmp/phomemo-push-body.$$ 2>/dev/null)
        rm -f /tmp/phomemo-push-body.$$
        case "${code}" in
            200|201)
                return 0
                ;;
        esac
        log "AVERR publication capteur HA : HTTP ${code:-000} : $(printf '%s' "${body_out}" | head -c 160)"
        sleep 2
    done
    return 1
}

last_state="unknown"
log "Monitor BLE passif demarre : ecoute de ${PRINTER_MAC} (aucune connexion, aucune interference)"

while true; do
    SEEN=0
    RSSI=""

    # 1) L imprimante est-elle deja connectee (au bridge d impression) ?
    if DBUS_SYSTEM_BUS_ADDRESS="${DBUS_SYSTEM_BUS_ADDRESS}" bluetoothctl info "${PRINTER_MAC}" 2>/dev/null | grep -qi "Connected: yes"; then
        SEEN=1
    fi

    # 2) Scan passif de 20 s : les trames de publicite du M08F contiennent sa MAC
    if [ "${SEEN}" = "0" ]; then
        while IFS= read -r line; do
            case "${line}" in
                *"${PRINTER_MAC}"*)
                    SEEN=1
                    RSSI_NEW=$(printf '%s' "${line}" | grep -o 'RSSI: *-*[0-9]*' | head -1 | grep -o '\-*[0-9]*$')
                    [ -n "${RSSI_NEW}" ] &  RSSI="${RSSI_NEW}"
                    ;;
            esac
        done < <(DBUS_SYSTEM_BUS_ADDRESS="${DBUS_SYSTEM_BUS_ADDRESS}" bluetoothctl --timeout 20 scan le 2>/dev/null)
    fi

    if [ "${SEEN}" = "1" ]; then
        date -Is > "${STATE_FILE}"
        state="online"
    elif [ -f "${STATE_FILE}" ]; then
        # Anti-rebond : vu il y a moins de 90 s, on garde "online"
        AGE=$(( $(date +%s) - $(date -d "$(cat "${STATE_FILE}")" +%s 2>/dev/null || echo 0) ))
        if [ "${AGE}" -lt 90 ]; then state="online"; else state="offline"; fi
    else
        state="offline"
    fi

    if [ "${state}" != "${last_state}" ]; then
        log "Imprimante BLE ${state}${RSSI:+ (RSSI ${RSSI})} -> capteur HA binary_sensor.phomemo_m08f_ble"
        push_state "${state}" "${RSSI}"
        last_state="${state}"
    fi
    sleep 5
done

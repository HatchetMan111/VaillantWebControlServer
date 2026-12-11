#!/usr/bin/env bash
# =============================================================================
#  🌡️ Webcontrol – One-Click-VM-Installer (Proxmox VE)
#  https://github.com/HatchetMan111/VaillantWebControlServer
#
#  Installiert Webcontrol (https://github.com/stadid/webcontrol) – die
#  selbst-gehostete Alternative zu Vaillant myVAILLANT/MultiMATIC auf Basis
#  von ebusd – als VM auf dem Proxmox-Host:
#    - Offizielles VM-Image (OVA, x86-64) wird geladen, entpackt und per
#      `qm importdisk` als VM-Disk übernommen (kein extra Mini-PC nötig)
#    - UEFI/OVMF + efidisk (Pflicht für dieses Image – SeaBIOS bootet nicht)
#    - USB-Passthrough für den eBUS-Adapter (CP2102-Standard, automatisch
#      erkannt; --usb VID:P oder --usb none für LAN-Adapter)
#    - Bridged Netzwerk (DHCP), onboot=1; Web-UI auf Port 80
#    - IP wird ohne Guest-Agent ermittelt: `qm guest exec` falls vorhanden,
#      sonst ARP-Tabelle der Bridge per fester VM-MAC
#
#  WICHTIG – Voraussetzungen (dieser Installer ersetzt sie nicht):
#    - Vaillant-Heizung mit kabelgebundenem VRC 700 / VRC 720
#    - eBUS-Adapter (USB-CP2102 empfohlen, oder LAN-Adapter per TCP)
#    - Erster Login: Benutzername `webcontrol` + selbst gewähltes Passwort
#      (setzt der Nutzer beim ersten Öffnen – wird hier NICHT generiert)
#    - Basic-Version (1 Zone, 1 Heizkreis) ist kostenlos; Full-Lizenz
#      (≤ 39 $ einmalig pro Regler) wird IN Webcontrol aktiviert.
#    - Updates der Webcontrol-Software laufen über die Web-UI selbst
#      (CU-ZIP hochladen) – dieser Installer fasst die VM-Daten nicht an.
#
#  Installation (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/VaillantWebControlServer/main/install/webcontrol.sh)"
#
#  Update-Check / Deinstall / Status / Debug:
#    ... " --update | ... " --uninstall | ... " --status | ... " --debug
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen sind Absicht
set -Eeuo pipefail

# ── Defaults ────────────────────────────────────────────────────────────────
APP_NAME="webcontrol"
REPO_OWNER="HatchetMan111"
REPO_NAME="VaillantWebControlServer"
VM_ID=""                     # leer = automatisch nächste freie ID (qm+pct)
ID_SCAN_START=200
VM_HOSTNAME="vaillantEBUS"   # VM-Name (Gast-Hostname des Images bleibt unberührt)
VM_STORAGE="local-lvm"
VM_CORES=2
VM_MEMORY=4096               # MB (Minimum 2048, empfohlen 4096 lt. Hersteller)
VM_BRIDGE="vmbr0"
WEB_PORT=80                  # Webcontrol-UI (feste Vorgabe des Images)
VM_MAC=""                    # leer = wird generiert (feste MAC → IP-Fund per ARP)
USB_MODE="auto"              # auto | none | VID:PID (z. B. 10c4:ea60)
USB_ID=""
RELEASE_TAG="v2026.11.14_VM_image"   # gepinnte, vom Hersteller freigegebene VM-Version
PINNED_TAG="v2026.11.14_VM_image"
PINNED_ZIP_SHA256="1893fec12b4c1d6df0a1ecc2772b00ce30d6d5fa152b44a03a5821abc7d8b914"  # ZIP der gepinnten Version
USE_LATEST=false
LOCAL_IMAGE=""               # --local-ova <pfad.zip|pfad.ova|pfad.vmdk> (kein Download)
NO_START=false
UNINSTALL=false
ATTACH_USB=false
UPDATE_CHECK=false
STATUS_CHECK=false
FORCE_RECREATE=false
ASSUME_YES=false
TMP_DIR=""
STATE_DIR="/root/webcontrol-proxmox"
STATE_FILE="${STATE_DIR}/state.conf"
# Interne Test-Lever (bewusst undokumentiert): Warte-Schleifen im Harness kurz.
IP_WAIT_TRIES="${WEBCONTROL_IP_TRIES:-60}"
HTTP_TRIES="${WEBCONTROL_HTTP_TRIES:-15}"
LOG_FILE="/tmp/${APP_NAME}-installer-$(date +%Y%m%d-%H%M%S).log"
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/VaillantWebControlServer/main/install/webcontrol.sh)"'

# ── Farben & Logging ────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; NC='\033[0m'; BOLD='\033[1m'

info()  { echo -e "${BLUE}ℹ${NC}  $1"; }
ok()    { echo -e "${GREEN}✔${NC}  $1"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $1"; }
err()   { echo -e "${RED}✘${NC}  $1" >&2; }
die()   { err "$1"; exit 1; }
header(){ echo -e "\n${CYAN}${BOLD}━━━ $1 ━━━${NC}"; }

# ── Kern (CP2102-Adapter am Proxmox-Host) ───────────────────────────────────
# Der Einzeiler installiert die Webcontrol-VM-Appliance. Webcontrol braucht
# einen Vaillant-Heizungsregler VRC 700/720 UND einen eBUS-Adapter – beides
# ist physische Hardware und kann von diesem Script nicht ersetzt werden.
# Der Installer erkennt den USB-Adapter automatisch (lsusb), hängt ihn per
# USB-Passthrough an die VM und meldet sich mit der Web-UI-URL + dem
# Ersteinrichtungs-Hinweis (Benutzer `webcontrol`, Passwort selbst setzen).

# ── Vollständiges Log mitschneiden (Debugging-Anforderung) ─────────────────
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
exec > >(tee "$LOG_FILE") 2>&1

# ── Cleanup & Fehlerkette ──────────────────────────────────────────────────
cleanup() {
    # if statt [[ ]] && – sonst gibt cleanup() bei leerem TMP_DIR Exit-Code 1
    # zurück und überschreibt den eigentlichen Exit-Status des Scripts.
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

on_error() {
    local ec=$1 line=$2 cmd=$3
    err "Installationsfehler – Exit-Code ${ec} in Zeile ${line}"
    err "Fehlgeschlagener Befehl: ${cmd}"
    if [[ -f "$LOG_FILE" ]]; then
        info "Letzte Logzeilen (${LOG_FILE}):"
        tail -n 20 "$LOG_FILE" | sed 's/^/    /' || true
    fi
    if [[ -n "${VM_ID:-}" ]] && command -v qm >/dev/null 2>&1 \
            && qm status "$VM_ID" &>/dev/null; then
        info "VM $VM_ID wurde NICHT gelöscht – Inspektion:"
        info "  PVE-GUI → VM $VM_ID → Console   (dort zeigt Webcontrol ggf. die IP)"
        info "  qm config $VM_ID | grep -E 'bios|efidisk|usb0|net0'   (UEFI/USB/Netz prüfen)"
        info "Aufräumen: qm stop $VM_ID && qm destroy $VM_ID --purge"
    fi
    info "Vollständiges Log: $LOG_FILE"
    info "Neu ausführen mit vollem bash -x-Trace (exakter Befehl):"
    echo "    ${ONE_LINER} --debug"
    exit "$ec"
}
trap 'on_error $? $LINENO "$BASH_COMMAND"' ERR

# ── Debug-Modus (voller bash -x-Trace) ─────────────────────────────────────
if [[ "${1:-}" == "--debug" || "$0" == "--debug" ]]; then
    set -x
fi

# ── Hilfsfunktionen ────────────────────────────────────────────────────────
find_free_id() {
    # ID-Kollisionen mit CTs UND VMs vermeiden. String-Vergleich statt
    # awk|grep -q in Pipeline (SIGPIPE/pipefail-Falle bei qm list).
    local id="$ID_SCAN_START" ids=""
    if command -v qm >/dev/null 2>&1; then
        ids+=$(qm list 2>/dev/null | awk 'NR>1 {printf "%s ", $1}' || true)
    fi
    if command -v pct >/dev/null 2>&1; then
        ids+=$(pct list 2>/dev/null | awk 'NR>1 {printf "%s ", $1}' || true)
    fi
    while [[ " ${ids} " == *" ${id} "* ]]; do
        id=$((id + 1))
    done
    echo "$id"
}

find_vm_id_by_hostname() {
    # qm list: Spalten VMID Name Status … – Name ist Feld 2.
    # Fallback auf den Legacy-Namen "webcontrol": VMs aus Installationen vor
    # der Umbenennung auf vaillantEBUS (Live-VM 204) müssen per --status /
    # --attach-usb weiter gefunden werden, auch ohne State-Datei.
    local h="" found=""
    for h in "$VM_HOSTNAME" "webcontrol"; do
        found=$(qm list 2>/dev/null | awk -v h="$h" \
            '$2==h {print $1; exit}' || true)
        if [[ -n "$found" ]]; then
            echo "$found"
            return 0
        fi
    done
    echo ""
    return 0
}

vm_mac_from_config() {
    # MAC aus der VM-Konfig. Echtformat von `qm config` (Live 2026-12-11):
    #   net0: e1000=52:54:00:6a:0d:5d,bridge=vmbr0,firewall=0
    # (NICHT macaddr=... – das ist nur die Eingabe-Syntax von qm create/set.)
    local id="$1" mac=""
    mac=$(qm config "$id" 2>/dev/null \
        | sed -n -e 's/^net0:.*macaddr=\([0-9A-Fa-f:]\{17\}\).*/\1/p' \
               -e 's/^net0: [^,=]*=\([0-9A-Fa-f:]\{17\}\).*/\1/p' | head -1 || true)
    echo "$mac"
}

bridge_addr_info() {
    # Setzt BRIDGE_IP / BRIDGE_PREFIX / BRIDGE_NETWORK_BASE / BRIDGE_BROADCAST
    # aus der IPv4-Adresse der Bridge (leer, wenn die Bridge keine hat).
    BRIDGE_IP=""; BRIDGE_PREFIX=""; BRIDGE_NETWORK_BASE=""; BRIDGE_BROADCAST=""
    local line=""
    line=$(ip -o -4 addr show dev "$VM_BRIDGE" 2>/dev/null | awk '{print $4}' | head -1 || true)
    if [[ -z "$line" || "$line" != */* ]]; then
        return 0
    fi
    BRIDGE_IP="${line%%/*}"
    BRIDGE_PREFIX="${line##*/}"
    if [[ ! "$BRIDGE_PREFIX" =~ ^[0-9]+$ ]] || [[ "$BRIDGE_PREFIX" -gt 32 ]]; then
        BRIDGE_IP=""; BRIDGE_PREFIX=""
        return 0
    fi
    local o1="" o2="" o3="" o4=""
    IFS=. read -r o1 o2 o3 o4 <<< "$BRIDGE_IP"
    local -a vals=("$o1" "$o2" "$o3" "$o4") base_parts=() bcast_parts=()
    local full=$((32 - BRIDGE_PREFIX)) i hb wild
    # Hostbits je Oktett von links: clamp(full-24/16/8/0, 0, 8)
    for i in 0 1 2 3; do
        case $i in
            0) hb=$((full - 24)) ;;
            1) hb=$((full - 16)) ;;
            2) hb=$((full - 8)) ;;
            *) hb=$full ;;
        esac
        if [[ $hb -lt 0 ]]; then hb=0; fi
        if [[ $hb -gt 8 ]]; then hb=8; fi
        wild=$(( (1 << hb) - 1 ))
        base_parts+=("$(( vals[$i] & ~wild ))")
        bcast_parts+=("$(( vals[$i] | wild ))")
    done
    BRIDGE_NETWORK_BASE=$(IFS=.; echo "${base_parts[*]}")
    BRIDGE_BROADCAST=$(IFS=.; echo "${bcast_parts[*]}")
    return 0
}

get_vm_ip() {
    # IP-Fund OHNE verlässlichen Guest-Agent – mehrere Quellen, alle tolerant:
    # 1) qm guest exec (falls das Image einen Agenten hat) – JSON parsen,
    #    `|| true` INNERHALB der Substitution (Grube: pipefail).
    # 2) dnsmasq-Leases des Hosts (falls der Bridge-DHCP-Server dnsmasq ist).
    # 3) ARP-Tabelle der Bridge zur festen VM-MAC (ip neigh).
    local id="$1" mac="" out="" ip=""
    out=$(qm guest exec "$id" -- hostname -I 2>/dev/null \
        | sed -n 's/.*"out-data":"\([^"]*\)".*/\1/p' \
        | sed 's/\\n.*//' | awk '{print $1}' || true)
    if [[ -n "$out" ]]; then
        echo "$out"
        return 0
    fi
    mac="${2:-}"
    if [[ -z "$mac" ]]; then
        mac=$(vm_mac_from_config "$id")
    fi
    if [[ -n "$mac" ]]; then
        local mac_lc=""
        mac_lc=$(echo "$mac" | tr 'A-F' 'a-f')
        if [[ -r /var/lib/misc/dnsmasq.leases ]]; then
            ip=$(awk -v m="$mac_lc" \
                '{ if (tolower($2)==m) found=$3 } END { print found }' \
                /var/lib/misc/dnsmasq.leases 2>/dev/null || true)
            if [[ -n "$ip" ]]; then
                echo "$ip"
                return 0
            fi
        fi
        ip=$(ip neigh show dev "$VM_BRIDGE" 2>/dev/null \
            | awk -v m="$mac_lc" \
                '$0 ~ ("lladdr " m "( |$)") {print $1; exit}' || true)
        if [[ -n "$ip" ]]; then
            echo "$ip"
            return 0
        fi
    fi
    return 0
}

trigger_broadcast_ping() {
    # Aktiver Trigger: Broadcast-Ping über die Bridge veranlasst die VM,
    # zu antworten – erst dann taucht sie in der ARP-Tabelle auf (Live-Fund:
    # rein passives Lesen der Nachbarschaft reichte auf ProxSmartHome nicht).
    bridge_addr_info
    if [[ -n "${BRIDGE_BROADCAST:-}" ]] && command -v ping >/dev/null 2>&1; then
        ping -c1 -b -I "$VM_BRIDGE" "$BRIDGE_BROADCAST" >/dev/null 2>&1 || true
        sleep 1
    fi
    return 0
}

sweep_bridge_subnet() {
    # Fallback nach der halben Wartezeit: aktives Ping-Sweep über das
    # Bridge-Subnetz (nur bis /24), danach trägt ip neigh die VM-MAC.
    bridge_addr_info
    if [[ -z "${BRIDGE_NETWORK_BASE:-}" ]] || ! command -v ping >/dev/null 2>&1; then
        return 0
    fi
    local count=$(( (1 << (32 - BRIDGE_PREFIX)) - 2 ))
    if [[ "$count" -gt 254 || "$count" -lt 1 ]]; then
        info "Bridge-Subnetz /${BRIDGE_PREFIX} zu groß für Sweep – überspringe ihn." >&2
        return 0
    fi
    local b1="" b2="" b3="" b4=""
    IFS=. read -r b1 b2 b3 b4 <<< "$BRIDGE_NETWORK_BASE"
    local start_n=$((b4 + 1)) end_n=$((b4 + count)) n=0
    info "Aktives Ping-Sweep im Bridge-Subnetz ${BRIDGE_NETWORK_BASE}/${BRIDGE_PREFIX} (${count} Hosts) ..." >&2
    for ((n=start_n; n<=end_n; n++)); do
        ping -c1 -W1 -I "$VM_BRIDGE" "${b1}.${b2}.${b3}.${n}" >/dev/null 2>&1 &
        if [[ $((n % 50)) -eq 0 ]]; then
            wait
        fi
    done
    wait
    return 0
}

verify_vm_started() {
    # Nach qm start aktiv prüfen, ob die VM WIRKLICH läuft (Grube 31a:
    # Start-Kommandos können Exit 0 melden, während die VM gestoppt bleibt).
    local id="$1" tries=0
    info "Prüfe, ob VM $id wirklich läuft ..."
    while true; do
        if qm status "$id" 2>/dev/null | grep -q "status: running"; then
            ok "VM $id läuft"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge 15 ]]; then
            die "VM $id läuft nach dem Start nicht (Status bleibt gestoppt).\n  Console: qm terminal $VM_ID   (PVE-GUI → VM $VM_ID → Console)\n  Typische Ursache: BIOS ist nicht OVMF/UEFI – prüfen mit:\n    qm config $VM_ID | grep -E 'bios|efidisk'"
        fi
        sleep 2
    done
}

wait_for_vm_ip() {
    # Nach Start aktiv pollen (DHCP im Image braucht 10–60 s) – nicht blind
    # sleep (Grube 4). WICHTIG: Alle Fortschritts-Ausgaben nach >&2 – der
    # Aufrufer fängt stdout per $(...) ab, sonst wird die letzte Info-Zeile
    # fälschlich als "IP" weitergereicht (Live-Bug 2026-12-11).
    local id="$1" mac="$2" tries=0 ip="" swept=0
    info "Warte auf DHCP-IP der VM (MAC $mac, Bridge $VM_BRIDGE) ..." >&2
    while true; do
        ip=$(get_vm_ip "$id" "$mac")
        if [[ -n "$ip" ]]; then
            ok "VM-IP gefunden: $ip" >&2
            echo "$ip"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -eq 2 ]]; then
            info "Kein Eintrag bisher – aktiviere die Suche per Broadcast-Ping ..." >&2
            trigger_broadcast_ping
        fi
        if [[ $swept -eq 0 && $IP_WAIT_TRIES -ge 4 && $tries -ge $((IP_WAIT_TRIES / 2)) ]]; then
            swept=1
            sweep_bridge_subnet
        fi
        if [[ $tries -ge "$IP_WAIT_TRIES" ]]; then
            err "Keine IP nach $((IP_WAIT_TRIES * 2)) s gefunden (Guest-Agent, Leases, ARP, Sweep alle leer)." >&2
            info "Die VM läuft (QEMU), bekommt aber offenbar keine IP oder bootet nicht ins OS." >&2
            info "Bitte Console ansehen: PVE-GUI → VM $id → Console" >&2
            info "  - IP auf dem Login-Screen sichtbar? Dann VM ist ok, nur der Fund hat versagt." >&2
            info "  - UEFI-Shell / Bootmenü? Dann Boot-Problem (BIOS/efidisk/SATA prüfen)." >&2
            info "  - Login ohne IP? Dann Netzwerk im Image (z. B. fester Interface-Name)." >&2
            info "Diagnose-Befehle (Ausgabe für den Support mitschicken):" >&2
            info "  qm config $id | grep -E 'bios|efidisk|sata0|net0'" >&2
            info "  bridge fdb show br $VM_BRIDGE | grep -i $mac" >&2
            info "  ip neigh show dev $VM_BRIDGE | grep -i $mac" >&2
            return 1
        fi
        sleep 2
    done
}

find_vm_ip_active() {
    # Einmalige aktive Suche (für --status): passiv → Broadcast-Trigger →
    # Subnetz-Sweep. Gibt die IP auf stdout aus (Fortschritt nach >&2).
    local id="$1" mac="$2" ip=""
    ip=$(get_vm_ip "$id" "$mac")
    if [[ -n "$ip" ]]; then
        echo "$ip"
        return 0
    fi
    info "Aktive IP-Suche: Broadcast-Ping über $VM_BRIDGE ..." >&2
    trigger_broadcast_ping
    ip=$(get_vm_ip "$id" "$mac")
    if [[ -n "$ip" ]]; then
        echo "$ip"
        return 0
    fi
    sweep_bridge_subnet
    ip=$(get_vm_ip "$id" "$mac")
    echo "$ip"
    return 0
}

wait_for_webui() {
    # Webcontrol-UI antwortet auf Port 80. Grep-Patterns unten ohne `!`.
    local ip="$1" tries=0 code=""
    info "Warte auf die Webcontrol-Web-UI (http://${ip}:${WEB_PORT}/) ..."
    while true; do
        code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 5 \
            "http://${ip}:${WEB_PORT}/" 2>/dev/null || true)
        if [[ "$code" == "200" ]]; then
            ok "Webcontrol-Web-UI antwortet (HTTP 200)"
            return 0
        fi
        tries=$((tries + 1))
        if [[ $tries -ge "$HTTP_TRIES" ]]; then
            err "Web-UI antwortet nicht (letzter HTTP-Code: ${code:-unbekannt})."
            info "VM läuft, aber :80 bleibt stumm – Console prüfen (Boot ok?):"
            info "  PVE-GUI → VM $VM_ID → Console"
            return 1
        fi
        sleep 2
    done
}

# ── USB eBUS-Adapter erkennen ──────────────────────────────────────────────
detect_usb_adapter() {
    # Bekannte eBUS-Adapter-Chipsätze (VID:PID):
    #   CP2102/CP2102N  10c4:ea60  (vom Hersteller empfohlen, Floris-Adapter)
    #   CH340           1a86:7523
    #   FT232           0403:6001 / 0403:6010
    # Setzt USB_ID (global). Rückgabe 0 = gefunden, 1 = keiner gefunden.
    local known="10c4:ea60 1a86:7523 0403:6001 0403:6010"
    local usb_list candidate="" found=""
    if ! command -v lsusb >/dev/null 2>&1; then
        warn "lsusb nicht verfügbar – USB-Adapter wird nicht automatisch erkannt."
        warn "  lsusb am Host ausführen und Adapter per --usb VID:PID angeben."
        return 1
    fi
    usb_list=$(lsusb 2>/dev/null || true)
    # shellcheck disable=SC2086  # Wortliste ist Absicht
    for candidate in $known; do
        if [[ "$usb_list" == *"${candidate}"* ]]; then
            if [[ -n "$found" && "$found" != "$candidate" ]]; then
                warn "Mehrere eBUS-Adapter-Chipsätze gefunden ($found und $candidate)."
                warn "  Der erste ($found) wird durchgereicht; bei Bedarf --usb VID:PID setzen."
            else
                found="$candidate"
            fi
        fi
    done
    if [[ -n "$found" ]]; then
        USB_ID="$found"
        ok "eBUS-USB-Adapter erkannt (VID:PID $found) – wird per USB-Passthrough an die VM gehängt"
        return 0
    fi
    return 1
}

# ── State-Datei (Host-seitig, überlebt Re-Runs) ────────────────────────────
write_state() {
    mkdir -p "$STATE_DIR"
    cat > "$STATE_FILE" <<EOF
VM_ID=$VM_ID
VM_HOSTNAME=$VM_HOSTNAME
RELEASE_TAG=$RELEASE_TAG
VM_STORAGE=$VM_STORAGE
VM_BRIDGE=$VM_BRIDGE
VM_MAC=$VM_MAC
USB_ID=${USB_ID:-none}
EOF
    chmod 600 "$STATE_FILE" 2>/dev/null || true
}

read_state() {
    # Werte in die Globals zurückladen (für --status/--update); tolerant,
    # wenn die Datei fehlt oder Felder leer sind (return 0 – Diagnose-Pfade
    # dürfen den ERR-Trap nicht auslösen, Grube 52).
    if [[ -f "$STATE_FILE" ]]; then
        # shellcheck disable=SC1090  # eigene State-Datei mit festen Keys
        . "$STATE_FILE"
    fi
    return 0
}

# ── Argumente parsen ───────────────────────────────────────────────────────
parse_args() {
    # Grube (bash -c): erstes Argument nach dem Script-String landet in $0 –
    # Optionen dennoch erkennen ($0-Fallback). `--` wird übersprungen
    # (Grube 41: bash -c "<script>" -- --update).
    local args=("$@")
    if [[ "$0" == -* ]]; then
        args=("$0" "$@")
    fi
    local i=0
    while [[ $i -lt ${#args[@]} ]]; do
        case "${args[$i]}" in
            --)            i=$((i+1)) ;;
            --id)          VM_ID="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --hostname)    VM_HOSTNAME="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --storage)     VM_STORAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --cores)       VM_CORES="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --memory)      VM_MEMORY="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --bridge)      VM_BRIDGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --mac)         VM_MAC="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --usb)         USB_MODE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --release)     RELEASE_TAG="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --latest)      USE_LATEST=true; i=$((i+1)) ;;
            --local-ova)   LOCAL_IMAGE="${args[$((i+1))]:-}"; i=$((i+2)) ;;
            --no-start)    NO_START=true; i=$((i+1)) ;;
            --force)       FORCE_RECREATE=true; i=$((i+1)) ;;
            --yes|-y)      ASSUME_YES=true; i=$((i+1)) ;;
            --update)      UPDATE_CHECK=true; i=$((i+1)) ;;
            --uninstall)   UNINSTALL=true; i=$((i+1)) ;;
            --attach-usb)  ATTACH_USB=true; i=$((i+1)) ;;
            --status)      STATUS_CHECK=true; i=$((i+1)) ;;
            --debug)       set -x; i=$((i+1)) ;;
            --help|-h)     print_help; exit 0 ;;
            *) die "Unbekannte Option: ${args[$i]}  (--help zeigt alle Optionen)" ;;
        esac
    done
}

print_help() {
    cat <<EOF
🌡️ Webcontrol – Proxmox-Installer (Vaillant-Regelung als VM, USB-Passthrough)

Installation:   bash -c "\$(wget -qLO - https://raw.githubusercontent.com/${REPO_OWNER}/${REPO_NAME}/main/install/webcontrol.sh)"

Optionen (hinter dem schließenden Anführungszeichen anhängen, z. B. ... " --id 210):
  --id ID            VM-ID (Default: nächste freie ab 200, CTs+VMs)
  --hostname NAME    VM-Name (Default: vaillantEBUS)
  --storage NAME     Storage für Disk + efidisk (Default: local-lvm)
  --cores N          vCPUs (Default: 2)
  --memory MB        RAM (Default: 4096, Minimum 2048)
  --bridge BR        Netzwerk-Bridge (Default: vmbr0)
  --mac MAC          Feste VM-MAC (Default: 52:54:00:xx:xx:xx generiert)
  --usb WERT         eBUS-USB-Passthrough: auto (Default, CP2102/CH340/FTDI
                     erkennen) | none (LAN-Adapter, kein USB) | VID:PID
                     (z. B. 10c4:ea60 für CP2102)
  --release TAG      Webcontrol-VM-Release-Tag (Default: ${PINNED_TAG})
  --latest           Neuesten VM-Image-Tag von GitHub auflösen statt Pin
  --local-ova PFAD   Lokales .zip/.ova/.vmdk verwenden (kein Download)
  --no-start         VM anlegen, aber NICHT starten (z. B. erst USB stecken)
  --force            Vorhandene VM mit gleichem Namen löschen + neu anlegen
  --yes / -y         Rückfragen überspringen
  --update           Nur prüfen, ob es eine neuere VM-Version gibt
                     (das eigentliche Update läuft IN der Webcontrol-UI!)
  --uninstall        VM stoppen und löschen (inkl. aller Webcontrol-Daten!)
  --attach-usb       eBUS-USB-Adapter nachträglich an die VM hängen
                     (erkennt den Adapter, setzt usb0, startet die VM neu –
                     OHNE Neuinstallation; Einstellungen bleiben erhalten)
  --status           Status anzeigen
  --debug            Vollständiges bash -x-Trace

  Modus:  Install (Default) / --update / --uninstall / --status / --debug

Voraussetzung: VRC 700/VRC 720 + eBUS-Adapter am Host (USB steckt im PVE-Host).
EOF
}

# ── Release auflösen / Image beschaffen ────────────────────────────────────
resolve_latest_vm_tag() {
    # Neuesten Tag mit Suffix _VM_image über die GitHub-API finden.
    # Gibt den Tag auf stdout aus; leer bei Fehler (Aufrufer entscheidet).
    local json=""
    json=$(curl -fsSL --max-time 20 \
        "https://api.github.com/repos/stadid/webcontrol/releases?per_page=30" \
        2>/dev/null || true)
    if [[ -z "$json" ]]; then
        return 0
    fi
    # Erstes Vorkommen "_VM_image" am Tag-Ende (Reihenfolge = neueste zuerst).
    echo "$json" | grep -o '"tag_name": *"[^"]*_VM_image"' \
        | head -1 | sed 's/.*"tag_name": *"\([^"]*\)"/\1/' || true
}

vm_zip_url() {
    echo "https://github.com/stadid/webcontrol/releases/download/${RELEASE_TAG}/Webcontrol_VM_image.zip"
}

ensure_vm_image() {
    # Setzt VMDK_FILE (global): Pfad zur entpackten VM-Disk.
    # ZIP-Integrität (unzip -t) ist Pflicht; die gepinnte ZIP-SHA256 wird
    # nur für genau die gepinnte Version geprüft (nie für --latest/lokal).
    header "🧱 Webcontrol-VM-Image beschaffen (Release ${RELEASE_TAG})"
    local workdir="$TMP_DIR/image"
    mkdir -p "$workdir"
    local zip_file="" ova_file="" members="" vmdk_member=""

    if [[ -n "$LOCAL_IMAGE" ]]; then
        if [[ ! -f "$LOCAL_IMAGE" ]]; then
            die "Lokales Image nicht gefunden: $LOCAL_IMAGE"
        fi
        info "Lokales Image: $LOCAL_IMAGE"
        case "$LOCAL_IMAGE" in
            *.zip) zip_file="$LOCAL_IMAGE" ;;
            *.ova) ova_file="$LOCAL_IMAGE" ;;
            *.vmdk)
                VMDK_FILE="$LOCAL_IMAGE"
                ok "Direkte VMDK-Datei übernommen"
                return 0
                ;;
            *) die "Unbekanntes Image-Format: $LOCAL_IMAGE (erwartet .zip, .ova oder .vmdk)" ;;
        esac
    else
        local cache_dir="${STATE_DIR}/cache"
        local cache_file="${cache_dir}/Webcontrol_${RELEASE_TAG}.zip"
        mkdir -p "$cache_dir"
        zip_file="$cache_file"
        if [[ -f "$cache_file" ]]; then
            info "Wiederverwende gecachtes VM-Image: $cache_file"
            info "  (Neu laden nach: rm -f $cache_file)"
        else
            info "Lade VM-Image (~666 MB) von GitHub ..."
            info "  $(vm_zip_url)"
            if ! curl -fL --retry 3 --progress-bar -o "${cache_file}.part" "$(vm_zip_url)"; then
                rm -f "${cache_file}.part"
                die "Download des VM-Images fehlgeschlagen.\n  URL: $(vm_zip_url)\n  Netzwerk/DNS auf dem PVE-Host prüfen, oder --local-ova <pfad> verwenden."
            fi
            mv "${cache_file}.part" "$cache_file"
        fi
    fi

    local actual_sha=""
    actual_sha=$(sha256sum "$zip_file" 2>/dev/null | awk '{print $1}' || true)
    info "ZIP-SHA256: ${actual_sha:-unbekannt} ($(du -h "$zip_file" 2>/dev/null | cut -f1 || true))"
    if [[ "$RELEASE_TAG" == "$PINNED_TAG" && -n "$PINNED_ZIP_SHA256" \
            && -z "$LOCAL_IMAGE" && -z "${WEBCONTROL_SKIP_ZIP_SHA:-}" \
            && "$actual_sha" != "$PINNED_ZIP_SHA256" ]]; then
        die "ZIP-SHA256 stimmt NICHT mit der gepinnten Version überein:\n  erwartet: $PINNED_ZIP_SHA256\n  erhalten: $actual_sha\n  Datei: $zip_file\n  Cache löschen und erneut laufen lassen: rm -f $zip_file\n  Oder --release/--latest mit bewusster Versionswahl verwenden."
    fi

    if [[ -n "$zip_file" ]]; then
        info "Prüfe ZIP-Integrität und entpacke ..."
        if ! unzip -t -q "$zip_file" >/dev/null; then
            die "ZIP-Integritätsprüfung fehlgeschlagen (Download defekt?): $zip_file"
        fi
        if ! unzip -o -q "$zip_file" -d "$workdir/extracted"; then
            die "ZIP konnte nicht entpackt werden: $zip_file"
        fi
        ova_file=$(find "$workdir/extracted" -maxdepth 3 -iname '*.ova' -print -quit || true)
        if [[ -z "$ova_file" ]]; then
            ova_file=$(find "$workdir/extracted" -maxdepth 3 -iname '*.vmdk' -print -quit || true)
            if [[ -n "$ova_file" ]]; then
                VMDK_FILE="$ova_file"
                ok "VMDK direkt aus dem ZIP übernommen"
                return 0
            fi
            die "Im ZIP kein .ova und kein .vmdk gefunden.\n  Inhalt: $(find "$workdir/extracted" -maxdepth 3 -type f | head -20 | tr '\n' ' ')"
        fi
    fi

    # Hersteller-Prüfsumme der OVA (Webcontrol.sha256 im ZIP), falls vorhanden:
    local ova_sha_file="" ova_expected="" ova_actual=""
    ova_sha_file=$(find "$(dirname "$ova_file")" -maxdepth 1 -iname '*.sha256' -print -quit || true)
    if [[ -n "$ova_sha_file" ]]; then
        ova_expected=$(awk '{print $1}' "$ova_sha_file" | tr -d '\r' || true)
        ova_actual=$(sha256sum "$ova_file" 2>/dev/null | awk '{print $1}' || true)
        if [[ -n "$ova_expected" && "$ova_actual" != "$ova_expected" ]]; then
            die "OVA-SHA256 stimmt nicht mit der mitgelieferten Prüfsumme überein:\n  erwartet: $ova_expected\n  erhalten: $ova_actual\n  Datei: $ova_sha_file"
        fi
        ok "OVA-Prüfsumme verifiziert (Herstellersumme aus dem ZIP)"
    fi

    info "Entpacke VM-Disk aus der OVA ..."
    members=$(tar -tf "$ova_file" 2>/dev/null || true)
    vmdk_member=$(echo "$members" | grep -i '\.vmdk$' | head -1 || true)
    if [[ -z "$vmdk_member" ]]; then
        die "In der OVA keine .vmdk-Datei gefunden.\n  OVA-Inhalt: $(echo "$members" | head -20 | tr '\n' ' ')"
    fi
    if ! tar -xf "$ova_file" -C "$workdir" "$vmdk_member"; then
        die "OVA-Extraktion fehlgeschlagen: $ova_file (Element: $vmdk_member)"
    fi
    VMDK_FILE="$workdir/$vmdk_member"
    if [[ ! -f "$VMDK_FILE" ]]; then
        die "VMDK nach der Extraktion fehlt: $VMDK_FILE"
    fi
    ok "VM-Disk bereit: $VMDK_FILE ($(du -h "$VMDK_FILE" 2>/dev/null | cut -f1 || true))"
}

# ── Preflight ──────────────────────────────────────────────────────────────
preflight_install() {
    if [[ $EUID -ne 0 ]]; then
        die "Bitte als root ausführen (auf dem Proxmox-Host)."
    fi
    if ! command -v qm >/dev/null 2>&1; then
        die "qm nicht gefunden – das Script muss auf einem Proxmox-VE-Host laufen."
    fi
    local need
    for need in curl unzip tar sha256sum awk grep sed; do
        if ! command -v "$need" >/dev/null 2>&1; then
            die "Pflichtwerkzeug fehlt: $need (auf dem PVE-Host installieren, z. B. apt-get install -y $need)"
        fi
    done
    # Image ist x86-64 – auf ARM-Hosts würde die VM nie booten.
    local arch=""
    arch=$(dpkg --print-architecture 2>/dev/null || uname -m 2>/dev/null || true)
    if [[ "$arch" != "amd64" && "$arch" != "x86_64" ]]; then
        die "Dieses VM-Image ist x86-64-only (Host-Architektur: ${arch:-unbekannt}). Auf ARM-Hosts nicht verwendbar."
    fi
    # Storage muss existieren – sonst scheitert erst der Disk-Import mit
    # kryptischer Meldung (Grube 5: Fehler früh mit Liste melden).
    local storages=""
    storages=$(pvesm status 2>/dev/null | awk 'NR>1 {print $1}' | tr '\n' ' ' || true)
    if [[ -n "$VM_STORAGE" && " ${storages} " != *" ${VM_STORAGE} "* ]]; then
        die "Storage '$VM_STORAGE' existiert auf diesem Host nicht.\n  Vorhandene Storages: ${storages:-keine ermittelt}\n  Auswahl z. B.: ${ONE_LINER} --storage <name>"
    fi
    # Das Image hat 65 GiB virtuelle Größe (OVF) – auf Thin-Storages (lvmthin/
    # zfspool) belegt es nur den tatsächlichen Inhalt, auf dir/raw-Storage
    # würde qm importdisk eine volle 65-GB-Datei anlegen. Früh warnen.
    local stype=""
    stype=$(pvesm status 2>/dev/null | awk -v s="$VM_STORAGE" '$1==s {print $2}' || true)
    if [[ -n "$stype" && "$stype" != "lvmthin" && "$stype" != "zfspool" && "$stype" != "cephpool" ]]; then
        warn "Storage '$VM_STORAGE' ist Typ '$stype' (nicht thin): das 65-GB-Image"
        warn "  wird dort als volle Datei geschrieben. --storage zu einem Thin-Pool"
        warn "  (z. B. local-lvm) empfohlen, falls Platz sonst knapp wird."
    fi
    ok "Preflight OK (x86-64, Storage '$VM_STORAGE', Werkzeuge vorhanden)"
}

# ── USB-Modus auflösen ─────────────────────────────────────────────────────
resolve_usb() {
    USB_ID=""
    case "$USB_MODE" in
        auto)
            if detect_usb_adapter; then
                return 0
            fi
            warn "Kein eBUS-USB-Adapter am Host erkannt (lsusb ohne CP2102/CH340/FTDI)."
            warn "  Die VM wird OHNE USB-Passthrough angelegt – das geht nur mit einem"
            warn "  LAN-Adapter (TCP), den du danach in Webcontrol (Settings → EBUSD)"
            warn "  einträgst, z. B.: -d 192.168.1.50:9999  (plain protocol, Ethernet)."
            warn "  Adapter später nachrüsten (ohne Neuinstallation/Datenverlust):"
            warn "    ${ONE_LINER} --attach-usb"
            return 0
            ;;
        none)
            warn "USB-Passthrough deaktiviert (--usb none) – LAN-Adapter-Modus."
            warn "  In Webcontrol unter Settings → EBUSD Configuration eintragen, z. B.:"
            warn "    -d <adapter-ip>:9999   (plain protocol über Ethernet bevorzugt)"
            return 0
            ;;
        *)
            if [[ "$USB_MODE" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]]; then
                USB_ID=$(echo "$USB_MODE" | tr 'A-F' 'a-f')
                info "USB-Passthrough fest gewählt: VID:PID $USB_ID"
                return 0
            fi
            die "Ungültiger --usb-Wert: '$USB_MODE'\n  Erlaubt: auto | none | VID:PID (z. B. 10c4:ea60)"
            ;;
    esac
}

# ── Verifikation ───────────────────────────────────────────────────────────
verify_installation() {
    local ip="$1"
    if [[ -z "$ip" ]]; then
        die "Keine VM-IP vorhanden – Verifikation übersprungen (Console der VM ansehen)."
    fi
    header "✅ Verifikation"
    if ! wait_for_webui "$ip"; then
        die "Webcontrol-UI nicht erreichbar – die VM wurde angelegt (ID $VM_ID),\n  ist aber so nicht nutzbar.\n  Prüfe die Console (Boot-Fehler?) und danach:\n    curl -v http://${ip}/"
    fi
}

# ── Zusammenfassung ────────────────────────────────────────────────────────
print_summary() {
    header "🌡️  Webcontrol ist bereit!"

    local ip=""
    ip=$(get_vm_ip "$VM_ID" "$VM_MAC")
    if [[ -z "$ip" ]]; then
        ip="<VM-IP aus der Console>"
    fi

    echo ""
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo -e "  ${GREEN}  🌐 Web-UI:     http://${ip}:${WEB_PORT}/${NC}"
    echo -e "  ${GREEN}  👤 Benutzer:   webcontrol${NC}"
    echo -e "  ${GREEN}  🔑 Passwort:   beim ERSTEN Login selbst festlegen${NC}"
    echo -e "  ${GREEN}  🆔 VM:         ${VM_ID} (${VM_HOSTNAME}), MAC ${VM_MAC:-?}${NC}"
    if [[ -n "${USB_ID:-}" ]]; then
        echo -e "  ${GREEN}  🔌 eBUS-USB:   VID:PID ${USB_ID} (Passthrough aktiv)${NC}"
    else
        echo -e "  ${GREEN}  🔌 eBUS-USB:   keiner (LAN-Adapter in Webcontrol eintragen)${NC}"
    fi
    echo -e "  ${GREEN}${BOLD}════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  ${CYAN}Erste Schritte im Browser (gleich erledigen):${NC}"
    echo "  1. http://${ip}:${WEB_PORT}/ öffnen → Passwort für 'webcontrol' festlegen"
    echo "     (der Recovery-Code wird angezeigt – sicher aufbewahren!)"
    echo "  2. Login → Settings → Equipment Search ausführen und die gefundenen"
    echo "     Zonen/Heizkreise bestätigen (VRC 700/720 wird erkannt)"
    echo "  3. USB-Adapter: EBUSD-Device muss /dev/ttyUSB0 sein (Default). Stimmt"
    echo "     es nicht, unter Settings → EBUSD Configuration korrigieren + speichern."
    echo "     LAN-Adapter: dort '-d <adapter-ip>:9999' eintragen (plain protocol)."
    echo "  4. Basic-Version = 1 Zone + 1 Heizkreis, kostenlos. Für mehr Zonen/"
    echo "     Kreise oder Kaskade: Full-Lizenz in Webcontrol (Settings → Licensing)."
    echo ""
    echo -e "  ${CYAN}Nützliche Befehle (exakt kopierbar):${NC}"
    echo "  Status:    ${ONE_LINER} --status"
    echo "  Update?:   ${ONE_LINER} --update        (prüft nur die Version)"
    echo "  Deinstall: ${ONE_LINER} --uninstall"
    echo "  Console:   qm terminal ${VM_ID}   (PVE-GUI → VM ${VM_ID} → Console)"
    echo ""
    warn "Hinweis: Webcontrol-UI ist HTTP ohne TLS – nur im LAN/VPN nutzen,"
    warn "nicht ohne Schutz ins Internet hängen. USB-Adapter fest am PVE-Host"
    warn "lassen (nicht umstecken/vertauschen – sonst /dev/ttyUSB* verrutscht)."
}

# ── Install ────────────────────────────────────────────────────────────────
do_install() {
    header "🌡️ Installiere Webcontrol (VM mit USB-Passthrough)"
    preflight_install

    if $USE_LATEST; then
        local latest_tag=""
        latest_tag=$(resolve_latest_vm_tag)
        if [[ -n "$latest_tag" ]]; then
            RELEASE_TAG="$latest_tag"
            warn "--latest: verwende Release $RELEASE_TAG (statt Pin $PINNED_TAG)"
        else
            warn "Konnte neuesten VM-Tag nicht ermitteln (GitHub-API?) – verwende Pin $PINNED_TAG."
        fi
    fi

    # Bereits vorhanden? (Name-Spalte bei `qm list` ist Feld 2)
    local all_ids existing
    # Auch Legacy-Name "webcontrol" mitzählen (VMs vor der Umbenennung)
    all_ids=$(qm list 2>/dev/null | awk -v h="$VM_HOSTNAME" \
                '$2==h || $2=="webcontrol" {print $1}' | tr '\n' ' ' | sed 's/ $//')
    if [[ -n "$all_ids" ]]; then
        existing=${all_ids%% *}
        if [[ "$all_ids" == *" "* ]]; then
            warn "MEHRERE VMs mit Name '$VM_HOSTNAME': $all_ids"
            warn "--force löscht nur $existing – überzählige vorher manuell räumen:"
            warn "  qm stop <ID> && qm destroy <ID> --purge   (für jede doppelte ID)"
        fi
        if $FORCE_RECREATE; then
            warn "VM $existing ($VM_HOSTNAME) existiert – --force: lösche und lege neu an (nächste freie ID)."
            warn "Alle Webcontrol-Daten/Einstellungen DIESER VM gehen verloren!"
            qm stop "$existing" 2>/dev/null || true
            qm destroy "$existing" --purge
        else
            die "VM $all_ids mit Name '$VM_HOSTNAME' existiert bereits.\n  Stand der Dinge:  ${ONE_LINER} --status\n  Neu aufsetzen (löscht VM, nächste freie ID):  ${ONE_LINER} --force\n  Doppelte manuell räumen:  qm stop <ID> && qm destroy <ID> --purge"
        fi
    fi

    resolve_usb

    # Feste MAC generieren (so findet der Installer die IP per ARP, auch
    # ohne Guest-Agent im Image). QEMU-OUI 52:54:00 + 3 Zufallsbytes.
    if [[ -z "$VM_MAC" ]]; then
        local hex6=""
        hex6=$(openssl rand -hex 3 2>/dev/null | tr 'A-F' 'a-f' || true)
        if [[ "$hex6" =~ ^[0-9a-f]{6}$ ]]; then
            VM_MAC="52:54:00:${hex6:0:2}:${hex6:2:2}:${hex6:4:2}"
        else
            VM_MAC="52:54:00:57:43:30"
        fi
        info "VM-MAC generiert: $VM_MAC"
    fi
    VM_MAC=$(echo "$VM_MAC" | tr 'A-F' 'a-f')
    if [[ ! "$VM_MAC" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
        die "Ungültige MAC-Adresse: '$VM_MAC' (Format xx:xx:xx:xx:xx:xx)"
    fi

    ensure_vm_image
    local vmdk_file="$VMDK_FILE"

    if [[ -z "$VM_ID" ]]; then
        VM_ID=$(find_free_id)
        info "Nächste freie VM-ID: $VM_ID"
    fi

    # VM anlegen – UEFI ist Pflicht (Grube aus der Hersteller-Doku: Proxmox
    # importiert OVA-Defaults sonst als SeaBIOS und das Image bootet nie).
    header "🚀 Erzeuge VM $VM_ID ($VM_HOSTNAME, UEFI/OVMF)"
    # --cpu host (NICHT --cputype: unbekannte Option auf PVE 8/9, Live-Bug 2026-12-11)
    qm create "$VM_ID" \
        --name "$VM_HOSTNAME" \
        --cores "$VM_CORES" \
        --memory "$VM_MEMORY" \
        --cpu host \
        --bios ovmf \
        --efidisk0 "${VM_STORAGE}:1,efitype=4m" \
        --net0 "e1000,bridge=${VM_BRIDGE},macaddr=${VM_MAC},firewall=0" \
        --agent enabled=1 \
        --ostype l26 \
        --vga std \
        --serial0 socket \
        --onboot 1
    ok "VM $VM_ID angelegt (OVMF + efidisk, MAC $VM_MAC)"

    # Disk importieren. Referenz NICHT aus der qm-importdisk-Ausgabe parsen:
    # Deren Textformat variiert je nach PVE-Version (Live-Bug 2026-12-11,
    # ProxSmartHome: kein Treffer fürs unused0-Regex, obwohl der Import
    # lief). Kanonisch steht die Referenz danach in `qm config` unter
    # unused0: – von dort lesen, die Ausgabe nur als Fehlertext behalten.
    header "💾 Importiere die Webcontrol-Disk"
    local import_out="" import_rc=0 imported_ref=""
    import_out=$(qm importdisk "$VM_ID" "$vmdk_file" "$VM_STORAGE" 2>&1) || import_rc=$?
    if [[ "$import_rc" -ne 0 ]]; then
        die "qm importdisk ist fehlgeschlagen (Exit ${import_rc}):\n$(echo "$import_out" | tail -5 | sed 's/^/    /')\n  Storage '$VM_STORAGE' vorhanden und genug Platz? vmdk: $vmdk_file"
    fi
    echo "$import_out" | grep -E "transferred|successfully|Imported|created" | tail -3 || true
    imported_ref=$(qm config "$VM_ID" 2>/dev/null \
        | sed -n 's/^unused0:[[:space:]]*\([^, ]*\).*/\1/p' | head -1 || true)
    if [[ -z "$imported_ref" ]]; then
        # Fallback: breite Suche in der Import-Ausgabe (altes Ausgabeformat)
        imported_ref=$(echo "$import_out" \
            | grep -oE "[A-Za-z0-9._-]+:vm-${VM_ID}-disk-[0-9]+" | head -1 || true)
    fi
    if [[ -z "$imported_ref" ]]; then
        die "Disk wurde importiert, aber keine unused0-Referenz gefunden (weder qm config noch Ausgabe).\n$(echo "$import_out" | tail -8 | sed 's/^/    /')\n  Manuell prüfen: qm config $VM_ID | grep unused"
    fi
    info "Importierte Disk: $imported_ref"
    # Hardware folgt der OVF-Beschreibung des Herstellers (SATA-Disk, E1000-
    # Netzkarte): Das fremde Initramfs der Appliance muss dann keine
    # VirtIO-Treiber aus dem laufenden System nachladen können – Boot auf
    # VirtIO-SCSI wäre ein vermeidbares Live-Test-Risiko.
    qm set "$VM_ID" --sata0 "$imported_ref"
    # Boot-Reihenfolge GEQUOTET mit Semikolon (Grube 5)
    qm set "$VM_ID" --boot "order=sata0"
    ok "Disk als sata0 übernommen + Boot-Reihenfolge gesetzt"

    # USB-Passthrough (vor dem ersten Start anhängen)
    if [[ -n "$USB_ID" ]]; then
        header "🔌 USB-Passthrough für den eBUS-Adapter"
        qm set "$VM_ID" --usb0 "host=${USB_ID}"
        ok "USB-Adapter $USB_ID an VM $VM_ID durchgereicht (in der VM: /dev/ttyUSB0)"
    fi

    write_state
    ok "Zustandsdatei geschrieben: $STATE_FILE"

    if $NO_START; then
        warn "--no-start: VM $VM_ID wurde angelegt, aber NICHT gestartet."
        info "Starten:  qm start $VM_ID"
        info "Danach IP finden:  ${ONE_LINER} --status"
        return 0
    fi

    qm start "$VM_ID"
    ok "VM $VM_ID gestartet"
    verify_vm_started "$VM_ID"

    local vm_ip=""
    # || true INNERHALB der Zuweisung: wait_for_vm_ip gibt bei Timeout 1
    # zurück – sonst killt set -e die folgende Diagnose per ERR-Trap.
    vm_ip=$(wait_for_vm_ip "$VM_ID" "$VM_MAC" | tail -1 || true)
    if [[ -z "$vm_ip" ]]; then
        die "VM läuft, aber keine IP ermittelt (s. o.).\n  Bitte zuerst die Console der laufenden VM ansehen (NICHT sofort neu installieren):\n    PVE-GUI → VM $VM_ID → Console\n    - Steht dort eine IP? Dann läuft alles – http://<diese-IP>/ direkt öffnen.\n    - UEFI-Shell/Bootmenü? Boot-Problem – Ausgabe/Foto mitschicken.\n    - Login ohne IP? Netzwerk-Konfig im Image prüfen (Support-Diagnose oben).\n  Die VM bleibt unverändert laufen; mit --status geht der IP-Fund später erneut."
    fi

    verify_installation "$vm_ip"
    print_summary
}

# ── Update-Check (kein VM-Rebuild – Update läuft in der UI) ───────────────
do_update() {
    header "🔄 Update-Check Webcontrol"
    read_state
    local vm_id="${VM_ID:-}"
    if [[ -z "$vm_id" ]]; then
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Name '$VM_HOSTNAME' gefunden – nichts zu aktualisieren."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    VM_ID="$vm_id"

    local installed_tag="${RELEASE_TAG:-unbekannt (keine State-Datei)}"
    info "Installierte VM-Version (State): $installed_tag"
    info "VM-ID: $VM_ID"

    local latest_tag=""
    latest_tag=$(resolve_latest_vm_tag)
    if [[ -z "$latest_tag" ]]; then
        warn "Konnte die neueste Version nicht von GitHub ermitteln (API/DNS?)."
        info "Aktuelle Releases: https://github.com/stadid/webcontrol/releases"
        info "Das Software-Update selbst erfolgt IN Webcontrol – s. u."
        return 0
    fi
    info "Neueste VM-Version auf GitHub: $latest_tag"

    echo ""
    echo -e "  ${CYAN}So geht das eigentliche Update (Daten bleiben erhalten):${NC}"
    echo "  1. In der Webcontrol-UI (http://<VM-IP>/) einloggen"
    echo "  2. Neues CU-ZIP des Ziel-Releases laden:"
    echo "       https://github.com/stadid/webcontrol/releases/tag/${latest_tag}"
    echo "       (Datei Webcontrol_CU_*.zip – NICHT die 666-MB-VM-Image-ZIP)"
    echo "  3. In Webcontrol: Settings → Software-Update → CU-ZIP hochladen"
    echo "  4. Nach dem Update Reboot der VM abwarten, dann erneut einloggen"
    echo ""
    warn "Dieses Delta ist nur eine Info-Hilfe: Der Installer ersetzt die VM"
    warn "NICHT (das würde alle Einstellungen löschen). ${ONE_LINER} --force"
    warn "legt eine frische VM an und löscht die alte – nur für Test-Neuaufbau."
    if [[ "$installed_tag" == "$latest_tag" ]]; then
        ok "Installierte Version entspricht der neuesten VM-Version."
    else
        warn "Installierte VM-Version ($installed_tag) != neueste ($latest_tag)."
    fi
    return 0
}

# ── Uninstall ──────────────────────────────────────────────────────────────
do_uninstall() {
    header "🗑️  Deinstalliere Webcontrol"
    read_state
    local vm_id="${VM_ID:-}"
    if [[ -z "$vm_id" ]]; then
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Name '$VM_HOSTNAME' gefunden – nichts zu tun."
        return 0
    fi
    VM_ID="$vm_id"

    warn "VM $VM_ID ($VM_HOSTNAME) wird GESTOPPT und GELÖSCHT."
    warn "Darin: komplette Webcontrol-Einstellungen, Passwort, Verlaufswerte!"
    if ! $ASSUME_YES; then
        local answer=""
        if ! read -r -t 60 -p "Wirklich löschen? (ja/NEIN): " answer; then
            die "Keine Bestätigung erhalten (nicht-interaktiv?) – nichts gelöscht.\n  Erzwingen:  ${ONE_LINER} --uninstall --yes"
        fi
        if [[ "$answer" != "ja" ]]; then
            info "Abgebrochen – nichts gelöscht."
            return 0
        fi
    fi
    qm stop "$VM_ID" 2>/dev/null || true
    qm destroy "$VM_ID" --purge
    rm -f "$STATE_FILE"
    ok "VM $VM_ID entfernt (Zustandsdatei mitgelöscht)."
}

# ── Status ─────────────────────────────────────────────────────────────────
do_attach_usb() {
    header "🔌 eBUS-USB-Adapter nachträglich an die VM hängen"
    read_state
    local vm_id="${VM_ID:-}"
    if [[ -z "$vm_id" ]]; then
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Name '$VM_HOSTNAME' gefunden – nichts anzuhängen."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    VM_ID="$vm_id"
    info "VM: $VM_ID ($VM_HOSTNAME)"

    # Adapter erkennen (auto) oder explizit per --usb VID:PID
    if [[ "$USB_MODE" == "none" ]]; then
        die "--usb none wurde angegeben – fürs Anhängen --usb auto oder --usb VID:PID nutzen."
    fi
    resolve_usb
    if [[ -z "${USB_ID:-}" ]]; then
        die "Kein eBUS-USB-Adapter am Host erkannt – nichts anzuhängen.\n  USB-Geräte am Host: $(lsusb 2>/dev/null | head -20 | tr '\n' '; ')\n  Adapter anstecken (z. B. CP2102 10c4:ea60) oder fest vorgeben:  ${ONE_LINER} --attach-usb --usb 10c4:ea60"
    fi

    # Bereits vorhanden?
    local existing_usb=""
    existing_usb=$(qm config "$VM_ID" 2>/dev/null | grep -E '^usb0:' || true)
    if [[ -n "$existing_usb" ]]; then
        if [[ "$existing_usb" == *"host=${USB_ID}"* ]]; then
            ok "USB-Passthrough ist bereits aktiv: $existing_usb"
            info "Kein Neustart nötig. State wird aktualisiert."
        else
            warn "Bestehender usb0-Eintrag wird ersetzt: $existing_usb"
        fi
    fi

    if [[ -z "$existing_usb" || "$existing_usb" != *"host=${USB_ID}"* ]]; then
        qm set "$VM_ID" --usb0 "host=${USB_ID}"
        ok "USB-Passthrough gesetzt: usb0 host=${USB_ID}"
        if ! $ASSUME_YES; then
            local answer=""
            if ! read -r -t 60 -p "VM $VM_ID jetzt neu starten (USB wird in der VM sichtbar)? (ja/NEIN): " answer; then
                warn "Keine Antwort (nicht-interaktiv?) – VM wurde NICHT neu gestartet."
                info "Manuell starten:  qm restart $VM_ID   (danach: ${ONE_LINER} --status)"
                write_state
                return 0
            fi
            if [[ "$answer" != "ja" ]]; then
                info "Nicht neu gestartet – bitte später:  qm restart $VM_ID"
                write_state
                return 0
            fi
        fi
        info "Starte VM $VM_ID neu (Einstellungen bleiben erhalten) ..."
        qm restart "$VM_ID"
    fi
    write_state
    verify_vm_started "$VM_ID"

    local vm_ip=""
    vm_ip=$(find_vm_ip_active "$VM_ID" "${VM_MAC:-}" | tail -1 || true)
    if [[ -n "$vm_ip" ]]; then
        if wait_for_webui "$vm_ip"; then
            ok "Webcontrol läuft wieder: http://${vm_ip}:${WEB_PORT}/"
        else
            warn "Web-UI antwortet noch nicht – kurz mit --status prüfen (Boot kann dauern)."
        fi
    else
        warn "Keine IP gefunden – mit --status erneut suchen (aktive Suche läuft dann weiter)."
    fi
    echo ""
    echo -e "  ${CYAN}Nächste Schritte:${NC}"
    echo "  1. Web-UI öffnen (s. o.) – in Webcontrol muss das EBUSD-Device /dev/ttyUSB0 sein"
    echo "     (Settings → EBUSD Configuration; Default ist bereits /dev/ttyUSB0)"
    echo "  2. Settings → Equipment Search ausführen (VRC 700/720 am eBUS wird gefunden)"
    echo "  3. Status:  ${ONE_LINER} --status"
    return 0
}

do_status() {
    header "📊 Status Webcontrol"
    read_state
    local vm_id="${VM_ID:-}"
    if [[ -z "$vm_id" ]]; then
        vm_id=$(find_vm_id_by_hostname || true)
    fi
    if [[ -z "$vm_id" ]]; then
        warn "Keine VM mit Name '$VM_HOSTNAME' gefunden."
        info "Installieren:  ${ONE_LINER}"
        return 0
    fi
    VM_ID="$vm_id"

    qm list 2>/dev/null | awk -v id="$VM_ID" \
        '$1==id {print "VM:         " $1 " – " $2 " – " $3 " – " $4 " MB RAM – uptime " $5 " min"}'
    local cfg=""
    cfg=$(qm config "$VM_ID" 2>/dev/null | grep -E '^(bios|efidisk0|usb0|net0):' || true)
    if [[ -n "$cfg" ]]; then
        echo "$cfg" | sed 's/^/Config:     /'
        if [[ "$cfg" != *"usb0:"* ]]; then
            warn "Kein USB-Passthrough in der VM – Adapter nachrüsten mit:"
            warn "  ${ONE_LINER} --attach-usb"
        fi
    fi
    if [[ -n "${RELEASE_TAG:-}" ]]; then
        echo "Version:    $RELEASE_TAG"
    fi
    # --status startet eine gestoppte VM NICHT – nur melden.
    if ! qm status "$VM_ID" 2>/dev/null | grep -q "status: running"; then
        warn "VM ist gestoppt – Web-UI nicht erreichbar."
        info "Starten:  qm start $VM_ID"
        return 0
    fi

    local ip code
    ip=$(find_vm_ip_active "$VM_ID" "${VM_MAC:-}")
    if [[ -z "$ip" ]]; then
        warn "VM läuft, aber IP nicht ermittelt (Guest-Agent/ARP leer)."
        info "Console: PVE-GUI → VM $VM_ID → Console"
        return 0
    fi
    if [[ -z "${VM_MAC:-}" ]]; then
        VM_MAC=$(vm_mac_from_config "$VM_ID")
    fi
    echo "MAC:        ${VM_MAC:-unbekannt}"
    echo "IP:         $ip"

    code=$(curl -sL -o /dev/null -w '%{http_code}' --max-time 8 \
        "http://${ip}:${WEB_PORT}/" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
        ok "Web-UI:    http://${ip}:${WEB_PORT}/"
    else
        warn "Web-UI:    HTTP-Code ${code:-unbekannt} von http://${ip}:${WEB_PORT}/"
    fi
    return 0
}

# ── Main ───────────────────────────────────────────────────────────────────
parse_args "$@"

TMP_DIR=$(mktemp -d)

if $ATTACH_USB; then
    do_attach_usb
elif $UNINSTALL; then
    do_uninstall
elif $UPDATE_CHECK; then
    do_update
elif $STATUS_CHECK; then
    do_status
else
    do_install
fi

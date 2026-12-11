#!/usr/bin/env bash
# =============================================================================
# Webcontrol-Proxmox Mock-Harness (kein Proxmox-Host nötig)
#
# Läuft als unprivilegierter User: `unshare -rm` mappt den User auf root
# (EUID 0 → Root-Prüfung des Production-Scripts testbar) und isoliert den
# Schreibpfad /root per Mount-Namespace (tmpfs). Alle qm/pct/pvesm/curl/
# unzip/tar/lsusb/ip-Aufrufe werden über test/fakebin gemockt; die
# "Netzwerk-IP" der VM kommt aus dem ARP-Mock (feste MAC → ip neigh).
#
# Aufruf:   test/run-harness.sh            (alle Cases)
#           test/run-harness.sh <name> ... (nur bestimmte Cases)
# =============================================================================
set -uo pipefail

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$HARNESS_DIR")"
FAKEBIN="$HARNESS_DIR/fakebin"
SELF="$(readlink -f "${BASH_SOURCE[0]}")"
WORK="/tmp/webcontrol-harness.$$"
INSTALLER="$REPO/install/webcontrol.sh"

PASS=0
FAIL=0
FAILED_CASES=()

# ── Assertions ─────────────────────────────────────────────────────────────
ok()   { echo "OK   $*" >> "$RESULTS_FILE"; }
fail() { echo "FAIL $*" >> "$RESULTS_FILE"; }

assert_eq() {
    if [[ "$1" == "$2" ]]; then ok "$3"; else fail "$3 (got=[$1] want=[$2])"; fi
}
assert_contains() {
    if grep -qF -- "$2" <<< "$1"; then ok "$3"; else fail "$3 (fehlt: [$2])"; fi
}
assert_not_contains() {
    if grep -qF -- "$2" <<< "$1"; then fail "$3 (unerwartet vorhanden: [$2])"; else ok "$3"; fi
}
assert_file() {
    if [[ -e "$1" ]]; then ok "$2"; else fail "$2 (Datei fehlt: $1)"; fi
}
assert_no_file() {
    if [[ ! -e "$1" ]]; then ok "$2"; else fail "$2 (Datei existiert: $1)"; fi
}

# ── Installer-Lauf (innerhalb NS) ──────────────────────────────────────────
run_installer() {
    OUT=$(bash "$INSTALLER" "$@" < /dev/null 2>&1)
    RC=$?
    printf '%s' "$OUT" > "${RESULTS_FILE}.out"
    return 0
}

# ── Presets (State-Seeding, läuft im NS) ───────────────────────────────────
seed_vm() {
    # $1=id $2=status $3=name
    mkdir -p "$HARNESS_STATE/vms" /root/webcontrol-proxmox
    printf '%s %s 10.0.0.42\n' "$2" "$3" > "$HARNESS_STATE/vms/$1"
    echo "52:54:00:aa:bb:cc" > "$HARNESS_STATE/vms/$1.mac"
    echo "qm set $1 --usb0 host=10c4:ea60" > "$HARNESS_STATE/qm-set-$1.args"
    cat > /root/webcontrol-proxmox/state.conf <<EOF
VM_ID=$1
VM_HOSTNAME=vaillantEBUS
RELEASE_TAG=v2026.11.14_VM_image
VM_STORAGE=local-lvm
VM_BRIDGE=vmbr0
VM_MAC=52:54:00:aa:bb:cc
USB_ID=10c4:ea60
EOF
}

seed_preset() {
    mkdir -p "$HARNESS_STATE/vms"
    case "$1" in
        fresh) ;;
        cached)
            mkdir -p /root/webcontrol-proxmox/cache
            printf 'gecachtes-fake-zip\n' > /root/webcontrol-proxmox/cache/Webcontrol_v2026.11.14_VM_image.zip
            ;;
        occupied200)
            printf 'running other 10.0.0.200\n' > "$HARNESS_STATE/vms/200" ;;
        dup) seed_vm 208 running vaillantEBUS ;;
        status_running) seed_vm 206 running vaillantEBUS ;;
        status_nostate)
            # VM ohne State-Datei: MAC muss aus `qm config` kommen (Realformat)
            mkdir -p "$HARNESS_STATE/vms"
            printf 'running vaillantEBUS 10.0.0.42\n' > "$HARNESS_STATE/vms/206"
            echo "52:54:00:aa:bb:cc" > "$HARNESS_STATE/vms/206.mac"
            echo "qm set 206 --usb0 host=10c4:ea60" > "$HARNESS_STATE/qm-set-206.args"
            ;;
        status_stopped) seed_vm 206 stopped vaillantEBUS ;;
        uninstall) seed_vm 207 running vaillantEBUS ;;
        status_legacy)
            # VM vor der Umbenennung: Name noch "webcontrol", keine State-Datei
            mkdir -p "$HARNESS_STATE/vms"
            printf 'running webcontrol 10.0.0.42\n' > "$HARNESS_STATE/vms/206"
            echo "52:54:00:aa:bb:cc" > "$HARNESS_STATE/vms/206.mac"
            echo "qm set 206 --usb0 host=10c4:ea60" > "$HARNESS_STATE/qm-set-206.args"
            ;;
        attach_running)
            seed_vm 206 running vaillantEBUS
            sed -i 's/USB_ID=.*/USB_ID=none/' /root/webcontrol-proxmox/state.conf
            rm -f "$HARNESS_STATE/qm-set-206.args"
            ;;
        *)
            echo "unbekanntes Preset: $1" >&2
            exit 64 ;;
    esac
}

# ── Cases (laufen im NS) ───────────────────────────────────────────────────
case_fresh_install() {
    export WEBCONTROL_SKIP_ZIP_SHA=1
    run_installer
    assert_eq "$RC" 0 "Install-Exit-Code 0"
    assert_contains "$OUT" "http://10.0.0.42:80/" "Summary zeigt Web-UI-URL (Port 80)"
    assert_contains "$OUT" "Benutzer:   webcontrol" "Summary nennt Benutzer webcontrol"
    assert_contains "$OUT" "selbst festlegen" "Summary: Passwort selbst setzen"
    assert_contains "$OUT" "OVA-Prüfsumme verifiziert" "Herstellersumme der OVA geprüft"
    assert_contains "$OUT" "eBUS-USB-Adapter erkannt (VID:PID 10c4:ea60)" "CP2102 auto-erkannt"

    local c s
    c=$(cat "$HARNESS_STATE/qm-create-200.args" 2>/dev/null || echo "")
    assert_contains "$c" "--name vaillantEBUS" "VM heißt 'vaillantEBUS' (neuer Default)"
    assert_contains "$c" "--bios ovmf" "UEFI/OVMF (SeaBIOS-Falle aus der Hersteller-Doku)"
    assert_contains "$c" "efidisk0 local-lvm:1,efitype=4m" "efidisk angelegt"
    assert_contains "$c" "e1000,bridge=vmbr0,macaddr=52:54:00:" "E1000-Netz wie OVF + feste MAC"
    assert_contains "$c" "--onboot 1" "onboot=1 (Reboot-sicher)"
    assert_contains "$c" "--cpu host" "CPU host per --cpu (qm kennt KEIN --cputype, Live-Bug)"
    assert_not_contains "$c" "--cputype" "kein --cputype mehr (400 unable to parse option)"

    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_contains "$s" "--sata0 local-lvm:vm-200-disk-1" "Disk als SATA aus qm config (kein Ausgabe-Parsing, Live-Bug)"
    assert_contains "$s" "order=sata0" "Boot-Reihenfolge gequotet"
    assert_contains "$s" "--usb0 host=10c4:ea60" "USB-Passthrough für eBUS-Adapter"

    local d
    d=$(cat "$HARNESS_STATE/qm-calls.log" 2>/dev/null || echo "")
    assert_contains "$d" "qm importdisk 200" "OVA-Disk importiert"
    assert_contains "$d" "qm start 200" "VM gestartet"

    assert_file /root/webcontrol-proxmox/state.conf "State-Datei geschrieben"
    local st
    st=$(cat /root/webcontrol-proxmox/state.conf 2>/dev/null || echo "")
    assert_contains "$st" "RELEASE_TAG=v2026.11.14_VM_image" "State: gepinnte Version"
    assert_contains "$st" "USB_ID=10c4:ea60" "State: USB-ID"
    assert_file "$HARNESS_STATE/curl-download.log" "Image wurde heruntergeladen"
}

case_zip_sha_mismatch() {
    # Ohne Test-Lever muss die gepinnte ZIP-Summe greifen (Fake-ZIP im Mock
    # hat NICHT die echte SHA256 der gepinnten Version → Abbruch).
    unset WEBCONTROL_SKIP_ZIP_SHA
    run_installer
    assert_eq "$RC" 1 "ZIP-SHA-Mismatch → Abbruch (Exit 1)"
    assert_contains "$OUT" "ZIP-SHA256 stimmt NICHT" "Checksum-Diagnose"
    assert_no_file "$HARNESS_STATE/qm-create-200.args" "keine VM angelegt bei kaputtem Download"
}

case_fresh_no_usb() {
    export WEBCONTROL_SKIP_ZIP_SHA=1 HARNESS_USB=none
    run_installer
    assert_eq "$RC" 0 "Install ohne USB-Adapter läuft weiter (LAN-Modus)"
    assert_contains "$OUT" "Kein eBUS-USB-Adapter am Host erkannt" "Warnung mit LAN-Hinweis"
    assert_contains "$OUT" "-d <adapter-ip>:9999" "LAN-Adapter-Anleitung in der Summary"
    local s
    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_not_contains "$s" "--usb0" "kein USB-Passthrough ohne Adapter"
}

case_usb_none_flag() {
    export WEBCONTROL_SKIP_ZIP_SHA=1
    run_installer --usb none
    assert_eq "$RC" 0 "Install mit --usb none"
    assert_contains "$OUT" "LAN-Adapter-Modus" "--usb none erklärt LAN-Modus"
    local s
    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_not_contains "$s" "--usb0" "kein USB-Passthrough bei --usb none"
}

case_usb_explicit() {
    export WEBCONTROL_SKIP_ZIP_SHA=1
    run_installer --usb 1a86:7523
    assert_eq "$RC" 0 "Install mit --usb 1a86:7523"
    local s
    s=$(cat "$HARNESS_STATE/qm-set-200.args" 2>/dev/null || echo "")
    assert_contains "$s" "--usb0 host=1a86:7523" "explizite VID:PID durchgereicht (CH340)"
}

case_local_ova() {
    local fake_ova="$WORK/fake-local.ova"
    mkdir -p "$WORK"
    printf 'lokale-ova-fixture\n' > "$fake_ova"
    run_installer --local-ova "$fake_ova"
    assert_eq "$RC" 0 "Install mit --local-ova"
    assert_no_file "$HARNESS_STATE/curl-download.log" "kein Download bei --local-ova"
    assert_contains "$OUT" "Lokales Image:" "lokales Image vermerkt"
}

case_import_fail() {
    export WEBCONTROL_SKIP_ZIP_SHA=1 HARNESS_FAIL_IMPORT=1
    run_installer
    assert_eq "$RC" 1 "qm importdisk-Fehler → Abbruch (Exit 1)"
    assert_contains "$OUT" "qm importdisk ist fehlgeschlagen (Exit 5)" "Import-Fehler mit Exit-Code"
    assert_contains "$OUT" "Storage voll" "echte Import-Ausgabe im Fehlertext (nicht geschluckt)"
}

case_cached_image() {
    export WEBCONTROL_SKIP_ZIP_SHA=1
    run_installer
    assert_eq "$RC" 0 "Install mit gecachtem Image"
    assert_contains "$OUT" "Wiederverwende gecachtes VM-Image" "Cache wird wiederverwendet"
    assert_no_file "$HARNESS_STATE/curl-download.log" "kein Download bei vorhandenem Cache"
}

case_id_skip() {
    export WEBCONTROL_SKIP_ZIP_SHA=1
    run_installer
    assert_eq "$RC" 0 "Install-Exit-Code 0 (belegte ID 200)"
    assert_no_file "$HARNESS_STATE/qm-create-200.args" "belegte ID 200 nicht erneut vergeben"
    assert_file "$HARNESS_STATE/qm-create-201.args" "nächste freie ID 201 vergeben"
}

case_dup_hostname() {
    run_installer
    assert_eq "$RC" 1 "Duplikat-Name → Abbruch"
    assert_contains "$OUT" "existiert bereits" "Duplikat-Diagnose"
    assert_contains "$OUT" "--status" "Hinweis auf --status"
    assert_contains "$OUT" "--force" "Hinweis auf --force"
}

case_force_recreate() {
    export WEBCONTROL_SKIP_ZIP_SHA=1
    run_installer --force
    assert_eq "$RC" 0 "Install mit --force"
    assert_no_file "$HARNESS_STATE/vms/208" "alte VM 208 gelöscht"
    local calls
    calls=$(cat "$HARNESS_STATE/qm-calls.log" 2>/dev/null || echo "")
    assert_contains "$calls" "qm destroy 208" "alte VM per destroy entfernt"
    assert_file "$HARNESS_STATE/qm-create-200.args" "neue VM auf nächster freier ID 200"
}

case_status_running() {
    run_installer --status
    assert_eq "$RC" 0 "Status-Exit-Code 0"
    assert_contains "$OUT" "Web-UI:    http://10.0.0.42:80/" "Web-UI-URL im Status"
    assert_contains "$OUT" "usb0: host=10c4:ea60" "USB-Passthrough in der Config-Anzeige"
    assert_contains "$OUT" "bios: ovmf" "UEFI in der Config-Anzeige"
}

case_status_nostate() {
    run_installer --status
    assert_eq "$RC" 0 "Status ohne State-Datei"
    assert_contains "$OUT" "MAC:        52:54:00:aa:bb:cc" "MAC aus qm config geparst (e1000=<MAC>-Format)"
    assert_contains "$OUT" "Web-UI:    http://10.0.0.42:80/" "IP gefunden ohne State"
}

case_status_active() {
    export HARNESS_IP="" HARNESS_PING_REVEALS=1
    run_installer --status
    assert_eq "$RC" 0 "Status mit aktiver IP-Suche"
    assert_contains "$OUT" "Aktive IP-Suche" "Status sucht aktiv (Broadcast-Trigger)"
    assert_contains "$OUT" "Web-UI:    http://10.0.0.42:80/" "IP im Status nach Trigger gefunden"
}

case_attach_ok() {
    export HARNESS_USB=present
    run_installer --attach-usb --yes
    assert_eq "$RC" 0 "Attach-Exit-Code 0"
    assert_contains "$OUT" "USB-Passthrough gesetzt: usb0 host=10c4:ea60" "usb0 gesetzt"
    local calls s
    calls=$(cat "$HARNESS_STATE/qm-calls.log" 2>/dev/null || echo "")
    assert_contains "$calls" "qm restart 206" "VM neu gestartet"
    assert_contains "$OUT" "Equipment Search" "nächste Schritte ausgegeben"
    s=$(cat /root/webcontrol-proxmox/state.conf 2>/dev/null || echo "")
    assert_contains "$s" "USB_ID=10c4:ea60" "State auf USB-ID aktualisiert"
}

case_attach_no_adapter() {
    export HARNESS_USB=none
    run_installer --attach-usb --yes
    assert_eq "$RC" 1 "Attach ohne Adapter bricht ab"
    assert_contains "$OUT" "nichts anzuhängen" "klare Diagnose statt stillem USB-Loch"
    assert_not_contains "$OUT" "USB-Passthrough gesetzt" "nichts gesetzt ohne Adapter"
}

case_attach_missing() {
    run_installer --attach-usb
    assert_eq "$RC" 0 "Attach ohne VM ist kein Fehler"
    assert_contains "$OUT" "nichts anzuhängen" "ruhige Meldung ohne VM"
    assert_contains "$OUT" "Installieren:" "Install-Hinweis"
}

case_status_legacy() {
    # Legacy-Fallback: VM heißt noch "webcontrol" und es gibt keine State-Datei
    run_installer --status
    assert_eq "$RC" 0 "Status findet Legacy-VM 'webcontrol' (Fallback)"
    assert_contains "$OUT" "VM:         206" "Legacy-VM 206 gefunden"
    assert_contains "$OUT" "Web-UI:    http://10.0.0.42:80/" "Web-UI der Legacy-VM im Status"
}

case_status_stopped() {
    run_installer --status
    assert_eq "$RC" 0 "Status-Exit-Code 0 (VM gestoppt)"
    assert_contains "$OUT" "VM ist gestoppt" "Stopp-Warnung"
    assert_contains "$OUT" "qm start 206" "Start-Hinweis mit VM-ID"
}

case_status_missing() {
    run_installer --status
    assert_eq "$RC" 0 "Status ohne VM ist kein Fehler (Exit 0)"
    assert_contains "$OUT" "Installieren:" "Install-Hinweis mit Einzeiler"
}

case_uninstall_yes() {
    run_installer --uninstall --yes
    assert_eq "$RC" 0 "Deinstall-Exit-Code 0"
    assert_no_file "$HARNESS_STATE/vms/207" "VM 207 gelöscht"
    assert_no_file /root/webcontrol-proxmox/state.conf "State-Datei mitgelöscht"
    assert_contains "$OUT" "entfernt" "Deinstall-Bestätigung"
}

case_uninstall_confirm() {
    run_installer --uninstall
    assert_eq "$RC" 1 "Deinstall ohne Bestätigung bricht ab"
    assert_file "$HARNESS_STATE/vms/207" "VM 207 NICHT gelöscht (Schutz funktioniert)"
    assert_contains "$OUT" "--uninstall --yes" "Erzwinge-Hinweis mit exaktem Befehl"
}

case_update_same() {
    run_installer --update
    assert_eq "$RC" 0 "Update-Check-Exit-Code 0"
    assert_contains "$OUT" "entspricht der neuesten VM-Version" "Version aktuell"
    assert_contains "$OUT" "CU-ZIP" "Update-Anleitung: CU-ZIP in die UI"
    assert_contains "$OUT" "Settings" "Update-Anleitung nennt Settings"
}

case_update_newer() {
    export HARNESS_LATEST_TAG="v2027.02.02_VM_image"
    run_installer --update
    assert_eq "$RC" 0 "Update-Check-Exit-Code 0 (neuere Version)"
    assert_contains "$OUT" "Neueste VM-Version auf GitHub: v2027.02.02_VM_image" "neuere Version erkannt"
    assert_contains "$OUT" "!= neueste" "Delta-Hinweis"
}

case_update_missing() {
    run_installer --update
    assert_eq "$RC" 0 "Update-Check ohne VM ist kein Fehler"
    assert_contains "$OUT" "nichts zu aktualisieren" "ruhige Meldung ohne VM"
}

case_ip_timeout() {
    export WEBCONTROL_SKIP_ZIP_SHA=1 HARNESS_IP="" WEBCONTROL_IP_TRIES=3
    run_installer
    assert_eq "$RC" 1 "IP-Timeout → Abbruch (Exit 1)"
    assert_contains "$OUT" "Keine IP nach" "IP-Timeout-Diagnose"
    assert_contains "$OUT" "Console" "Console-Hinweis statt Blindflug"
}

case_ip_via_trigger() {
    # Live-Fall ProxSmartHome: ARP leer, VM erscheint erst nach Broadcast-Ping.
    export WEBCONTROL_SKIP_ZIP_SHA=1 HARNESS_IP="" HARNESS_PING_REVEALS=1 WEBCONTROL_IP_TRIES=6
    run_installer
    assert_eq "$RC" 0 "Install mit IP erst nach Broadcast-Trigger"
    assert_contains "$OUT" "VM-IP gefunden: 10.0.0.42" "IP nach aktivem Ping gefunden"
    assert_contains "$OUT" "Broadcast-Ping" "Trigger wurde ausgelöst (Live-Fix)"
    assert_file "$HARNESS_STATE/ping-calls.log" "ping wurde aufgerufen (Mock)"
}

case_web_dead() {
    export WEBCONTROL_SKIP_ZIP_SHA=1 HARNESS_WEB_DEAD=1 WEBCONTROL_HTTP_TRIES=2
    run_installer
    assert_eq "$RC" 1 "Web-UI tot → Abbruch (Exit 1)"
    assert_contains "$OUT" "Webcontrol-UI nicht erreichbar" "Web-Diagnose"
}

case_storage_missing() {
    export HARNESS_STORAGE_MISSING=1
    run_installer
    assert_eq "$RC" 1 "fehlender Storage → Abbruch"
    assert_contains "$OUT" "Storage 'local-lvm' existiert" "Storage-Diagnose mit Liste"
    assert_contains "$OUT" "Vorhandene Storages: local" "tatsächliche Storages gelistet"
}

case_help() {
    run_installer --help
    assert_eq "$RC" 0 "Help-Exit-Code 0"
    assert_contains "$OUT" "--usb" "Help listet --usb"
    assert_contains "$OUT" "--local-ova" "Help listet --local-ova"
    assert_contains "$OUT" "--update" "Help listet --update"
}

case_zero_fallback() {
    # bash -c "$(wget ...)" --status: $0 ist "--status" – Installer muss die
    # Option trotzdem erkennen ($0-Fallback, Grube 8).
    OUT=$(bash -c "$(cat "$INSTALLER")" --status < /dev/null 2>&1)
    RC=$?
    printf '%s' "$OUT" > "${RESULTS_FILE}.out"
    assert_eq "$RC" 0 "Exit-Code 0 (\$0-Fallback)"
    assert_contains "$OUT" "Status Webcontrol" "Option als --status erkannt"
    assert_contains "$OUT" "Web-UI:" "Status-Output vollständig"
}

case_zero_separator() {
    # bash -c "<script>" -- --status: $0 ist "--" (Grube 41).
    OUT=$(bash -c "$(cat "$INSTALLER")" -- --status < /dev/null 2>&1)
    RC=$?
    printf '%s' "$OUT" > "${RESULTS_FILE}.out"
    assert_eq "$RC" 0 "Exit-Code 0 (--Trenner)"
    assert_contains "$OUT" "Status Webcontrol" "Option als --status erkannt (nach --)"
}

case_error_chain() {
    export WEBCONTROL_SKIP_ZIP_SHA=1 HARNESS_FAIL_CREATE=1
    run_installer
    assert_eq "$RC" 9 "qm create-Fehler → Exit-Code 9 durchgereicht"
    assert_contains "$OUT" "Installationsfehler – Exit-Code 9" "on_error: Exit-Code genannt"
    assert_contains "$OUT" "Fehlgeschlagener Befehl: qm create" "on_error: fehlgeschlagener Befehl genannt"
    assert_contains "$OUT" "Letzte Logzeilen" "on_error: Log-Auszug"
    assert_contains "$OUT" "--debug" "on_error: bash -x-Hinweis mit exaktem Befehl"
}

case_non_root() {
    # Läuft bewusst AUSSERHALB des unshare-NS (dort wäre man root):
    OUT=$(bash "$INSTALLER" < /dev/null 2>&1)
    RC=$?
    assert_eq "$RC" 1 "nicht-root → Exit 1"
    assert_contains "$OUT" "Bitte als root ausführen" "Root-Prüfung greift"
}

# ── NS-Runner (host-seitig) ────────────────────────────────────────────────
declare -A PRESETS=(
    [fresh_install]=fresh [zip_sha_mismatch]=fresh [fresh_no_usb]=fresh
    [usb_none_flag]=fresh [usb_explicit]=fresh [local_ova]=fresh [cached_image]=cached
    [id_skip]=occupied200 [dup_hostname]=dup [force_recreate]=dup
    [status_running]=status_running [status_nostate]=status_nostate [status_active]=status_nostate [status_legacy]=status_legacy [status_stopped]=status_stopped
    [status_missing]=fresh [uninstall_yes]=uninstall [uninstall_confirm]=uninstall [attach_ok]=attach_running [attach_no_adapter]=attach_running [attach_missing]=fresh
    [update_same]=status_running [update_newer]=status_running
    [update_missing]=fresh [ip_timeout]=fresh [ip_via_trigger]=fresh [web_dead]=fresh
    [storage_missing]=fresh [import_fail]=fresh [help]=fresh [zero_fallback]=status_running
    [zero_separator]=status_running [error_chain]=fresh
)

run_case() {
    local name="$1"
    local preset="${PRESETS[$name]:-fresh}"
    local state="$WORK/state-$name"
    rm -rf "$state"
    mkdir -p "$state"
    RESULTS_FILE="$WORK/results-$name.log"
    : > "$RESULTS_FILE"
    export HARNESS_STATE="$state" RESULTS_FILE FAKEBIN_PATH="$FAKEBIN"
    # Saubere Lever-Defaults pro Case (keine Vererbung zwischen Cases):
    unset HARNESS_USB HARNESS_IP HARNESS_WEB_DEAD HARNESS_FAIL_CREATE HARNESS_FAIL_IMPORT \
        HARNESS_STORAGE_MISSING HARNESS_LATEST_TAG HARNESS_GUEST_AGENT HARNESS_PING_REVEALS \
        WEBCONTROL_SKIP_ZIP_SHA WEBCONTROL_IP_TRIES WEBCONTROL_HTTP_TRIES

    if [[ "$name" == "non_root" ]]; then
        "case_non_root"
    else
        unshare -rm bash "$SELF" --ns-setup --inner "$name" "$preset" < /dev/null
    fi

    local o x
    o=$(grep -c '^OK' "$RESULTS_FILE" || true)
    x=$(grep -c '^FAIL' "$RESULTS_FILE" || true)
    # 0 Assertions = Case lief gar nicht (z. B. Seed-Fehler im NS) – das darf
    # NIE als bestanden zählen.
    if [[ $((o + x)) -eq 0 ]]; then
        fail "Case lief nicht (0 Assertions – NS-/Seed-Fehler?)"
        x=1
    fi
    if [[ "$x" -eq 0 ]]; then
        PASS=$((PASS + 1))
        echo "  ✔ $name  ($o Assertions)"
    else
        FAIL=$((FAIL + 1))
        FAILED_CASES+=("$name")
        echo "  ✘ $name  ($x von $((o + x)) Assertions fehlgeschlagen)"
        grep '^FAIL' "$RESULTS_FILE" | sed 's/^/      /'
        if [[ -f "${RESULTS_FILE}.out" ]]; then
            tail -n 25 "${RESULTS_FILE}.out" | sed 's/^/      OUT│ /'
        fi
    fi
}

CASES=(
    fresh_install
    zip_sha_mismatch
    fresh_no_usb
    usb_none_flag
    usb_explicit
    local_ova
    cached_image
    id_skip
    dup_hostname
    force_recreate
    status_running
    status_nostate
    status_legacy
    status_active
    status_stopped
    status_missing
    uninstall_yes
    attach_ok
    attach_no_adapter
    attach_missing
    uninstall_confirm
    update_same
    update_newer
    update_missing
    ip_timeout
    ip_via_trigger
    web_dead
    storage_missing
    import_fail
    help
    zero_fallback
    zero_separator
    error_chain
    non_root
)

cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

# ── Inner-Dispatch: läuft INNERHALB des unshare-Mount-Namespace ────────────
MODE="${1:-host}"
if [[ "$MODE" == "--ns-setup" || "$MODE" == "--inner" ]]; then
    if [[ "$MODE" == "--ns-setup" ]]; then
        shift
        mount --make-rprivate /
        # Nur /root wird per tmpfs isoliert (State-Datei des Installers).
        mount -t tmpfs tmpfs /root
    fi
    shift  # --inner Flag ablegen
    CASE_NAME="${1:?Case-Name fehlt}"
    PRESET="${2:?Preset fehlt}"
    shift 2
    export PATH="$FAKEBIN:$PATH"
    seed_preset "$PRESET"
    "case_$CASE_NAME"
    exit 0
fi

# ── Main (host-seitig) ─────────────────────────────────────────────────────
mkdir -p "$WORK"

echo "🧪 Webcontrol-Proxmox Mock-Harness"
echo "   Installer: $INSTALLER"

echo ""
SELECTED=("${CASES[@]}")
if [[ $# -gt 0 ]]; then
    SELECTED=("$@")
fi
for name in "${SELECTED[@]}"; do
    run_case "$name"
done

echo ""
echo "════════════════════════════════════════"
if [[ $FAIL -eq 0 ]]; then
    echo "✅ ALLE ${PASS} TESTS BESTANDEN"
    echo "════════════════════════════════════════"
    exit 0
else
    echo "❌ ${FAIL} von $((PASS + FAIL)) Tests fehlgeschlagen:"
    for c in "${FAILED_CASES[@]}"; do
        echo "   ✘ $c"
    done
    echo "════════════════════════════════════════"
    exit 1
fi

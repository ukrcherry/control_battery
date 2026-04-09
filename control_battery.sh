#!/usr/bin/env bash
# =============================================================
#  Battery Guardian – keep charge between 40% and 80%
#  Ubuntu 24.04 | Run with: sudo bash setup.sh
# =============================================================
set -euo pipefail

START_THRESHOLD=50   # start charging below this %
STOP_THRESHOLD=90    # stop charging above this %

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
info()    { echo -e "${GREEN}[✓]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
error()   { echo -e "${RED}[✗]${NC} $*"; }
die()     { error "$*"; exit 1; }

[[ $EUID -ne 0 ]] && die "Run as root: sudo bash $0"

# ── 1. Find battery ──────────────────────────────────────────
BAT=""
for b in /sys/class/power_supply/BAT* /sys/class/power_supply/BATT* \
          /sys/class/power_supply/CMB*; do
    [[ -d "$b" ]] && BAT="$b" && break
done
[[ -z "$BAT" ]] && die "No battery found in /sys/class/power_supply/"
BAT_NAME=$(basename "$BAT")
info "Battery found: $BAT_NAME"

# ── 2. Try native kernel threshold interface ──────────────────
NATIVE=false
START_FILE=""
STOP_FILE=""

# Candidate file pairs (Linux 5.4+ on supported hardware)
declare -A PAIRS=(
    ["charge_control_start_threshold"]="charge_control_end_threshold"
    ["charge_start_threshold"]="charge_stop_threshold"
)

for start_key in "${!PAIRS[@]}"; do
    stop_key="${PAIRS[$start_key]}"
    sf="$BAT/$start_key"
    ef="$BAT/$stop_key"
    if [[ -w "$sf" && -w "$ef" ]]; then
        NATIVE=true
        START_FILE="$sf"
        STOP_FILE="$ef"
        info "Native threshold support detected ($start_key / $stop_key)"
        break
    fi
done

# ── 3. Apply native thresholds ────────────────────────────────
apply_native() {
    echo "$START_THRESHOLD" > "$START_FILE"
    echo "$STOP_THRESHOLD"  > "$STOP_FILE"
    local got_start got_stop
    got_start=$(cat "$START_FILE")
    got_stop=$(cat "$STOP_FILE")
    info "Thresholds set → start: ${got_start}%, stop: ${got_stop}%"
}

# ── 4. Persist native thresholds via udev ─────────────────────
install_udev_rule() {
    local start_attr stop_attr
    start_attr=$(basename "$START_FILE")
    stop_attr=$(basename  "$STOP_FILE")

    cat > /etc/udev/rules.d/70-battery-thresholds.rules <<EOF
# Battery Guardian – applied on AC plug/unplug and boot
SUBSYSTEM=="power_supply", KERNEL=="${BAT_NAME}", \\
    ATTR{${start_attr}}="${START_THRESHOLD}", \\
    ATTR{${stop_attr}}="${STOP_THRESHOLD}"
EOF
    udevadm control --reload-rules
    udevadm trigger --subsystem-match=power_supply
    info "udev rule installed: /etc/udev/rules.d/70-battery-thresholds.rules"
}

# ── 5. Polling service (fallback for hardware without native ──
#       threshold support – e.g. some Dell, HP, older Lenovo)
install_polling_service() {
    warn "No native threshold interface found – installing polling service"

    # The daemon script
    cat > /usr/local/bin/battery-guardian <<'DAEMON'
#!/usr/bin/env bash
# Battery Guardian polling daemon
START_THRESHOLD=40
STOP_THRESHOLD=80
POLL=30   # seconds between checks

log() { echo "$(date '+%F %T') $*" | systemd-cat -t battery-guardian -p info; }

find_bat() {
    for b in /sys/class/power_supply/BAT* /sys/class/power_supply/BATT* \
              /sys/class/power_supply/CMB*; do
        [[ -d "$b" ]] && echo "$b" && return
    done
}

ac_online() {
    for ac in /sys/class/power_supply/AC* /sys/class/power_supply/ADP* \
               /sys/class/power_supply/ACAD*; do
        [[ -f "$ac/online" ]] && [[ $(cat "$ac/online") == "1" ]] && return 0
    done
    return 1
}

inhibit_charging() {
    # Works on many laptops via /sys charging_enabled (ASUS, some others)
    local bat="$1"
    for ctrl in "$bat/charging_enabled" \
                /sys/bus/platform/drivers/battery/*/charging_enabled; do
        [[ -w "$ctrl" ]] && echo 0 > "$ctrl" && return 0
    done
    # TLP fallback
    command -v tlp >/dev/null && tlp chargeonce 1 2>/dev/null && return 0
    return 1
}

allow_charging() {
    local bat="$1"
    for ctrl in "$bat/charging_enabled" \
                /sys/bus/platform/drivers/battery/*/charging_enabled; do
        [[ -w "$ctrl" ]] && echo 1 > "$ctrl" && return 0
    done
    command -v tlp >/dev/null && tlp chargeonce 0 2>/dev/null && return 0
    return 1
}

BAT=$(find_bat) || { log "ERROR: no battery"; exit 1; }
log "Started. Battery: $BAT  range: ${START_THRESHOLD}%–${STOP_THRESHOLD}%"

charging_inhibited=false

while true; do
    CAP=$(cat "$BAT/capacity" 2>/dev/null || echo 50)
    
    if ac_online; then
        if [[ "$CAP" -ge "$STOP_THRESHOLD" ]] && ! $charging_inhibited; then
            if inhibit_charging "$BAT"; then
                log "AC: capacity ${CAP}% ≥ ${STOP_THRESHOLD}% – inhibited charging"
                charging_inhibited=true
            fi
        elif [[ "$CAP" -lt "$START_THRESHOLD" ]] && $charging_inhibited; then
            if allow_charging "$BAT"; then
                log "AC: capacity ${CAP}% < ${START_THRESHOLD}% – resumed charging"
                charging_inhibited=false
            fi
        fi
    else
        # Not on AC – reset flag
        charging_inhibited=false
    fi

    sleep "$POLL"
done
DAEMON
    chmod +x /usr/local/bin/battery-guardian

    # systemd unit
    cat > /etc/systemd/system/battery-guardian.service <<EOF
[Unit]
Description=Battery Guardian – keep charge ${START_THRESHOLD}%–${STOP_THRESHOLD}%
After=multi-user.target

[Service]
Type=simple
ExecStart=/usr/local/bin/battery-guardian
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now battery-guardian
    info "Polling service installed and started (battery-guardian.service)"
    info "Logs: journalctl -t battery-guardian -f"
}

# ── 6. Check for TLP (optional enhancement) ───────────────────
maybe_configure_tlp() {
    if ! command -v tlp &>/dev/null; then
        warn "TLP not installed. For better power management consider: apt install tlp"
        return
    fi
    local cfg=/etc/tlp.conf
    [[ -f "$cfg" ]] || return
    sed -i "s/^#*START_CHARGE_THRESH_BAT0=.*/START_CHARGE_THRESH_BAT0=${START_THRESHOLD}/" "$cfg"
    sed -i "s/^#*STOP_CHARGE_THRESH_BAT0=.*/STOP_CHARGE_THRESH_BAT0=${STOP_THRESHOLD}/"  "$cfg"
    tlp start &>/dev/null || true
    info "TLP thresholds updated in $cfg"
}

# ── Main ──────────────────────────────────────────────────────
if $NATIVE; then
    apply_native
    install_udev_rule
else
    maybe_configure_tlp
    install_polling_service
fi

echo ""
info "Battery Guardian installed successfully!"
echo -e "   Battery : ${YELLOW}${BAT_NAME}${NC}"
echo -e "   Range   : ${YELLOW}${START_THRESHOLD}% – ${STOP_THRESHOLD}%${NC}"
echo -e "   Method  : ${YELLOW}$( $NATIVE && echo 'native kernel thresholds (udev)' || echo 'polling service' )${NC}"
echo ""
echo "── Useful commands ──────────────────────────────────────"
echo "  Check current level : cat /sys/class/power_supply/${BAT_NAME}/capacity"
echo "  Service status      : systemctl status battery-guardian"
echo "  Live logs           : journalctl -t battery-guardian -f"
echo "  Remove everything   : sudo bash uninstall.sh"
echo "─────────────────────────────────────────────────────────"

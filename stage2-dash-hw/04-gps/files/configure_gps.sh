#!/bin/bash
# Configure u-blox MAX-M10S for track car lap timing / datalogging
#
# The receiver has no backup battery, so it can be found in either of two states:
#   - factory defaults after a real power-up (9600 baud / 1 Hz / Portable / full NMEA)
#   - whatever it was last set to, if only the Pi rebooted (soft reboot keeps it powered)
# plus anything in between (a run killed half way, an older version of this script).
#
# So nothing is assumed about the starting state: find the baud rate the receiver is
# actually using, apply the complete configuration (setting a key to the value it already
# has is a no-op), then check the result -- both by reading every key back and by watching
# the receiver's actual output for a few seconds.
#
# Settings are written to RAM and BBR (layer 3). RAM is what the receiver runs; BBR is
# cheap insurance for a receiver reset that doesn't fully remove power (a brownout during
# cranking, say), after which it reloads from BBR rather than factory defaults.
#
# Output is UBX only. Full NMEA at 10 Hz with four constellations (GSV/GSA scale with the
# satellite count) overruns 115200 baud once ~27+ satellites are tracked, which showed up
# in race logs as dropped fixes and 0.4-1.4 s of extra latency (cm5-dash-app docs/gps_findings.md).
# NAV-PVT is ~100 bytes per epoch regardless of satellite count; at 20 Hz the whole output
# is ~2.6 kB/s, about a fifth of the link.
#
# Constellations: GPS + Galileo, plus SBAS (WAAS/EGNOS) corrections. Both GPS and Galileo
# are rated 1.5 m CEP, and dropping GLONASS/BeiDou is what allows 20 Hz. Changing
# CFG-SIGNAL-* restarts the receiver's GNSS subsystem, so those keys are only written to
# RAM when the running values differ (a soft reboot finds them already set); otherwise
# they're written to BBR only, which doesn't touch the running configuration.
#
# Navigation rate: the datasheet maximum for GPS + Galileo (MAX-M10S data sheet
# UBX-20035208 R08, Table 1): 10 Hz by default, 20 Hz in "high performance mode". The
# script asks the receiver whether high performance mode is enabled (the integration
# manual's verification sequence) and picks the rate from that.
#
# It deliberately does NOT probe for the fastest rate that seems to work. Per the
# integration manual (UBX-20053088 R05, section 2.1.7), rates above the datasheet figure
# "may result in a reduced fix rate if a very large number of satellites is tracked". At
# boot, after a cold start, few satellites are tracked yet, so a short output check would
# pass a rate that then degrades as satellites are acquired. That's exactly what the race
# logs showed with the old 10 Hz / 4-constellation setup, whose datasheet maximum is 3-4 Hz.
#
# High performance mode is a ONE-TIME, IRREVERSIBLE write to the module's OTP memory. This
# script never does it; that's gps_enable_high_performance.py. Once it has been done, this
# script picks up 20 Hz by itself.
#
# Requirements:
#   - gpsd and gpsd.socket must be stopped before running (configure-gps.service is
#     ordered before gpsd.service for this)
#   - pyserial installed (apt install python3-serial)
#   - user must have r/w access to the serial device
#   - gpsd should run in passive/read-only mode, or it may re-enable messages of its own
#
# Usage:
#   sudo systemctl stop gpsd gpsd.socket
#   configure_gps.sh [DEVICE]          (installed in /usr/local/sbin)
#   sudo systemctl start gpsd gpsd.socket
#
# Settings applied (RAM + BBR):
#   CFG-UART1-BAUDRATE               115200
#   CFG-UART1OUTPROT-NMEA            0       (no NMEA on UART1)
#   CFG-UART1OUTPROT-UBX             1
#   CFG-MSGOUT-UBX_NAV_PVT_UART1     1       (every epoch: position, velocity, time)
#   CFG-MSGOUT-UBX_NAV_EOE_UART1     1       (every epoch: end-of-epoch marker for gpsd)
#   CFG-MSGOUT-UBX_NAV_SAT_UART1     ~1 Hz   (satellite list; the value is in epochs, so it
#                                             is set to match the chosen rate)
#   CFG-MSGOUT-UBX_NAV_{SIG,POSECEF,VELECEF,DOP,TIMEGPS,TIMELS}_UART1   0
#                                            (what gpsd's u-blox driver enables when it isn't
#                                             passive; seen left over at 10 Hz, ~3.6 kB/s)
#   CFG-SIGNAL-GPS_ENA / _L1CA_ENA   1
#   CFG-SIGNAL-GAL_ENA / _E1_ENA     1
#   CFG-SIGNAL-SBAS_ENA / _L1CA_ENA  1       (WAAS/EGNOS)
#   CFG-SIGNAL-GLO_ENA               0
#   CFG-SIGNAL-BDS_ENA               0
#   CFG-NAVSPG-DYNMODEL              4       (Automotive)
#   CFG-RATE-NAV                     1       (1 solution per measurement epoch)
#   CFG-RATE-MEAS                    50 ms (20 Hz) with high performance mode, else 100 ms (10 Hz)
#
# QZSS is left at its default: it shares GPS's L1 band and isn't visible from North America.

set -euo pipefail

DEVICE="${1:-/dev/ttyAMA4}"
TARGET_BAUD=115200
PROT="34.10"
LAYER=3   # RAM (bit 0) | BBR (bit 1)
LAYER_BBR=2
BAUD=""   # set by detect_baud_and_slow_down

# Datasheet maximum navigation rates for the constellations set below (GPS + Galileo).
# Change these together with SIGNAL_CONFIG.
HIGH_PERF_RATE_MEAS=50  # 20 Hz, needs high performance mode (OTP)
DEFAULT_RATE_MEAS=100   # 10 Hz

# Probed in this order. The target comes first because it's what a soft reboot leaves;
# 9600 is factory default; the rest cover rates an earlier configuration might have used.
CANDIDATE_BAUDS=("$TARGET_BAUD")
for b in 9600 38400 57600 115200 230400 460800 921600; do
    [[ "$b" == "$TARGET_BAUD" ]] || CANDIDATE_BAUDS+=("$b")
done

# Output protocol and messages. Applied first, so the NMEA flood stops before the
# remaining VALSETs need their ACKs read back. The NAV-SAT divider is set with the rate.
OUTPUT_CONFIG=(
    "CFG-UART1OUTPROT-NMEA 0"
    "CFG-UART1OUTPROT-UBX 1"
    "CFG-MSGOUT-UBX_NAV_PVT_UART1 1"
    "CFG-MSGOUT-UBX_NAV_EOE_UART1 1"
)

# Messages to switch off: the set gpsd's u-blox driver enables when it isn't running passive
# (-p). The receiver keeps them across a soft reboot, and they were found running at 10 Hz,
# NAV-SIG alone at ~2.5 kB/s. They're applied like everything else but not read back one by
# one -- each ubxtool round trip costs ~2 s -- since check_output reports any message on the
# port that isn't NAV-PVT, NAV-EOE or NAV-SAT.
DISABLE_CONFIG=(
    "CFG-MSGOUT-UBX_NAV_SIG_UART1 0"
    "CFG-MSGOUT-UBX_NAV_POSECEF_UART1 0"
    "CFG-MSGOUT-UBX_NAV_VELECEF_UART1 0"
    "CFG-MSGOUT-UBX_NAV_DOP_UART1 0"
    "CFG-MSGOUT-UBX_NAV_TIMEGPS_UART1 0"
    "CFG-MSGOUT-UBX_NAV_TIMELS_UART1 0"
)

# Constellation selection. Order matters when it's applied to a running receiver: GPS is
# made sure of first, then the unwanted constellations are dropped, then Galileo is added,
# so no intermediate state has zero constellations or more than the receiver allows.
SIGNAL_CONFIG=(
    "CFG-SIGNAL-GPS_ENA 1"
    "CFG-SIGNAL-GPS_L1CA_ENA 1"
    "CFG-SIGNAL-GLO_ENA 0"
    "CFG-SIGNAL-BDS_ENA 0"
    "CFG-SIGNAL-GAL_ENA 1"
    "CFG-SIGNAL-GAL_E1_ENA 1"
    "CFG-SIGNAL-SBAS_ENA 1"
    "CFG-SIGNAL-SBAS_L1CA_ENA 1"
)

# Navigation settings. CFG-RATE-MEAS is handled separately and last: the receiver is held
# at 1 Hz while being configured and jumps to full rate the moment that VALSET is ACKed.
NAV_CONFIG=(
    "CFG-NAVSPG-DYNMODEL 4"
    "CFG-RATE-NAV 1"
)

die() { echo "ERROR: $*" >&2; exit 1; }

[[ -e "$DEVICE" ]] || die "device $DEVICE not found"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Flush the kernel serial input buffer using pyserial.
# Prevents stale nav messages from burying ACK responses.
flush_serial() {
    python3 -c "
import serial
with serial.Serial('$DEVICE', $1, timeout=0) as s:
    s.reset_input_buffer()
" 2>/dev/null || true
}

ubx() { ubxtool -f "$DEVICE" -s "$BAUD" -P "$PROT" "$@"; }

# Send a VALSET, flush first. Returns 0 on ACK, 1 otherwise; prints the outcome.
try_set() {
    local label="$1"; shift
    local out
    flush_serial "$BAUD"
    out=$(ubx "$@" 2>&1) || true
    if [[ "$out" == *"UBX-ACK-ACK"* ]]; then
        echo "  OK  $label"
        return 0
    fi
    echo "  FAIL $label"
    echo "$out" | grep -E "ACK|NAK|ERROR" >&2 || true
    return 1
}

# Apply one "KEY VALUE" pair to the given layer (default RAM + BBR), or die.
apply() {
    local key="${1% *}" val="${1#* }" layer="${2:-$LAYER}"
    try_set "$key = $val" -z "$key,$val,$layer" || die "VALSET rejected for: $key = $val"
}

# ubxtool prints booleans either as 0/1 or as False/True depending on version.
normalize() {
    case "$1" in
        True|true) echo 1 ;;
        False|false) echo 0 ;;
        *) echo "$1" ;;
    esac
}

# Read a key's value from the RAM layer (what the receiver is running).
get_ram() {
    local key="$1" out
    flush_serial "$BAUD"
    out=$(ubx -g "$key" 2>&1) || true
    normalize "$(echo "$out" | awk "/item $key/{print \$NF; exit}")"
}

# ---------------------------------------------------------------------------
# Baud rate detection -- also slows the device to 1 Hz (RAM only) so subsequent
# config reads/writes aren't drowned by nav message floods. A VALSET is used as
# the probe because only the right baud rate gets an ACK back.
# ---------------------------------------------------------------------------
detect_baud_and_slow_down() {
    local baud out
    for baud in "${CANDIDATE_BAUDS[@]}"; do
        flush_serial "$baud"
        out=$(ubxtool -f "$DEVICE" -s "$baud" -P "$PROT" -z CFG-RATE-MEAS,1000,1 2>&1) || true
        if [[ "$out" == *"UBX-ACK-ACK"* ]]; then
            BAUD="$baud"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# Baud rate change. The M10S sends the VALSET ACK at the NEW baud rate, so we
# can't look for it at the old one. Instead: send the VALSET, then verify by
# reconnecting at the new rate.
# ---------------------------------------------------------------------------
change_baud() {
    local to="$1" out
    flush_serial "$BAUD"
    ubxtool -f "$DEVICE" -s "$BAUD" -P "$PROT" \
        -z "CFG-UART1-BAUDRATE,$to,$LAYER" > /dev/null 2>&1 || true
    sleep 0.2
    flush_serial "$to"
    out=$(ubxtool -f "$DEVICE" -s "$to" -P "$PROT" -p MON-VER 2>&1) || true
    if [[ "$out" == *"swVersion"* ]]; then
        echo "  OK  CFG-UART1-BAUDRATE = $to (was $BAUD)"
        BAUD="$to"
    else
        die "baud change $BAUD -> $to failed -- device not responding at $to"
    fi
}

# Constellations: write to RAM only if the running values differ, since a change restarts
# the GNSS subsystem. Always write BBR, which doesn't affect the running configuration.
apply_signals() {
    local item key val cur changed=false
    for item in "${SIGNAL_CONFIG[@]}"; do
        key="${item% *}"; val="${item#* }"
        cur="$(get_ram "$key")"
        if [[ "$cur" != "$val" ]]; then
            echo "  $key is $cur in RAM, want $val"
            changed=true
        fi
    done

    if $changed; then
        echo "  Constellations differ -- applying to RAM + BBR (receiver restarts GNSS)"
        for item in "${SIGNAL_CONFIG[@]}"; do apply "$item" "$LAYER"; done
        sleep 2   # let the GNSS restart settle before the next VALSETs
    else
        echo "  Constellations already set in RAM -- writing BBR only"
        for item in "${SIGNAL_CONFIG[@]}"; do apply "$item" "$LAYER_BBR"; done
    fi
}

# Read a key back and compare its RAM and BBR values against what we set.
verify() {
    local key="$1" expect="$2" out vals ram bbr status="OK"
    flush_serial "$BAUD"
    out=$(ubx -g "$key" 2>&1) || true
    mapfile -t vals < <(echo "$out" | awk "/item $key/{print \$NF}")
    ram="$(normalize "${vals[0]:-?}")"
    bbr="$(normalize "${vals[1]:-?}")"
    [[ "$ram" == "$expect" && "$bbr" == "$expect" ]] || status="MISMATCH"
    printf "  %-35s RAM=%-8s BBR=%-8s [%s]\n" "$key" "$ram" "$bbr" "$status"
    [[ "$status" == "OK" ]]
}

# Watch the receiver's real output for a few seconds. NAV-PVT is sent every epoch, fix or
# not, so its count gives the actual navigation rate. Any other UBX message than NAV-PVT,
# NAV-EOE and NAV-SAT is reported as a warning (it doesn't change the exit status): that's
# how DISABLE_CONFIG is checked, and it also catches anything left over that isn't in it.
#   exit 0: UBX only, NAV-PVT at >= the given rate
#   exit 1: NMEA present or no NAV-PVT at all (configuration problem)
#   exit 2: UBX only, but NAV-PVT slower than the given rate
check_output() {
    python3 - "$DEVICE" "$BAUD" "$1" <<'PYEOF'
import collections
import re
import sys
import time

import serial

dev, baud, min_rate, seconds = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), 2.0
with serial.Serial(dev, baud, timeout=0.1) as s:
    s.reset_input_buffer()
    buf = bytearray()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        buf += s.read(4096)

# Count UBX frames by (class, id), only those with a valid checksum.
frames = collections.Counter()
i = 0
while (i := buf.find(b"\xb5\x62", i)) >= 0 and i + 8 <= len(buf):
    n = buf[i + 4] | buf[i + 5] << 8
    a = b = 0
    for x in buf[i + 2:i + 6 + n]:
        a = (a + x) & 0xFF
        b = (b + a) & 0xFF
    if buf[i + 6 + n:i + 8 + n] == bytes([a, b]):
        frames[(buf[i + 2], buf[i + 3])] += 1
        i += 8 + n
    else:
        i += 2

EXPECTED = {(0x01, 0x07), (0x01, 0x61), (0x01, 0x35), (0x05, 0x00), (0x05, 0x01)}  # PVT EOE SAT ACK
pvt = frames[(0x01, 0x07)]
nmea = len(re.findall(rb"\$G[A-Z]{4},", buf))  # $GPGGA, $GNRMC, ...
rate = pvt / seconds
print(f"  NAV-PVT {pvt} in {seconds:.0f} s ({rate:.1f} Hz, want >= {min_rate:.0f}), "
      f"NMEA sentences {nmea}, {len(buf) / seconds:.0f} bytes/s")
unexpected = {k: v for k, v in frames.items() if k not in EXPECTED}
if unexpected:
    listed = ", ".join(f"0x{c:02x} 0x{m:02x} x{v}" for (c, m), v in sorted(unexpected.items()))
    print(f"  WARNING: unexpected UBX messages (class id xcount): {listed}")
if nmea or not pvt:
    print("  [UNEXPECTED OUTPUT]")
    sys.exit(1)
if rate < min_rate:
    print("  [RATE TOO LOW]")
    sys.exit(2)
print("  [OK]")
PYEOF
}

# Is high performance mode (the higher CPU clock) enabled? Uses the verification sequence
# from the integration manual (UBX-20053088 R05, section 2.1.7, step 5): a UBX-CFG-VALGET
# poll whose exact expected response means the setting is present.
high_perf_enabled() {
    python3 - "$DEVICE" "$BAUD" <<'PYEOF'
import sys
import time

import serial

POLL = bytes.fromhex(
    "B5 62 06 8B 14 00 00 04 00 00 01 00 A4 40 03 00 A4 40 05 00 A4 40 0A 00 A4 40 4C 15")
EXPECTED = bytes.fromhex(
    "B5 62 06 8B 24 00 01 04 00 00 01 00 A4 40 00 B0 71 0B 03 00 A4 40 00 B0 71 0B 05 00 A4"
    " 40 00 B0 71 0B 0A 00 A4 40 00 D8 B8 05 76 81")

with serial.Serial(sys.argv[1], int(sys.argv[2]), timeout=0.1) as s:
    s.reset_input_buffer()
    s.write(POLL)
    buf = bytearray()
    end = time.monotonic() + 1.5
    while time.monotonic() < end and EXPECTED not in buf:
        buf += s.read(4096)
sys.exit(0 if EXPECTED in buf else 1)
PYEOF
}

# ---------------------------------------------------------------------------
echo "Detecting baud rate on $DEVICE ..."
detect_baud_and_slow_down \
    || die "no ACK at any of ${CANDIDATE_BAUDS[*]} -- is gpsd stopped?"
echo "Connected at ${BAUD} bps (device now at 1 Hz)"

# ---------------------------------------------------------------------------
echo ""
echo "Applying configuration (layer $LAYER = RAM + BBR) ..."

for item in "${OUTPUT_CONFIG[@]}" "${DISABLE_CONFIG[@]}"; do apply "$item"; done

if [[ "$BAUD" == "$TARGET_BAUD" ]]; then
    # Already at the target rate: still set it, so BBR holds it too.
    apply "CFG-UART1-BAUDRATE $TARGET_BAUD"
else
    change_baud "$TARGET_BAUD"
fi

apply_signals

for item in "${NAV_CONFIG[@]}"; do apply "$item"; done

# Rate last -- the device jumps to the new rate immediately on ACK. Use the datasheet
# maximum for whether high performance mode is enabled, then confirm the receiver delivers
# it. (A delivered rate only means "not overloaded right now": see the header for why the
# script doesn't go above the datasheet figure even if it looks fine at boot.)
ok=true
echo ""
echo "Checking for high performance mode ..."
if high_perf_enabled; then
    echo "  Enabled (higher CPU clock)"
    rate_meas=$HIGH_PERF_RATE_MEAS
else
    echo "  Not enabled (see gps_enable_high_performance.py)"
    rate_meas=$DEFAULT_RATE_MEAS
fi

set_rate() {
    # NAV-SAT once a second at the chosen rate (its setting counts epochs).
    sat_divider=$(( (1000 + rate_meas / 2) / rate_meas ))
    rate_hz=$(awk "BEGIN { printf \"%.1f\", 1000 / $rate_meas }")
    echo ""
    echo "Setting $rate_hz Hz ..."
    apply "CFG-MSGOUT-UBX_NAV_SAT_UART1 $sat_divider"
    apply "CFG-RATE-MEAS $rate_meas"
    sleep 1
    check_output "$(awk "BEGIN { printf \"%.1f\", 0.9 * 1000 / $rate_meas }")"
}

rc=0; set_rate || rc=$?
if [[ $rc == 2 && $rate_meas != "$DEFAULT_RATE_MEAS" ]]; then
    echo ""
    echo "WARNING: high performance mode is enabled but $rate_hz Hz isn't being delivered;"
    echo "         dropping to the default rate."
    rate_meas=$DEFAULT_RATE_MEAS
    rc=0; set_rate || rc=$?
fi
[[ $rc == 0 ]] || ok=false

# ---------------------------------------------------------------------------
echo ""
echo "Verifying settings ..."

verify CFG-UART1-BAUDRATE "$TARGET_BAUD" || ok=false
for item in "${OUTPUT_CONFIG[@]}" "${SIGNAL_CONFIG[@]}" "${NAV_CONFIG[@]}" \
            "CFG-MSGOUT-UBX_NAV_SAT_UART1 $sat_divider" "CFG-RATE-MEAS $rate_meas"; do
    verify "${item% *}" "${item#* }" || ok=false
done

echo ""
if ! $ok; then
    echo "One or more checks failed." >&2
    exit 1
fi
echo "Configuration complete at $rate_hz Hz. Restart gpsd to resume normal operation."
if (( rate_meas > HIGH_PERF_RATE_MEAS )); then
    echo "(GPS + Galileo reaches 20 Hz only in high performance mode -- a one-time OTP write"
    echo " this script doesn't do; see gps_enable_high_performance.py.)"
fi

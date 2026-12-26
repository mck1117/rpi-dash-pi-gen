#!/usr/bin/env python3
"""Configure the u-blox MAX-M10S for track car lap timing / datalogging.

Runs before every gpsd start (configure-gps.service, which gpsd.service's drop-in pulls in
first). One process holding the port open and talking UBX directly: a few seconds plus a 2 s
check of the output.

The receiver has no backup battery, so it can be found in either of two states:
  - factory defaults after a real power-up (9600 baud / 1 Hz / Portable / full NMEA)
  - whatever it was last set to, if only the Pi rebooted (soft reboot keeps it powered)
plus anything in between (a run killed half way, an older version of this script).

So nothing is assumed about the starting state: find the baud rate the receiver is actually
using, apply the complete configuration (setting a key to the value it already has is a
no-op), then check the result -- both by reading every key back and by watching the
receiver's actual output for a couple of seconds.

Settings are written to RAM and BBR (layer 3). RAM is what the receiver runs; BBR is cheap
insurance for a receiver reset that doesn't fully remove power (a brownout during cranking,
say), after which it reloads from BBR rather than factory defaults.

Output is UBX only. Full NMEA at 10 Hz with four constellations (GSV/GSA scale with the
satellite count) overruns 115200 baud once ~27+ satellites are tracked, which showed up in
race logs as dropped fixes and 0.4-1.4 s of extra latency (cm5-dash-app docs/gps_findings.md).
NAV-PVT is ~100 bytes per epoch regardless of satellite count; at 20 Hz the whole output is
~2.6 kB/s, about a fifth of the link.

Every other UBX message on UART1 is switched off, in RAM and BBR. gpsd's u-blox driver turns
on NAV-SIG, NAV-POSECEF, NAV-VELECEF, NAV-DOP, NAV-TIMEGPS and NAV-TIMELS when it isn't
passive, and the receiver keeps them across a soft reboot (seen at 10 Hz, NAV-SIG alone
~2.5 kB/s). Rather than a fixed list, the script reads the receiver's whole CFG-MSGOUT group
and zeroes whatever UBX message is on. The per-sentence NMEA settings are left at their
factory values: NMEA output is off as a whole, and turning it back on for debugging then
gives normal NMEA straight away.

Constellations: GPS + Galileo, plus SBAS (WAAS/EGNOS) corrections. Both GPS and Galileo are
rated 1.5 m CEP, and dropping GLONASS/BeiDou is what allows 20 Hz. Changing CFG-SIGNAL-*
restarts the receiver's GNSS subsystem, so those keys are only written to RAM when the
running values differ (a soft reboot finds them already set), all in one VALSET so there's
no in-between state; otherwise they're written to BBR only, which doesn't touch the running
configuration. QZSS is left at its default: it shares GPS's L1 band and isn't visible from
North America.

Navigation rate: the datasheet maximum for GPS + Galileo (MAX-M10S data sheet UBX-20035208
R08, Table 1): 10 Hz by default, 20 Hz in "high performance mode". The script asks the
receiver whether high performance mode is enabled (the integration manual's verification
sequence) and picks the rate from that.

It deliberately does NOT probe for the fastest rate that seems to work. Per the integration
manual (UBX-20053088 R05, section 2.1.7), rates above the datasheet figure "may result in a
reduced fix rate if a very large number of satellites is tracked". At boot, after a cold
start, few satellites are tracked yet, so a short output check would pass a rate that then
degrades as satellites are acquired. That's exactly what the race logs showed with the old
10 Hz / 4-constellation setup, whose datasheet maximum is 3-4 Hz.

High performance mode is a ONE-TIME, IRREVERSIBLE write to the module's OTP memory. This
script never does it (it sends no UBX-CFG-OTP); that's gps_enable_high_performance.py. Once
it has been done, this script picks up 20 Hz by itself.

Exit status is non-zero if a setting is rejected or doesn't read back, if there's NMEA, or if
no NAV-PVT arrives. A rate fallback or unexpected UBX messages are warnings only. gpsd starts
either way (its drop-in uses Wants=).

Requirements:
  - gpsd and gpsd.socket stopped (configure-gps.service is ordered before gpsd.service)
  - pyserial (apt install python3-serial), and ubx_common.py next to this script
  - read/write access to the serial device
  - gpsd in passive mode (-p), or it may re-enable messages of its own

Usage:
  sudo systemctl stop gpsd gpsd.socket
  configure_gps.py [DEVICE]          (installed in /usr/local/sbin)
  sudo systemctl start gpsd gpsd.socket

Settings applied (RAM + BBR):
  CFG-UART1-BAUDRATE               115200
  CFG-UART1OUTPROT-NMEA            0       (no NMEA on UART1)
  CFG-UART1OUTPROT-UBX             1
  CFG-MSGOUT-UBX_NAV_PVT_UART1     1       (every epoch: position, velocity, time)
  CFG-MSGOUT-UBX_NAV_EOE_UART1     1       (every epoch: end-of-epoch marker for gpsd)
  CFG-MSGOUT-UBX_NAV_SAT_UART1     ~1 Hz   (satellite list; the value is in epochs, so it is
                                            set to match the chosen rate)
  CFG-MSGOUT-UBX_*_UART1           0       (every other UBX message)
  CFG-SIGNAL-GPS_ENA / _L1CA_ENA   1
  CFG-SIGNAL-GAL_ENA / _E1_ENA     1
  CFG-SIGNAL-SBAS_ENA / _L1CA_ENA  1       (WAAS/EGNOS)
  CFG-SIGNAL-GLO_ENA               0
  CFG-SIGNAL-BDS_ENA               0
  CFG-NAVSPG-DYNMODEL              8       (Airborne <4g)
  CFG-RATE-NAV                     1       (1 solution per measurement epoch)
  CFG-RATE-MEAS                    50 ms (20 Hz) with high performance mode, else 100 ms (10 Hz)
"""

import argparse
import collections
import os
import re
import struct
import sys
import time

sys.dont_write_bytecode = True  # no __pycache__ in /usr/local/sbin
from ubx_common import (  # noqa: E402  (next to this script)
    CLS_CFG, ID_CFG_VALGET, ID_CFG_VALSET, ID_NAK, UbxPort, check_enabled, frame,
    is_ack_for, is_msg)

import serial  # noqa: E402  (ubx_common has already reported it if it's missing)

TARGET_BAUD = 115200
# Probed in this order. The target comes first because it's what a soft reboot leaves; 9600
# is factory default; the rest cover rates an earlier configuration might have used.
CANDIDATE_BAUDS = [TARGET_BAUD] + [b for b in (9600, 38400, 57600, 115200, 230400, 460800,
                                               921600) if b != TARGET_BAUD]

# Datasheet maximum navigation rates for the constellations in SIGNAL_CONFIG (GPS + Galileo).
# Change these together with SIGNAL_CONFIG.
HIGH_PERF_RATE_MEAS = 50  # 20 Hz, needs high performance mode (OTP)
DEFAULT_RATE_MEAS = 100   # 10 Hz

# VALSET layers are a bit mask; VALGET takes one layer as a number.
SET_RAM, SET_BBR = 0x01, 0x02
SET_BOTH = SET_RAM | SET_BBR
GET_RAM, GET_BBR = 0, 1

# Configuration keys (u-blox M10 SPG 5.10 interface description, UBX-21035062; the same IDs
# as gpsd's gps/ubx.py). A key ID's bits 28-30 give its value's size, so values are decoded
# from the ID alone (see value_size()).
KEYS = {
    "CFG-UART1-BAUDRATE": 0x40520001,
    "CFG-UART1OUTPROT-UBX": 0x10740001,
    "CFG-UART1OUTPROT-NMEA": 0x10740002,
    "CFG-MSGOUT-UBX_NAV_PVT_UART1": 0x20910007,
    "CFG-MSGOUT-UBX_NAV_SAT_UART1": 0x20910016,
    "CFG-MSGOUT-UBX_NAV_EOE_UART1": 0x20910160,
    "CFG-SIGNAL-GPS_ENA": 0x1031001F,
    "CFG-SIGNAL-GPS_L1CA_ENA": 0x10310001,
    "CFG-SIGNAL-SBAS_ENA": 0x10310020,
    "CFG-SIGNAL-SBAS_L1CA_ENA": 0x10310005,
    "CFG-SIGNAL-GAL_ENA": 0x10310021,
    "CFG-SIGNAL-GAL_E1_ENA": 0x10310007,
    "CFG-SIGNAL-BDS_ENA": 0x10310022,
    "CFG-SIGNAL-GLO_ENA": 0x10310025,
    "CFG-NAVSPG-DYNMODEL": 0x20110021,
    "CFG-RATE-MEAS": 0x30210001,
    "CFG-RATE-NAV": 0x30210002,
}

# CFG-MSGOUT group wildcard: VALGET returns every output-message key the firmware has.
MSGOUT_ALL = 0x2091FFFF

# Names of the UART1 output-message keys found on this receiver (MAX-M10S, SPG 5.10), for
# the log and to tell NMEA from UBX. On the M10 each message has three keys: I2C at n, UART1
# at n+1, SPI at n+4 (is_uart1()). The firmware has 99 messages; these are the ones gpsd's
# table names. Any other UART1 key found on, the script switches off and logs by number.
# (gpsd's table has NAV-TIMEQZSS's UART1 key as 0x20910388, which this firmware doesn't
# have; by the layout above it is 0x20910387, which gpsd calls _USB.)
MSGOUT_UART1 = {
    0x20910007: "UBX_NAV_PVT", 0x20910011: "UBX_NAV_ORB", 0x20910016: "UBX_NAV_SAT",
    0x2091001B: "UBX_NAV_STATUS", 0x20910025: "UBX_NAV_POSECEF", 0x2091002A: "UBX_NAV_POSLLH",
    0x20910039: "UBX_NAV_DOP", 0x2091003E: "UBX_NAV_VELECEF", 0x20910043: "UBX_NAV_VELNED",
    0x20910048: "UBX_NAV_TIMEGPS", 0x2091004D: "UBX_NAV_TIMEGLO", 0x20910052: "UBX_NAV_TIMEBDS",
    0x20910057: "UBX_NAV_TIMEGAL", 0x2091005C: "UBX_NAV_TIMEUTC", 0x20910061: "UBX_NAV_TIMELS",
    0x20910066: "UBX_NAV_CLOCK", 0x2091006B: "UBX_NAV_SBAS", 0x2091007A: "UBX_NAV_AOPSTATUS",
    0x2091007F: "UBX_NAV_ODO", 0x20910093: "UBX_TIM_VRFY", 0x20910160: "UBX_NAV_EOE",
    0x20910179: "UBX_TIM_TM2", 0x2091017E: "UBX_TIM_TP", 0x20910188: "UBX_MON_RXR",
    0x20910197: "UBX_MON_MSGPP", 0x2091019C: "UBX_MON_TXBUF", 0x209101A1: "UBX_MON_RXBUF",
    0x209101A6: "UBX_MON_IO", 0x209101B5: "UBX_MON_HW", 0x209101BA: "UBX_MON_HW2",
    0x20910205: "UBX_RXM_MEASX", 0x20910232: "UBX_RXM_SFRBX", 0x2091025F: "UBX_RXM_RLM",
    0x209102A5: "UBX_RXM_RAWX", 0x20910346: "UBX_NAV_SIG", 0x20910350: "UBX_MON_COMMS",
    0x20910355: "UBX_MON_HW3", 0x2091035A: "UBX_MON_RF", 0x20910387: "UBX_NAV_TIMEQZSS",
    0x2091038C: "UBX_MON_SPAN",
    0x209100A7: "NMEA_ID_DTM", 0x209100AC: "NMEA_ID_RMC", 0x209100B1: "NMEA_ID_VTG",
    0x209100B6: "NMEA_ID_GNS", 0x209100BB: "NMEA_ID_GGA", 0x209100C0: "NMEA_ID_GSA",
    0x209100C5: "NMEA_ID_GSV", 0x209100CA: "NMEA_ID_GLL", 0x209100CF: "NMEA_ID_GRS",
    0x209100D4: "NMEA_ID_GST", 0x209100D9: "NMEA_ID_ZDA", 0x209100DE: "NMEA_ID_GBS",
    0x209100E8: "NMEA_ID_VLW", 0x20910401: "NMEA_ID_RLM",
    0x209100ED: "PUBX_ID_POLYP", 0x209100F2: "PUBX_ID_POLYS", 0x209100F7: "PUBX_ID_POLYT",
}
NAMES = {v: k for k, v in KEYS.items()}
NAMES.update({k: f"CFG-MSGOUT-{v}_UART1" for k, v in MSGOUT_UART1.items()})

# Output messages kept on: everything else UBX on UART1 is switched off.
KEEP_MSGOUT = {KEYS["CFG-MSGOUT-UBX_NAV_PVT_UART1"], KEYS["CFG-MSGOUT-UBX_NAV_EOE_UART1"],
               KEYS["CFG-MSGOUT-UBX_NAV_SAT_UART1"]}

# Output protocol and messages. Applied first, so nothing but these is left to bury the
# replies to the rest. The NAV-SAT divider is set with the rate.
OUTPUT_CONFIG = [
    ("CFG-UART1OUTPROT-NMEA", 0),
    ("CFG-UART1OUTPROT-UBX", 1),
    ("CFG-MSGOUT-UBX_NAV_PVT_UART1", 1),
    ("CFG-MSGOUT-UBX_NAV_EOE_UART1", 1),
]

# Constellation selection, applied as one VALSET.
SIGNAL_CONFIG = [
    ("CFG-SIGNAL-GPS_ENA", 1),
    ("CFG-SIGNAL-GPS_L1CA_ENA", 1),
    ("CFG-SIGNAL-GLO_ENA", 0),
    ("CFG-SIGNAL-BDS_ENA", 0),
    ("CFG-SIGNAL-GAL_ENA", 1),
    ("CFG-SIGNAL-GAL_E1_ENA", 1),
    ("CFG-SIGNAL-SBAS_ENA", 1),
    ("CFG-SIGNAL-SBAS_L1CA_ENA", 1),
]

# Navigation settings. CFG-RATE-MEAS is handled separately and last: the receiver is held at
# 1 Hz while being configured and jumps to full rate the moment that VALSET is applied.
NAV_CONFIG = [
    ("CFG-NAVSPG-DYNMODEL", 8),
    ("CFG-RATE-NAV", 1),
]

REPLY_TIMEOUT = 1.0     # for a VALSET/VALGET reply at the working baud rate
SIGNAL_SETTLE = 2.0     # after a constellation change restarts the GNSS subsystem
OUTPUT_CHECK_SECS = 2.0


class Failed(Exception):
    """A step that can't continue; the message is the reason."""


def value_size(key: int) -> int:
    return {1: 1, 2: 1, 3: 2, 4: 4, 5: 8}[(key >> 28) & 7]


def name(key: int) -> str:
    return NAMES.get(key, f"CFG-MSGOUT-{key:#010x}")


def is_uart1(key: int, keys: set) -> bool:
    """An output-message key is UART1's if its message's I2C (n-1) and SPI (n+3) keys exist."""
    return key - 1 in keys and key + 3 in keys


def is_nmea(key: int) -> bool:
    return MSGOUT_UART1.get(key, "").startswith(("NMEA_", "PUBX_"))


# --- VALSET / VALGET ----------------------------------------------------------------------

def valset(port: UbxPort, items: list, layers: int, timeout: float = REPLY_TIMEOUT):
    """Send one UBX-CFG-VALSET of (key, value) pairs. Return "ACK", "NAK" or None (no reply)."""
    assert 0 < len(items) <= 64
    payload = struct.pack("<BBH", 0, layers, 0)
    for key, value in items:
        payload += struct.pack("<L", key) + int(value).to_bytes(value_size(key), "little")
    port.send(frame(CLS_CFG, ID_CFG_VALSET, payload))
    for f in port.frames(timeout):
        if is_ack_for(f, CLS_CFG, ID_CFG_VALSET):
            return "ACK"
        if is_ack_for(f, CLS_CFG, ID_CFG_VALSET, ID_NAK):
            return "NAK"
    return None


def valget(port: UbxPort, layer: int, keys: list, position: int = 0):
    """One UBX-CFG-VALGET. Return [(key, value)], or None if it's NAKed or unanswered.

    The receiver leaves out keys that aren't stored in the layer asked for (BBR holds only
    what has been written to it)."""
    assert 0 < len(keys) <= 64
    payload = struct.pack("<BBH", 0, layer, position) + b"".join(struct.pack("<L", k) for k in keys)
    port.send(frame(CLS_CFG, ID_CFG_VALGET, payload))
    items = None
    for f in port.frames(REPLY_TIMEOUT):
        if is_msg(f, CLS_CFG, ID_CFG_VALGET):
            p, i, items = f[6:-2], 4, []
            while i + 4 <= len(p):
                key = struct.unpack_from("<L", p, i)[0]
                size = value_size(key)
                items.append((key, int.from_bytes(p[i + 4:i + 4 + size], "little")))
                i += 4 + size
        elif is_ack_for(f, CLS_CFG, ID_CFG_VALGET):
            if items is not None:
                return items
        elif is_ack_for(f, CLS_CFG, ID_CFG_VALGET, ID_NAK):
            return None
    return items


def valget_all(port: UbxPort, layer: int, wildcard: int) -> dict:
    """Every key matching a group wildcard, paging through replies of up to 64 keys."""
    result = {}
    while True:
        items = valget(port, layer, [wildcard], position=len(result))
        if items is None:
            raise Failed(f"no reply to VALGET {wildcard:#010x} (layer {layer})")
        result.update(items)
        if len(items) < 64:
            return result


def apply(port: UbxPort, items: list, layers: int = SET_BOTH) -> None:
    """VALSET named (name, value) pairs in one message, logging each; raise if not ACKed."""
    result = valset(port, [(KEYS[n], v) for n, v in items], layers)
    for n, v in items:
        print(f"  {'OK ' if result == 'ACK' else 'FAIL'} {n} = {v}")
    if result != "ACK":
        raise Failed(f"VALSET {'rejected' if result else 'not answered'} for: "
                     + ", ".join(n for n, _ in items))


# --- Steps --------------------------------------------------------------------------------

def port_holders(device: str) -> list:
    """Other processes with the device open. Best effort: needs root to see everyone's."""
    target, holders = os.path.realpath(device), []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        if int(pid) == os.getpid():
            continue
        try:
            fds = os.listdir(f"/proc/{pid}/fd")
            if any(os.path.realpath(f"/proc/{pid}/fd/{fd}") == target for fd in fds):
                with open(f"/proc/{pid}/comm") as f:
                    holders.append(f"{f.read().strip()} (pid {pid})")
        except OSError:
            continue
    return holders


def detect_baud_and_quiet(port: UbxPort) -> int:
    """Find the receiver's baud rate, and slow it to 1 Hz with NMEA off (RAM only), so its
    output doesn't bury the replies to what follows.

    The VALSET doing that is the probe: only the right baud rate gets an ACK back. UBX output
    is switched on in the same message, in case an earlier configuration turned it off. At
    9600 with factory NMEA the ACK can queue behind up to a second of sentences, hence the
    longer wait at slow rates."""
    quiet = [(KEYS["CFG-RATE-MEAS"], 1000), (KEYS["CFG-UART1OUTPROT-NMEA"], 0),
             (KEYS["CFG-UART1OUTPROT-UBX"], 1)]
    for baud in CANDIDATE_BAUDS:
        port.set_baud(baud)
        result = valset(port, quiet, SET_RAM, timeout=max(0.4, 12000 / baud))
        if result == "ACK":
            return baud
        if result == "NAK":
            raise Failed(f"receiver at {baud} bps rejected the 1 Hz / NMEA-off VALSET")
    raise Failed(f"no ACK at any of {', '.join(map(str, CANDIDATE_BAUDS))} bps "
                 "-- is the receiver connected, and is gpsd stopped?")


def switch_off_leftovers(port: UbxPort) -> None:
    """Switch off every UBX message on UART1 but NAV-PVT, NAV-EOE and NAV-SAT, wherever it's
    on in RAM or stored in BBR. Usually there's nothing to do."""
    ram = valget_all(port, GET_RAM, MSGOUT_ALL)
    bbr = valget_all(port, GET_BBR, MSGOUT_ALL)
    leftovers = sorted(k for k in set(ram) | set(bbr)
                       if is_uart1(k, set(ram)) and k not in KEEP_MSGOUT and not is_nmea(k)
                       and (ram.get(k) or bbr.get(k)))
    if not leftovers:
        print("  No other UBX messages on UART1")
        return
    for i in range(0, len(leftovers), 64):
        chunk = leftovers[i:i + 64]
        result = valset(port, [(k, 0) for k in chunk], SET_BOTH)
        for k in chunk:
            print(f"  {'OK ' if result == 'ACK' else 'FAIL'} {name(k)} = 0 "
                  f"(was RAM={ram.get(k, '-')} BBR={bbr.get(k, '-')})")
        if result != "ACK":
            raise Failed("VALSET rejected for leftover output messages")


def set_baud(port: UbxPort, baud: int) -> None:
    """Set CFG-UART1-BAUDRATE. When it changes, the receiver ACKs at the NEW rate, so send,
    switch, then confirm with a poll at the new rate."""
    current = port.port.baudrate
    if current == baud:
        apply(port, [("CFG-UART1-BAUDRATE", baud)])  # still set it, so BBR holds it too
        return
    port.send(frame(CLS_CFG, ID_CFG_VALSET, struct.pack("<BBHL", 0, SET_BOTH, 0,
                                                        KEYS["CFG-UART1-BAUDRATE"])
                    + baud.to_bytes(4, "little")))
    time.sleep(0.1)  # let the VALSET go out at the old rate before switching
    port.set_baud(baud)
    time.sleep(0.1)
    items = valget(port, GET_RAM, [KEYS["CFG-UART1-BAUDRATE"]])
    if items != [(KEYS["CFG-UART1-BAUDRATE"], baud)]:
        raise Failed(f"baud change {current} -> {baud} failed -- no reply at {baud}")
    print(f"  OK  CFG-UART1-BAUDRATE = {baud} (was {current})")


def apply_signals(port: UbxPort) -> None:
    """Constellations: to RAM only if the running values differ, since a change restarts the
    GNSS subsystem (and throws away a hot start). BBR is always written; that doesn't affect
    the running configuration."""
    keys = [KEYS[n] for n, _ in SIGNAL_CONFIG]
    items = valget(port, GET_RAM, keys)
    if items is None:
        raise Failed("no reply to VALGET of CFG-SIGNAL-*")
    running = dict(items)
    changed = False
    for n, want in SIGNAL_CONFIG:
        cur = running.get(KEYS[n], "?")
        if cur != want:
            print(f"  {n} is {cur} in RAM, want {want}")
            changed = True
    if changed:
        print("  Constellations differ -- applying to RAM + BBR (receiver restarts GNSS)")
        apply(port, SIGNAL_CONFIG, SET_BOTH)
        time.sleep(SIGNAL_SETTLE)  # let the GNSS restart settle before the next VALSETs
    else:
        print("  Constellations already set in RAM -- writing BBR only")
        apply(port, SIGNAL_CONFIG, SET_BBR)


def check_output(port: UbxPort, min_rate: float) -> int:
    """Watch the receiver's real output. NAV-PVT is sent every epoch, fix or not, so its count
    gives the actual navigation rate. Any other UBX message than NAV-PVT, NAV-EOE and NAV-SAT
    is reported as a warning.
      0: UBX only, NAV-PVT at >= min_rate
      1: NMEA present or no NAV-PVT at all (configuration problem)
      2: UBX only, but NAV-PVT slower than min_rate"""
    s = port.port
    s.reset_input_buffer()
    buf = bytearray()
    end = time.monotonic() + OUTPUT_CHECK_SECS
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

    expected = {(0x01, 0x07), (0x01, 0x61), (0x01, 0x35), (0x05, 0x00), (0x05, 0x01)}
    pvt = frames[(0x01, 0x07)]
    nmea = len(re.findall(rb"\$G[A-Z]{4},", buf))  # $GPGGA, $GNRMC, ...
    rate = pvt / OUTPUT_CHECK_SECS
    print(f"  NAV-PVT {pvt} in {OUTPUT_CHECK_SECS:.0f} s ({rate:.1f} Hz, want >= {min_rate:.0f}), "
          f"NMEA sentences {nmea}, {len(buf) / OUTPUT_CHECK_SECS:.0f} bytes/s")
    unexpected = {k: v for k, v in frames.items() if k not in expected}
    if unexpected:
        listed = ", ".join(f"0x{c:02x} 0x{m:02x} x{v}" for (c, m), v in sorted(unexpected.items()))
        print(f"  WARNING: unexpected UBX messages (class id xcount): {listed}")
    if nmea or not pvt:
        print("  [UNEXPECTED OUTPUT]")
        return 1
    if rate < min_rate:
        print("  [RATE TOO LOW]")
        return 2
    print("  [OK]")
    return 0


def set_rate(port: UbxPort, rate_meas: int) -> int:
    """Set the measurement rate (and NAV-SAT to about once a second), then check the output."""
    sat_divider = (1000 + rate_meas // 2) // rate_meas
    print(f"\nSetting {1000 / rate_meas:.1f} Hz ...")
    apply(port, [("CFG-MSGOUT-UBX_NAV_SAT_UART1", sat_divider), ("CFG-RATE-MEAS", rate_meas)])
    time.sleep(1)
    return check_output(port, 0.9 * 1000 / rate_meas)


def verify(port: UbxPort, expected: list) -> bool:
    """Read every key back from RAM and BBR and compare; also check no other UBX message is on."""
    keys = [KEYS[n] for n, _ in expected]
    ram, bbr = valget(port, GET_RAM, keys), valget(port, GET_BBR, keys)
    if ram is None or bbr is None:
        print("  No reply to VALGET")
        return False
    ram, bbr = dict(ram), dict(bbr)
    ok = True
    for n, want in expected:
        r, b = ram.get(KEYS[n], "?"), bbr.get(KEYS[n], "?")
        status = "OK" if r == want and b == want else "MISMATCH"
        ok &= status == "OK"
        print(f"  {n:35s} RAM={r!s:8s} BBR={b!s:8s} [{status}]")

    ram_all = valget_all(port, GET_RAM, MSGOUT_ALL)
    bbr_all = valget_all(port, GET_BBR, MSGOUT_ALL)
    others = [k for k in sorted(set(ram_all) | set(bbr_all))
              if is_uart1(k, set(ram_all)) and k not in KEEP_MSGOUT and not is_nmea(k)
              and (ram_all.get(k) or bbr_all.get(k))]
    for k in others:
        print(f"  {name(k):35s} RAM={ram_all.get(k, '-')!s:8s} BBR={bbr_all.get(k, '-')!s:8s} "
              "[MISMATCH]")
    if not others:
        print(f"  {'other UBX output on UART1':35s} none{'':18s}[OK]")
    return ok and not others


def configure(device: str) -> bool:
    """Configure the receiver. True if every check passed; raises Failed if it can't go on."""
    if not os.path.exists(device):
        raise Failed(f"device {device} not found")
    holders = port_holders(device)
    if holders:
        raise Failed(f"{device} is in use by {', '.join(holders)} -- stop gpsd and gpsd.socket")
    try:
        port = UbxPort(device, TARGET_BAUD)
    except serial.SerialException as e:
        raise Failed(f"cannot open {device}: {e} (is gpsd stopped?)") from None

    try:
        print(f"Detecting baud rate on {device} ...")
        baud = detect_baud_and_quiet(port)
        print(f"Connected at {baud} bps (device now at 1 Hz, NMEA off)")

        print("\nApplying configuration (layer 3 = RAM + BBR) ...")
        apply(port, OUTPUT_CONFIG)
        switch_off_leftovers(port)
        set_baud(port, TARGET_BAUD)
        apply_signals(port)
        apply(port, NAV_CONFIG)

        # Rate last -- the device jumps to the new rate as soon as it's applied. Use the
        # datasheet maximum for whether high performance mode is enabled, then confirm the
        # receiver delivers it. (A delivered rate only means "not overloaded right now": see
        # the header for why this doesn't go above the datasheet figure even if it looks fine.)
        print("\nChecking for high performance mode ...")
        state = check_enabled(port)
        if state is True:
            print("  Enabled (higher CPU clock)")
            rate_meas = HIGH_PERF_RATE_MEAS
        else:
            print("  Not enabled (see gps_enable_high_performance.py)" if state is False else
                  "  WARNING: couldn't tell (no complete reply); assuming not enabled")
            rate_meas = DEFAULT_RATE_MEAS

        rc = set_rate(port, rate_meas)
        if rc == 2 and rate_meas != DEFAULT_RATE_MEAS:
            print(f"\nWARNING: high performance mode is enabled but {1000 / rate_meas:.1f} Hz "
                  "isn't being delivered;\n         dropping to the default rate.")
            rate_meas = DEFAULT_RATE_MEAS
            rc = set_rate(port, rate_meas)
        ok = rc == 0

        print("\nVerifying settings ...")
        sat_divider = (1000 + rate_meas // 2) // rate_meas
        ok &= verify(port, [("CFG-UART1-BAUDRATE", TARGET_BAUD), *OUTPUT_CONFIG,
                            *SIGNAL_CONFIG, *NAV_CONFIG,
                            ("CFG-MSGOUT-UBX_NAV_SAT_UART1", sat_divider),
                            ("CFG-RATE-MEAS", rate_meas)])
    finally:
        port.close()

    print()
    if not ok:
        print("One or more checks failed.", file=sys.stderr)
        return False
    print(f"Configuration complete at {1000 / rate_meas:.1f} Hz.")
    if rate_meas > HIGH_PERF_RATE_MEAS:
        print("(GPS + Galileo reaches 20 Hz only in high performance mode -- a one-time OTP "
              "write\n this script doesn't do; see gps_enable_high_performance.py.)")
    return True


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Configure the u-blox MAX-M10S (UBX output, GPS + Galileo + SBAS, rated "
                    "navigation rate). gpsd must be stopped.")
    parser.add_argument("device", nargs="?", default="/dev/gps-internal")
    args = parser.parse_args()

    # Under systemd stdout is a pipe, which Python block-buffers: the journal would get every
    # line at exit with the same timestamp, and nothing at all from a run killed on timeout.
    sys.stdout.reconfigure(line_buffering=True)
    sys.stderr.reconfigure(line_buffering=True)

    start = time.monotonic()
    try:
        ok = configure(args.device)
    except Failed as e:
        print(f"ERROR: {e}", file=sys.stderr)
        ok = False
    except serial.SerialException as e:
        print(f"ERROR: serial port: {e}", file=sys.stderr)
        ok = False
    print(f"({time.monotonic() - start:.1f} s)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

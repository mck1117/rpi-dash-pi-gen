#!/usr/bin/env python3
"""Enable u-blox M10 "high performance" navigation update rate by writing OTP memory.

THIS IS A ONE-TIME, IRREVERSIBLE CHANGE TO THE RECEIVER. It raises the receiver's CPU
clock, which lets GPS + Galileo run at 20 Hz instead of 10 Hz (GPS only: 25 Hz instead of
18 Hz), at a small cost in power. The setting lives in OTP (one-time programmable) memory,
so it survives power loss without a backup battery and is applied at every startup.

Source: u-blox MAX-M10S Integration manual, UBX-20053088 - R05, section 2.1.7 "High
performance navigation update rate configuration", Table 8, for MAX-M10S-00B-01 running
ROM SPG 5.10. The manual says: "Changes made in the OTP configuration are permanent and
cannot be reverted." The write uses 18 of the 64 bytes of OTP space.

Datasheet (UBX-20035208 - R08), max navigation update rate:
    GPS+GAL           default 10 Hz, high performance 20 Hz
    single GNSS       default 18 Hz, high performance 25 Hz

What this script does:
    default        Check only: find the baud rate, print UBX-MON-VER, report whether high
                   performance mode is already enabled. Writes nothing.
    --write        As above, then (after typed confirmation) write the Table 8 string,
                   expect two UBX-ACK-ACKs, hardware-reset the receiver so the new clock
                   applies, and verify with the manual's UBX-CFG-VALGET sequence.

It refuses to write unless the receiver reports firmware SPG 5.10, and does nothing if the
manual's verification sequence shows the setting is already present (writing it again
would only waste OTP space).

gpsd must be stopped first (it holds the port):
    sudo systemctl stop gpsd gpsd.socket
    gps_enable_high_performance.py [--device /dev/gps-internal] [--write]   (installed in /usr/local/sbin)
    sudo systemctl start gpsd gpsd.socket   # configure-gps.service runs first and will
                                            # find the higher rate by itself

Needs pyserial (apt install python3-serial).
"""

import argparse
import struct
import sys
import time

sys.dont_write_bytecode = True  # no __pycache__ in /usr/local/sbin
from ubx_common import (  # noqa: E402  (next to this script)
    CLS_CFG, CLS_MON, ID_CFG_OTP, ID_CFG_RST, ID_MON_VER, ID_NAK, VERIFY_ACK, VERIFY_POLL,
    VERIFY_RESPONSE, UbxPort, check_enabled, frame, is_ack_for, is_msg, split_frames)

import serial  # noqa: E402  (ubx_common has already reported it if it's missing)


# --- Byte sequences copied verbatim from the integration manual (R05, section 2.1.7) -------
# Their UBX checksums are re-checked at startup, so an accidental edit can't be sent.

# Table 8: two UBX-CFG-OTP (0x06 0x41) messages setting the high CPU clock.
OTP_HIGH_CLOCK = bytes.fromhex(
    "B5 62 06 41 10 00 03 00 04 1F 54 5E 79 BF 28 EF 12 05 FD FF FF FF 8F 0D"
    " B5 62 06 41 1C 00 04 01 A4 10 BD 34 F9 12 28 EF 12 05 05 00 A4 40 00 B0 71 0B 0A 00"
    " A4 40 00 D8 B8 05 DE AE"
)
# Step 3: the device answers with two of these.
OTP_ACK = bytes.fromhex("B5 62 05 01 02 00 06 41 4F 78")

# Step 5's verification sequence is in ubx_common.py (VERIFY_POLL, VERIFY_RESPONSE,
# VERIFY_ACK), which configure_gps.py uses too.

REQUIRED_FIRMWARE = "SPG 5.10"
EXPECTED_MODULE = "MAX-M10S"

# Probed in order: the rate configure_gps.py sets, factory default, then the rest.
CANDIDATE_BAUDS = [115200, 9600, 38400, 57600, 230400, 460800, 921600]



def self_check() -> None:
    """Make sure the sequences above are intact, well-formed UBX before anything is sent."""
    sequences = {
        "OTP_HIGH_CLOCK": (OTP_HIGH_CLOCK, 2),
        "OTP_ACK": (OTP_ACK, 1),
        "VERIFY_POLL": (VERIFY_POLL, 1),
        "VERIFY_RESPONSE": (VERIFY_RESPONSE, 1),
        "VERIFY_ACK": (VERIFY_ACK, 1),
    }
    for name, (data, count) in sequences.items():
        try:
            n = len(split_frames(data))
        except ValueError as e:
            sys.exit(f"internal error: {name} is corrupt ({e}); refusing to continue")
        if n != count:
            sys.exit(f"internal error: {name} has {n} frames, expected {count}")


# --- Receiver operations ----------------------------------------------------------------

def poll_mon_ver(port: UbxPort):
    """Return (swVersion, hwVersion, [extensions]) or None."""
    port.send(frame(CLS_MON, ID_MON_VER))
    f = port.wait_for(lambda f: is_msg(f, CLS_MON, ID_MON_VER), timeout=1.5)
    if f is None:
        return None
    payload = f[6:-2]
    text = lambda b: b.split(b"\0", 1)[0].decode("ascii", "replace")  # noqa: E731
    sw, hw = text(payload[0:30]), text(payload[30:40])
    ext = [text(payload[i:i + 30]) for i in range(40, len(payload), 30)]
    return sw, hw, ext


def connect(device: str):
    """Find the baud rate by polling UBX-MON-VER at each candidate rate."""
    for baud in CANDIDATE_BAUDS:
        try:
            port = UbxPort(device, baud)
        except serial.SerialException as e:
            sys.exit(f"cannot open {device}: {e} (is gpsd stopped?)")
        ver = poll_mon_ver(port)
        if ver is not None:
            return port, baud, ver
        port.close()
    return None, None, None


def hardware_reset(port: UbxPort) -> None:
    """UBX-CFG-RST: navBbrMask 0x0000 (hot start), resetMode 0x00 (hardware reset now).

    No ACK is sent for a reset."""
    port.send(frame(CLS_CFG, ID_CFG_RST, struct.pack("<HBB", 0x0000, 0x00, 0x00)))
    time.sleep(0.1)


def describe(ver) -> None:
    sw, hw, ext = ver
    print(f"  swVersion: {sw}")
    print(f"  hwVersion: {hw}")
    for e in ext:
        print(f"  extension: {e}")


# --- Main -------------------------------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser(
        description="Enable u-blox M10 high performance navigation rate (permanent OTP write).")
    parser.add_argument("--device", default="/dev/gps-internal")
    parser.add_argument("--write", action="store_true",
                        help="actually write OTP (otherwise only checks and reports)")
    parser.add_argument("--no-reset", action="store_true",
                        help="after writing, don't send UBX-CFG-RST; power-cycle by hand instead")
    args = parser.parse_args()

    self_check()

    print(f"Looking for the receiver on {args.device} ...")
    port, baud, ver = connect(args.device)
    if port is None:
        print("No UBX-MON-VER response at any baud rate. Is gpsd stopped?", file=sys.stderr)
        return 1
    print(f"Connected at {baud} bps")
    describe(ver)

    fields = [ver[0], *ver[2]]
    if not any(REQUIRED_FIRMWARE in f for f in fields):
        print(f"\nFirmware is not {REQUIRED_FIRMWARE}; the OTP string in the manual is only "
              "documented for that firmware. Not continuing.", file=sys.stderr)
        return 1
    module = next((f.split("=", 1)[1] for f in ver[2] if f.startswith("MOD=")), None)
    if module is not None and EXPECTED_MODULE not in module:
        print(f"\nModule reports {module}, not {EXPECTED_MODULE}; this script follows the "
              f"{EXPECTED_MODULE} integration manual. Not continuing.", file=sys.stderr)
        return 1
    if module is None:
        print(f"\nNote: MON-VER doesn't name the module; make sure it really is a "
              f"{EXPECTED_MODULE}.")

    print("\nChecking whether high performance mode is already enabled ...")
    state = check_enabled(port)
    if state is True:
        print("  Already enabled (verification sequence matches). Nothing to do.")
        return 0
    print("  Not enabled." if state is False else "  Couldn't tell (no complete reply).")

    if not args.write:
        print("\nCheck only; nothing written. Re-run with --write to enable it.")
        return 0
    if state is None:
        print("\nRefusing to write without a clear 'not enabled' answer from the receiver.",
              file=sys.stderr)
        return 1

    print("\n" + "=" * 78)
    print("ABOUT TO WRITE OTP MEMORY. This is PERMANENT and cannot be undone.")
    print("It raises the receiver's CPU clock for higher navigation rates, uses 18 of its")
    print("64 bytes of OTP, and slightly increases power consumption.")
    print("Do not remove power while it runs.")
    print("=" * 78)
    if input("Type 'write otp' to continue: ").strip() != "write otp":
        print("Not confirmed; nothing written.")
        return 1

    print("\nWriting Table 8 configuration string ...")
    port.send(OTP_HIGH_CLOCK)
    acks = naks = 0
    for f in port.frames(timeout=3.0):
        if f == OTP_ACK:
            acks += 1
        elif is_ack_for(f, CLS_CFG, ID_CFG_OTP, ID_NAK):
            naks += 1
        if acks + naks >= 2:
            break
    print(f"  ACKs {acks}, NAKs {naks} (expected 2 ACKs)")
    if acks != 2:
        print("Did not get the two expected ACKs. The OTP may be partly written; check it "
              "with this script (no --write) after a power cycle before doing anything else.",
              file=sys.stderr)
        return 1

    if args.no_reset:
        print("\nWritten. Power-cycle the receiver, then run this script again without "
              "--write to verify.")
        return 0

    print("\nHardware-resetting the receiver so the new clock applies ...")
    hardware_reset(port)
    port.close()
    time.sleep(2.0)

    port, baud, ver = connect(args.device)
    if port is None:
        print("Receiver didn't come back after the reset. Power-cycle it, then run this "
              "script again without --write to verify.", file=sys.stderr)
        return 1
    print(f"Reconnected at {baud} bps")

    print("Verifying ...")
    state = check_enabled(port)
    port.close()
    if state is True:
        print("  Verified: high performance mode is enabled.")
        print("\nNext: run configure_gps.py (or restart gpsd, which runs it first); it will "
              "pick the higher rate by itself.")
        return 0
    print("  Verification did not match. Power-cycle the receiver and run this script "
          "again without --write.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())

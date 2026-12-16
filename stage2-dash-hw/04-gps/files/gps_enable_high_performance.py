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
    gps_enable_high_performance.py [--device /dev/ttyAMA4] [--write]   (installed in /usr/local/sbin)
    sudo systemctl start gpsd gpsd.socket   # configure-gps.service runs first and will
                                            # find the higher rate by itself

Needs pyserial (apt install python3-serial).
"""

import argparse
import struct
import sys
import time

try:
    import serial
except ImportError:
    sys.exit("pyserial is required: apt install python3-serial")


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

# Step 5: verification poll (UBX-CFG-VALGET), the expected response, and its ACK.
VERIFY_POLL = bytes.fromhex(
    "B5 62 06 8B 14 00 00 04 00 00 01 00 A4 40 03 00 A4 40 05 00 A4 40 0A 00 A4 40 4C 15"
)
VERIFY_RESPONSE = bytes.fromhex(
    "B5 62 06 8B 24 00 01 04 00 00 01 00 A4 40 00 B0 71 0B 03 00 A4 40 00 B0 71 0B 05 00 A4"
    " 40 00 B0 71 0B 0A 00 A4 40 00 D8 B8 05 76 81"
)
VERIFY_ACK = bytes.fromhex("B5 62 05 01 02 00 06 8B 99 C2")

REQUIRED_FIRMWARE = "SPG 5.10"
EXPECTED_MODULE = "MAX-M10S"

# Probed in order: the rate configure_gps.sh sets, factory default, then the rest.
CANDIDATE_BAUDS = [115200, 9600, 38400, 57600, 230400, 460800, 921600]

CLS_ACK, ID_ACK, ID_NAK = 0x05, 0x01, 0x00
CLS_CFG, ID_CFG_OTP, ID_CFG_VALGET, ID_CFG_RST = 0x06, 0x41, 0x8B, 0x04
CLS_MON, ID_MON_VER = 0x0A, 0x04


# --- UBX framing ------------------------------------------------------------------------

def checksum(body: bytes) -> bytes:
    """8-bit Fletcher over class, id, length and payload."""
    a = b = 0
    for x in body:
        a = (a + x) & 0xFF
        b = (b + a) & 0xFF
    return bytes([a, b])


def frame(cls: int, msg_id: int, payload: bytes = b"") -> bytes:
    body = struct.pack("<BBH", cls, msg_id, len(payload)) + payload
    return b"\xb5\x62" + body + checksum(body)


def split_frames(data: bytes) -> list[bytes]:
    """Split a byte string that should be nothing but UBX frames; raise if it isn't."""
    frames, i = [], 0
    while i < len(data):
        if data[i:i + 2] != b"\xb5\x62" or i + 6 > len(data):
            raise ValueError(f"no UBX frame at offset {i}")
        length = data[i + 4] | data[i + 5] << 8
        end = i + 8 + length
        if end > len(data) or checksum(data[i + 2:end - 2]) != data[end - 2:end]:
            raise ValueError(f"bad UBX frame at offset {i}")
        frames.append(data[i:end])
        i = end
    return frames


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


class UbxPort:
    """Serial port that reads UBX frames, skipping NMEA and anything else in between."""

    def __init__(self, device: str, baud: int):
        self.port = serial.Serial(device, baud, timeout=0.05)
        self.buf = bytearray()

    def close(self) -> None:
        self.port.close()

    def send(self, data: bytes) -> None:
        self.port.reset_input_buffer()
        self.buf.clear()
        self.port.write(data)
        self.port.flush()

    def frames(self, timeout: float):
        """Yield valid UBX frames as raw bytes until the timeout expires."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.buf += self.port.read(512)
            while True:
                start = self.buf.find(b"\xb5\x62")
                if start < 0:
                    del self.buf[:-1]  # keep a possible trailing 0xB5
                    break
                del self.buf[:start]
                if len(self.buf) < 6:
                    break
                length = self.buf[4] | self.buf[5] << 8
                if length > 4096:  # not a real frame; skip this sync pair
                    del self.buf[:2]
                    continue
                end = 8 + length
                if len(self.buf) < end:
                    break
                candidate = bytes(self.buf[:end])
                if checksum(candidate[2:-2]) == candidate[-2:]:
                    del self.buf[:end]
                    yield candidate
                else:
                    del self.buf[:2]

    def wait_for(self, predicate, timeout: float):
        for f in self.frames(timeout):
            if predicate(f):
                return f
        return None


def is_msg(f: bytes, cls: int, msg_id: int) -> bool:
    return f[2] == cls and f[3] == msg_id


def is_ack_for(f: bytes, cls: int, msg_id: int, ack_id: int = ID_ACK) -> bool:
    return is_msg(f, CLS_ACK, ack_id) and f[6] == cls and f[7] == msg_id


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


def check_enabled(port: UbxPort):
    """Run the manual's verification sequence. True if enabled, False if not, None if unclear."""
    port.send(VERIFY_POLL)
    got_response = got_ack = False
    other = None
    for f in port.frames(timeout=1.5):
        if is_msg(f, CLS_CFG, ID_CFG_VALGET):
            if f == VERIFY_RESPONSE:
                got_response = True
            else:
                other = f
        elif is_ack_for(f, CLS_CFG, ID_CFG_VALGET):
            got_ack = True
        elif is_ack_for(f, CLS_CFG, ID_CFG_VALGET, ID_NAK):
            return False  # the keys aren't present at all
        if got_ack and (got_response or other is not None):
            break
    if got_response and got_ack:
        return True
    if other is not None:
        print(f"  VALGET returned different values: {other.hex(' ').upper()}")
        return False
    return None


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
    parser.add_argument("--device", default="/dev/ttyAMA4")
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
        print("\nNext: run configure_gps.sh (or restart gpsd, which runs it first); it will "
              "pick the higher rate by itself.")
        return 0
    print("  Verification did not match. Power-cycle the receiver and run this script "
          "again without --write.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())

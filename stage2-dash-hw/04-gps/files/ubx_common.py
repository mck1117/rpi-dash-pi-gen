"""UBX framing and serial I/O shared by configure_gps.py and gps_enable_high_performance.py.

Installed next to both scripts in /usr/local/sbin; Python finds it there because a script's
own directory is first on sys.path. Not a program itself.

Also holds the integration manual's high-performance-mode verification sequence, which
both scripts use to ask the receiver whether the OTP setting is present. It only reads.
"""

import struct
import sys
import time

try:
    import serial
except ImportError:
    sys.exit("pyserial is required: apt install python3-serial")


CLS_ACK, ID_ACK, ID_NAK = 0x05, 0x01, 0x00
CLS_CFG = 0x06
ID_CFG_OTP, ID_CFG_RST, ID_CFG_VALSET, ID_CFG_VALGET = 0x41, 0x04, 0x8A, 0x8B
CLS_MON, ID_MON_VER = 0x0A, 0x04


# --- Framing ----------------------------------------------------------------------------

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


def is_msg(f: bytes, cls: int, msg_id: int) -> bool:
    return f[2] == cls and f[3] == msg_id


def is_ack_for(f: bytes, cls: int, msg_id: int, ack_id: int = ID_ACK) -> bool:
    return is_msg(f, CLS_ACK, ack_id) and f[6] == cls and f[7] == msg_id


class UbxPort:
    """Serial port that reads UBX frames, skipping NMEA and anything else in between."""

    def __init__(self, device: str, baud: int):
        self.port = serial.Serial(device, baud, timeout=0.05)
        self.buf = bytearray()

    def close(self) -> None:
        self.port.close()

    def set_baud(self, baud: int) -> None:
        self.port.baudrate = baud
        self.port.reset_input_buffer()
        self.buf.clear()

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


# --- High performance mode verification --------------------------------------------------
# u-blox MAX-M10S Integration manual, UBX-20053088 - R05, section 2.1.7, step 5: a
# UBX-CFG-VALGET poll, the response that means the OTP setting is present, and its ACK.
# Copied verbatim; gps_enable_high_performance.py re-checks their checksums at startup.

VERIFY_POLL = bytes.fromhex(
    "B5 62 06 8B 14 00 00 04 00 00 01 00 A4 40 03 00 A4 40 05 00 A4 40 0A 00 A4 40 4C 15"
)
VERIFY_RESPONSE = bytes.fromhex(
    "B5 62 06 8B 24 00 01 04 00 00 01 00 A4 40 00 B0 71 0B 03 00 A4 40 00 B0 71 0B 05 00 A4"
    " 40 00 B0 71 0B 0A 00 A4 40 00 D8 B8 05 76 81"
)
VERIFY_ACK = bytes.fromhex("B5 62 05 01 02 00 06 8B 99 C2")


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

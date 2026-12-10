"""KRAMER -- Protocol 2000 driver for the Kramer VS-606xl matrix on MP.

Used by SCRUTE's KRAMER page. Talks 9600 8N1 binary over the FTDI adapter
(null modem, DIP 8 = RS-232, DIP 5 = replies on, machine #1).

Frame = 4 bytes: [instr | 0x40 if reply] [0x80|input] [0x80|output] [0x80|machine].
A background reader thread parses every frame the switcher sends, both
replies to our queries and unsolicited front-panel reports, and keeps
`self.video` / `self.audio` (output -> input, 0 = disconnected) current.

Names live in kramer.ini (gitignored; template kramer.example.ini) so the
CRTs can be rearranged without touching code.
"""

import configparser
import threading
import time
from pathlib import Path

import serial  # python3-serial (apt)

HERE = Path(__file__).resolve().parent
INI_PATH = HERE / "kramer.ini"
DEFAULT_PORT = "/dev/serial/by-id/usb-FTDI_FT232R_USB_UART_A9CNRR0R-if00-port0"
SIZE = 6            # VS-606xl: 6 in x 6 out
MACHINE = 1

# Protocol 2000 instruction numbers (manual Table 10)
SWITCH_VIDEO = 1
SWITCH_AUDIO = 2
REQ_VIDEO = 5
REQ_AUDIO = 6
SET_BREAKAWAY = 8
REQ_BREAKAWAY = 11
REQ_VALID = 15
ERROR_BUSY = 16


def load_config(path=INI_PATH):
    """Return (port, inputs{n:name}, outputs{n:name}, audio_outputs set)."""
    cp = configparser.ConfigParser()
    cp.read(path)
    port = cp.get("serial", "port", fallback=DEFAULT_PORT)
    inputs = {n: cp.get("inputs", str(n), fallback="IN %d" % n) for n in range(1, SIZE + 1)}
    outputs = {n: cp.get("outputs", str(n), fallback="OUT %d" % n) for n in range(1, SIZE + 1)}
    raw = cp.get("audio", "outputs", fallback="")
    audio_outputs = {int(x) for x in raw.replace(",", " ").split() if x.isdigit()}
    return port, inputs, outputs, audio_outputs


class Kramer:
    def __init__(self, port=DEFAULT_PORT, log=None):
        self.port_path = port
        self.log = log or (lambda msg: None)
        self.lock = threading.Lock()
        self.video = {}          # output -> input (0 = disconnected)
        self.audio = {}
        self.valid = {}          # input -> bool (signal detected)
        self.breakaway = None    # True = audio breakaway, False = audio-follow-video
        self.last_rx = 0.0       # monotonic time of the last good frame
        self.error = None
        self.ser = None
        self._stop = threading.Event()
        self._thread = None
        self._got = threading.Event()
        self._last_frame = None
        self.listeners = []      # callables(kind, instr, a, b) for front-panel events

    # ---- connection -------------------------------------------------
    def open(self):
        try:
            self.ser = serial.Serial(self.port_path, 9600, bytesize=8, parity="N",
                                     stopbits=1, timeout=0.1)
            self.error = None
        except (serial.SerialException, OSError) as exc:
            self.ser = None
            self.error = str(exc)
            return False
        self._thread = threading.Thread(target=self._reader, daemon=True)
        self._thread.start()
        return True

    def close(self):
        self._stop.set()
        if self._thread:
            self._thread.join(timeout=1)
        if self.ser:
            self.ser.close()

    @property
    def online(self):
        return self.ser is not None and self.error is None

    # ---- framing ----------------------------------------------------
    def _send(self, instr, a, b):
        frame = bytes([instr & 0x3F, 0x80 | a, 0x80 | b, 0x80 | MACHINE])
        with self.lock:
            if not self.ser:
                return False
            try:
                self.ser.write(frame)
                self.ser.flush()
            except (serial.SerialException, OSError) as exc:
                self.error = str(exc)
                return False
        time.sleep(0.03)  # keep the old box from choking on back-to-back frames
        return True

    def _reader(self):
        buf = bytearray()
        while not self._stop.is_set():
            try:
                chunk = self.ser.read(32)
            except (serial.SerialException, OSError) as exc:
                self.error = str(exc)
                return
            if not chunk:
                continue
            buf.extend(chunk)
            # A frame starts on a byte with bit 7 clear; the next 3 have it set.
            while len(buf) >= 4:
                if buf[0] & 0x80:
                    del buf[0]
                    continue
                if not all(x & 0x80 for x in buf[1:4]):
                    del buf[0]
                    continue
                frame = bytes(buf[:4])
                del buf[:4]
                self._handle(frame)

    def _handle(self, frame):
        is_reply = bool(frame[0] & 0x40)
        instr = frame[0] & 0x3F
        a, b = frame[1] & 0x7F, frame[2] & 0x7F
        self.last_rx = time.monotonic()
        self.log("rx %s %s instr=%d a=%d b=%d" % (frame.hex(" "), "reply" if is_reply else "panel", instr, a, b))
        if instr == SWITCH_VIDEO:
            self._apply(self.video, a, b)
        elif instr == SWITCH_AUDIO:
            self._apply(self.audio, a, b)
        elif instr == REQ_VIDEO:
            # reply: a = output asked about, b = input routed to it (verified 2026-10-27)
            pass
        elif instr == REQ_BREAKAWAY:
            pass
        for fn in self.listeners:
            try:
                fn(is_reply, instr, a, b)
            except Exception:  # a listener bug must never kill the reader
                pass
        self._last_frame = (instr, a, b)
        self._got.set()

    @staticmethod
    def _apply(table, inp, out):
        if out == 0:
            for o in range(1, SIZE + 1):
                table[o] = inp
        else:
            table[out] = inp

    # ---- queries ----------------------------------------------------
    def _query(self, instr, a, b, timeout=0.5):
        """Send a request and wait for the matching reply frame. Returns (a, b) or None."""
        deadline = time.monotonic() + timeout
        self._got.clear()
        if not self._send(instr, a, b):
            return None
        while time.monotonic() < deadline:
            if self._got.wait(deadline - time.monotonic()):
                self._got.clear()
                f = self._last_frame
                if f and f[0] == instr:
                    return f[1], f[2]
        return None

    def refresh(self):
        """Re-read the whole matrix + mode + signal presence."""
        for out in range(1, SIZE + 1):
            r = self._query(REQ_VIDEO, 0, out)
            if r:
                self.video[out] = self._status_input(r, out)
            r = self._query(REQ_AUDIO, 0, out)
            if r:
                self.audio[out] = self._status_input(r, out)
        r = self._query(REQ_BREAKAWAY, 0, 0)
        if r:
            self.breakaway = bool(r[1])
        for inp in range(1, SIZE + 1):
            r = self._query(REQ_VALID, inp, 1)
            if r:
                self.valid[inp] = bool(r[1])

    @staticmethod
    def _status_input(reply, out):
        # Filled in from the live test: which reply byte carries the input.
        return reply[1]

    # ---- commands ---------------------------------------------------
    def switch(self, inp, out, video=True, audio=True):
        ok = True
        if video:
            ok &= self._send(SWITCH_VIDEO, inp, out)
        if audio:
            ok &= self._send(SWITCH_AUDIO, inp, out)
        return ok

    def set_breakaway(self, on):
        return self._send(SET_BREAKAWAY, 0, 1 if on else 0)


if __name__ == "__main__":
    import sys
    port, inputs, outputs, audio_outputs = load_config()
    k = Kramer(port, log=print if "-v" in sys.argv else None)
    if not k.open():
        sys.exit("open failed: %s" % k.error)
    k.refresh()
    mode = {True: "BREAKAWAY", False: "AFV", None: "?"}[k.breakaway]
    print("MODE", mode)
    for out in range(1, SIZE + 1):
        v, a = k.video.get(out), k.audio.get(out)
        print("OUT %d %-18s V<-%s %-12s A<-%s" % (out, outputs[out], v, inputs.get(v, "--"), a))
    print("VALID", k.valid)
    k.close()

#!/usr/bin/env python3
"""load.py IMAGE.bin [PORT]: send a program to the AE350's boot ROM ("LOAD!", its
length, the bytes), which puts it in the DDR3 at address 0 and runs it, then
show what the program prints on the serial port (115200 8N1) until it has been
quiet for QUIET seconds (default 3), or the program exits."""
import os, re, select, struct, sys, termios, time

image = open(sys.argv[1], "rb").read()
port = sys.argv[2] if len(sys.argv) > 2 else "/dev/ttyUSB1"
quiet = float(os.environ.get("QUIET", "3"))

fd = os.open(port, os.O_RDWR | os.O_NOCTTY)
a = termios.tcgetattr(fd)
a[0] = 0; a[1] = 0; a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL; a[3] = 0
a[4] = a[5] = termios.B115200
a[6][termios.VMIN] = 0; a[6][termios.VTIME] = 0
termios.tcsetattr(fd, termios.TCSANOW, a)

def drain(seconds):
    out = b""
    end = time.time() + seconds
    while time.time() < end:
        if select.select([fd], [], [], 0.05)[0]:
            out += os.read(fd, 4096)
    return out

drain(0.3)
msg = b"LOAD!" + struct.pack("<I", len(image)) + image
t0 = time.time()
sent = 0
while sent < len(msg):
    sent += os.write(fd, msg[sent:sent + 256])
    if sent % 65536 < 256:
        print("\r%d / %d bytes" % (sent, len(msg)), end="", file=sys.stderr, flush=True)
termios.tcdrain(fd)
print("\nsent %d bytes in %.1f s" % (len(msg), time.time() - t0), file=sys.stderr)

# SEND (with \\n and \\x04 escapes) is typed at the program a line at a time: the first once
# SEND_AFTER has appeared, each next one when the output ends with SEND_AFTER again (the
# console's receive FIFO is 16 bytes, so a busy program loses what is typed ahead).
send = os.environ.get("SEND", "").encode().decode("unicode_escape").encode("latin-1")
lines = send.splitlines(keepends=True) if send else []
send_after = os.environ.get("SEND_AFTER", "").encode()   # a regular expression, matched at the end of the output
buf = b""
last = time.time()
while time.time() - last < quiet:
    if select.select([fd], [], [], 0.1)[0]:
        d = os.read(fd, 4096)
        buf += d
        last = time.time()
        if lines and re.search(send_after + rb"$", buf[-200:]):
            line = lines.pop(0)
            time.sleep(0.3)
            for i in range(0, len(line), 4):
                os.write(fd, line[i:i + 4]); time.sleep(0.02)
        sys.stdout.write(d.decode("latin-1")); sys.stdout.flush()
        # The program is done when "[exit NN]" ends the output, and nothing is left to type.
        if not lines and re.search(rb"\[exit [0-9a-fx-]+\]\s*$", buf):
            break

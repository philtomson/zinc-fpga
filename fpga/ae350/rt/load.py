#!/usr/bin/env python3
"""load.py IMAGE.bin [PORT]: send a program to the AE350's boot ROM ("LOAD!", its
length, the bytes), which puts it in the DDR3 at address 0 and runs it, then
show what the program prints on the serial port (115200 8N1) until it has been
quiet for QUIET seconds (default 3), or the program exits.

INTERACTIVE=1: after the load (or, with IMAGE given as "-", straight away, for a board already
waiting at its prompt: nothing is loaded; an empty line is sent to get the prompt
shown again), type at the program from this terminal instead: each line
you enter goes to the board when its prompt ("zinc> " or "# ", or SEND_AFTER) has appeared,
so typing ahead is safe, and the session runs until the program exits ("[exit NN]"), you
type ^D alone on a line (sent to the program as end-of-file, which leaves the toplevel),
or stdin ends. The board's echo of a line is hidden, as your terminal already shows it."""
import os, re, select, struct, sys, termios, time

attach = sys.argv[1] == "-"          # "-": no image, attach to a program already waiting at its prompt
image = b"" if attach else open(sys.argv[1], "rb").read()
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
if not attach and os.environ.get("NOCHECK", "") in ("", "0"):
    # Only the boot ROM takes LOAD!. If a program is running (a toplevel from the last session,
    # say) the image would be fed to it as input, for the 8 minutes it takes to send; so ask the
    # ROM first, and stop if it doesn't answer.
    os.write(fd, b"AE350?")
    answer = drain(1.5)
    if b"AE350 alive" not in answer:
        os.write(fd, b"\n")                      # a waiting zinc> prompt answers a whole line
        answer += drain(1.5)
        if b"zinc> " in answer:
            sys.exit("The board is at its zinc> prompt (booted from the SD card, perhaps), not in the boot ROM.\n"
                     "Type quit there first:  echo quit | INTERACTIVE=1 load.py -")
        sys.exit("The boot ROM did not answer AE350? (got %r).\nReload the bitstream (openFPGALoader -b "
                 "tangmega138k BITSTREAM.fs). With an SD card to boot\nfrom in the slot, send Ctrl-C within "
                 "two seconds of that, or quit the program it boots.\nOr set NOCHECK=1 to send the image anyway."
                 % answer[-60:])
msg = b"" if attach else b"LOAD!" + struct.pack("<I", len(image)) + image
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
interactive = os.environ.get("INTERACTIVE", "") not in ("", "0")
send_after = os.environ.get("SEND_AFTER", "(zinc> |# )" if interactive else "").encode()   # a regular expression, matched at the end of the output
buf = b""
last = time.time()
while not interactive and time.time() - last < quiet:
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

if interactive:
    # Lines typed here are queued and sent one per prompt, with the board's echo of each dropped.
    # (Ctrl-C leaves; so does the program's [exit NN].) A line is sent as soon as it is queued
    # and the output ends at a prompt, not only when more output arrives: at a prompt the board
    # says nothing more, so waiting for output would never send it.
    queue, eof, instr, echo = [], False, b"", b""
    last_out = time.time()
    if attach:
        # The prompt was probably printed before we were listening: an empty line makes zinc>
        # print it again. The toplevel says nothing to one, so then the prompt is assumed.
        os.write(fd, b"\n")
        buf = drain(1.0).lstrip(b"\r\n")
        if re.search(send_after + rb"$", buf[-200:]):
            sys.stdout.write(buf.decode("latin-1")); sys.stdout.flush()
        else:
            buf = b"zinc> "
            print("[attached: no prompt seen; assuming the board is waiting at one]", file=sys.stderr, flush=True)
    while True:
        r = select.select([fd] if eof else [fd, sys.stdin], [], [], 0.1)[0]
        if sys.stdin in r:
            d = os.read(sys.stdin.fileno(), 4096)
            if not d: eof = True
            instr += d
            while b"\n" in instr:
                line, instr = instr.split(b"\n", 1)
                queue.append(b"\x04\n" if line.strip() == b"^D" else line + b"\n")
            if eof and instr: queue.append(instr + b"\n"); instr = b""
        if fd in r:
            d = os.read(fd, 4096)
            buf += d
            shown = b""
            for c in d:
                if echo and c == echo[0]: echo = echo[1:]; continue
                if echo and c in (10, 13) and echo[:1] in (b"\n", b"\r"): echo = echo[1:]; continue
                echo = b""; shown += bytes([c])
            sys.stdout.write(shown.decode("latin-1")); sys.stdout.flush()
            last_out = time.time()
        # "[exit NN]" ends the session only if nothing follows it: zinc> prints one after each program
        # and then its prompt, a moment later.
        if re.search(rb"\[exit [0-9a-fx-]+\]\s*$", buf) and time.time() - last_out > 1.0: break
        at_prompt = re.search(send_after + rb"$", buf[-200:]) is not None
        if queue and at_prompt:
            line = queue.pop(0); buf = b""
            echo = line.rstrip(b"\n\x04") + (b"\n" if line.endswith(b"\n") else b"")
            time.sleep(0.3)
            for i in range(0, len(line), 4):
                os.write(fd, line[i:i + 4]); time.sleep(0.02)
        elif eof and not queue and at_prompt:
            break
    sys.exit(0)

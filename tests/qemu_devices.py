#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Host-verified virtio device + crash-report tests for NimixOS under QEMU.

Each device test makes the guest do something with a real effect outside the
VM, then checks that effect on the host — not the guest's word for it:

    console shell output  → screendump equals the serial byte stream rendered
                            on the host by the same term/gfx code; keys typed
                            on the virtio keyboard reach the shell
    gpu    devtest gpu    → QMP screendump of the virtio-gpu head: 4 colour bars
    snd    devtest snd    → QEMU wav audiodev recording: ~440 Hz square wave
    net    devtest net    → QEMU filter-dump pcap: our UDP marker frame
    input  QMP keys a, b  → guest prints evdev codes 30/48 (down + up)

Crash tests check the serial crash report — vector, registers, a backtrace
that tools/symbolize.py resolves to the faulting proc — and the policy:
a ring-3 fault (fault.elf) kills only that task and the system carries on;
a kernel-mode fault (devtest crash-*) halts, one boot per fault.

    python3 tests/qemu_devices.py                 # devices + crashes
    python3 tests/qemu_devices.py --only devices  # or: crashes
"""
import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import nimix_qemu as nq            # noqa: E402
import symbolize                   # noqa: E402

PROMPT = "nimixos> "
BAR_COLORS = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 255)]
NET_MARKER = b"NIMIXOS-DEVTEST"


class Guest:
    """QEMU with serial on stdio pipes and a QMP socket."""

    def __init__(self, cfg: nq.QemuConfig):
        self.proc = subprocess.Popen(nq.build_cmd(cfg), stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=open(os.environ.get("NIMIX_QEMU_STDERR", os.devnull), "wb"))
        self.out = bytearray()
        threading.Thread(target=self._pump, daemon=True).start()
        self.qmp = None
        if cfg.qmp:
            self.qmp = nq.Qmp(cfg.qmp)

    def _pump(self):
        for chunk in iter(lambda: self.proc.stdout.read1(4096), b""):
            self.out.extend(chunk)

    def text(self, start=0) -> str:
        return self.out[start:].replace(b"\x00", b"").decode(errors="replace")

    def wait(self, pattern: str, timeout: float, start=0, times=1) -> bool:
        """Until the pattern was printed (that many times). Two programs print in no fixed order: wait for each line."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self.text(start).count(pattern) >= times:
                return True
            if self.proc.poll() is not None:
                return self.text(start).count(pattern) >= times
            time.sleep(0.1)
        return False

    def type(self, line: str):
        for ch in line + "\r":                 # the shell reads one char at a time
            self.proc.stdin.write(ch.encode())
            self.proc.stdin.flush()
            time.sleep(0.02)

    def run(self, line: str, timeout=30, until=PROMPT) -> str:
        mark = len(self.out)
        self.type(line)
        self.wait(until, timeout, mark + len(line))
        return self.text(mark)

    def close(self):
        try:
            if self.qmp:
                self.qmp.execute("quit")
        except Exception:                      # noqa: BLE001 — already gone is fine
            pass
        try:
            self.proc.wait(10)
        except subprocess.TimeoutExpired:
            self.proc.kill()


# ── host-side evidence ───────────────────────────────────────────────────────

def read_ppm(path):
    data = open(path, "rb").read()
    magic, dims, maxval, pixels = data.split(b"\n", 3)
    assert magic == b"P6" and maxval == b"255", (magic, maxval)
    w, h = map(int, dims.split())
    return w, h, pixels


def check_gpu(ppm):
    w, h, px = read_ppm(ppm)
    y = h // 2
    got = []
    for i in range(4):
        x = i * w // 4 + w // 8                # middle of bar i
        o = (y * w + x) * 3
        got.append(tuple(px[o:o + 3]))
    assert got == BAR_COLORS, f"bar pixels {got} != {BAR_COLORS}"
    return f"{w}x{h}, bars {got}"


def check_snd(wav):
    data = open(wav, "rb").read()
    i = data.index(b"data") + 8
    samples = struct.unpack(f"<{(len(data) - i) // 2}h", data[i:i + (len(data) - i) // 2 * 2])
    left = samples[0::2]
    nz = [k for k, s in enumerate(left) if s != 0]
    assert nz, "recording is silent"
    seg = left[nz[0]:nz[-1] + 1]
    crossings = sum(1 for a, b in zip(seg, seg[1:]) if (a < 0) != (b < 0))
    hz = crossings / 2 / (len(seg) / 44100)
    assert 400 < hz < 480, f"tone {hz:.0f} Hz, expected ~440"
    return f"{len(seg)} frames, {hz:.0f} Hz"


CONSOLE_START = "[SERVICES] \u2713 framebuffer console".encode()
REPLAY = os.path.join(ROOT, "build/term_replay")


def check_console(serial: bytes, ppm: str, tmp: str) -> str:
    """The display must equal the console byte stream rendered on the host
    by the same term/gfx code (tools/term_replay.nim) — pixel for pixel."""
    start = serial.index(CONSOLE_START)
    start = serial.rindex(b"\n", 0, start) + 1          # the mirror starts at this line
    stream = os.path.join(tmp, "console.bin")
    open(stream, "wb").write(serial[start:])
    w, h, shown = read_ppm(ppm)
    want = os.path.join(tmp, "console-want.ppm")
    subprocess.run([REPLAY, stream, str(w), str(h), want], check=True)
    expected = read_ppm(want)[2]
    if shown != expected:
        bad = sum(1 for i in range(0, len(shown), 3) if shown[i:i + 3] != expected[i:i + 3])
        raise AssertionError(f"{bad} pixels differ from the host replay ({ppm} vs {want})")
    return f"{w}x{h} matches host replay of {len(serial) - start} console bytes"


def check_net(pcap):
    data = open(pcap, "rb").read()
    assert NET_MARKER in data, "marker frame not in pcap"
    return f"marker frame captured ({len(data)} B pcap)"


# ── tests ────────────────────────────────────────────────────────────────────

def boot(tmp, **kw) -> Guest:
    cfg = nq.QemuConfig(iso=os.path.join(ROOT, kw.pop("iso")), bios=kw.pop("bios"),
                        disk=kw.pop("disk", os.path.join(ROOT, "disk.img")), serial="stdio",
                        qmp=os.path.join(tmp, "qmp.sock"), **kw)
    g = Guest(cfg)
    if not g.wait(PROMPT, 120):
        g.close()
        raise RuntimeError("no shell prompt:\n" + g.text()[-2000:])
    return g


def test_devices(tmp, iso, bios) -> list:
    results = []
    pcap, wav, ppm = (os.path.join(tmp, n) for n in ("net.pcap", "snd.wav", "gpu.ppm"))
    g = boot(tmp, iso=iso, bios=bios, devices=("all",), pcap=pcap, wav=wav)
    try:
        def step(name, guest_cmd, ok_text, check):
            try:
                out = g.run(guest_cmd) if guest_cmd else ""
                assert ok_text in out, f"guest said: {out.strip()[-300:]}"
                results.append((name, True, check()))
            except Exception as e:             # noqa: BLE001 — report and continue
                results.append((name, False, str(e)))

        def console_check():
            g.run("version")                       # typed on serial
            # ls.elf (ring 3) writes while the shell task renders: the race
            # the console's snapshot flush exists for.
            g.run("ls", until="app exit code")
            mark = len(g.out)
            for k in "version":                    # typed on the virtio keyboard
                g.qmp.send_key(k)
            g.qmp.send_key("ret")
            assert g.wait("NimixOS v", 15, mark), "keyboard input did not reach the shell"
            g.wait(PROMPT, 10, mark)
            time.sleep(0.5)                        # let the console's batched flush land
            g.qmp.screendump(ppm, device="gpu0")
            return check_console(bytes(g.out), ppm, tmp)
        step("console", None, "", console_check)   # before gpu: devtest paints over it
        step("gpu", "devtest gpu", "bars presented",
             lambda: (g.qmp.screendump(ppm, device="gpu0"), check_gpu(ppm))[1])
        step("snd", "devtest snd", "in flight 0", lambda: "recorded")
        step("net", "devtest net", "sent", lambda: "sent")

        def input_check():
            mark = len(g.out)
            g.type("devtest input")
            assert g.wait("listening", 15, mark), "devtest input did not start"
            time.sleep(0.5)
            for k in ("a", "b"):
                g.qmp.send_key(k)
            assert g.wait("devtest input: done", 15, mark), "devtest input did not finish"
            out = g.text(mark)
            for code in (30, 48):
                for val in (1, 0):
                    assert f"key code={code} value={val}" in out, f"missing key {code}/{val}: {out[-300:]}"
            g.wait(PROMPT, 10, mark)             # the shell is idle again before the next command
            return "a/b down+up delivered by IRQ"
        step("input", None, "", input_check)

        def pointer_check():
            """The mouse and the tablet are driven too, not just the keyboard: a tablet
            position, a relative move and a button press arrive as evdev events."""
            g.type("")                           # submit the a/b the previous check left on the line
            time.sleep(0.5)
            mark = len(g.out)
            g.type("devtest input")
            assert g.wait("listening", 15, mark), "devtest input did not start: " + g.text(mark)[-300:]
            time.sleep(0.5)
            g.qmp.tablet_move(16384, 8192)
            g.qmp.mouse_move(7, -3)
            g.qmp.button("left", True)
            g.qmp.button("left", False)
            assert g.wait("devtest input: done", 15, mark), "devtest input did not finish: " + g.text(mark)[-500:]
            out = g.text(mark)
            for want in ("motion abs 16384 8192", "motion rel 7 -3",
                         "button code=272 value=1", "button code=272 value=0"):
                assert want in out, f"missing '{want}': {out[-400:]}"
            assert "devices=3" in out, "keyboard, mouse and tablet should all be driven: " + out[-200:]
            return "tablet abs, mouse rel and left button arrive as typed input-port events (3 devices)"
        step("pointer", None, "", pointer_check)
    finally:
        g.close()                               # flushes the wav + pcap files
    # snd/net evidence is complete only after QEMU exits.
    for i, (name, ok, msg) in enumerate(results):
        if ok and name in ("snd", "net"):
            try:
                results[i] = (name, True, check_snd(wav) if name == "snd" else check_net(pcap))
            except Exception as e:             # noqa: BLE001
                results[i] = (name, False, str(e))
    return results


CRASHES = [
    # (devtest arg, serial evidence, proc the symbolizer must name)
    ("crash-pf",    "CPU EXCEPTION 14 (Page Fault) in kernel mode", "crashPageFault"),
    ("crash-ud",    "CPU EXCEPTION 6 (Invalid Opcode) in kernel mode", "crashInvalidOpcode"),
    # The index check fails in crashPanic, which the C compiler may inline.
    ("crash-panic", "not in 0 .. 2 [IndexDefect]\n\n=== KERNEL PANIC", ("crashPanic", "devtest")),
]


def named_frame(serial: str, tables, names) -> str:
    """The first symbolized backtrace frame naming one of `names`."""
    assert "backtrace:" in serial, "no backtrace"
    named = "".join(symbolize.symbolize(serial.splitlines(keepends=True), tables))
    names = names if isinstance(names, tuple) else (names,)
    hits = [l for l in named.splitlines() if "<-" in l and any(f"<- {p}" in l for p in names)]
    assert hits, f"{names} not in symbolized frames:\n{named[-800:]}"
    return hits[0].split("<-")[1].strip()


def test_crashes(tmp, iso, bios, kernel) -> list:
    """Kernel-mode faults: report + backtrace, then the machine halts."""
    results = []
    for arg, evidence, proc in CRASHES:
        g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
        try:
            out = g.run(f"devtest {arg}", timeout=20, until="=== halted")
            assert evidence in out.replace("\r", ""), f"no '{evidence}' in: {out[-400:]}"
            results.append((arg, True, named_frame(out, [symbolize.SymTab(kernel)], proc)))
        except Exception as e:                 # noqa: BLE001
            results.append((arg, False, str(e)))
        finally:
            g.close()
    return results


USER_FAULTS = [
    # (fault.elf arg, serial evidence, proc the symbolizer must name)
    ("",   "CPU EXCEPTION 14 (Page Fault) in USER mode", "nullWrite"),
    ("ud", "CPU EXCEPTION 6 (Invalid Opcode) in USER mode", "invalidOpcode"),
    ("int", "CPU EXCEPTION 13 (General Protection Fault) in USER mode", "kernelInterrupt"),
]


BUFFER_CASES = [
    # (buftest mode, expected app message, must the kernel kill it?)
    ("ok",   "buftest: ok", False),
    ("big",  "buftest: big ok", False),
    ("pass", "buftest: passed through a channel intact", False),
    ("move", "buftest: writing after giving the buffer away", True),
    ("seal", "buftest: writing to a sealed buffer", True),
    ("lend", "buftest: writing after giving the buffer away", True),
]


def test_buffers(tmp, iso, bios) -> list:
    """ipc/buffers enforced from ring 3: the rule (owned or sealed, never
    shared mutable) holds by page rights; a violation kills only that task."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        for mode, said, killed in BUFFER_CASES:
            name = f"buffers-{mode}"
            try:
                until = "system continues" if killed else "app exit code"
                out = g.run(f"buftest {mode}", timeout=40, until=until)
                assert said in out, f"app did not say '{said}': {out[-300:]}"
                assert "still alive" not in out and "FAIL" not in out, out[-300:]
                if killed:
                    assert "CPU EXCEPTION 14 (Page Fault) in USER mode" in out, out[-300:]
                    results.append((name, True, "violation faulted; only buftest was killed"))
                else:
                    assert "app exit code: 0" in out, out[-300:]
                    results.append((name, True, said.split(": ", 1)[1]))
            except Exception as e:             # noqa: BLE001
                results.append((name, False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after buffer violations"
    finally:
        g.close()
    return results


def test_clock(tmp, iso, bios) -> list:
    """V3b: the fine clock reaches ring 3 through a read-only page, no syscall.
    3 s of PIT ticks must measure 3 s (+-1 %) on the app's own rdtsc, and
    writing the page must fault and kill only the writer."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            out = g.run("clocktest", timeout=60, until="app exit code")
            assert "clocktest: ok" in out and "FAIL" not in out, out[-400:]
            m = re.search(r"3000 ms of ticks measured (\d+) ms", out)
            assert m and 2970 <= int(m.group(1)) <= 3030, f"measured: {out[-300:]}"
            per = re.search(r"a clock read costs (\d+) ns, no syscall", out)
            assert per, out[-300:]
            results.append(("clock-read", True,
                            f"3000 ticks-ms measured {m.group(1)} ms; a read costs {per.group(1)} ns"))
        except Exception as e:                 # noqa: BLE001
            results.append(("clock-read", False, str(e)))
        try:
            out = g.run("clocktest write", timeout=40, until="system continues")
            assert "writing the read-only time page" in out, out[-300:]
            assert "still alive" not in out, out[-300:]
            assert "CPU EXCEPTION 14 (Page Fault) in USER mode" in out, out[-300:]
            results.append(("clock-write", True, "write to the time page faulted; only clocktest was killed"))
        except Exception as e:                 # noqa: BLE001
            results.append(("clock-write", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after the time page fault"
    finally:
        g.close()
    return results


def test_libc(tmp, iso, bios) -> list:
    """V2b: a plain C program (picolibc + libnimix) runs on NimixOS: printf,
    strtod, qsort, malloc, libm, nanosleep, files, directories, arguments."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            out = g.run("libctest a b", timeout=60, until="app exit code")
            assert "libctest: ok" in out and "FAIL" not in out, out[-600:]
            m = re.search(r"libctest: (\d+) checks, 0 failed", out)
            assert m, out[-300:]
            slept = re.search(r"slept 250 ms, measured (\d+) ms", out)
            results.append(("libc", True, f"{m.group(1)} checks; 250 ms sleep measured {slept.group(1)} ms"))
        except Exception as e:                 # noqa: BLE001
            results.append(("libc", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after libctest"
    finally:
        g.close()
    return results


def test_fpu(tmp, iso, bios) -> list:
    """A program's x87/SSE state survives timer interrupts and doesn't leak
    between tasks (the kernel must not clobber xmm before saving it)."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            out = g.run("fputest", timeout=40, until="app exit code")
            assert "fputest: ok" in out and "FAIL" not in out and "changed" not in out, out[-500:]
            results.append(("fpu", True, "xmm0-15 + x87 intact across ~8 timer ticks; clean start"))
        except Exception as e:                 # noqa: BLE001
            results.append(("fpu", False, str(e)))
    finally:
        g.close()
    return results


def gfx_pattern(w=640, h=400):
    """tests: the exact pixels apps/c/gfxtest presents (B8G8R8X8 -> RGB bytes)."""
    out = bytearray()
    for y in range(h):
        for x in range(w):
            if x in (0, w - 1) or y in (0, h - 1):
                out += b"\xff\xff\xff"
            else:
                out += bytes((x * 255 // (w - 1), y * 255 // (h - 1), (x ^ y) & 255))
    return bytes(out)


def region(ppm, x0, y0, w, h):
    sw, sh, px = read_ppm(ppm)
    return b"".join(px[((y0 + y) * sw + x0) * 3:((y0 + y) * sw + x0 + w) * 3] for y in range(h))


def test_display(tmp, iso, bios) -> list:
    """Display ABI v1: a ring-3 program presents an owned buffer. The screendump of
    the region must equal the pattern recomputed on the host, bad requests are
    refused, and the console returns when the program exits."""
    results = []
    ppm1, ppm2 = os.path.join(tmp, "gfx1.ppm"), os.path.join(tmp, "gfx2.ppm")
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "gpu"))
    try:
        try:
            mark = len(g.out)
            g.type("gfxtest hold")
            assert g.wait("gfxtest: presented", 40, mark), "never presented: " + g.text(mark)[-500:]
            out = g.text(mark)
            assert "FAIL" not in out, out[-600:]
            time.sleep(0.5)
            g.qmp.screendump(ppm1, device="gpu0")
            want = gfx_pattern()
            got = region(ppm1, 100, 50, 640, 400)
            bad = sum(1 for i in range(0, len(want), 3) if want[i:i + 3] != got[i:i + 3])
            assert bad == 0, f"{bad} of {len(want) // 3} pixels differ from the host pattern"
            results.append(("display-present", True, "640x400 region == host pattern; 10 bad requests refused"))
        except Exception as e:                 # noqa: BLE001
            results.append(("display-present", False, str(e)))
        try:
            assert g.wait("app exit code: 0", 30, mark), "gfxtest did not exit cleanly: " + g.text(mark)[-300:]
            g.wait(PROMPT, 10, mark)
            time.sleep(1.0)                    # the console repaints in a batched flush
            g.qmp.screendump(ppm2, device="gpu0")
            got2 = region(ppm2, 100, 50, 640, 400)
            same = sum(1 for i in range(0, len(want), 3) if want[i:i + 3] == got2[i:i + 3])
            assert same < len(want) // 3 // 20, f"{same} pixels still show the program's frame"
            results.append(("display-release", True, "the console repainted the screen after the owner exited"))
        except Exception as e:                 # noqa: BLE001
            results.append(("display-release", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after gfxtest"
    finally:
        g.close()
    return results


def test_display_modes(tmp, iso, bios) -> list:
    """Display ABI v2: a graphics program switches the display to its own mode. The screen
    really is 800x600 with only the program's frame on it (the rest black), bad modes are
    refused, and when the program ends the boot mode and the console come back exactly
    (the console check: the whole screen equals the host replay of the console stream)."""
    results = []
    ppm1, ppm2 = os.path.join(tmp, "mode1.ppm"), os.path.join(tmp, "mode2.ppm")
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "gpu"))
    try:
        boot_dims = None
        try:
            g.qmp.screendump(ppm2, device="gpu0")
            boot_dims = read_ppm(ppm2)[:2]
            mark = len(g.out)
            g.type("gfxtest mode")
            assert g.wait("gfxtest: presented", 40, mark), "never presented: " + g.text(mark)[-600:]
            out = g.text(mark)
            assert "FAIL" not in out, out[-600:]
            time.sleep(0.5)
            g.qmp.screendump(ppm1, device="gpu0")
            sw, sh, px = read_ppm(ppm1)
            assert (sw, sh) == (800, 600), f"screen is {sw}x{sh}, want 800x600"
            want = gfx_pattern()
            got = region(ppm1, 100, 50, 640, 400)
            bad = sum(1 for i in range(0, len(want), 3) if want[i:i + 3] != got[i:i + 3])
            assert bad == 0, f"{bad} pixels of the frame differ from the host pattern"
            lit = sum(1 for i in range(0, len(px), 3) if px[i:i + 3] != b"\0\0\0")
            assert lit <= 640 * 400, f"{lit} lit pixels: more than the frame (stale console?)"
            results.append(("display-mode-set", True, f"{sw}x{sh}, frame == host pattern, nothing else lit"))
        except Exception as e:                 # noqa: BLE001
            results.append(("display-mode-set", False, str(e)))
        try:
            assert g.wait("app exit code: 0", 30, mark), "gfxtest did not exit cleanly: " + g.text(mark)[-300:]
            g.wait(PROMPT, 10, mark)
            detail, err = None, ""
            for _ in range(8):                 # the console repaints in batched flushes: poll until settled
                time.sleep(0.75)
                g.qmp.screendump(ppm2, device="gpu0")
                assert read_ppm(ppm2)[:2] == boot_dims, f"mode is {read_ppm(ppm2)[:2]}, boot was {boot_dims}"
                try:
                    detail = check_console(bytes(g.out), ppm2, tmp)
                    break
                except AssertionError as e:
                    err = str(e)
            assert detail, err
            results.append(("display-mode-restore", True, detail))
        except Exception as e:                 # noqa: BLE001
            results.append(("display-mode-restore", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after the mode switch"
    finally:
        g.close()
    return results


def test_raylib(tmp, iso, bios) -> list:
    """V5b: raylib 6.2 (rlsw) running on NimixOS in a ring-3 C program. The guest
    screendump must equal the host render of the same scene, and show REAL colours."""
    results = []
    ppm = os.path.join(tmp, "rl.ppm")
    host = os.path.join(ROOT, "build/v5/rldemo_host.ppm")
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "gpu"))
    try:
        mark = len(g.out)
        g.type("rldemo hold")
        try:
            assert g.wait("rldemo: presented", 60, mark), "never presented: " + g.text(mark)[-600:]
            assert "FAIL" not in g.text(mark), g.text(mark)[-600:]
            time.sleep(0.7)
            g.qmp.screendump(ppm, device="gpu0")
            got = region(ppm, 0, 0, 640, 400)
            want = read_ppm(host)[2]
            bad = [i // 3 for i in range(0, len(want), 3) if want[i:i + 3] != got[i:i + 3]]
            assert not bad, (f"{len(bad)} of {len(want) // 3} pixels differ from the host render; "
                             f"first at (x={bad[0] % 640}, y={bad[0] // 640})")
            results.append(("raylib-render", True, "raylib on NimixOS == the host render, all 256,000 pixels"))
        except Exception as e:                 # noqa: BLE001
            results.append(("raylib-render", False, str(e)))
        try:
            def px(x, y):
                i = (y * 640 + x) * 3
                return tuple(got[i:i + 3])
            truth = {"SKYBLUE rectangle": ((50, 50), (102, 191, 255)),
                     "GREEN circle": ((120, 260), (0, 228, 48)),
                     "MAROON triangle": ((520, 120), (190, 33, 55)),
                     "RAYWHITE background": ((600, 20), (245, 245, 245))}
            for name, (pos, rgb) in truth.items():
                assert px(*pos) == rgb, f"{name} at {pos} is {px(*pos)}, want {rgb} (red/blue swapped?)"
            results.append(("raylib-colours", True, "real colours on screen (SKYBLUE, GREEN, MAROON, RAYWHITE)"))
        except Exception as e:                 # noqa: BLE001
            results.append(("raylib-colours", False, str(e)))
        try:
            assert g.wait("rldemo: ok", 30, mark), "rldemo did not finish: " + g.text(mark)[-300:]
            assert g.wait("app exit code: 0", 20, mark), g.text(mark)[-300:]
        except Exception as e:                 # noqa: BLE001
            results.append(("raylib-exit", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after rldemo"
    finally:
        g.close()
    return results


def test_nim_raylib(tmp, iso, bios) -> list:
    """The render server's command executor (Nim, with picolibc and raylib) as a program on NimixOS: the scene sent as draw
    commands is, pixel for pixel, what raylib draws on the host. Bad commands, a churning heap and a failed bounds
    check are survived or end only the program."""
    ppm = os.path.join(tmp, "nimrl.ppm")
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "gpu"))
    try:
        mark = len(g.out)
        g.type("nimrl hold")
        assert g.wait("nimrl: presented", 60, mark), "never presented: " + g.text(mark)[-600:]
        time.sleep(0.7)
        g.qmp.screendump(ppm, device="gpu0")
        want = read_ppm(os.path.join(ROOT, "build/v5/rldemo_host.ppm"))[2]
        got = region(ppm, 0, 0, 640, 400)
        bad = [i // 3 for i in range(0, len(want), 3) if want[i:i + 3] != got[i:i + 3]]
        assert not bad, (f"{len(bad)} of {len(want) // 3} pixels differ from the host render; "
                         f"first at (x={bad[0] % 640}, y={bad[0] // 640})")
        assert g.wait("app exit code: 0", 30, mark) and "nimrl: ok" in g.text(mark), g.text(mark)[-300:]
        results.append(("nim-raylib", True, "draw commands played by the Nim executor == the host render, all 256,000 pixels"))
        for mode in ("bad", "heap"):
            mark = len(g.out)
            g.type("nimrl " + mode)
            assert g.wait("app exit code: 0", 60, mark) and f"nimrl: {mode} ok" in g.text(mark), g.text(mark)[-600:]
        mark = len(g.out)
        g.type("nimrl crash")
        assert g.wait("app exit code: 1", 30, mark), g.text(mark)[-600:]
        text = g.text(mark)
        assert "index 6 not in 0 .. 2" in text and "FAIL" not in text, "no message for a failed bounds check: " + text[-600:]
        assert "NimixOS" in g.run("version"), "shell dead after nimrl"
        results.append(("nim-raylib-errors", True, "bad commands refused, heap steady, a bounds error ends only the program"))
    except Exception as e:                     # noqa: BLE001
        results.append(("nim-raylib", False, str(e)))
    finally:
        g.close()
    return results


def test_raylib_keys(tmp, iso, bios) -> list:
    """V5c: keyboard input into raylib. Real key events injected through QEMU (the
    virtio keyboard) reach the program as raylib key codes and characters, move a
    square on the screen, and do NOT reach the shell: input follows display ownership.
    Each key waits for the program's own acknowledgement (its log line) before the
    next is sent: a frame takes a while under TCG, and two taps in one frame are one
    IsKeyPressed edge by raylib's design."""
    results = []
    shots = [os.path.join(tmp, f"keys{i}.ppm") for i in range(2)]
    RED, BG = (230, 41, 55), (245, 245, 245)
    KEY_D, KEY_RIGHT, KEY_LEFT, KEY_Q = 68, 262, 263, 81          # raylib 6.2 KeyboardKey values

    def pixel(ppm, x, y):
        sw, sh, px = read_ppm(ppm)
        i = (y * sw + x) * 3
        return tuple(px[i:i + 3])

    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "gpu", "input"))
    try:
        mark = len(g.out)
        g.type("rlkeys")

        def press(name, code):
            seen = len(g.out)
            g.qmp.send_key(name)
            assert g.wait(f"rlkeys: key {code}", 15, seen), f"the program never saw {name}: " + g.text(seen)[-300:]
            time.sleep(0.4)                    # let the frame that reacts to it be drawn

        try:
            assert g.wait("rlkeys: ready", 60, mark), "never started: " + g.text(mark)[-500:]
            time.sleep(1.0)
            g.qmp.screendump(shots[0], device="gpu0")
            assert pixel(shots[0], 40, 170) == RED and pixel(shots[0], 100, 170) == BG, "start position wrong"
            keys_mark = len(g.out)
            for _ in range(3):
                press("d", KEY_D)
            g.qmp.screendump(shots[1], device="gpu0")
            assert pixel(shots[1], 40 + 60, 170) == RED, f"3 x D: square not at step 3: {pixel(shots[1], 100, 170)}"
            assert pixel(shots[1], 40, 170) == BG, "the square is also still at step 0"
            results.append(("keys-move", True, "3 injected D presses moved the square 3 steps on screen"))
        except Exception as e:                 # noqa: BLE001
            results.append(("keys-move", False, str(e)))
        try:
            press("right", KEY_RIGHT)
            press("left", KEY_LEFT)
            press("left", KEY_LEFT)
            g.qmp.send_key("q")
            assert g.wait("rlkeys: ok", 20, mark), "did not quit on Q: " + g.text(mark)[-400:]
            out = g.text(mark)
            seq = [int(x) for x in re.findall(r"rlkeys: key (\d+)", out)]
            assert seq == [KEY_D] * 3 + [KEY_RIGHT, KEY_LEFT, KEY_LEFT, KEY_Q], f"keys received: {seq}"
            m = re.search(r'rlkeys: x=(-?\d+) text="([^"]*)"', out)
            assert m and m.group(1) == "2", f"final position {m and m.group(1)}, want 2 (3 +1 -1 -1)"
            assert m.group(2) == "ddd", f"characters received: {m.group(2)!r}, want 'ddd'"
            results.append(("keys-received", True, "exact key sequence D D D Right Left Left Q; characters 'ddd'; x = 2"))
        except Exception as e:                 # noqa: BLE001
            results.append(("keys-received", False, str(e)))
        try:
            g.wait(PROMPT, 10, mark)
            time.sleep(0.5)
            out = g.run("version")
            assert "NimixOS" in out, "shell dead: " + out[-200:]
            typed = g.text(keys_mark)
            assert "Unknown command" not in typed, "the shell received the program's keystrokes: " + typed[-300:]
            results.append(("keys-not-leaked", True, "the shell did not receive the keys typed into the program"))
        except Exception as e:                 # noqa: BLE001
            results.append(("keys-not-leaked", False, str(e)))
    finally:
        g.close()
    return results


def test_raylib_mouse(tmp, iso, bios) -> list:
    """V5e: pointer input into raylib. A tablet position, mouse motion, clicks and the
    wheel injected through QEMU arrive as raylib's mouse position, buttons and wheel; the
    square on the screen follows the pointer and changes colour with the buttons. Paced on
    the program's own log lines (a frame is slow under TCG)."""
    results = []
    shot = os.path.join(tmp, "mouse.ppm")
    BLUE, RED, GREEN, BG = (0, 121, 241), (230, 41, 55), (0, 228, 48), (245, 245, 245)

    def px_of(v, extent):                          # libnimix/nimix_pointer.h: nimix_abs_to_px
        return (v * (extent - 1) + 16383) // 32767

    def pixel(x, y):
        g.qmp.screendump(shot, device="gpu0")
        sw, sh, px = read_ppm(shot)
        i = (y * sw + x) * 3
        return tuple(px[i:i + 3])

    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "gpu", "input"))
    try:
        mark = len(g.out)
        g.type("rlmouse")

        def wait_for(line, since, what):
            assert g.wait(line, 20, since), f"{what}: never saw '{line}': " + g.text(since)[-300:]
            time.sleep(0.5)                    # let the frame that reacts to it be drawn

        try:
            assert g.wait("rlmouse: ready", 60, mark), "never started: " + g.text(mark)[-500:]
            time.sleep(1.0)
            x, y = px_of(8000, 1280), px_of(6000, 800)           # 312, 146
            seen = len(g.out)
            g.qmp.tablet_move(8000, 6000)
            wait_for(f"rlmouse: pos {x} {y}", seen, "tablet move")
            assert pixel(x, y) == BLUE and pixel(100, 300) == BG, "the square is not at the tablet position"
            seen = len(g.out)
            g.qmp.button("left", True)
            wait_for("rlmouse: left down", seen, "left press")
            assert pixel(x, y) == RED, "the square did not turn red while the left button is down"
            seen = len(g.out)
            g.qmp.button("left", False)
            wait_for("rlmouse: left up", seen, "left release")
            assert pixel(x, y) == BLUE, "the square did not return to blue"
            results.append(("mouse-tablet", True, f"tablet -> ({x}, {y}); the square follows and turns red on the left button"))
        except Exception as e:                 # noqa: BLE001
            results.append(("mouse-tablet", False, str(e)))
        try:
            seen = len(g.out)
            g.qmp.mouse_move(10, -6)
            wait_for(f"rlmouse: pos {x + 10} {y - 6}", seen, "relative move")
            assert pixel(x + 10, y - 6) == BLUE, "the square did not follow the relative motion"
            seen = len(g.out)
            g.qmp.mouse_move(-4000, 0)                              # far past the left edge: clamps at 0
            wait_for(f"rlmouse: pos 0 {y - 6}", seen, "clamped move")
            results.append(("mouse-relative", True, "mouse motion moves the pointer (+10, -6) and clamps at the display edge"))
        except Exception as e:                 # noqa: BLE001
            results.append(("mouse-relative", False, str(e)))
        try:
            seen = len(g.out)
            g.qmp.button("right", True)                              # a quick click: press and release back to back
            g.qmp.button("right", False)
            wait_for("rlmouse: right up", seen, "quick right click")
            out = g.text(seen)
            assert out.index("rlmouse: right down") < out.index("rlmouse: right up"), "click edges out of order: " + out[-200:]
            seen = len(g.out)
            g.qmp.button("wheel-up", True); g.qmp.button("wheel-up", False)
            wait_for("rlmouse: wheel 1", seen, "wheel up")
            seen = len(g.out)
            g.qmp.button("wheel-down", True); g.qmp.button("wheel-down", False)
            wait_for("rlmouse: wheel -1", seen, "wheel down")
            results.append(("mouse-buttons", True, "a quick click keeps both edges; the wheel gives +1 and -1"))
        except Exception as e:                 # noqa: BLE001
            results.append(("mouse-buttons", False, str(e)))
        g.qmp.send_key("q")
        assert g.wait("rlmouse: ok", 20, mark), "did not quit on Q: " + g.text(mark)[-300:]
        g.wait(PROMPT, 10, mark)
        time.sleep(0.5)
        assert "NimixOS" in g.run("version"), "shell dead after rlmouse"
    finally:
        g.close()
    return results


def test_abi_hostile(tmp, iso, bios) -> list:
    """V14: a ring-3 program passes hostile arguments (NULL, kernel and foreign addresses,
    wrapping and negative sizes, unterminated names, stale handles and tokens) to every syscall.
    Each must be refused and the kernel must carry on: the program reports all checks passed,
    no kernel panic or CPU exception appears on serial, and the shell still answers."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            g.run("leaker hang", until="App spawned")  # a bystander: abifuzz tries to kill every program by its number
            mark = len(g.out)
            g.type("abifuzz")
            done = g.wait("app exit code", 90, mark)
            out = g.text(mark)
            assert "KERNEL PANIC" not in out and "CPU EXCEPTION" not in out, "the kernel died: " + out[-700:]
            assert done, "abifuzz did not finish: " + out[-500:]
            assert "abifuzz: FAIL" not in out, "refusal failures:\n" + "\n".join(l for l in out.splitlines() if "FAIL" in l)[:800]
            m = re.search(r"abifuzz: (\d+) checks, (\d+) failed", out)
            assert m and m.group(2) == "0", f"abifuzz: {m and m.group(0)}"
            assert "abifuzz: ok" in out, out[-400:]
            assert "syscall refused" in out, "the kernel never logged a refused call (is the gate check installed?)"
            results.append(("abi-hostile", True, f"{m.group(1)} hostile and legitimate calls, all as expected; kernel alive"))
        except Exception as e:                 # noqa: BLE001
            results.append(("abi-hostile", False, str(e)))
        out = g.run("version")
        if "NimixOS" not in out:
            results.append(("abi-hostile-alive", False, "shell dead after abifuzz: " + out[-300:]))
        try:
            def bystander():
                return re.search(r"^\s*(\d+)\b.*leaker", g.run("ps", until="app exit code"), re.M)
            victim = bystander()
            assert victim, "abifuzz killed another program"
            assert "Usage" in g.run("kill " + victim.group(1) + "x"), "kill took something that is not a number"
            assert "no such program" in g.run("kill 99999"), "kill of a program that does not exist"
            assert "killed" in g.run("kill " + victim.group(1)), "the shell could not kill it"
            assert not bystander(), "killed, but still listed"
            results.append(("kill", True, "a program cannot kill another one; the shell can"))
        except Exception as e:                 # noqa: BLE001
            results.append(("kill", False, str(e)))
    finally:
        g.close()
    return results


def test_channels(tmp, iso, bios) -> list:
    """S2k: handles and channels between a ring-3 program and the kernel shell. The shell starts
    chantest.elf with ONE handle (its bootstrap channel end, badge 77) and talks to it: the badge
    is stamped by the kernel from the handle the program wrote through; a handle sent by the
    program arrives and works, and the program's copy dies; handle values the program does not hold
    (the shell's decoys, forged and stale values) are refused for every operation and change nothing;
    rights only narrow; and when the program exits, the shell's end reports peer-closed."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            mark = len(g.out)
            g.type("chantest")
            done = g.wait("app exit code", 60, mark) and g.wait("chan-kernel:", 5, mark)
            time.sleep(1.0)
            out = g.text(mark)
            assert "KERNEL PANIC" not in out and "CPU EXCEPTION" not in out, "the kernel died: " + out[-600:]
            assert done, "chantest did not finish: " + out[-600:]
            bad = [l for l in out.splitlines() if "FAIL" in l]
            assert not bad, "failures:\n" + "\n".join(bad)[:800]
            for want in ("chan-kernel: ping badge=77 ok", "chan-kernel: handle received and used ok",
                         "chan-kernel: burst of 12 in order ok", "chan-kernel: lent buffer not usable by the lender ok",
                         "chan-kernel: lend returned with the child's reply ok", "chan-kernel: buffer moved to us ok",
                         "chan-kernel: peer closed after exit ok",
                         "chan-kernel: ok", "chantest: ok"):
                assert want in out, f"missing '{want}': {out[-500:]}"
            m = re.search(r"chantest: (\d+) checks, (\d+) failed", out)
            results.append(("chan-handles", True, f"{m.group(1)} checks in ring 3, none failed; badge, move, forgery, rights, peer-closed all as designed"))
        except Exception as e:                 # noqa: BLE001
            results.append(("chan-handles", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after chantest"
    finally:
        g.close()
    return results


def test_spawn(tmp, iso, bios) -> list:
    """S3: spawn authority. The launcher reads the program's manifest and the system policy and gives
    it the intersection (spawntest asks for spawn and net; the policy allows spawn): one process
    handle. That program spawns a child with exactly one channel end, and every way of cheating the
    grant list (forged, widened, duplicated, non-transferable, too many, no process handle) is refused.
    The child holds only that end: it cannot spawn and no other handle value works. A program with no
    manifest (isotest) is granted nothing."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            mark = len(g.out)
            g.type("spawntest parent")
            ok = g.wait("spawntest: parent ok", 60, mark) or g.wait("spawntest: parent FAILED", 1, mark)
            g.wait("spawntest: child ok", 20, mark)
            time.sleep(1.0)
            out = g.text(mark)
            assert "KERNEL PANIC" not in out, "the kernel died: " + out[-600:]
            fails = [l for l in out.splitlines() if "spawntest: FAIL" in l]
            assert not fails, "\n".join(fails)
            assert ok and "spawntest: parent ok" in out, "the parent did not finish: " + out[-700:]
            assert "spawntest: child ok" in out, "the child did not finish: " + out[-700:]
            assert "launcher: spawntest.elf grants: spawn" in out and "net" not in \
                out.split("launcher: spawntest.elf grants:")[1].split("\n")[0], \
                "the policy did not narrow the manifest: " + out[-700:]
            results.append(("spawn-authority", True, "forged/widened/duplicated/non-transferable grants refused; child holds exactly one end and cannot spawn"))
        except Exception as e:                 # noqa: BLE001
            results.append(("spawn-authority", False, str(e)))
        try:
            mark = len(g.out)
            g.type("isotest own")
            assert g.wait("isotest: own region and buffer ok", 30, mark), g.text(mark)[-400:]
            assert "launcher: isotest.elf grants: none" in g.text(mark), "a program with no manifest was granted something: " + g.text(mark)[-500:]
            results.append(("spawn-no-manifest", True, "no manifest, no grants"))
        except Exception as e:                 # noqa: BLE001
            results.append(("spawn-no-manifest", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after spawntest"
    finally:
        g.close()
    return results


def test_self_grant(tmp, iso, bios) -> list:
    """A program with no manifest tries to write one, to rewrite system.pol and to replace a program. Every
    write is refused, an ordinary file still works, and its second start is granted nothing."""
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        for start in ("first", "second"):
            mark = len(g.out)
            g.type("selfgrant")
            done = g.wait("selfgrant: all refused", 40, mark) or g.wait("selfgrant: FAILED", 1, mark)
            out = g.text(mark)
            assert done and "selfgrant: all refused" in out, f"{start} start: " + out[-700:]
            assert "launcher: selfgrant.elf grants: none" in out, f"{start} start was granted something: " + out[-700:]
        return [("self-grant", True, "a program cannot write its manifest, the policy or a program; still no grants on restart")]
    except Exception as e:                     # noqa: BLE001
        return [("self-grant", False, str(e))]
    finally:
        g.close()


def test_leaks(tmp, iso, bios) -> list:
    """Programs that exit, crash or are killed leave nothing behind. `leaktest` runs one that takes everything
    72 times and compares every shared table after each. The totals it prints first are compared across the
    dispatcher and spawn tests too: what those programs leave shows as a difference."""
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))

    def leaktest():
        mark = len(g.out)
        g.type("leaktest")
        done = g.wait("leaktest-kernel: finished", 150, mark)
        fails = [l for l in g.text(mark).splitlines() if "FAIL" in l]
        assert done and not fails, "\n".join(fails[:12]) or "leaktest did not finish: " + g.text(mark)[-700:]
        return re.search(r"leaktest-kernel: in use:(.*)", g.text(mark)).group(1).strip()

    try:
        first = leaktest()
        for cmd, ok in (("dispatchtest", "dispatchtest-kernel: ok"), ("spawntest parent", "spawntest: child ok")):
            mark = len(g.out)
            g.type(cmd)
            assert g.wait(ok, 90, mark), f"{cmd}: " + g.text(mark)[-500:]
        time.sleep(2.0)                        # the last of them exit
        again = leaktest()
        assert again == first, f"the dispatcher or spawn test left something:\n  before {first}\n  after  {again}"
        return [("leaks", True, "144 programs exited, crashed or were killed holding everything; every table came back")]
    except Exception as e:                     # noqa: BLE001
        return [("leaks", False, str(e))]
    finally:
        g.close()


def test_channel_hog(tmp, iso, bios) -> list:
    """Two programs take every message channel they can get. Others still start, and still get the ones they need."""
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        took = []
        for _ in range(2):
            mark = len(g.out)
            g.type("leaker hog")
            assert g.wait("leaker: hog took", 30, mark), g.text(mark)[-500:]
            time.sleep(0.3)
            took.append(int(re.search(r"hog took (\d+)", g.text(mark)).group(1)))
        mark = len(g.out)
        g.type("leaker exit")                  # needs six channels
        assert g.wait("app exit code: 0", 30, mark) and "FAIL" not in g.text(mark), f"hogs took {took}: " + g.text(mark)[-400:]
        assert took[0] > 20, "the hog got too few for this to prove anything"
        return [("channel-hog", True, f"two programs took {took[0]} and {took[1]} of 64 channels; the next one still got its six")]
    except Exception as e:                     # noqa: BLE001
        return [("channel-hog", False, str(e))]
    finally:
        g.close()


def test_slow_disk(tmp, iso, bios) -> list:
    """The host's disk stops answering, then comes back. While it is stuck a program fails to load, loudly; the
    driver resets the device, so afterwards the same program loads and runs (it used to stay broken until reboot,
    each request being matched with the previous one's answer)."""
    def throttle(bps):
        g.qmp.execute("block_set_io_throttle", device="d0", bps=bps, bps_rd=0, bps_wr=0, iops=0, iops_rd=0, iops_wr=0)

    def load(want, timeout):
        mark = len(g.out)
        g.type("isotest own")
        assert g.wait(want, timeout, mark), f"no '{want}': " + g.text(mark)[-700:]

    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        load("isotest: own region and buffer ok", 30)
        throttle(1)                            # one byte a second: a 512-byte sector never arrives in time
        mark = len(g.out)
        load("no such program", 60)            # the shell gave up on every name it tries
        assert "virtio-blk: device reset after a timeout" in g.text(mark), "no reset: " + g.text(mark)[-700:]
        throttle(0)
        for _ in range(3):
            load("isotest: own region and buffer ok", 30)
        return [("slow-disk", True, "a stuck disk fails loudly, is reset, and works again afterwards")]
    except Exception as e:                     # noqa: BLE001
        return [("slow-disk", False, str(e))]
    finally:
        g.close()


def test_dispatcher(tmp, iso, bios) -> list:
    """K2: the dispatcher over handles. `dispatchtest` starts the dispatcher, a file server (serve-files),
    a hostile network server (serve-net, floods forged answers and session closes) and a client
    (dispatcher + files) that tries to cheat: a service it was not granted, a claimed urgency above its
    ceiling, garbage bytes, a flood past its quota, a reused correlation id, a session. The client checks
    every answer against what only the real file server could have said; the launcher's log must show
    the grants that made this possible and nothing else."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            mark = len(g.out)
            g.type("dispatchtest")
            ok = g.wait("dispatchtest-kernel: ok", 90, mark) or g.wait("dispatchtest-kernel: FAIL", 1, mark)
            time.sleep(1.0)
            out = g.text(mark)
            assert "KERNEL PANIC" not in out, "the kernel died: " + out[-800:]
            fails = [l for l in out.splitlines() if "dispclient: FAIL" in l or "dispatchtest-kernel: FAIL" in l]
            assert not fails, "\n".join(fails) + "\n" + out[-600:]
            assert "cdispclient: ok" in out, "the C client did not finish: " + out[-900:]
            assert "\ndispclient: ok" in out.replace("\r", ""), "the Nim client did not finish: " + out[-900:]
            assert "launcher: dispclient.elf grants: dispatcher" in out, "client grants: " + out[-900:]
            assert "launcher: dispserver.elf grants: serve-files" in out, "server grants: " + out[-900:]
            assert "launcher: disprogue.elf grants: serve-net" in out, "rogue grants: " + out[-900:]
            results.append(("dispatcher", True, "access set, QoS ceiling, quota, garbage, reused id, sessions; forged answers from a hostile server never reached the client"))
        except Exception as e:                 # noqa: BLE001
            results.append(("dispatcher", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after dispatchtest"
    finally:
        g.close()
    return results


def test_isolation(tmp, iso, bios) -> list:
    """S8: per-task address spaces. A victim app plants secrets in its own region and in an owned
    buffer and stays alive; attacker apps, running at the same time on their own page tables, try to
    read and write them (and the kernel). Every attacker must be killed by the hardware before it can
    print a word about what it found; the victim's secrets must be intact; and a control app must be
    able to use its own memory, so a broken attacker cannot pass as a contained one."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            mark = len(g.out)
            g.type("isotest")
            done = g.wait("isotest-kernel: ok", 120, mark) or g.wait("isotest-kernel: FAIL", 1, mark)
            time.sleep(1.5)
            out = g.text(mark)
            assert "KERNEL PANIC" not in out, "the kernel died: " + out[-600:]
            leaks = [l for l in out.splitlines() if "LEAK" in l or "CORRUPTED" in l]
            assert not leaks, "isolation broken:\n" + "\n".join(leaks)
            fails = [l for l in out.splitlines() if "isotest-kernel: FAIL" in l]
            assert not fails, "\n".join(fails)
            assert done, "isotest did not finish: " + out[-700:]
            assert "isotest: own region and buffer ok" in out, "the control app could not use its own memory"
            contained = out.count(" contained")
            assert contained == 8, f"{contained} of 8 attacks contained: " + out[-900:]
            assert "isotest: neighbor owns" in out and "(usable)" in out, "the neighbour never owned its own page: " + out[-900:]
            killed = out.count("=== killed pid")
            assert killed >= 8, f"only {killed} attackers were killed by the hardware"
            assert "victim: intact" in out, "the victim's secrets were not confirmed intact"
            results.append(("isolation", True, f"{contained} attacks (read/write region, stack, buffer, kernel) each killed by a page fault, incl. a neighbour owning the next page of the victim's 2 MB block; victim intact; control ok"))
        except Exception as e:                 # noqa: BLE001
            results.append(("isolation", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after isotest"
    finally:
        g.close()
    return results


def test_wake(tmp, iso, bios) -> list:
    """A woken program runs at once. `hoptest` sends 1000 requests to another program while two more compute without
    a pause; the kernel counts the ticks between each wake and the woken program running. Then the same for a wake
    that comes from a device: real key presses for a program that waits on the keyboard, beside a busy one."""
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "input"))
    results = []

    try:
        mark = len(g.out)
        g.type("hoptest")
        done = g.wait("hoptest: ok", 90, mark)
        text = g.text(mark)
        assert done, "a woken program waited, or hoptest did not finish: " + text[-600:]
        line = re.search(r"hoptest: (\d+ round trips.*)", text).group(1).strip()
        end = time.time() + 30
        while g.text(mark).count("hoptest: spinner got") < 2 and time.time() < end: time.sleep(0.2)
        got = [int(n) for n in re.findall(r"spinner got (\d+) rounds", g.text(mark))]
        assert len(got) == 2 and min(got) > 0, f"a busy program was starved: {got}"
        results.append(("wake", True, line))
        mark = len(g.out)
        g.type("hoptest keys")
        assert g.wait("hoptest: press", 30, mark), g.text(mark)[-600:]
        for i in range(1, 11):
            g.qmp.send_key("a")
            assert g.wait(f"hoptest: key {i}", 15, mark), g.text(mark)[-600:]
            time.sleep(0.1)                    # it must be waiting again, not catching up
        done = g.wait("hoptest: keys ok", 20, mark)
        assert done, "a program woken by a key press waited: " + g.text(mark)[-600:]
        results.append(("wake-device", True, re.search(r"hoptest: (10 keys.*)", g.text(mark)).group(1).strip()))
        time.sleep(1.0)                        # its busy program ends
        mark = len(g.out)
        g.type("hoptest nap")
        done = g.wait("hoptest: nap ok", 60, mark)
        assert done, "a 2 ms sleep waited for the tick: " + g.text(mark)[-600:]
        results.append(("nap", True, re.search(r"hoptest: (\d+ naps.*)", g.text(mark)).group(1).strip()))
        assert g.wait("hoptest: spinner got", 30, mark, times=2), g.text(mark)[-600:]
        mark = len(g.out)
        g.type("hoptest thieves")
        assert g.wait("hoptest: spinner got", 60, mark) and g.wait("hoptest: thief got", 30, mark, times=2), g.text(mark)[-600:]
        text = g.text(mark)
        honest = int(re.search(r"spinner got (\d+)", text).group(1))
        thief = [int(n) for n in re.findall(r"thief got (\d+)", text)]
        stops = int(re.search(r"stopped (\d+) times", text).group(1))
        # Its turn is every third one, and at least half of it is left: a sixth. An eighth, to be safe.
        assert honest * 8 >= honest + sum(thief), f"two napping programs starved a third: it got {honest} rounds, they {thief}"
        assert stops > 0, "no program reached the limit, so this proves nothing"
        results.append(("nap-thieves", True, f"honest program {honest} rounds, thieves {thief}, stopped {stops} times"))
    except Exception as e:                     # noqa: BLE001
        results.append(("wake", False, str(e)))
    finally:
        g.close()
    return results


def test_keyboard_isolation(tmp, iso, bios) -> list:
    """K3: who sees the keyboard? A keylogger with no grant tries every way to read keys (an input port among
    its handles, guessed handle values, the old global `input` topic) while a legitimate client, granted the
    input port by its manifest, receives every event. A second client that asks for the port while the first
    holds it is refused, and when the holder exits the console gets the port back."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            mark = len(g.out)
            g.type("keytest")
            done = g.wait("keytest-kernel: ok", 90, mark) or g.wait("keytest-kernel: FAIL", 1, mark)
            time.sleep(1.0)
            out = g.text(mark)
            assert "KERNEL PANIC" not in out, "the kernel died: " + out[-600:]
            fails = [l for l in out.splitlines() if "keytest-kernel: FAIL" in l]
            assert not fails, "\n".join(fails)
            leaks = [l for l in out.splitlines() if "keylog: LEAK" in l]
            assert not leaks, "a keylogger saw input:\n" + "\n".join(leaks)
            assert done, "keytest did not finish: " + out[-700:]
            assert "keylog: got nothing" in out, "the keylogger did not finish cleanly: " + out[-600:]
            for want in ("keyclient: key 30 1", "keyclient: key 30 0", "keyclient: motion 5 -2 rel",
                         "keyclient: wheel 0 1", "keyclient: done"):
                assert want in out, f"the legitimate client missed '{want}': " + out[-700:]
            assert out.count("keyclient: no input port") == 1, "the second client should have been refused the port: " + out[-700:]
            assert "launcher: keyclient.elf grants: input" in out and "input: held by another program" in out
            assert "keytest-kernel: console took the port back" in out
            results.append(("keyboard-isolation", True, "keylogger saw nothing; the granted client got key/motion/wheel; a second bind was refused; the console got the port back"))
        except Exception as e:                 # noqa: BLE001
            results.append(("keyboard-isolation", False, str(e)))
        assert "NimixOS" in g.run("version"), "shell dead after keytest"
    finally:
        g.close()
    return results


def test_display_isolation(tmp, iso, bios) -> list:
    """D3 option A: only a program granted the display port can draw. A program with no grant (overlay) tries
    info, modes, setMode, a present of a buffer it really owns, and raw port calls on guessed handles; every
    attempt is refused, the console keeps the screen, and the shell is alive afterwards."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "gpu"))
    try:
        try:
            mark = len(g.out)
            g.type("overlay")
            assert g.wait("overlay: refused", 40, mark) or g.wait("overlay: LEAKED", 1, mark), "overlay did not finish: " + g.text(mark)[-500:]
            out = g.text(mark)
            assert "overlay: LEAK" not in out, "the overlay program drew or changed the display:\n" + out[-600:]
            assert "display: owned by pid" not in out, "the display was taken: " + out[-400:]
            assert "launcher: overlay.elf grants: none" in out, "a program with no manifest was granted something: " + out[-400:]
            g.wait(PROMPT, 10, mark)
            assert "NimixOS" in g.run("version"), "the console did not keep working"
            results.append(("display-isolation", True, "a program with no display grant could not read info/modes, set a mode or present; the console kept the screen"))
        except Exception as e:                 # noqa: BLE001
            results.append(("display-isolation", False, str(e)))
    finally:
        g.close()
    return results


def test_sound_port(tmp, iso, bios) -> list:
    """The speaker belongs to the one program that was given it. soundthief (no manifest) gets nothing, also through the
    retired system calls. A holder that ends with a full queue leaves an empty one. The recording is the clean tone."""
    wav = os.path.join(tmp, "port.wav")
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "snd"), wav=wav)
    try:
        def step(cmd, done):
            mark = len(g.out)
            g.type(cmd)
            assert g.wait(done, 40, mark), f"{cmd}: no '{done}': " + g.text(mark)[-900:]
            assert g.wait("app exit code", 10, mark), f"{cmd} did not end: " + g.text(mark)[-600:]
            return g.text(mark)
        out = step("soundthief", "soundthief: refused")
        assert "launcher: soundthief.elf grants: none" in out, "it was granted something: " + out[-600:]
        out = step("soundtest cut", "soundtest: cut")
        assert "launcher: soundtest.elf grants: sound" in out, "grants: " + out[-600:]
        step("soundtest", "soundtest: ok")
        step("soundthief", "soundthief: refused")      # also after a program has had it
    except Exception as e:                     # noqa: BLE001
        return [("sound-port", False, str(e))]
    finally:
        g.close()
    try:
        heard = check_snd(wav)
        assert int(heard.split()[0]) == 43 * 1024, "not the whole tone: " + heard
        return [("sound-port", True, "only the holder plays, its queue ends with it; recorded " + heard)]
    except Exception as e:                     # noqa: BLE001
        return [("sound-port", False, str(e))]


def check_mix(wav):
    """audioclient's two square waves. Every sample tells who was playing: low is +-6000 (sign changes every 50 frames),
    high +-2000 (every 22). Nothing may be lost, repeated or changed, whatever gaps a slow machine puts between blocks."""
    data = open(wav, "rb").read()
    i = data.index(b"data") + 8
    s = struct.unpack(f"<{(len(data) - i) // 2}h", data[i:i + (len(data) - i) // 4 * 4])
    assert s[0::2] == s[1::2], "the two channels differ"
    left = s[0::2]
    strange = sorted(set(left) - {0, 2000, -2000, 4000, -4000, 6000, -6000, 8000, -8000})
    assert not strange, f"samples nobody played: {strange[:10]}"
    low = [1 if v > 0 else -1 for v in left if abs(v) >= 4000]
    high = [1 if (abs(v) == 8000) == (v > 0) else -1 for v in left if abs(v) in (4000, 8000)]
    high_all = [(1 if v > 0 else -1) if abs(v) == 2000 else 1 if (abs(v) == 8000) == (v > 0) else -1
                for v in left if abs(v) in (2000, 4000, 8000)]
    for name, got, frames, half in (("low", low, 132300, 50), ("high", high_all, 66000, 22)):
        want = [1 if (k // half) % 2 == 0 else -1 for k in range(frames)]
        assert len(got) == frames, f"{name}: {len(got)} frames of {frames}"
        assert got == want, f"{name}: wrong from frame {next(k for k in range(frames) if got[k] != want[k])} on"
    assert len(high) > 20000, f"only {len(high)} frames were played together"
    return f"{len(low)} and {len(high_all)} frames, {len(high)} of them together, none lost"


def test_audio(tmp, iso, bios) -> list:
    """V10: two programs play at the same time through the audio server while a third attacks it. A program without the
    grant gets no session, and one that loses the right is silent at once. The recording must hold every sample of both."""
    wav = os.path.join(tmp, "mix.wav")
    g = boot(tmp, iso=iso, bios=bios, devices=("blk", "snd"), wav=wav)
    try:
        mark = len(g.out)
        g.type("audiotest")
        done = g.wait("audiotest-kernel: ok", 150, mark)
        out = g.text(mark)
        fails = [l for l in out.splitlines() if "FAIL" in l]
        assert done and not fails, "\n".join(fails[:12]) or "audiotest did not finish: " + out[-900:]
        assert out.count("audioclient: done") == 5, "a program did not say that it was done: " + out[-900:]
        assert "audio_server.elf grants: serve-audio sound" in out, "grants: " + out[-900:]
        assert "NimixOS" in g.run("version"), "shell dead after audiotest"
    except Exception as e:                     # noqa: BLE001
        return [("audio-server", False, str(e))]
    finally:
        g.close()
    try:
        return [("audio-server", True, "two programs at once: " + check_mix(wav))]
    except Exception as e:                     # noqa: BLE001
        return [("audio-server", False, str(e))]


def test_disk_port(tmp, iso, bios) -> list:
    """M3: the raw disk belongs to the one program that was given it. disktest (manifest: grant disk) reads and writes
    sectors, is refused everything outside the disk or its buffers, sees the kernel's file calls refused meanwhile, and
    renames a file by editing the directory's raw bytes; afterwards the kernel must see the new name (it must not go on
    with what it had cached). diskthief (no manifest) gets nothing. The host then checks the disk image itself."""
    disk = os.path.join(tmp, "own-disk.img")       # its own copy: this test changes the disk
    shutil.copyfile(os.path.join(ROOT, "disk.img"), disk)
    with open(disk, "rb") as f:
        f.seek(-512, 2)
        last = f.read()
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",), disk=disk)
    try:
        def step(cmd, done, timeout=60):
            mark = len(g.out)
            g.type(cmd)
            assert g.wait(done, timeout, mark), f"{cmd}: no '{done}': " + g.text(mark)[-900:]
            g.wait("app exit code", 10, mark)
            return g.text(mark)
        out = step("diskthief", "diskthief: refused")
        assert "launcher: diskthief.elf grants: none" in out, "it was granted something: " + out[-600:]
        # while a program holds the disk, the kernel starts others from it, but not in the middle of a change
        mark = len(g.out)
        g.type("disktest hold")
        assert g.wait("disktest: in the middle", 20, mark), "hold: " + g.text(mark)[-600:]
        g.type("diskthief")
        assert g.wait("the program is not started", 20, mark), "started in the middle of a change: " + g.text(mark)[-600:]
        assert g.wait("disktest: settled", 20, mark), "hold: " + g.text(mark)[-600:]
        assert "diskthief: refused" not in g.text(mark), "started in the middle of a change: " + g.text(mark)[-600:]
        mark2 = len(g.out)
        g.type("diskthief")
        assert g.wait("diskthief: refused", 20, mark2), "not started after the change: " + g.text(mark2)[-600:]
        assert "disktest: held" not in g.text(mark2), "too late to prove anything: the disk was free again"
        assert g.wait("disktest: held", 20, mark2), "hold: " + g.text(mark)[-600:]
        g.wait("app exit code", 10, mark2)
        assert "notes.txt" in step("ls", "app exit code").lower(), "no notes.txt to begin with"
        out = step("disktest", "disktest: ok")
        assert "launcher: disktest.elf grants: disk" in out, "grants: " + out[-600:]
        assert "the kernel's file code is refused" in out, "the kernel did not say that it stood aside: " + out[-600:]
        names = step("ls", "app exit code").lower()
        assert "moved.txt" in names and "notes.txt" not in names, "the kernel still sees the old directory: " + names[-900:]
        listing = subprocess.run(["mdir", "-b", "-i", disk, "::"], capture_output=True, text=True).stdout.lower()
        assert "moved.txt" in listing and "notes.txt" not in listing and "intruder" not in listing, "the image: " + listing[-600:]
        with open(disk, "rb") as f:
            f.seek(-512, 2)
            assert f.read() == last, "the last sector was not restored"
        out = step("disktest wipe", "disktest: wiped")    # also: the port came back and could be given again
        assert "file code is refused" not in out, "a file call happened meanwhile, so this proves nothing: " + out[-600:]
        step("ls", "no such program")              # with the old cache the kernel would go on as if nothing had happened
        assert "NimixOS" in g.run("version"), "shell dead after disktest"
        return [("disk-port", True, "only the holder reads and writes sectors, inside the disk and its buffers; the kernel stands aside, then sees the change")]
    except Exception as e:                     # noqa: BLE001
        return [("disk-port", False, str(e))]
    finally:
        g.close()


def test_files(tmp, iso, bios) -> list:
    """V2: files through the file server. The server (grants: serve-files, disk) is told by the launcher that
    filesclient may read /docs and change /docs/out. A client asks while there is no server (unavailable), then reads, lists, copies a big
    file, makes and removes things, tries to get out of its folders in every way we know, and lies about its buffers; a
    hostile client floods the server at the same time and dies in the middle of a request. Then the server is killed: the
    client is told, and the kernel has the disk back. The host prepares the disk and checks it afterwards."""
    disk = os.path.join(tmp, "files-disk.img")
    shutil.copyfile(os.path.join(ROOT, "disk.img"), disk)
    big = os.urandom(150_001)
    files = {"notes.txt": b"hello from the host\n", "big.bin": big, "secret.txt": b"not for programs\n"}
    for name, data in files.items():
        with open(os.path.join(tmp, name), "wb") as f:
            f.write(data)

    def mtool(*args):
        r = subprocess.run(args, capture_output=True)
        assert r.returncode == 0, f"{args}: {r.stderr.decode()[-300:]}"
        return r.stdout

    mtool("mmd", "-i", disk, "::docs", "::docs/out", "::docs2")
    mtool("mcopy", "-i", disk, os.path.join(tmp, "notes.txt"), os.path.join(tmp, "big.bin"), "::docs/")
    mtool("mcopy", "-i", disk, os.path.join(tmp, "secret.txt"), "::")
    policy = mtool("mtype", "-i", disk, "::system.pol")
    # the same program under another name is another program: nothing is approved for it
    for ext in ("elf", "mf"):
        copy = os.path.join(tmp, "other." + ext)
        mtool("mcopy", "-n", "-i", disk, "::filesclient." + ext, copy)
        mtool("mcopy", "-i", disk, copy, "::filesother." + ext)
    fnv = 2166136261
    for b in big:
        fnv = ((fnv ^ b) * 16777619) & 0xFFFFFFFF
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",), disk=disk)
    try:
        mark = len(g.out)
        g.type("filetest")
        # while the server holds the disk and the client is copying, programs start all the same, from the shell and from a
        # program, with their manifests
        assert g.wait("files_server: ready", 60, mark), "the file server did not start: " + g.text(mark)[-900:]
        g.type("spawntest parent")
        done = g.wait("filesclient: all as expected", 90, mark) or g.wait("filesclient: FAILED", 1, mark)
        g.wait("filesrogue: done", 30, mark)
        g.wait("spawntest: child ok", 30, mark)
        out = g.text(mark)
        fails = [l for l in out.splitlines() if ": FAIL" in l]
        assert done and not fails, "\n".join(fails) + "\n" + out[-900:]
        assert "launcher: files_server.elf grants: serve-files disk" in out, "server grants: " + out[-900:]
        assert "launcher: filesclient.elf grants: dispatcher" in out, "client grants: " + out[-900:]
        assert f"big.bin {len(big)} bytes, sum {fnv:08x}" in out, f"wanted sum {fnv:08x}: " + out[-900:]
        assert "list Fnotes.txt Fbig.bin Dout" in out or "Dout Fnotes.txt Fbig.bin" in out, "the list: " + out[-900:]
        assert "filesrogue: done" in out, "the hostile client did not finish: " + out[-900:]
        assert "spawntest: parent ok" in out and "spawntest: child ok" in out, "starting programs beside the server: " + out[-900:]
        assert "launcher: spawntest.elf grants: spawn" in out, "its manifest was not read: " + out[-900:]
        # and after many changes: the server must have said that the disk is whole again
        mark = len(g.out)
        g.type("diskthief")
        assert g.wait("diskthief: refused", 30, mark), "no program starts after the server changed files: " + g.text(mark)[-900:]
        # access taken away from a running program; another one lets go of the dispatcher to keep its session
        mark = len(g.out)
        g.type("filetest revoke")
        done = g.wait("filetest-kernel: revoked", 60, mark)
        out = g.text(mark)
        fails = [l for l in out.splitlines() if ": FAIL" in l]
        assert done and not fails, "revoke: " + "\n".join(fails) + "\n" + out[-900:]
        assert "filesloses: ok" in out and "filesdodges: ok" in out and "filesasks: ok" in out, "revoke: " + out[-900:]
        assert g.wait("dispatcher: a client is gone", 20, mark, times=2), "the dispatcher did not notice that programs left: " + g.text(mark)[-900:]
        assert "filesclient: ok" not in out, "the other program lost its access too: " + out[-900:]
        mark = len(g.out)
        g.type("filetest stop")
        assert g.wait("filetest-kernel: ok", 60, mark), "after the server died: " + g.text(mark)[-900:]
        assert g.wait("filesclient: ok", 20, mark), "the client was not told: " + g.text(mark)[-900:]
        assert g.wait("dispatcher: a server is gone", 20, mark), "the dispatcher did not notice: " + g.text(mark)[-900:]
        mark = len(g.out)
        g.type("ls")                               # the kernel has the disk back and can start programs from it
        assert g.wait("app exit code", 30, mark) and "secret.txt" in g.text(mark), "ls: " + g.text(mark)[-600:]
        assert "NimixOS" in g.run("version"), "shell dead after filetest"
        g.close()
        assert mtool("mtype", "-i", disk, "::docs/out/copy.bin") == big, "the copy on the disk differs"
        assert mtool("mtype", "-i", disk, "::docs/notes.txt") == files["notes.txt"], "notes.txt was changed"
        assert mtool("mtype", "-i", disk, "::secret.txt") == files["secret.txt"], "secret.txt was changed"
        assert mtool("mtype", "-i", disk, "::system.pol") == policy, "the policy was changed"
        left = mtool("mdir", "-b", "-i", disk, "::docs/out").decode().split()
        assert left == ["::/docs/out/copy.bin"], f"left behind in /docs/out: {left}"
        return [("files", True, "read, list, copy, make and remove through the file server; no way out of the allowed folders; lies about buffers refused; a dead server is reported")]
    except Exception as e:                     # noqa: BLE001
        return [("files", False, str(e))]
    finally:
        g.close()


def test_stack_guard(tmp, iso, bios) -> list:
    """A program that overflows its own stack hits the guard page and is killed by a page fault (and the
    kernel survives); a program that uses a lot of stack legitimately (about 400 KB) is not disturbed."""
    results = []
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        try:
            mark = len(g.out)
            g.type("stackbomb ok")
            assert g.wait("stackbomb: ok, reached", 40, mark), "the control did not finish: " + g.text(mark)[-500:]
            assert "reached 100 frames" in g.text(mark)
            g.wait(PROMPT, 10, mark)
            results.append(("stack-deep-ok", True, "100 frames of 4 KB (about 400 KB of stack) run normally"))
        except Exception as e:                 # noqa: BLE001
            results.append(("stack-deep-ok", False, str(e)))
        try:
            mark = len(g.out)
            g.type("stackbomb bomb")
            assert g.wait("stackbomb: recursing", 40, mark), g.text(mark)[-300:]
            assert g.wait("=== killed pid", 40, mark), "the overflowing program was not killed: " + g.text(mark)[-600:]
            time.sleep(1.0)
            out = g.text(mark)
            assert "survived" not in out, "the overflow was not stopped"
            assert "KERNEL PANIC" not in out, "the kernel died: " + out[-600:]
            g.wait(PROMPT, 10, mark)
            assert "NimixOS" in g.run("version"), "the shell is dead after the overflow"
            results.append(("stack-guard", True, "an endless recursion was killed by a page fault at the guard page; the kernel and shell are fine"))
        except Exception as e:                 # noqa: BLE001
            results.append(("stack-guard", False, str(e)))
    finally:
        g.close()
    return results


def test_user_faults(tmp, iso, bios, kernel) -> list:
    """Ring-3 faults kill only the faulting task: one boot survives them all."""
    results = []
    app = os.path.join(ROOT, "build/apps/fault.elf")
    g = boot(tmp, iso=iso, bios=bios, devices=("blk",))
    try:
        for arg, evidence, proc in USER_FAULTS:
            name = f"user-fault{('-' + arg) if arg else ''}"
            try:
                out = g.run(f"fault {arg}".strip(), timeout=30, until="system continues")
                assert evidence in out, f"no '{evidence}' in: {out[-400:]}"
                bias = int(symbolize.BIAS_LINE.findall(out)[-1], 16)
                tables = [symbolize.SymTab(kernel), symbolize.SymTab(app, bias)]
                results.append((name, True, named_frame(out, tables, proc)))
            except Exception as e:             # noqa: BLE001
                results.append((name, False, str(e)))
        try:
            assert "NimixOS" in g.run("version"), "shell dead after user faults"
            ps = g.run("ps", until="app exit code")
            assert "fault.elf" not in ps, f"faulted task still listed:\n{ps[-400:]}"
            results.append(("survives", True, "shell alive, faulted tasks gone, region reused"))
        except Exception as e:                 # noqa: BLE001
            results.append(("survives", False, str(e)))
    finally:
        g.close()
    return results


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--iso", default="nimixos.iso")
    ap.add_argument("--bios", default=nq.DEFAULT_BIOS)
    ap.add_argument("--kernel", default=os.path.join(ROOT, "build/kernel-monolithic"))
    ap.add_argument("--only", choices=("devices", "crashes"))
    ap.add_argument("--one", help="run just test_<name> (a test taking tmp, iso, bios), for quick iteration")
    a = ap.parse_args()
    results = []
    with tempfile.TemporaryDirectory(prefix="nimix-dev-") as tmp:
        if a.one:
            results += globals()["test_" + a.one](tmp, a.iso, a.bios)
            a.only = "none"
        if a.only in (None, "devices"):
            results += test_devices(tmp, a.iso, a.bios)
        if a.only in (None, "crashes"):
            results += test_user_faults(tmp, a.iso, a.bios, a.kernel)
            results += test_buffers(tmp, a.iso, a.bios)
            results += test_clock(tmp, a.iso, a.bios)
            results += test_libc(tmp, a.iso, a.bios)
            results += test_fpu(tmp, a.iso, a.bios)
            results += test_display(tmp, a.iso, a.bios)
            results += test_display_modes(tmp, a.iso, a.bios)
            results += test_raylib(tmp, a.iso, a.bios)
            results += test_nim_raylib(tmp, a.iso, a.bios)
            results += test_raylib_keys(tmp, a.iso, a.bios)
            results += test_raylib_mouse(tmp, a.iso, a.bios)
            results += test_abi_hostile(tmp, a.iso, a.bios)
            results += test_channels(tmp, a.iso, a.bios)
            results += test_isolation(tmp, a.iso, a.bios)
            results += test_spawn(tmp, a.iso, a.bios)
            results += test_self_grant(tmp, a.iso, a.bios)
            results += test_channel_hog(tmp, a.iso, a.bios)
            results += test_slow_disk(tmp, a.iso, a.bios)
            results += test_leaks(tmp, a.iso, a.bios)
            results += test_dispatcher(tmp, a.iso, a.bios)
            results += test_wake(tmp, a.iso, a.bios)
            results += test_keyboard_isolation(tmp, a.iso, a.bios)
            results += test_display_isolation(tmp, a.iso, a.bios)
            results += test_sound_port(tmp, a.iso, a.bios)
            results += test_audio(tmp, a.iso, a.bios)
            results += test_disk_port(tmp, a.iso, a.bios)
            results += test_files(tmp, a.iso, a.bios)
            results += test_stack_guard(tmp, a.iso, a.bios)
            results += test_crashes(tmp, a.iso, a.bios, a.kernel)
    for name, ok, msg in results:
        print(f"{'PASS' if ok else 'FAIL'}: {name:12} {msg}")
    failed = sum(not ok for _, ok, _ in results)
    print(f"{len(results) - failed}/{len(results)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

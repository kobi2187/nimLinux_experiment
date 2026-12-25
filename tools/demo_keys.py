#!/usr/bin/env python3
"""Demo: keys reach only the program that was given the keyboard.

Boots NimixOS under QEMU (virtio keyboard + GPU). Starts `rlkeys` (a raylib program whose manifest grants
the display and the input port), then `keylog` (a keylogger with NO manifest: it holds nothing and tries
every way to read the keyboard, including the old global event topics). Then types "hello os" through QEMU's
virtual keyboard. Result: the text appears in rlkeys' window (screenshot) and keylog reports it saw nothing.

    python3 tools/demo_keys.py --iso nimixos.iso --out docs/demo

Needs a built ISO and disk image (`make disk-add-apps nimixos.iso`). Writes keys-isolation.png and
keys-isolation.txt (the serial transcript of the interesting lines) into --out.
"""
import argparse, os, struct, sys, tempfile, time, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tests"))
import qemu_devices as q  # noqa: E402


def write_png(path, w, h, rgb):
    raw = b"".join(b"\x00" + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))

    def chunk(tag, data):
        c = struct.pack(">I", len(data)) + tag + data
        return c + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
    open(path, "wb").write(png)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--iso", default="nimixos.iso")
    ap.add_argument("--bios", default="/usr/share/ovmf/OVMF.fd")
    ap.add_argument("--out", default=os.path.join(ROOT, "docs/demo"))
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    text = [("h", 72), ("e", 69), ("l", 76), ("l", 76), ("o", 79), ("spc", 32), ("o", 79), ("s", 83)]
    with tempfile.TemporaryDirectory(prefix="nimix-demo-") as tmp:
        g = q.boot(tmp, iso=a.iso, bios=a.bios, devices=("blk", "gpu", "input"))
        try:
            mark = len(g.out)
            g.type("rlkeys")
            assert g.wait("rlkeys: ready", 90, mark), "rlkeys did not start:\n" + g.text(mark)[-600:]
            time.sleep(1.0)
            g.type("keylog 40")                        # watches every way to read the keyboard for 40 seconds
            assert g.wait("launcher: keylog.elf grants: none", 30, mark), "keylog was granted something:\n" + g.text(mark)[-600:]
            time.sleep(1.0)
            for name, code in text:
                seen = len(g.out)
                g.qmp.send_key(name)
                assert g.wait(f"rlkeys: key {code}", 20, seen), f"rlkeys never saw {name}"
                time.sleep(0.4)
            time.sleep(0.8)
            ppm = os.path.join(tmp, "shot.ppm")
            g.qmp.screendump(ppm, device="gpu0")
            w, h, px = q.read_ppm(ppm)
            write_png(os.path.join(a.out, "keys-isolation.png"), w, h, px)
            g.qmp.send_key("q")
            assert g.wait("rlkeys: ok", 30, mark), "rlkeys did not quit"
            verdict = g.wait("keylog: got nothing", 60, mark) or g.wait("keylog: LEAK", 1, mark)
            out = g.text(mark)
            lines = [l for l in out.splitlines()
                     if any(k in l for k in ("rlkeys: ", "keylog: ", "launcher: rlkeys", "launcher: keylog"))]
            open(os.path.join(a.out, "keys-isolation.txt"), "w").write("\n".join(lines) + "\n")
            print("\n".join(lines))
            assert verdict and "keylog: LEAK" not in out, "the keylogger saw something"
            assert 'text="hello os"' in out, "rlkeys did not collect the typed text"
            print("DEMO OK: screenshot", os.path.join(a.out, "keys-isolation.png"))
        finally:
            g.close()


if __name__ == "__main__":
    main()

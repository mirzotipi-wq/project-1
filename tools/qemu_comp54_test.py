#!/usr/bin/env python3
"""Phase 54 compositor evidence harness.

Boots the real aarch64 kernel under QEMU, captures two known `comp motion`
poses to prove the tile moves on the panel, and runs `comp test`. The kernel builds
a five-layer POS scene in a 1280x800 back buffer, animates a tile over a 60 Hz
software vblank while an 80-line receipt prints on a background thread, presents
only damaged rectangles, moves the cursor plane, scrolls a taller list, and
checks the front/back buffers. The harness independently inspects the final QEMU
screendump at exact scene pixels, then arms the test-only dropped-present fault.
The stale status card must be visible in a second screendump and the kernel must
print FAIL; repair must return the exact original image and snapshot.

    zig build
    python3 tools/qemu_comp54_test.py

QEMU=/path/to/qemu-system-aarch64 may override the binary.
"""

from __future__ import annotations

import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from qemu_vfs_test import Failure, Machine, check, log  # noqa: E402

SHOT_DIR = Path(__file__).resolve().parent.parent / "docs" / "screenshots"

BG = (8, 11, 16)
HEADER = (18, 28, 44)
HEADER_ACCENT = (36, 120, 220)
PANEL = (20, 27, 37)
STATUS_GREEN = (30, 110, 76)
STATUS_AMBER = (138, 82, 40)
TILE_INNER = (32, 48, 70)
CURSOR_INK = (245, 248, 252)
SCROLL_FINAL = (82, 132, 136)
SENTINEL = (255, 0, 255)

STATUS_RECT = (660, 110, 1000, 320)


def load_rgb(ppm: Path):
    try:
        from PIL import Image
    except ImportError as exc:
        raise Failure(f"Pillow is required to inspect the screendump: {exc}")
    deadline = time.time() + 5.0
    while not ppm.exists() and time.time() < deadline:
        time.sleep(0.05)
    check(ppm.exists(), f"screendump did not produce {ppm}")
    with Image.open(ppm) as image:
        return image.convert("RGB")


def parse_evidence(output: str) -> int:
    check("comp target  : PASS 1280x800 bgrx8888, back 4096000 B" in output,
          "compositor target geometry did not match:\n" + output[-5000:])
    check("comp double  : PASS" in output,
          "front-buffer double-buffer boundary did not pass:\n" + output[-5000:])
    check("comp layers  : PASS 5 layers, z-order header>receipt>status>scroll>tile" in output,
          "layer tree did not compose five layers:\n" + output[-5000:])
    damage = re.search(
        r"comp damage  : PASS 75 frames, max (\d+) px \((\d+)\.(\d+)%\), avg (\d+) px",
        output,
    )
    check(damage is not None, "damage proof missing or not PASS:\n" + output[-5000:])
    max_px = int(damage.group(1))
    pct_tenths = int(damage.group(2)) * 10 + int(damage.group(3))
    check(max_px > 0 and pct_tenths < 200,
          f"animation damage covered too much of the frame: {max_px} px ({pct_tenths / 10:.1f}%)")
    check("comp cursor  : PASS 24x32 at 830,650, old 0xff080b10, new 0xfff5f8fc" in output,
          "cursor plane did not restore its old pixels and draw the new one:\n" + output[-5000:])
    check("comp scroll  : PASS source 0->140, 2 steps, hardware 0 software 2" in output,
          "scrolling viewport proof did not pass:\n" + output[-5000:])
    anim = re.search(
        r"comp anim    : PASS 75 frames, (\d+)\.(\d+) fps, avg (\d+) ms, max (\d+) ms, late (\d+)",
        output,
    )
    check(anim is not None, "animation cadence proof missing or not PASS:\n" + output[-5000:])
    fps_tenths = int(anim.group(1)) * 10 + int(anim.group(2))
    max_ms = int(anim.group(4))
    late = int(anim.group(5))
    check(fps_tenths >= 595, f"animation averaged only {fps_tenths / 10:.1f} fps")
    check(max_ms <= 30 and late <= 1,
          f"animation had {late} late frame(s), max interval {max_ms} ms")
    timing = re.search(
        r"comp timing  : render (\d+) us, present (\d+) us, total (\d+) us/frame",
        output,
    )
    check(timing is not None, "render/present timing missing:\n" + output[-5000:])
    check(int(timing.group(1)) > 0 and int(timing.group(2)) > 0,
          "render or present time was not measured")
    receipt = re.search(
        r"comp receipt : PASS 80 lines, active (\d+)/75 frames, thread spawned",
        output,
    )
    check(receipt is not None, "background receipt did not complete:\n" + output[-5000:])
    active = int(receipt.group(1))
    check(active >= 20, f"receipt only overlapped {active} animation frames")
    check("comp status  : PASS front 0xff1e6e4c, back 0xff1e6e4c, before 0xff8a5228" in output,
          "final status transition did not reach both buffers:\n" + output[-5000:])
    check("comp pixels  : PASS bg 0xff080b10 header 0xff121c2c panel 0xff141b25 tile 0xff203046" in output,
          "scene pixel readback did not pass:\n" + output[-5000:])
    present = re.search(
        r"comp present : PASS front/back synchronized yes, snapshot 0x([0-9a-f]{8})",
        output,
    )
    check(present is not None, "front/back synchronization did not pass:\n" + output[-5000:])
    check("comp sentinel: PASS outside-damage pixel 0xffff00ff at 1279,799" in output,
          "partial present overwrote the outside-damage sentinel:\n" + output[-5000:])
    check("comp verdict : PASS" in output, "compositor verdict is not PASS:\n" + output[-5000:])
    check("comp verdict : FAIL" not in output, "PASS output also contains a FAIL verdict")
    return int(present.group(1), 16)


def check_final_pixels(image) -> None:
    check(image.size == (1280, 800), f"screendump is {image.size}, expected 1280x800")
    checks = (
        ("background", (5, 760), BG),
        ("header", (1250, 20), HEADER),
        ("header accent", (1250, 77), HEADER_ACCENT),
        ("receipt panel", (60, 180), PANEL),
        ("approved status", (680, 130), STATUS_GREEN),
        ("tile", (950, 630), TILE_INNER),
        ("cursor", (842, 666), CURSOR_INK),
        ("scrolled list", (670, 360), SCROLL_FINAL),
        ("outside-damage sentinel", (1279, 799), SENTINEL),
    )
    for name, (x, y), expected in checks:
        actual = image.getpixel((x, y))
        check(actual == expected, f"{name} pixel at {x},{y} is {actual}, expected {expected}")


def check_bad_pixels(image) -> None:
    check(image.getpixel((680, 130)) == STATUS_AMBER,
          f"dropped present did not leave the amber status visible: {image.getpixel((680, 130))}")
    check(image.getpixel((950, 630)) == TILE_INNER, "negative control disturbed the tile")
    check(image.getpixel((842, 666)) == CURSOR_INK, "negative control disturbed the cursor")
    check(image.getpixel((670, 360)) == SCROLL_FINAL, "negative control disturbed the scroll viewport")
    check(image.getpixel((1279, 799)) == SENTINEL, "negative control disturbed the sentinel")


def diff_bbox(a, b):
    from PIL import ImageChops
    return ImageChops.difference(a, b).getbbox()


def main() -> int:
    machine = Machine("comp54", None, disk=False)
    try:
        info = machine.cmd("comp info", 20.0)
        check("bounded 16-layer tree" in info and "double-buffered damage" in info,
              "comp info did not describe the tree/present path:\n" + info[-2500:])
        check("software vblank" in info and "cursor plane" in info and "scanout-scroll" in info,
              "comp info did not describe cadence/cursor/scroll:\n" + info[-2500:])

        # Two known poses captured by separate commands prove the tile layer really
        # moves on the panel; this does not depend on the animation's serial lines.
        m0 = machine.cmd("comp motion 0", 30.0)
        check("comp motion  : PASS frame 0 at 860,540" in m0, "motion pose 0 missing:\n" + m0[-2000:])
        shot0 = machine.dir / "comp54-motion0.ppm"
        machine.qmp.screendump(shot0)
        image0 = load_rgb(shot0)
        m45 = machine.cmd("comp motion 45", 30.0)
        check("comp motion  : PASS frame 45 at 895,555" in m45, "motion pose 45 missing:\n" + m45[-2000:])
        shot45 = machine.dir / "comp54-motion45.ppm"
        machine.qmp.screendump(shot45)
        image45 = load_rgb(shot45)
        check(image0.size == (1280, 800) and image45.size == (1280, 800),
              "motion screendumps are not 1280x800")
        check(image0.getpixel((880, 580)) == TILE_INNER and image45.getpixel((915, 595)) == TILE_INNER,
              "motion poses do not show the tile at their reported coordinates")
        check(image0.getpixel((5, 760)) == BG and image45.getpixel((5, 760)) == BG,
              "motion poses changed the frame background")
        check(diff_bbox(image0, image45) is not None,
              "two motion poses produced an identical panel")

        good = machine.cmd("comp test", 90.0)
        log(good[-1600:].strip())
        snapshot = parse_evidence(good)
        final_ppm = machine.dir / "comp54-good.ppm"
        machine.qmp.screendump(final_ppm)
        final_image = load_rgb(final_ppm)
        check_final_pixels(final_image)

        inject = machine.cmd("comp inject", 20.0)
        check("comp inject  : armed" in inject, "the dropped-present fault did not arm:\n" + inject[-1500:])
        bad = machine.cmd("comp test", 90.0)
        log(bad[-1100:].strip())
        check("comp status  : FAIL" in bad, "stale status card was not rejected:\n" + bad[-5000:])
        check("comp present : FAIL" in bad, "stale front/back buffers were not rejected:\n" + bad[-5000:])
        check("comp verdict : FAIL" in bad, "faulted compositor still claimed PASS:\n" + bad[-5000:])
        for unaffected in (
            "comp target  : PASS",
            "comp layers  : PASS",
            "comp damage  : PASS",
            "comp double  : PASS",
            "comp cursor  : PASS",
            "comp scroll  : PASS",
            "comp receipt : PASS",
            "comp pixels  : PASS",
            "comp sentinel: PASS",
        ):
            check(unaffected in bad, f"dropped present disturbed an unrelated check: {unaffected}\n" + bad[-5000:])
        # Cadence/timing are intentionally not in this set: a host/TCG stall can
        # delay the animation while the dropped-present control is otherwise
        # correct. The clean run above still enforces the full timing budget.
        bad_ppm = machine.dir / "comp54-bad.ppm"
        machine.qmp.screendump(bad_ppm)
        bad_image = load_rgb(bad_ppm)
        check_bad_pixels(bad_image)
        bbox = diff_bbox(final_image, bad_image)
        check(bbox is not None, "dropped-present fault produced an identical screenshot")
        sx0, sy0, sx1, sy1 = STATUS_RECT
        check(bbox[0] >= sx0 and bbox[1] >= sy0 and bbox[2] <= sx1 and bbox[3] <= sy1,
              f"fault changed pixels outside the status card: {bbox}")

        repair = machine.cmd("comp repair", 20.0)
        check("comp inject  : cleared" in repair, "the fault did not clear:\n" + repair[-1500:])
        final = machine.cmd("comp test", 90.0)
        log(final[-1100:].strip())
        final_snapshot = parse_evidence(final)
        check(final_snapshot == snapshot,
              f"repaired snapshot {final_snapshot:#x} != original {snapshot:#x}")
        final_ppm = machine.dir / "comp54-repaired.ppm"
        machine.qmp.screendump(final_ppm)
        repaired_image = load_rgb(final_ppm)
        check_final_pixels(repaired_image)
        check(diff_bbox(final_image, repaired_image) is None,
              "repaired screendump differs from the original final image")

        try:
            SHOT_DIR.mkdir(parents=True, exist_ok=True)
            repaired_image.save(SHOT_DIR / "comp54-card.png")
        except OSError as exc:
            log(f"[comp54] screenshot archive skipped: {exc}")

        log(f"phase 54 compositor: PASS snapshot=0x{snapshot:08x} "
            f"layers=5 frames=75 receipt=80 cursor=24x32")
        log("negative control: PASS (dropped status present rejected visibly, then repaired)")
        return 0
    finally:
        machine.close()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Failure as exc:
        print(f"FAIL: {exc}", file=sys.stderr, flush=True)
        sys.exit(1)

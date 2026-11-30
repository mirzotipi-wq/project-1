#!/usr/bin/env python3
"""Phase 55 UI toolkit evidence harness.

Boots the real aarch64 kernel under QEMU and runs `ui test`: a settings screen
described entirely through the retained widget tree, flex layout, token styles,
focus routing, events and bounded invalidation, rendered through the phase-54
compositor layer. The harness parses the UI evidence, checks exact probes in the
QEMU screendump, then arms the test-only missing-theme-transition fault. The
negative run must visibly stay dark and print only the expected theme/verdict
FAIL lines; repair must return the identical snapshot and image.

    zig build
    python3 tools/qemu_ui55_test.py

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

LIGHT_BG = (242, 245, 248)
LIGHT_CARD = (255, 255, 255)
LIGHT_ACCENT = (31, 100, 200)
LIGHT_RING = (179, 92, 0)
DARK_BG = (12, 17, 22)
DARK_ACCENT = (47, 120, 220)
DARK_RING = (255, 206, 84)
PROBE_NAMES = {"bg", "header", "card", "active", "save", "ring"}
GOOD_SNAPSHOT = 0xE8B5F445
BAD_SNAPSHOT = 0x9EF7CD93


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


def parse_probes(output: str) -> dict[str, tuple[tuple[int, int, int], int, int]]:
    probes: dict[str, tuple[tuple[int, int, int], int, int]] = {}
    for match in re.finditer(
        r"ui pixel   : (\w+) 0x([0-9a-f]{6}) at (-?\d+),(-?\d+)", output
    ):
        name = match.group(1)
        color = int(match.group(2), 16)
        rgb = ((color >> 16) & 0xFF, (color >> 8) & 0xFF, color & 0xFF)
        probes[name] = (rgb, int(match.group(3)), int(match.group(4)))
    check(set(probes) == PROBE_NAMES, f"UI probes are {sorted(probes)}, expected {sorted(PROBE_NAMES)}")
    check(len({(x, y) for _, x, y in probes.values()}) == len(PROBE_NAMES),
          "UI probes do not select distinct screen points")
    return probes


def parse_evidence(output: str) -> tuple[int, dict[str, tuple[tuple[int, int, int], int, int]]]:
    for line in (
        "ui build    : PASS 38 nodes, retained tree, 3 actions",
        "ui layout   : PASS 1280x800, root inset, 0 overflow",
        "ui focus    : PASS 3 focusables, save -> toggle_theme -> cancel, ring 3 px",
        "ui event    : PASS tab handled, pointer toggle_theme, enter cancel",
        "ui theme    : PASS light palette, toggle text LIGHT",
        "ui pixels   : PASS",
        "ui verdict  : PASS",
    ):
        check(line in output, f"missing UI evidence {line!r}:\n" + output[-5000:])
    check("ui theme    : FAIL" not in output and "ui verdict  : FAIL" not in output,
          "PASS output contains a FAIL line:\n" + output[-5000:])

    inval = re.search(
        r"ui inval    : PASS focus damage (\d+) px / (\d+) rects, frame (\d+) px",
        output,
    )
    check(inval is not None, "invalidation evidence missing or not PASS:\n" + output[-5000:])
    damaged, rects, frame = (int(v) for v in inval.groups())
    check(damaged == 23954 and rects == 3 and frame == 1024000,
          f"focus invalidation changed: {damaged}/{frame} px, {rects} rects "
          "(expected 23954/1024000 px, 3 rects)")

    present = re.search(
        r"ui present  : PASS layer 1280x800, synchronized yes, snapshot 0x([0-9a-f]{8})",
        output,
    )
    check(present is not None, "UI layer was not synchronized:\n" + output[-5000:])
    snapshot = int(present.group(1), 16)
    check(snapshot == GOOD_SNAPSHOT,
          f"normal snapshot 0x{snapshot:08x} != expected 0x{GOOD_SNAPSHOT:08x}")

    return snapshot, parse_probes(output)


def parse_negative(output: str) -> tuple[int, dict[str, tuple[tuple[int, int, int], int, int]]]:
    for line in (
        "ui build    : PASS 38 nodes, retained tree, 3 actions",
        "ui layout   : PASS 1280x800, root inset, 0 overflow",
        "ui focus    : PASS 3 focusables, save -> toggle_theme -> cancel, ring 3 px",
        "ui event    : PASS tab handled, pointer toggle_theme, enter cancel",
        "ui inval    : PASS",
        "ui present  : PASS layer 1280x800, synchronized yes",
        "ui pixels   : PASS",
        "ui theme    : FAIL dark palette, toggle text DARK",
        "ui verdict  : FAIL",
    ):
        check(line in output, f"negative UI evidence missing {line!r}:\n" + output[-5000:])
    present = re.search(
        r"ui present  : PASS layer 1280x800, synchronized yes, snapshot 0x([0-9a-f]{8})",
        output,
    )
    check(present is not None, "negative UI layer snapshot missing:\n" + output[-5000:])
    snapshot = int(present.group(1), 16)
    check(snapshot == BAD_SNAPSHOT,
          f"negative snapshot 0x{snapshot:08x} != expected 0x{BAD_SNAPSHOT:08x}")
    return snapshot, parse_probes(output)


def check_probes(image, probes) -> None:
    check(image.size == (1280, 800), f"screendump is {image.size}, expected 1280x800")
    for name, (expected, x, y) in probes.items():
        actual = image.getpixel((x, y))
        check(actual == expected, f"{name} probe at {x},{y} is {actual}, expected {expected}")


def check_positive_pixels(image, probes) -> None:
    check_probes(image, probes)
    check(probes["bg"][0] == LIGHT_BG, f"background probe is {probes['bg'][0]}, expected light")
    check(probes["header"][0] == LIGHT_CARD, "header is not the light surface")
    check(probes["card"][0] == LIGHT_CARD, "card is not the light surface")
    check(probes["active"][0] == LIGHT_ACCENT, "active navigation is not the light accent")
    check(probes["save"][0] == LIGHT_ACCENT, "primary action is not the light accent")
    check(probes["ring"][0] == LIGHT_RING, "focus ring is not the light focus token")
    check(image.getpixel((2, 2)) == LIGHT_BG, "screen background is not the light theme")
    check(image.getpixel((284, 368)) == LIGHT_ACCENT,
          "active navigation pixel is not the light accent")


def check_negative_pixels(image, probes) -> None:
    check_probes(image, probes)
    check(image.getpixel((2, 2)) == DARK_BG,
          f"faulted panel stayed {image.getpixel((2, 2))}, expected visibly dark")
    check(image.getpixel((284, 368)) == DARK_ACCENT,
          "faulted panel did not retain the dark active navigation token")
    check(image.getpixel((1071, 702)) == DARK_RING,
          "faulted panel did not retain the dark focus ring")
    check(probes["bg"][0] == DARK_BG and probes["active"][0] == DARK_ACCENT,
          "faulted UI probes do not describe the dark palette")


def diff_bbox(a, b):
    from PIL import ImageChops
    return ImageChops.difference(a, b).getbbox()


def main() -> int:
    machine = Machine("ui55", None, disk=False)
    try:
        info = machine.cmd("ui info", 20.0)
        for line in (
            "bounded 64-node retained tree, no allocation",
            "row/column flex with padding, gap, basis, grow, min/max",
            "token styles and dark/light themes",
            "tab/arrow routing, focus ring, visible/enabled filtering",
            "pointer hit-test and key activation to action ids",
            "bounded damage from layout, focus and theme changes",
        ):
            check(line in info, f"ui info did not describe {line!r}:\n" + info[-2500:])

        good = machine.cmd("ui test", 90.0)
        log(good[-1900:].strip())
        snapshot, probes = parse_evidence(good)
        good_ppm = machine.dir / "ui55-good.ppm"
        machine.qmp.screendump(good_ppm)
        good_image = load_rgb(good_ppm)
        check_positive_pixels(good_image, probes)

        inject = machine.cmd("ui inject", 20.0)
        check("ui inject   : armed" in inject, "the missing-theme fault did not arm:\n" + inject[-1500:])
        bad = machine.cmd("ui test", 90.0)
        log(bad[-1400:].strip())
        check("ui theme    : FAIL" in bad, "faulted UI still reported a light theme:\n" + bad[-5000:])
        check("ui verdict  : FAIL" in bad, "faulted UI still claimed PASS:\n" + bad[-5000:])
        for unaffected in (
            "ui build    : PASS",
            "ui layout   : PASS",
            "ui focus    : PASS",
            "ui event    : PASS",
            "ui inval    : PASS",
            "ui present  : PASS",
            "ui pixels   : PASS",
        ):
            check(unaffected in bad, f"fault disturbed an unrelated UI check: {unaffected}\n" + bad[-5000:])
        check(bad.count(" : FAIL") == 2,
              "the missing-theme fault produced more than the two expected failures:\n" + bad[-5000:])

        bad_snapshot, bad_probes = parse_negative(bad)
        check(bad_snapshot == BAD_SNAPSHOT,
              f"negative snapshot 0x{bad_snapshot:08x} != expected 0x{BAD_SNAPSHOT:08x}")
        bad_ppm = machine.dir / "ui55-bad.ppm"
        machine.qmp.screendump(bad_ppm)
        bad_image = load_rgb(bad_ppm)
        check_negative_pixels(bad_image, bad_probes)
        bbox = diff_bbox(good_image, bad_image)
        check(bbox is not None, "missing-theme fault produced an identical panel")
        check(bbox[0] <= 2 and bbox[1] <= 2 and bbox[2] >= 1200 and bbox[3] >= 700,
              f"theme fault did not visibly change the frame: {bbox}")

        repair = machine.cmd("ui repair", 20.0)
        check("ui inject   : cleared" in repair, "the fault did not clear:\n" + repair[-1500:])
        final = machine.cmd("ui test", 90.0)
        log(final[-1000:].strip())
        final_snapshot, final_probes = parse_evidence(final)
        check(final_snapshot == snapshot,
              f"repaired snapshot {final_snapshot:#x} != original {snapshot:#x}")
        check(final_probes == probes, "repaired UI probes differ from the original")
        repaired_ppm = machine.dir / "ui55-repaired.ppm"
        machine.qmp.screendump(repaired_ppm)
        repaired_image = load_rgb(repaired_ppm)
        check(diff_bbox(good_image, repaired_image) is None,
              "repaired screendump differs from the original")

        SHOT_DIR.mkdir(parents=True, exist_ok=True)
        good_image.save(SHOT_DIR / "ui55-settings.png")
        log(f"phase 55 UI toolkit: PASS snapshot=0x{snapshot:08x} nodes=38 focus=3")
        log("negative control: PASS (missing light-theme transition visibly rejected, then repaired)")
        return 0
    finally:
        machine.close()


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Failure as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        raise SystemExit(1)

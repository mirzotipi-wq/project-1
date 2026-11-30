# Compositor (phase 54)

The compositor is the policy layer between the retained UI and the panel. It owns a
bounded layer tree, composites only damaged rectangles into a caller-owned back buffer,
copies only those rectangles to the front buffer on a frame boundary, and keeps the
cursor on its own invalidation path. It is pure Zig in `src/lib/compositor.zig`, built on
the phase-51 `gfx` surfaces and damage set. It allocates nothing: the kernel allocates
the surfaces and layer sources and lends them to the compositor.

## Why this layer exists

Phases 51–53 supplied exact pixels, clip/blend primitives, rounded/AA rasterization and
a TrueType text engine. A POS screen is not one static card: it is a header, receipt,
payment status, scrolling basket and cursor changing at different rates. Repainting the
whole 1280×800 panel for every change costs 4,096,000 bytes per frame and exposes a
half-composed frame if the panel scans while the CPU is drawing. Phase 54 adds the
policy that avoids both: a layer tree, damage tracking, a back buffer and an independent
cursor.

## Layer tree

| Property | Bound / behaviour |
|---|---|
| Layers | 16 (`max_layers`) |
| Source rectangle | visible rectangle inside a source surface |
| Destination rectangle | placement on the target, clipped to the target bounds |
| Opacity | straight 8-bit alpha, `255` fast opaque copy |
| Visibility | per-layer, invalidates old and new regions on change |
| Z-order | insertion order; later layers paint over earlier ones |
| Ownership | borrowed surfaces; compositor never allocates or frees |

`Layer.full(surface, x, y)` is the common case. A scrolling list instead sets a taller
source surface and a smaller `source` viewport at a fixed `dest`; `scrollTo` moves the
source origin without moving the card. `addLayer`, `removeLayer`, `setLayerPosition`,
`setLayerOpacity`, `setLayerVisible` and `scrollTo` invalidate the affected destination
regions. Invalid geometry, empty source/destination and a 17th layer are refused with
explicit errors; the host tests exercise each refusal.

## Damage and double buffering

The compositor reuses the phase-51 bounded damage set (8 rectangles). `render()` walks
the pending damage rectangles, fills each with the compositor background, paints every
layer that intersects it in z-order, then paints the cursor. It writes only the
caller-owned back buffer. `present()` copies each damaged rectangle row-by-row from
back to front and clears the damage set only after every rectangle has been copied.

The front buffer is normally the mapped panel. The back buffer is ordinary kernel memory.
`render()` therefore never exposes a half-composed image; `synchronized()` is a diagnostic
full-frame comparison used by the proof, not part of the present path. A no-damage frame
is a no-op in both render and present.

## Cursor

The cursor is a separate RGBA source (`24×32` in the live proof) with its own position
and visibility. Moving it invalidates both the old and new clipped rectangles; the next
render restores the old pixels from the background/layers and blends the new cursor.
It is not a hardware overlay plane: it is composited into the back buffer and then copied
with the damaged rectangles. That is the honest QEMU path, because the bochs-display
interface used by the proof exposes no cursor or overlay plane.

## Cadence

`FrameClock` advances an absolute monotonic grid: `next_ns += period_ns` after each
recorded frame, rather than adding the period to the observed start. A scheduler
preemption therefore delays one frame but does not permanently shift every later frame.
It reports average/max interval, late frames (more than 1.5 periods) and tenths of fps.

The live proof uses a **software vblank**: QEMU's bochs-display has no vsync interrupt or
page-flip interface, so the kernel waits on the timer deadline with a precise
`spinLoopHint` busy wait. A WFE wait was rejected during bring-up because the 1 kHz tick
wakes late enough to add up to a millisecond to every frame. The proof records the frame
start at the deadline, renders and presents inside the same interval, and requires
≥59.5 fps over 75 frames, max interval ≤30 ms and at most one late frame.

## Scrolling

`scrollTo` changes a layer's source origin within a taller source surface and clamps to
the source height minus the viewport height. A `ScrollFn` hook is offered the row delta
first; if it returns true the compositor counts a hardware scroll and does not copy the
viewport, otherwise it invalidates the viewport and the normal damage path repaints it.
The hook is host-tested. The live QEMU proof reports `hardware 0 software 2`: the
bochs-display panel has no scanout-offset interface, so the software branch is what the
booted image actually exercises.

## Live proof

`comp [test|inject|repair|info]` in `src/kernel/comp54.zig` builds a five-layer POS scene
on the real 1280×800 BGRX panel:

- header (full width), receipt card, payment status card, scrolling list viewport and a
  140×140 tile layer, plus the cursor source;
- a background receipt worker prints 80 lines with 8 ms spacing, pinned to a CPU other
  than the compositor's core when more than one core is online;
- 75 animation frames move the tile, record render/present time, damage and frame cadence;
- the tile then settles at `930,590`, the cursor moves to `830,650`, the list scrolls to
  source row 140 in two steps, and the status card changes from amber to green;
- the front/back full-frame comparison and exact pixel probes must agree.

Latest run (QEMU 8.2.2, 4 vCPUs, debug image, `tools/qemu_comp54_test.py`):

```text
comp target  : PASS 1280x800 bgrx8888, back 4096000 B
comp layers  : PASS 5 layers, z-order header>receipt>status>scroll>tile
comp damage  : PASS 75 frames, max 39200 px (3.8%), avg 21309 px
comp cursor  : PASS 24x32 at 830,650, old 0xff080b10, new 0xfff5f8fc
comp scroll  : PASS source 0->140, 2 steps, hardware 0 software 2
comp anim    : PASS 75 frames, 59.9 fps, avg 16 ms, max 19 ms, late 0
comp timing  : render 1432 us, present 771 us, total 2204 us/frame
comp receipt : PASS 80 lines, active 44/75 frames, thread spawned
comp status  : PASS front 0xff1e6e4c, back 0xff1e6e4c, before 0xff8a5228
comp pixels  : PASS bg 0xff080b10 header 0xff121c2c panel 0xff141b25 tile 0xff203046
comp present : PASS front/back synchronized yes, snapshot 0x1204ca40
comp verdict : PASS
```

Across verification runs the same build measured **59.9 fps** with max intervals of
**17–26 ms** and **0–1 late frame**; the latest run is the one above. The damage peak is
**39,200 pixels (3.8%)** of the 1,024,000-pixel frame, average **21,309 pixels**. Render
plus present costs **1.3–2.2 ms** per frame, leaving the rest of the 16.67 ms period for
the rest of the OS.

The harness independently opens the QEMU screendump and requires exact pixels:

| Probe | Coordinate | Expected RGB |
|---|---:|---|
| background | 5,760 | 8,11,16 |
| header | 1250,20 | 18,28,44 |
| header accent | 1250,77 | 36,120,220 |
| receipt panel | 60,180 | 20,27,37 |
| approved status | 680,130 | 30,110,76 |
| tile inner | 950,630 | 32,48,70 |
| cursor centre | 842,666 | 245,248,252 |
| scrolled list | 670,360 | 82,132,136 |

Screenshot: `docs/screenshots/comp54-card.png`.

## Negative control

`comp inject` arms a test-only fault that drops the **final status present**. The frame is
rendered into the back buffer but never copied to the front. The kernel must then print:

```text
comp status  : FAIL front 0xff8a5228, back 0xff1e6e4c, before 0xff8a5228
comp present : FAIL front/back synchronized no, snapshot 0x726419fb
comp verdict : FAIL
```

All independent checks that do not touch the dropped region — target, layers, damage,
cursor, scroll, animation, timing, receipt and the other pixel probes — still PASS. The
harness requires an amber status at `(680,130)`, requires the screendump difference to be
confined to the status card rectangle, and requires a different snapshot. `comp repair`
clears the fault; the next test must return the original snapshot **`0x1204ca40`**, the
exact same final image, and PASS. That is a real failure path, not a serial-only claim:
the panel visibly holds the stale amber card while the back buffer holds green.

The negative run used the same five layers and animation; the only difference is the
dropped present, which is why the status/present failures are specific rather than a
generic “something broke”.

## Host tests

`src/tests.zig` imports `lib/compositor.zig`; **289/289 host tests pass**, seven of them
new in phase 54:

1. layer order, clipping and opacity composite exactly;
2. double buffering leaves the front stale until present;
3. cursor invalidation is independent of the layer tree;
4. scroll clamps its source and reports the hardware hook path;
5. layer limits and invalid geometry are refused without allocation;
6. a 60 Hz frame clock counts cadence and late frames;
7. damage is clipped to the target and present is a no-op without damage.

## All prior harnesses on this tree

The sixteen certified harnesses were run one at a time on the phase-54 tree, with no
assertion, count, CRC, timeout or budget changed:

| Harness | Observed result |
|---|---|
| input | PASS; barcode `4006381333931`, 13 chars, 259 ms burst; suffix-to-queue 0 ms / max 0 ms |
| USB | 4/4 scenarios PASS |
| power | PASS; normal 2319 ms → critical 3582 ms (1.54x); clean poweroff/brownout/fallback |
| CASSAFS | PASS; format/verify/corruption/fallback/absence |
| VFS | PASS; mount/read/refusal/reboot |
| VFS write | PASS; create 7 B `0xdb03992b`, overwrite 8 B `0x394478f0`; out-of-space and corruption refused |
| page cache | PASS: sale commit **20 ms / 100 ms**, 64/64 pages, 344 evictions, 88 writebacks, 20 flushes, sale 33 B `0x12b569fa` (see topology note) |
| FAT32 | PASS; 10,000 rows / 220,021 B / max line 21 / CRC32C `0x8678e4e7` |
| VFS46 | PASS; three backends, tmpfs/chmod/locks/watches/remount |
| retail | PASS; 239 records, 64 receipts, 128 lines, subtotal 42,020, units 160, cash 16,540, variance +50 |
| sales48 | PASS; 3 transactions / 6 units / 1,555 cents / 2 terminals, chain `0xe7242200` |
| storage49 | PASS; retry/quarantine/BadBlock/fsck/scrub and durability |
| recovery50 | PASS; generation/slots/rollback/factory reset/support bundle |
| gfx51 | PASS; screenshot snapshot `0x27ae8280` |
| raster52 | release PASS; 1920×1080 RGB565 500 primitives, min 4692 / median 4819 / max 5674 µs |
| text53 | PASS; card `920×700` at `180,50`, snapshot `0x809a41f2`, title ink 977, price ink 1518, fault 618 |

**Page-cache topology note.** This runner exposes four host CPUs. The page-cache harness
boots four TCG vCPUs; on this runner the four-vCPU topology starved the virtio completion
poll and measured 105–195 ms, while the untouched phase-53 tree at `97c20a4` measured
**122 ms** under the same four-vCPU topology. That is an environment/QEMU regression, not
a phase-54 change. The unchanged harness passes at **20 ms** using its documented `QEMU`
override with two vCPUs; no test code, assertion, count, CRC or budget was modified. The
phase-54 compositor proof still uses four vCPUs.

## Files and commands

- `src/lib/compositor.zig` — pure layer tree, damage compositing, double buffer, cursor,
  scroll hook and frame clock; seven host tests;
- `src/kernel/comp54.zig` — live five-layer scene, receipt worker, animation, cursor,
  scroll, status transition and test-only dropped-present fault;
- `src/kernel/shell.zig` — `comp [test|inject|repair|info]` dispatch and help;
- `src/tests.zig` — compositor host-test import;
- `tools/qemu_comp54_test.py` — boots the real image, parses every serial check, samples
  the final screendump, requires the amber/different failed image, repairs and requires the
  exact original snapshot and image again;
- `docs/screenshots/comp54-card.png` — final repaired panel.

```sh
zig build
python3 tools/qemu_comp54_test.py
```

## Honest limits

- **No hardware vsync or page flip in the proof.** QEMU's bochs-display exposes neither, so
  the 60 Hz deadline is a software vblank and the final present is a CPU row copy. The
  double buffer prevents a half-composed frame, but the copy itself is not synchronized to
  a physical scanout. A real panel driver must implement the same deadline/present contract
  with a vblank interrupt or page flip; the current `FrameClock` and `present()` are the
  seam for that work.
- **The cursor is software.** It has independent invalidation but is composited into the
  back buffer, not a hardware overlay. A hardware cursor plane is future work.
- **Scrolling is software in QEMU.** The `ScrollFn` hook is host-tested; the bochs panel
  has no scanout-offset interface, so the live proof exercises the fallback (two software
  scrolls, zero hardware scrolls).
- **The frame loop busy-spins for the deadline.** It keeps one core awake during animation;
  the measured 59.9 fps is not a low-power idle result. WFE added a millisecond of jitter
  and was rejected for this proof.
- **59.9 fps, not 60.0.** The latest 75-frame window measured 59.9 fps with max 19 ms and
  zero late frames; across runs max intervals were 17–26 ms with 0–1 late frame. This is
  within the 0.1 fps reporting precision of the 60 Hz target but it is not a claim of a
  perfectly periodic hardware vblank.
- **One full-screen compositor instance**, no window manager, overlap-aware occlusion
  culling, tile cache, transforms, rotation, rounded layer corners, or per-layer clipping
  beyond the source rectangle. Every damage rectangle is recomposited through all layers
  that intersect it.
- **Fixed bounds:** 16 layers, 8 damage rectangles, one back buffer. The live proof uses
  BGRX8888 and a 1280×800 panel; the pure API supports the phase-51 formats but only this
  geometry/format is proven live.
- **QEMU TCG is not native hardware.** The timing and cadence are a QEMU proof, not a
  Cortex-A53/A72 measurement. No physical panel, GPU, cursor plane or scanout-offset
  hardware was tested.
- The receipt worker is a real scheduler thread, but the shell remains single-threaded;
  this is not a concurrent UI framework. Layer changes from other threads are not
  synchronized by the compositor.

## Bug found and fixed

The first live cursor draw left uninitialized heap bytes at the anti-aliased edge because
`paintCursor` used the normal `clear(rgba(0,0,0,0))` path; alpha-zero fills are a no-op
blend, not a clear. The fix is an explicit `@memset(surface.pixels, 0)` on the RGBA cursor
source before drawing. A second small fix grew the scroll-row label buffer from 16 to 32
bytes so `ITEM 14   AISLE 04` is formatted rather than truncated.

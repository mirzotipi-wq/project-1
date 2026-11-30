# Phase 55 — UI toolkit core

Status: **shipped**. `src/lib/ui.zig` is the pure toolkit; `src/kernel/ui55.zig`
is the booted proof; `tools/qemu_ui55_test.py` is the independent harness.

## Goal

Describe the UI, do not hand-draw it. A settings screen must be built entirely
from the toolkit, with no pixel positions in the screen description.

The phase scope is deliberately the core, not the widget library: a retained
widget tree, a flex-like constraint layout, token styles and themes, focus
routing, event dispatch and invalidation. Phase 56 adds the controls; phase 57
adds the design system tokens as a product system.

## Architecture

`src/lib/ui.zig` is allocation-free and bounded:

| Part | Implementation |
|---|---|
| retained tree | 64 nodes in a fixed array; parent/first-child/next-sibling links; each node owns up to 96 bytes of UTF-8 text |
| kinds | `column`, `row`, `label`, `button`, `spacer`, `divider` |
| layout | measured bottom-up, arranged top-down; padding, gap, basis width/height, grow weight, min/max width/height and per-child cross alignment |
| text | phase-53 `font.Renderer` measurement and drawing; one line per label/button, clipped by the toolkit surface |
| styles | token resolver: background, foreground, border, padding, gap, radius, font size, minimum height, text centring |
| themes | dark and light palettes over one metric scale |
| focus | tab/shift-tab and linear arrow routing over visible, enabled buttons; checked focus setter; focus ring drawn outside the widget |
| events | pointer down/up hit-testing, enter/space activation, escape clearing, action ids returned to the caller |
| invalidation | bounded `gfx.Damage`, old/new focus rectangles, full-tree damage on layout/theme/text changes, render clears after drawing |
| rendering | fills the damaged rectangles with the theme background, redraws intersecting nodes, clips text and focus rings to that damage |
| compositor bridge | the proof renders into a 1280×800 layer and feeds the toolkit's damage rectangles to `compositor.Compositor`; the compositor presents only those rectangles |

Widget setters validate geometry, parent, style-kind compatibility, text length,
UTF-8, min/max constraints, node capacity, focusability and visibility. There is
no allocation in the tree, layout, event or render path after `Ui.init`.

## Settings screen

`src/kernel/ui55.zig` constructs a **38-node** settings screen with three
actions (`toggle_theme`, `cancel`, `save`). The scene contains **no absolute
pixel positions**: header, sidebar, card, rows, labels, buttons, the spacer and
the footer are all named nodes with styles and constraint roles. Theme metrics
supply the only dimensions (`screen_pad`, `header_h`, `sidebar_w`, `row_h`,
`button_h`, `footer_h`, radii, font sizes).

Visual structure:

- header row: `TERMINAL SETTINGS`, store/terminal identity, phase badge;
- body row: sidebar with `GENERAL/RECEIPTS/PAYMENTS/DISPLAY/DEVICES`, active
  item `DISPLAY`;
- card: `STORE PROFILE` rows, divider, `APPEARANCE` theme and density rows,
  theme toggle;
- footer: `LOCAL SETTINGS / READY`, `CANCEL`, focused `SAVE SETTINGS`.

The theme toggle was exercised through a real pointer event (down/up returns
`toggle_theme`), and the screen transitioned from dark to light for the normal
proof. The screenshot is `docs/screenshots/ui55-settings.png`.

## Evidence

Host suite: **300/300 pass**, up from 290 — ten new toolkit tests covering flex
row/column layout and constraints, malformed parent/text/config/focus and
oversized-constraint rejection, container-only parenting, the 64-node cap,
ancestor-aware hiding for layout/drawing and hiding/disabling for focus/hit,
pointer/keyboard action dispatch, distinct theme palettes, bounded invalidation
and padded-stride rendering.

QEMU 8.2.2, 1280×800 BGRX, exact-panel live proof:

```text
ui build    : PASS 38 nodes, retained tree, 3 actions
ui layout   : PASS 1280x800, root inset, 0 overflow
ui focus    : PASS 3 focusables, save -> toggle_theme -> cancel, ring 3 px
ui event    : PASS tab handled, pointer toggle_theme, enter cancel
ui inval    : PASS focus damage 23954 px / 3 rects, frame 1024000 px
ui theme    : PASS light palette, toggle text LIGHT
ui present  : PASS layer 1280x800, synchronized yes, snapshot 0xe8b5f445
ui pixels   : PASS
ui verdict  : PASS
```

Exact panel probes, parsed from the serial line and checked independently in the
QEMU screendump:

| Probe | Coordinate | RGB |
|---|---:|---:|
| background | 2,2 | 242,245,248 |
| header surface | 48,48 | 255,255,255 |
| card surface | 348,164 | 255,255,255 |
| active navigation | 284,368 | 31,100,200 |
| primary action | 1078,702 | 31,100,200 |
| focus ring | 1071,702 | 179,92,0 |

The focus invalidation is **23,954 pixels in 3 rectangles** of the 1,024,000-pixel
frame, and the harness pins all three numbers rather than accepting any partial
damage. A focus move redraws only the old/new ring regions; it does not repaint
the screen. The layer and front buffer are synchronized after every present.

### Negative control

`ui inject` arms a test-only state fault: the next proof deliberately skips the
dark→light theme transition. The panel is left visibly dark, while the proof
still demands the light palette. The output is:

```text
ui theme    : FAIL dark palette, toggle text DARK
ui present  : PASS layer 1280x800, synchronized yes, snapshot 0x9ef7cd93
ui pixels   : PASS
ui verdict  : FAIL
```

Only `theme` and `verdict` fail; build, layout, focus, event, invalidation,
present and pixel checks stay PASS. The pixel check reports the **actual**
palette probes (dark), which is why it is green in the faulted run. The fault is
a UI state transition fault, not a dropped compositor present.

The QEMU screendump is independently checked for the dark background
`12,17,22` at `2,2`, the dark accent `47,120,220` at `284,368`, the dark focus
ring `255,206,84` at `1071,702`, and a bounding box covering the whole frame.
`ui repair` clears the fault; the next proof returns snapshot
**`0xe8b5f445`** and a byte-identical image.

## Prior harnesses on this tree

Run one at a time on the phase-55 tree and again in fresh clones at the pushed
SHA. QEMU host stalls required isolated unchanged reruns of USB (prompt
timeout), CASSAFS (virtio timeout), power (journal self-test), page cache
(303–306 ms contaminated runs), storage49, recovery50 (virtio timeout and CPU
halt), sales48, comp54 and VFS-write; raster52 was rebuilt from the
documented release image before its run. No assertion, timeout or threshold
was changed. Figures below are the observed range across
the phase-55 main-tree and fresh-clone runs, not a best-case single run;
timing varies with host and QEMU topology.

| Harness | Final observed result |
|---|---|
| comp54 | PASS, **59.8–59.9 fps / avg 16 ms / max 18–29 ms / late 0–1**, snapshot **`0x1204ca40`**, sentinel `0xffff00ff` |
| text53 | PASS, card `0x809a41f2`, title ink 977, fault 618 |
| raster52 | release PASS, 1920×1080 RGB565 500 primitives, **2.6–13.0 ms** min/median/max on the final timed frame (main 3,724/3,740/3,771; fresh clones 3,192/3,279/3,373, 3,459/4,385/4,432, 3,700/4,147/6,731, 3,016/3,097/6,734, 2,887/2,940/2,948 and 4,417/4,889/8,195, 4,763/4,941/11,497, 3,925/3,995/5,134, 2,780/2,868/3,854) |
| gfx51 | PASS, snapshot `0x27ae8280` |
| input | PASS, 13-char barcode, **261–300 ms**, delivery **0 ms** |
| USB | 4/4 scenarios PASS |
| power | PASS, normal **1.8–4.0 s** → critical **3.0–8.5 s (1.3–2.5x)** |
| CASSAFS / VFS / VFS-write | PASS |
| page cache | PASS, sale commit **max 19–60 ms / 100 ms**, 64/64 pages, sale `0x12b569fa` |
| FAT32 / VFS46 | PASS, 10,000 rows / 220,021 B / max line 21 / `0x8678e4e7` |
| retail | PASS, 239 records / 64 receipts / 128 lines |
| sales48 | PASS, 3 transactions / 6 units / 1,555 cents |
| storage49 | PASS, corruption refused `BadCrc` |
| recovery50 | PASS, support bundle 1,312 B / `0x66d093ce`, audit 576 B |

## Limits

- **Single-line text only.** No wrapping, ellipsis, bidi layout, rich text or
  font fallback beyond the phase-53 face/5×7 fallback. A label is clipped by the
  surface, not by an ellipsis policy.
- **No scrolling or virtualisation.** There is no scroll container, sticky
  header, list recycling or nested clip stack; phase 56 can build list controls
  on this core, but this core does not claim them.
- **Flex subset.** No flex shrink, wrapping, baseline alignment, aspect ratio,
  margins or per-side padding; constraints are integer pixels capped at 4096
  (grow weight capped at 1024) and larger values are rejected. Over-constrained
  content can exceed its parent; the settings screen is checked with zero
  overflow, but the toolkit does not silently shrink arbitrary content.
- **Actions belong to buttons.** `add` rejects a non-button node carrying an
  action id, and only a focusable enabled button can return one; containers and
  labels are not clickable.
- **Focus model is linear.** Tab/shift-tab and arrow keys move through creation
  order; there is no spatial focus graph, roving tab index or type-ahead. Only
  buttons are focusable by default.
- **Visibility is ancestor-aware, but there is no opacity stack.** Hiding a
  container removes its descendants from layout, drawing, hit-testing and focus;
  disabling it removes them from hit-testing and focus but still draws them with
  their enabled styling. Showing it again triggers a full relayout. There is no
  transition, animation or per-child clip.
- **State is retained but not reactive.** Actions are returned to the caller;
  there is no observable model, binding language, undo stack or transaction.
  The live proof explicitly applies its theme change after receiving the panel
  state, not through a data-binding framework.
- **Two themes, one metric scale.** Styles are enum tokens, not a user-authored
  CSS-like language. There is no hot reload, transition or animation.
- **Accessibility is not implemented here.** No semantic tree, screen-reader
  stream, scalable text or reduced motion; phases 57–58 own those.
- **Live coverage is exact-panel.** The booted proof accepts only 1280×800
  BGRX and uses a single compositor layer. Padded-stride rendering is host-
  tested, but alternate live formats, fractional scaling and multi-display are
  not proven.
- **No timing claim.** The harness has no fps or latency budget; a theme change
  is a correctness operation. The 23,954-pixel focus damage is a pixel count,
  not a frame-time measurement.
- **No hardware UI.** QEMU has no touch controller, panel vsync or hardware
  cursor plane involved in this proof; input is host-driven QMP and output is
  the bochs framebuffer.
- **Scene no-pixel-literals rule.** `ui55.zig` contains no widget coordinates;
  the probe coordinates and `(2,2)` sample are proof instrumentation, not scene
  layout. Theme metric values necessarily live in the theme table.

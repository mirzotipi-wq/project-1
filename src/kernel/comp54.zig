//! Phase 54 kernel proof: compose a live POS surface from a bounded layer tree,
//! animate it on the mapped panel at a 60 Hz software vblank while a receipt
//! worker prints in the background, and verify the front/back buffers and exact
//! pixels. The test-only `inject` fault drops the final status present so the
//! harness must reject a visibly stale panel, then `repair` restores it.

const std = @import("std");
const uart = @import("../devices/pl011.zig");
const fb = @import("fb.zig");
const gfx = @import("../lib/gfx.zig");
const raster = @import("../lib/raster2d.zig");
const font = @import("../lib/font.zig");
const compositor = @import("../lib/compositor.zig");
const heap = @import("heap.zig");
const timer = @import("../arch/aarch64/timer.zig");
const sched = @import("sched.zig");
const percpu = @import("percpu.zig");

var fault_armed: bool = false;
var renderer: font.Renderer = undefined;
var renderer_ready: bool = false;

const W: u32 = 1280;
const H: u32 = 800;
const FRAME_PERIOD_NS: u64 = 16_666_667;
const FRAME_COUNT: u32 = 75;
const RECEIPT_LINES: u32 = 80;

const BG = gfx.rgb(8, 11, 16);
const HEADER_BG = gfx.rgb(18, 28, 44);
const HEADER_ACCENT = gfx.rgb(36, 120, 220);
const PANEL_BG = gfx.rgb(20, 27, 37);
const PANEL_HEAD = gfx.rgb(30, 42, 58);
const STATUS_AMBER = gfx.rgb(138, 82, 40);
const STATUS_GREEN = gfx.rgb(30, 110, 76);
const TILE_BG = gfx.rgb(24, 34, 50);
const TILE_INNER = gfx.rgb(32, 48, 70);
const CURSOR_INK = gfx.rgb(245, 248, 252);
const SENTINEL = gfx.rgb(255, 0, 255);
const SENTINEL_X: i32 = W - 1;
const SENTINEL_Y: i32 = H - 1;

const HEADER_RECT = gfx.Rect{ .x = 0, .y = 0, .w = 1280, .h = 80 };
const RECEIPT_RECT = gfx.Rect{ .x = 40, .y = 110, .w = 580, .h = 420 };
const STATUS_RECT = gfx.Rect{ .x = 660, .y = 110, .w = 340, .h = 210 };
const SCROLL_RECT = gfx.Rect{ .x = 660, .y = 350, .w = 220, .h = 200 };
const TILE_SIZE: i32 = 140;
const TILE_START_X: i32 = 900;
const TILE_START_Y: i32 = 560;
const TILE_FINAL_X: i32 = 930;
const TILE_FINAL_Y: i32 = 590;
const CURSOR_W: u32 = 24;
const CURSOR_H: u32 = 32;
const CURSOR_START_X: i32 = 900;
const CURSOR_START_Y: i32 = 600;
const CURSOR_FINAL_X: i32 = 830;
const CURSOR_FINAL_Y: i32 = 650;

const receipt_band = [_]gfx.Color{
    gfx.rgb(46, 72, 100),
    gfx.rgb(58, 92, 112),
    gfx.rgb(70, 112, 124),
    gfx.rgb(82, 132, 136),
    gfx.rgb(94, 152, 148),
};

var receipt_done: bool = false;
var receipt_active: bool = false;
var receipt_lines: u32 = 0;

fn write(comptime fmt: []const u8, args: anytype) void {
    uart.Writer.print(fmt, args);
}

fn mapFormat(format: fb.Format) gfx.Format {
    return switch (format) {
        .bgrx8888 => .bgrx8888,
        .rgb888 => .rgb888,
        .rgb565 => .rgb565,
    };
}

const SurfaceBuf = struct {
    mem: []u8,
    surface: gfx.Surface,
};

fn allocSurface(heap_ptr: *heap.Heap, width: u32, height: u32, format: gfx.Format) ?SurfaceBuf {
    const len = @as(usize, width) * @as(usize, height) * format.bytesPerPixel();
    const ptr = heap_ptr.alloc(len, 16) orelse return null;
    const mem = ptr[0..len];
    const surface = gfx.Surface.init(mem, width, height, width * format.bytesPerPixel(), format) catch {
        heap_ptr.free(ptr);
        return null;
    };
    return .{ .mem = mem, .surface = surface };
}

fn ensureRenderer() bool {
    if (renderer_ready) return true;
    renderer.initInPlace(font.embedded_font) catch return false;
    renderer_ready = true;
    return true;
}

fn label(surface: *gfx.Surface, text: []const u8, x: i32, baseline: i32, px: u16, color: gfx.Color) void {
    if (!renderer_ready) return;
    _ = font.drawText(&renderer, surface, text, x << 16, baseline, px, color, .{});
}

fn paintHeader(surface: *gfx.Surface) void {
    surface.clear(HEADER_BG);
    surface.fillRect(0, HEADER_RECT.h - 6, HEADER_RECT.w, 6, HEADER_ACCENT);
    surface.fillRect(28, 20, 8, 40, HEADER_ACCENT);
    label(surface, "CASSA", 54, 49, 30, gfx.rgb(240, 244, 248));
    label(surface, "COMPOSITOR / TERMINAL 07", 190, 46, 14, gfx.rgb(170, 190, 208));
    label(surface, "PHASE 54    60 HZ", 1030, 46, 14, gfx.rgb(150, 172, 192));
}

fn paintReceipt(surface: *gfx.Surface) void {
    surface.clear(PANEL_BG);
    surface.fillRect(0, 0, RECEIPT_RECT.w, 52, PANEL_HEAD);
    surface.fillRect(0, 52, RECEIPT_RECT.w, 2, gfx.rgb(52, 70, 90));
    label(surface, "RECEIPT  #0042", 20, 34, 18, gfx.rgb(236, 241, 246));
    const lines = [_][]const u8{
        "OAT MILK 1L          2 x 1.89       3.78",
        "SOURDOUGH            1 x 4.50       4.50",
        "SEASONAL GREENS      1 x 3.25       3.25",
        "COLD BREW            2 x 3.10       6.20",
        "STORE TOTE           1 x 1.50       1.50",
    };
    for (lines, 0..) |line, i| {
        const baseline: i32 = 88 + @as(i32, @intCast(i)) * 36;
        label(surface, line, 20, baseline, 13, gfx.rgb(170, 188, 204));
        surface.fillRect(20, baseline + 10, RECEIPT_RECT.w - 40, 1, gfx.rgb(34, 46, 60));
    }
    surface.fillRect(20, 296, RECEIPT_RECT.w - 40, 1, gfx.rgb(52, 70, 90));
    label(surface, "SUBTOTAL                         19.23", 20, 326, 15, gfx.rgb(220, 230, 238));
    label(surface, "TOTAL DUE                        20.77", 20, 356, 20, gfx.rgb(255, 206, 84));
    label(surface, "CARD **** 4242             APPROVED", 20, 388, 13, gfx.rgb(76, 210, 168));
}

fn paintStatus(surface: *gfx.Surface, color: gfx.Color) void {
    surface.clear(color);
    surface.fillRect(0, 0, STATUS_RECT.w, 4, gfx.rgb(255, 255, 255));
    label(surface, "PAYMENT", 20, 42, 14, gfx.rgb(245, 238, 222));
    label(surface, "APPROVED", 20, 92, 26, gfx.rgb(255, 255, 255));
    label(surface, "60 FPS / FRAME 075", 20, 132, 13, gfx.rgb(232, 242, 232));
    label(surface, "DAMAGE ONLY", 20, 166, 11, gfx.rgb(220, 236, 224));
}

fn paintScroll(surface: *gfx.Surface) void {
    surface.clear(gfx.rgb(14, 19, 27));
    var y: i32 = 0;
    while (y < @as(i32, @intCast(surface.height))) : (y += 40) {
        const band = @as(usize, @intCast(@divTrunc(y, 40))) % receipt_band.len;
        surface.fillRect(0, y, SCROLL_RECT.w, 40, receipt_band[band]);
        surface.fillRect(0, y + 38, SCROLL_RECT.w, 2, gfx.rgb(12, 18, 26));
        var row_buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&row_buf, "ITEM {d:0>2}   AISLE 04", .{@divTrunc(y, 40) + 1}) catch "ITEM";
        label(surface, text, 12, y + 25, 12, gfx.rgb(240, 246, 250));
    }
    surface.fillRect(0, 0, 4, SCROLL_RECT.h, gfx.rgb(255, 206, 84));
}

fn paintTile(surface: *gfx.Surface) void {
    surface.clear(TILE_BG);
    raster.fillRoundedRect(surface, .{ .x = 6, .y = 18, .w = 128, .h = 116 }, 14, TILE_INNER);
    surface.fillRect(6, 18, 128, 20, HEADER_ACCENT);
    label(surface, "60", 22, 108, 54, gfx.rgb(240, 246, 252));
    label(surface, "FPS", 102, 108, 14, gfx.rgb(76, 210, 168));
}

fn paintCursor(surface: *gfx.Surface) void {
    // An RGBA source must be zeroed, not alpha-cleared: the normal fill path
    // with alpha 0 is a no-op blend, which would leave uninitialized heap
    // bytes at the anti-aliased cursor edge.
    @memset(surface.pixels, 0);
    raster.fillCircle(surface, 12, 16, 9, gfx.rgba(8, 12, 16, 255));
    raster.fillCircle(surface, 12, 16, 7, gfx.rgba(245, 248, 252, 255));
}

fn receiptWorker(_: ?*anyopaque) void {
    @atomicStore(bool, &receipt_active, true, .release);
    var i: u32 = 0;
    while (i < RECEIPT_LINES) : (i += 1) {
        write("  [receipt {d:0>2}] LINE ITEM {d:0>2}   EUR {d}.{d:0>2}\n", .{
            i + 1,
            i + 1,
            1 + (i * 7) % 9,
            (i * 13) % 100,
        });
        sched.sleepMsBlocking(8);
    }
    @atomicStore(u32, &receipt_lines, i, .release);
    @atomicStore(bool, &receipt_active, false, .release);
    @atomicStore(bool, &receipt_done, true, .release);
}

fn waitForReceipt() bool {
    var waited: u32 = 0;
    while (!@atomicLoad(bool, &receipt_done, .acquire) and waited < 400) : (waited += 1) {
        sched.sleepMsBlocking(5);
    }
    return @atomicLoad(bool, &receipt_done, .acquire);
}

pub fn command(heap_ptr: *heap.Heap, tokens: *std.mem.TokenIterator(u8, .scalar)) void {
    const sub = tokens.next() orelse "test";
    if (std.mem.eql(u8, sub, "inject")) {
        fault_armed = true;
        write("  comp inject  : armed; the next test drops the status present\n", .{});
        return;
    }
    if (std.mem.eql(u8, sub, "repair")) {
        fault_armed = false;
        write("  comp inject  : cleared\n", .{});
        return;
    }
    if (std.mem.eql(u8, sub, "info")) {
        write("  comp tree    : bounded 16-layer tree, z-order, opacity, clipped blits\n", .{});
        write("  comp present : double-buffered damage copy, tear-free front/back boundary\n", .{});
        write("  comp cadence : software vblank deadline, 60 Hz target\n", .{});
        write("  comp cursor  : independent RGBA cursor plane with old/new invalidation\n", .{});
        write("  comp scroll  : source viewport plus optional scanout-scroll hook\n", .{});
        write("  comp motion  : leave the live tile at a known animation frame\n", .{});
        return;
    }
    if (std.mem.eql(u8, sub, "motion")) {
        const frame = std.fmt.parseInt(u32, tokens.next() orelse "0", 10) catch 0;
        motion(heap_ptr, @min(frame, 300));
        return;
    }
    if (!std.mem.eql(u8, sub, "test")) {
        write("  usage: comp [test|inject|repair|info|motion <frame>]\n", .{});
        return;
    }
    testCompositor(heap_ptr);
}

/// Leave the tile at one deterministic animation pose so an external QEMU
/// screendump can compare two known frames without racing a live loop.
fn motion(heap_ptr: *heap.Heap, target: u32) void {
    const screen = fb.screen() orelse {
        write("  comp motion  : FAIL (no framebuffer)\n", .{});
        return;
    };
    if (screen.mode.width != W or screen.mode.height != H or
        screen.mode.stride != W * 4 or mapFormat(screen.mode.format) != .bgrx8888)
    {
        write("  comp motion  : FAIL (proof requires 1280x800 bgrx8888)\n", .{});
        return;
    }
    const back_mem = heap_ptr.alloc(W * H * 4, 16) orelse {
        write("  comp motion  : FAIL (back buffer)\n", .{});
        return;
    };
    defer heap_ptr.free(back_mem);
    var tile = allocSurface(heap_ptr, TILE_SIZE, TILE_SIZE, .bgrx8888) orelse {
        write("  comp motion  : FAIL (tile)\n", .{});
        return;
    };
    defer heap_ptr.free(tile.mem.ptr);
    paintTile(&tile.surface);
    const front = gfx.Surface.init(screen.rawBytes(), screen.mode.width, screen.mode.height, screen.mode.stride, mapFormat(screen.mode.format)) catch {
        write("  comp motion  : FAIL (framebuffer surface)\n", .{});
        return;
    };
    var comp = compositor.Compositor.init(front, back_mem[0 .. W * H * 4]) catch {
        write("  comp motion  : FAIL (compositor)\n", .{});
        return;
    };
    comp.background = BG;
    const index = comp.addLayer(compositor.Layer.full(&tile.surface, TILE_START_X, TILE_START_Y)) catch {
        write("  comp motion  : FAIL (tile layer)\n", .{});
        return;
    };
    var frame: u32 = 0;
    while (frame <= target) : (frame += 1) {
        const ax: i32 = @intCast(860 + (frame * 5) % 190);
        const ay: i32 = @intCast(540 + (frame * 3) % 120);
        comp.setLayerPosition(index, ax, ay) catch {};
        _ = comp.render();
        _ = comp.present();
    }
    const ax: i32 = @intCast(860 + (target * 5) % 190);
    const ay: i32 = @intCast(540 + (target * 3) % 120);
    write("  comp motion  : PASS frame {d} at {d},{d}, snapshot 0x{x:0>8}\n", .{
        target, ax, ay, front.snapshot(),
    });
}

fn testCompositor(heap_ptr: *heap.Heap) void {
    if (!ensureRenderer()) {
        write("  comp font    : FAIL (embedded face)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    }
    const screen = fb.screen() orelse {
        write("  comp target  : FAIL (no framebuffer)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    // The proof asserts exact panel pixels, so it accepts only the panel it was
    // written for. A larger or differently packed panel must be a new proof,
    // not a sheared 1280-wide image written through the real stride.
    if (screen.mode.width != W or screen.mode.height != H or
        screen.mode.stride != W * 4 or mapFormat(screen.mode.format) != .bgrx8888)
    {
        write("  comp target  : FAIL (proof requires 1280x800 bgrx8888, stride 5120)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    }
    const back_mem = heap_ptr.alloc(W * H * 4, 16) orelse {
        write("  comp target  : FAIL (cannot allocate 4194304 B back buffer)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(back_mem);
    const back = gfx.Surface.init(back_mem[0 .. W * H * 4], W, H, W * 4, .bgrx8888) catch {
        write("  comp target  : FAIL (back-buffer geometry)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };

    var header = allocSurface(heap_ptr, W, @intCast(HEADER_RECT.h), .bgrx8888) orelse {
        write("  comp layers  : FAIL (header allocation)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(header.mem.ptr);
    var receipt = allocSurface(heap_ptr, @intCast(RECEIPT_RECT.w), @intCast(RECEIPT_RECT.h), .bgrx8888) orelse {
        write("  comp layers  : FAIL (receipt allocation)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(receipt.mem.ptr);
    var status = allocSurface(heap_ptr, @intCast(STATUS_RECT.w), @intCast(STATUS_RECT.h), .bgrx8888) orelse {
        write("  comp layers  : FAIL (status allocation)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(status.mem.ptr);
    var scroll = allocSurface(heap_ptr, @intCast(SCROLL_RECT.w), 340, .bgrx8888) orelse {
        write("  comp layers  : FAIL (scroll allocation)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(scroll.mem.ptr);
    var tile = allocSurface(heap_ptr, @intCast(TILE_SIZE), @intCast(TILE_SIZE), .bgrx8888) orelse {
        write("  comp layers  : FAIL (tile allocation)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(tile.mem.ptr);
    var cursor = allocSurface(heap_ptr, CURSOR_W, CURSOR_H, .rgba8888) orelse {
        write("  comp layers  : FAIL (cursor allocation)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(cursor.mem.ptr);

    paintHeader(&header.surface);
    paintReceipt(&receipt.surface);
    paintStatus(&status.surface, STATUS_AMBER);
    paintScroll(&scroll.surface);
    paintTile(&tile.surface);
    paintCursor(&cursor.surface);

    const raw = screen.rawBytes();
    var front = gfx.Surface.init(raw, screen.mode.width, screen.mode.height, screen.mode.stride, mapFormat(screen.mode.format)) catch {
        write("  comp target  : FAIL (framebuffer surface geometry)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    var comp = compositor.Compositor.init(front, back.pixels) catch {
        write("  comp target  : FAIL (compositor geometry)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    comp.background = BG;
    _ = comp.addLayer(compositor.Layer.full(&header.surface, HEADER_RECT.x, HEADER_RECT.y)) catch {
        write("  comp layers  : FAIL (header layer)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    _ = comp.addLayer(compositor.Layer.full(&receipt.surface, RECEIPT_RECT.x, RECEIPT_RECT.y)) catch {
        write("  comp layers  : FAIL (receipt layer)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    _ = comp.addLayer(compositor.Layer.full(&status.surface, STATUS_RECT.x, STATUS_RECT.y)) catch {
        write("  comp layers  : FAIL (status layer)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    const scroll_index = comp.addLayer(.{
        .surface = &scroll.surface,
        .source = .{ .x = 0, .y = 0, .w = SCROLL_RECT.w, .h = SCROLL_RECT.h },
        .dest = SCROLL_RECT,
    }) catch {
        write("  comp layers  : FAIL (scroll layer)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    const tile_index = comp.addLayer(compositor.Layer.full(&tile.surface, TILE_START_X, TILE_START_Y)) catch {
        write("  comp layers  : FAIL (tile layer)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    comp.setCursor(&cursor.surface, CURSOR_START_X, CURSOR_START_Y, true);

    _ = comp.render();
    _ = comp.present();
    const warm_synced = comp.synchronized();

    // Move the tile to a disjoint region before the animation. Reading the
    // front buffer after render must still show the old frame; only present
    // may expose the back buffer.
    const double_x: i32 = 700;
    const double_y: i32 = 600;
    comp.setLayerPosition(tile_index, double_x, double_y) catch {};
    _ = comp.render();
    const front_stale = front.pixelAt(double_x + 20, double_y + 40);
    const back_new = comp.back.pixelAt(double_x + 20, double_y + 40);
    const damage_before_present = comp.damage.pixels();
    const stale_ok = front_stale == BG and back_new == TILE_INNER;
    const synced_before_present = comp.synchronized();
    _ = comp.present();
    const front_new = front.pixelAt(double_x + 20, double_y + 40);
    const double_ok = stale_ok and !synced_before_present and front_new == back_new;
    write("  comp double  : {s} stale 0x{x:0>8} -> 0x{x:0>8}, damage {d} px before present\n", .{
        if (double_ok) "PASS" else "FAIL", front_stale, front_new, damage_before_present,
    });

    // Start the receipt worker only for the measured animation window.
    comp.setLayerPosition(tile_index, TILE_START_X, TILE_START_Y) catch {};
    comp.damage.reset();
    comp.invalidateAll();
    _ = comp.render();
    _ = comp.present();
    @atomicStore(bool, &receipt_done, false, .release);
    @atomicStore(bool, &receipt_active, false, .release);
    @atomicStore(u32, &receipt_lines, 0, .release);
    // Keep the printer off the compositor's core. The receipt path is real
    // serial work; on a uniprocessor this falls back to the current core, but
    // the four-core QEMU proof must not charge its UART lock to the frame loop.
    const here = percpu.this().id;
    const online = @max(percpu.onlineCount(), 1);
    const receipt_cpu = if (online > 1) (here + 1) % online else here;
    const receipt_thread = sched.spawnPinnedOn(receipt_cpu, "receipt", receiptWorker, null);

    comp.stats = .{};
    var clock = compositor.FrameClock.init(FRAME_PERIOD_NS, timer.uptimeNs()) catch {
        write("  comp anim    : FAIL (frame clock)\n", .{});
        write("  comp verdict : FAIL\n", .{});
        return;
    };
    var max_damage: u64 = 0;
    var total_damage: u64 = 0;
    var render_ns: u64 = 0;
    var present_ns: u64 = 0;
    var active_frames: u32 = 0;
    var frame: u32 = 0;
    while (frame < FRAME_COUNT) : (frame += 1) {
        const due = clock.deadline();
        // A precise spin (rather than WFE) is required for a real 60 Hz
        // cadence: WFE wakes on the next 1 kHz tick and adds up to a
        // millisecond to every frame. The frame starts at its vblank deadline;
        // render and present then land inside the same 16.7 ms interval.
        spinUntil(due);
        const frame_start = timer.uptimeNs();
        clock.record(frame_start);

        const ax: i32 = @intCast(860 + (frame * 5) % 190);
        const ay: i32 = @intCast(540 + (frame * 3) % 120);
        comp.setLayerPosition(tile_index, ax, ay) catch {};
        const render_start = timer.uptimeNs();
        const damage = comp.render();
        const present_start = timer.uptimeNs();
        _ = comp.present();
        const frame_end = timer.uptimeNs();
        render_ns += present_start - render_start;
        present_ns += frame_end - present_start;
        if (damage > max_damage) max_damage = damage;
        total_damage += damage;
        if (@atomicLoad(bool, &receipt_active, .acquire)) active_frames += 1;
    }
    comp.setLayerPosition(tile_index, TILE_FINAL_X, TILE_FINAL_Y) catch {};
    _ = comp.render();
    _ = comp.present();
    const animation_frames = FRAME_COUNT;
    const fps_tenths = clock.fpsTenths();
    const avg_interval_ms = clock.averageIntervalNs() / 1_000_000;
    const max_interval_ms = clock.max_interval_ns / 1_000_000;
    const max_damage_pct_x10 = animPercent(max_damage);
    const avg_damage = if (animation_frames == 0) 0 else total_damage / animation_frames;

    const receipt_seen = waitForReceipt();
    const lines = @atomicLoad(u32, &receipt_lines, .acquire);
    const receipt_ok = receipt_thread != null and receipt_seen and lines == RECEIPT_LINES and active_frames >= 20;

    // Cursor is an independent plane: move it, present only its old/new regions,
    // and prove the old pixels are restored and the new centre is white.
    comp.setCursor(&cursor.surface, CURSOR_FINAL_X, CURSOR_FINAL_Y, true);
    _ = comp.render();
    _ = comp.present();
    const cursor_new = front.pixelAt(CURSOR_FINAL_X + 12, CURSOR_FINAL_Y + 16);
    const cursor_old = front.pixelAt(CURSOR_START_X + 12, CURSOR_START_Y + 16);
    const cursor_ok = cursor_new == CURSOR_INK and cursor_old == BG;

    // The scrolling list changes only its fixed viewport. The panel has no
    // scanout-offset interface, so this is the honest software branch of the
    // hook contract.
    var scroll_ok = true;
    const scroll_steps = [_]i32{ 70, 140 };
    for (scroll_steps) |target| {
        const outcome = comp.scrollTo(scroll_index, target) catch {
            scroll_ok = false;
            break;
        };
        if (outcome != .software) scroll_ok = false;
        _ = comp.render();
        _ = comp.present();
    }
    const scroll_pixel = front.pixelAt(SCROLL_RECT.x + 10, SCROLL_RECT.y + 10);
    const expected_scroll = receipt_band[3];
    scroll_ok = scroll_ok and scroll_pixel == expected_scroll and comp.stats.software_scrolls == 2;

    // The final status change is the negative-control boundary. A dropped
    // present leaves the front showing amber while the back holds green.
    paintStatus(&status.surface, STATUS_GREEN);
    comp.invalidate(STATUS_RECT);
    _ = comp.render();
    const status_before_present = front.pixelAt(STATUS_RECT.x + 20, STATUS_RECT.y + 20);
    const status_back = comp.back.pixelAt(STATUS_RECT.x + 20, STATUS_RECT.y + 20);
    if (!fault_armed) _ = comp.present();
    const status_front = front.pixelAt(STATUS_RECT.x + 20, STATUS_RECT.y + 20);
    const synced = comp.synchronized();
    const status_ok = status_front == STATUS_GREEN and status_back == STATUS_GREEN;
    const present_ok = status_ok and synced and !fault_armed;

    const layers_ok = comp.layer_count == 5 and warm_synced;
    const damage_ok = max_damage > 0 and max_damage < @as(u64, W) * H / 5 and animation_frames >= FRAME_COUNT;
    // One 25 ms scheduler preemption in 1.25 s is visible in the max but not
    // in the sustained cadence. Require 59.5 fps over the whole window, at most
    // one late interval, and no rolling average below the 60 Hz target by more
    // than measurement rounding.
    const anim_ok = fps_tenths >= 595 and max_interval_ms <= 30 and clock.late_frames <= 1 and animation_frames >= FRAME_COUNT;
    const pixels_ok = front.pixelAt(5, 760) == BG and
        front.pixelAt(1250, 20) == HEADER_BG and
        front.pixelAt(RECEIPT_RECT.x + 20, RECEIPT_RECT.y + 70) == PANEL_BG and
        front.pixelAt(TILE_FINAL_X + 20, TILE_FINAL_Y + 40) == TILE_INNER and
        cursor_ok and scroll_ok;

    const synced_snapshot = front.snapshot();

    // A live present must not overwrite a front pixel outside its damage. Put a
    // sentinel in the far corner, then present only one status pixel; a full-frame
    // copy would erase the sentinel and the QEMU screendump would show it. Clear
    // the pending damage first: the injected fault deliberately left the full
    // status rectangle unpresented, and that must stay stale for the screenshot.
    comp.damage.reset();
    front.setPixel(SENTINEL_X, SENTINEL_Y, SENTINEL);
    comp.invalidate(.{ .x = STATUS_RECT.x + 1, .y = STATUS_RECT.y + 1, .w = 1, .h = 1 });
    _ = comp.render();
    _ = comp.present();
    const sentinel_ok = front.pixelAt(SENTINEL_X, SENTINEL_Y) == SENTINEL;

    write("  comp target  : PASS {d}x{d} bgrx8888, back {d} B\n", .{ W, H, W * H * 4 });
    write("  comp layers  : {s} {d} layers, z-order header>receipt>status>scroll>tile\n", .{
        if (layers_ok) "PASS" else "FAIL", comp.layer_count,
    });
    write("  comp damage  : {s} {d} frames, max {d} px ({d}.{d}%), avg {d} px\n", .{
        if (damage_ok) "PASS" else "FAIL",
        animation_frames,
        max_damage,
        max_damage_pct_x10 / 10,
        max_damage_pct_x10 % 10,
        avg_damage,
    });
    write("  comp cursor  : {s} 24x32 at {d},{d}, old 0x{x:0>8}, new 0x{x:0>8}\n", .{
        if (cursor_ok) "PASS" else "FAIL", CURSOR_FINAL_X, CURSOR_FINAL_Y, cursor_old, cursor_new,
    });
    write("  comp scroll  : {s} source 0->140, 2 steps, hardware {d} software {d}\n", .{
        if (scroll_ok) "PASS" else "FAIL", comp.stats.hardware_scrolls, comp.stats.software_scrolls,
    });
    write("  comp anim    : {s} {d} frames, {d}.{d} fps, avg {d} ms, max {d} ms, late {d}\n", .{
        if (anim_ok) "PASS" else "FAIL",
        animation_frames,
        fps_tenths / 10,
        fps_tenths % 10,
        avg_interval_ms,
        max_interval_ms,
        clock.late_frames,
    });
    write("  comp timing  : render {d} us, present {d} us, total {d} us/frame\n", .{
        if (animation_frames == 0) 0 else render_ns / animation_frames / 1000,
        if (animation_frames == 0) 0 else present_ns / animation_frames / 1000,
        if (animation_frames == 0) 0 else (render_ns + present_ns) / animation_frames / 1000,
    });
    write("  comp receipt : {s} {d} lines, active {d}/{d} frames, thread {s}\n", .{
        if (receipt_ok) "PASS" else "FAIL",
        lines,
        active_frames,
        animation_frames,
        if (receipt_thread != null) "spawned" else "absent",
    });
    write("  comp status  : {s} front 0x{x:0>8}, back 0x{x:0>8}, before 0x{x:0>8}\n", .{
        if (status_ok) "PASS" else "FAIL", status_front, status_back, status_before_present,
    });
    write("  comp pixels  : {s} bg 0x{x:0>8} header 0x{x:0>8} panel 0x{x:0>8} tile 0x{x:0>8}\n", .{
        if (pixels_ok) "PASS" else "FAIL",
        front.pixelAt(5, 760),
        front.pixelAt(1250, 20),
        front.pixelAt(RECEIPT_RECT.x + 20, RECEIPT_RECT.y + 70),
        front.pixelAt(TILE_FINAL_X + 20, TILE_FINAL_Y + 40),
    });
    write("  comp present : {s} front/back synchronized {s}, snapshot 0x{x:0>8}\n", .{
        if (present_ok) "PASS" else "FAIL",
        if (synced) "yes" else "no",
        synced_snapshot,
    });
    write("  comp sentinel: {s} outside-damage pixel 0x{x:0>8} at {d},{d}\n", .{
        if (sentinel_ok) "PASS" else "FAIL", front.pixelAt(SENTINEL_X, SENTINEL_Y), SENTINEL_X, SENTINEL_Y,
    });
    const passed = double_ok and layers_ok and damage_ok and cursor_ok and scroll_ok and
        anim_ok and receipt_ok and status_ok and present_ok and pixels_ok and sentinel_ok;
    write("  comp verdict : {s}\n", .{if (passed) "PASS" else "FAIL"});
}

fn spinUntil(deadline_ns: u64) void {
    while (timer.uptimeNs() < deadline_ns) std.atomic.spinLoopHint();
}

fn animPercent(pixels: u64) u64 {
    return pixels * 1000 / (@as(u64, W) * H);
}

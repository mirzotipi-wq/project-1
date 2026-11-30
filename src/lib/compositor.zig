//! Phase 54 compositor.
//!
//! The compositor is the policy layer above `gfx` and `raster2d`: it owns a
//! bounded layer tree, composites only damaged rectangles into a caller-owned
//! back buffer, and copies exactly those rectangles to the front buffer on a
//! frame boundary. The front buffer is normally the mapped panel; the back
//! buffer is ordinary kernel memory, so a slow frame can never expose a
//! half-drawn panel.
//!
//! Everything here is pure and allocation-free. The kernel allocates the two
//! surfaces and every layer source, then hands the compositor borrowed slices.
//! The cursor is a separate source with its own invalidation, and a scroll
//! callback lets a future scanout driver shift the front buffer instead of
//! repainting it; when no callback exists the normal damage path is used.

const std = @import("std");
const gfx = @import("gfx.zig");

pub const max_layers: usize = 16;

pub const Error = error{
    InvalidGeometry,
    InvalidLayer,
    TooManyLayers,
    NoSuchLayer,
    InvalidPeriod,
};

/// One composited source. `source` is the visible rectangle inside `surface`;
/// `dest` is where its top-left corner is placed on the framebuffer. A layer
/// can therefore be a small card, a full-screen image, or a taller scrolling
/// list whose source origin changes without moving its destination.
pub const Layer = struct {
    surface: *const gfx.Surface,
    source: gfx.Rect,
    dest: gfx.Rect,
    opacity: u8 = 255,
    visible: bool = true,

    pub fn full(surface: *const gfx.Surface, x: i32, y: i32) Layer {
        return .{
            .surface = surface,
            .source = surface.bounds(),
            .dest = .{ .x = x, .y = y, .w = @intCast(surface.width), .h = @intCast(surface.height) },
        };
    }
};

pub const Cursor = struct {
    surface: ?*const gfx.Surface = null,
    x: i32 = 0,
    y: i32 = 0,
    visible: bool = false,
};

pub const ScrollOutcome = enum {
    unchanged,
    hardware,
    software,
};

/// A scanout driver can implement this to pan an already-presented window.
/// The compositor still owns damage bookkeeping; a true hardware path can use
/// the delta to avoid copying the shifted rows.
pub const ScrollFn = *const fn (context: ?*anyopaque, layer: *const Layer, delta: i32) bool;

pub const Stats = struct {
    frames: u32 = 0,
    cursor_moves: u32 = 0,
    scroll_steps: u32 = 0,
    hardware_scrolls: u32 = 0,
    software_scrolls: u32 = 0,
};

pub const Compositor = struct {
    width: u32,
    height: u32,
    format: gfx.Format,
    front: gfx.Surface,
    back: gfx.Surface,
    background: gfx.Color = 0,
    layers: [max_layers]Layer = undefined,
    layer_count: usize = 0,
    damage: gfx.Damage = .{},
    cursor: Cursor = .{},
    scroll_hook: ?ScrollFn = null,
    scroll_context: ?*anyopaque = null,
    stats: Stats = .{},

    /// The front surface is the caller's real scanout view: its width, height,
    /// stride and format are authoritative and copied into the back buffer. The
    /// compositor never assumes a packed width*4 layout, so a padded stride or a
    /// smaller panel cannot silently shear the image.
    pub fn init(front: gfx.Surface, back_pixels: []u8) Error!Compositor {
        if (front.width == 0 or front.height == 0) return error.InvalidGeometry;
        const bpp = front.format.bytesPerPixel();
        const row_bytes = std.math.mul(u32, front.width, bpp) catch return error.InvalidGeometry;
        if (front.stride < row_bytes) return error.InvalidGeometry;
        const needed = std.math.mul(usize, front.stride, front.height) catch return error.InvalidGeometry;
        if (front.pixels.len < needed) return error.InvalidGeometry;
        if (!std.meta.eql(front.clip_rect, front.bounds())) return error.InvalidGeometry;
        const back = gfx.Surface.init(
            back_pixels,
            front.width,
            front.height,
            front.stride,
            front.format,
        ) catch return error.InvalidGeometry;
        var self = Compositor{
            .width = front.width,
            .height = front.height,
            .format = front.format,
            .front = front,
            .back = back,
        };
        self.invalidateAll();
        return self;
    }

    pub fn bounds(self: *const Compositor) gfx.Rect {
        return .{ .x = 0, .y = 0, .w = @intCast(self.width), .h = @intCast(self.height) };
    }

    pub fn invalidate(self: *Compositor, rect: gfx.Rect) void {
        const clipped = gfx.Rect.intersect(rect, self.bounds()) orelse return;
        self.damage.add(clipped);
    }

    pub fn invalidateAll(self: *Compositor) void {
        self.damage.reset();
        self.damage.add(self.bounds());
    }

    pub fn addLayer(self: *Compositor, candidate: Layer) Error!usize {
        if (self.layer_count >= max_layers) return error.TooManyLayers;
        if (candidate.surface.width == 0 or candidate.surface.height == 0) return error.InvalidLayer;
        if (candidate.dest.isEmpty() or candidate.source.isEmpty()) return error.InvalidLayer;
        if (gfx.Rect.intersect(candidate.source, candidate.surface.bounds()) == null) return error.InvalidLayer;
        const index = self.layer_count;
        self.layers[index] = candidate;
        self.layer_count += 1;
        self.invalidate(candidate.dest);
        return index;
    }

    pub fn removeLayer(self: *Compositor, index: usize) Error!void {
        if (index >= self.layer_count) return error.NoSuchLayer;
        const removed = self.layers[index];
        self.invalidate(removed.dest);
        var i = index;
        while (i + 1 < self.layer_count) : (i += 1) self.layers[i] = self.layers[i + 1];
        self.layer_count -= 1;
    }

    pub fn layer(self: *Compositor, index: usize) Error!*Layer {
        if (index >= self.layer_count) return error.NoSuchLayer;
        return &self.layers[index];
    }

    pub fn setLayerPosition(self: *Compositor, index: usize, x: i32, y: i32) Error!void {
        const l = try self.layer(index);
        if (l.visible) self.invalidate(l.dest);
        l.dest.x = x;
        l.dest.y = y;
        if (l.visible) self.invalidate(l.dest);
    }

    pub fn setLayerOpacity(self: *Compositor, index: usize, opacity: u8) Error!void {
        const l = try self.layer(index);
        if (l.visible) self.invalidate(l.dest);
        l.opacity = opacity;
        if (l.visible) self.invalidate(l.dest);
    }

    pub fn setLayerVisible(self: *Compositor, index: usize, visible: bool) Error!void {
        const l = try self.layer(index);
        if (l.visible) self.invalidate(l.dest);
        l.visible = visible;
        if (l.visible) self.invalidate(l.dest);
    }

    pub fn setScrollHook(self: *Compositor, hook: ?ScrollFn, context: ?*anyopaque) void {
        self.scroll_hook = hook;
        self.scroll_context = context;
    }

    /// Scroll a taller source through a fixed destination viewport. The hook is
    /// offered the row delta first; the normal damage path is the fallback.
    pub fn scrollTo(self: *Compositor, index: usize, source_y: i32) Error!ScrollOutcome {
        const l = try self.layer(index);
        const max_y = @max(0, @as(i32, @intCast(l.surface.height)) - l.source.h);
        const target = std.math.clamp(source_y, 0, max_y);
        if (target == l.source.y) return .unchanged;
        const delta = target - l.source.y;
        const hardware = if (self.scroll_hook) |hook| hook(self.scroll_context, l, delta) else false;
        l.source.y = target;
        self.stats.scroll_steps += 1;
        if (hardware) {
            // The hook owns the scanout shift; adding a destination damage rect
            // would make the normal present path copy the viewport again.
            self.stats.hardware_scrolls += 1;
            return .hardware;
        }
        self.invalidate(l.dest);
        self.stats.software_scrolls += 1;
        return .software;
    }

    pub fn setCursor(self: *Compositor, surface: ?*const gfx.Surface, x: i32, y: i32, visible: bool) void {
        if (self.cursor.visible) {
            if (self.cursorRect()) |old| self.invalidate(old);
        }
        self.cursor.surface = surface;
        self.cursor.x = x;
        self.cursor.y = y;
        self.cursor.visible = visible;
        if (visible) {
            if (self.cursorRect()) |new| self.invalidate(new);
        }
        self.stats.cursor_moves += 1;
    }

    pub fn cursorRect(self: *const Compositor) ?gfx.Rect {
        if (!self.cursor.visible) return null;
        const surface = self.cursor.surface orelse return null;
        if (surface.width == 0 or surface.height == 0) return null;
        return gfx.Rect.intersect(.{
            .x = self.cursor.x,
            .y = self.cursor.y,
            .w = @intCast(surface.width),
            .h = @intCast(surface.height),
        }, self.bounds());
    }

    fn layerVisibleRect(item: Layer) ?gfx.Rect {
        if (!item.visible or item.opacity == 0 or item.dest.isEmpty()) return null;
        const bx0 = @max(item.source.x, 0);
        const by0 = @max(item.source.y, 0);
        const bx1 = @min(item.source.right(), @as(i32, @intCast(item.surface.width)));
        const by1 = @min(item.source.bottom(), @as(i32, @intCast(item.surface.height)));
        if (bx1 <= bx0 or by1 <= by0) return null;
        const dx = item.dest.x + (bx0 - item.source.x);
        const dy = item.dest.y + (by0 - item.source.y);
        const dw = @min(bx1 - bx0, item.dest.right() - dx);
        const dh = @min(by1 - by0, item.dest.bottom() - dy);
        if (dw <= 0 or dh <= 0) return null;
        return .{ .x = dx, .y = dy, .w = dw, .h = dh };
    }

    fn drawLayer(self: *Compositor, item: Layer, clip: gfx.Rect) void {
        const visible = layerVisibleRect(item) orelse return;
        const target = gfx.Rect.intersect(visible, clip) orelse return;
        const sx = item.source.x + (target.x - item.dest.x);
        const sy = item.source.y + (target.y - item.dest.y);
        if (item.opacity == 255 and item.surface.format == self.format and
            std.meta.eql(item.surface.clip_rect, item.surface.bounds()))
        {
            self.copyOpaqueLayer(item.surface, sx, sy, target);
            return;
        }
        self.back.blit(
            item.surface,
            .{ .x = sx, .y = sy, .w = target.w, .h = target.h },
            target,
            item.opacity,
        );
    }

    fn copyOpaqueLayer(self: *Compositor, source: *const gfx.Surface, sx: i32, sy: i32, target: gfx.Rect) void {
        const bpp = self.format.bytesPerPixel();
        const count: usize = @as(usize, @intCast(target.w)) * bpp;
        var y: i32 = target.y;
        while (y < target.bottom()) : (y += 1) {
            const src_off = @as(usize, @intCast(sy + (y - target.y))) * source.stride +
                @as(usize, @intCast(sx)) * bpp;
            const dst_off = @as(usize, @intCast(y)) * self.back.stride +
                @as(usize, @intCast(target.x)) * bpp;
            @memcpy(
                self.back.pixels[dst_off..][0..count],
                source.pixels[src_off..][0..count],
            );
        }
    }

    fn drawCursor(self: *Compositor, clip: gfx.Rect) void {
        const visible = self.cursorRect() orelse return;
        const surface = self.cursor.surface orelse return;
        const target = gfx.Rect.intersect(visible, clip) orelse return;
        self.back.blit(
            surface,
            .{
                .x = target.x - self.cursor.x,
                .y = target.y - self.cursor.y,
                .w = target.w,
                .h = target.h,
            },
            target,
            255,
        );
    }

    /// Composite every pending damage rectangle into the back buffer. The front
    /// buffer is not touched here; this is what makes the swap tear-free.
    pub fn render(self: *Compositor) u64 {
        if (self.damage.count == 0) return 0;
        self.back.damage.reset();
        var rendered: u64 = 0;
        var i: usize = 0;
        while (i < self.damage.count) : (i += 1) {
            const rect = self.damage.rects[i];
            self.back.fillRect(rect.x, rect.y, rect.w, rect.h, self.background);
            var j: usize = 0;
            while (j < self.layer_count) : (j += 1) self.drawLayer(self.layers[j], rect);
            self.drawCursor(rect);
            rendered += @as(u64, @intCast(rect.w)) * @as(u64, @intCast(rect.h));
        }
        return rendered;
    }

    fn copyRect(self: *Compositor, rect: gfx.Rect) void {
        const bpp = self.format.bytesPerPixel();
        const count: usize = @as(usize, @intCast(rect.w)) * bpp;
        var y: i32 = rect.y;
        while (y < rect.bottom()) : (y += 1) {
            const src_off = @as(usize, @intCast(y)) * self.back.stride +
                @as(usize, @intCast(rect.x)) * bpp;
            const dst_off = @as(usize, @intCast(y)) * self.front.stride +
                @as(usize, @intCast(rect.x)) * bpp;
            @memcpy(
                self.front.pixels[dst_off..][0..count],
                self.back.pixels[src_off..][0..count],
            );
        }
    }

    /// Present exactly the pending damage to the front buffer. The damage set
    /// is cleared only after every rectangle has been copied.
    pub fn present(self: *Compositor) u64 {
        if (self.damage.count == 0) return 0;
        var copied: u64 = 0;
        var i: usize = 0;
        while (i < self.damage.count) : (i += 1) {
            const rect = self.damage.rects[i];
            self.copyRect(rect);
            copied += @as(u64, @intCast(rect.w)) * @as(u64, @intCast(rect.h));
        }
        self.damage.reset();
        self.front.damage.reset();
        self.stats.frames += 1;
        return copied;
    }

    /// A diagnostic full-frame compare used by the proof. It is not part of the
    /// present path and allocates nothing.
    pub fn synchronized(self: *const Compositor) bool {
        if (self.front.pixels.len != self.back.pixels.len) return false;
        return std.mem.eql(u8, self.front.pixels, self.back.pixels);
    }
};

/// Integer frame cadence for a software vblank. The kernel calls `record` once
/// after each present; `deadline` is the next absolute monotonic nanosecond.
pub const FrameClock = struct {
    period_ns: u64,
    next_ns: u64,
    first_ns: u64 = 0,
    last_ns: u64 = 0,
    frames: u32 = 0,
    total_interval_ns: u64 = 0,
    max_interval_ns: u64 = 0,
    late_frames: u32 = 0,

    pub fn init(period_ns: u64, start_ns: u64) Error!FrameClock {
        if (period_ns == 0) return error.InvalidPeriod;
        return .{ .period_ns = period_ns, .next_ns = start_ns };
    }

    pub fn deadline(self: *const FrameClock) u64 {
        return self.next_ns;
    }

    pub fn record(self: *FrameClock, now_ns: u64) void {
        if (self.frames == 0) {
            self.first_ns = now_ns;
            self.last_ns = now_ns;
            self.next_ns = now_ns + self.period_ns;
        } else {
            if (now_ns < self.last_ns) return;
            const interval = now_ns - self.last_ns;
            self.total_interval_ns += interval;
            if (interval > self.max_interval_ns) self.max_interval_ns = interval;
            if (interval > self.period_ns + self.period_ns / 2) self.late_frames += 1;
            self.last_ns = now_ns;
            // Advance the absolute vblank grid, not the observed start. A
            // scheduler preemption must not permanently shift every later
            // frame later: the next deadline stays on the nominal cadence.
            self.next_ns += self.period_ns;
            if (self.next_ns <= now_ns) self.next_ns = now_ns + self.period_ns;
        }
        self.frames += 1;
    }

    pub fn averageIntervalNs(self: *const FrameClock) u64 {
        if (self.frames < 2) return 0;
        return self.total_interval_ns / (self.frames - 1);
    }

    pub fn fpsTenths(self: *const FrameClock) u32 {
        if (self.frames < 2) return 0;
        const elapsed = self.last_ns - self.first_ns;
        if (elapsed == 0) return 0;
        const scaled: u64 = @as(u64, self.frames - 1) * 10_000_000_000;
        return @intCast(scaled / elapsed);
    }
};

// ---------------------------------------------------------------------------
// Host tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testSurface(buf: []u8, width: u32, height: u32, format: gfx.Format) !gfx.Surface {
    return gfx.Surface.init(buf, width, height, width * format.bytesPerPixel(), format);
}

test "layer order, clipping and opacity composite exactly" {
    var front_buf = [_]u8{0} ** (32 * 32 * 4);
    var back_buf = [_]u8{0} ** (32 * 32 * 4);
    var red_buf = [_]u8{0} ** (20 * 20 * 4);
    var blue_buf = [_]u8{0} ** (16 * 16 * 4);
    const front = try testSurface(&front_buf, 32, 32, .bgrx8888);
    var red = try testSurface(&red_buf, 20, 20, .bgrx8888);
    var blue = try testSurface(&blue_buf, 16, 16, .bgrx8888);
    red.clear(gfx.rgb(200, 20, 20));
    blue.clear(gfx.rgb(20, 20, 200));
    var comp = try Compositor.init(front, back_buf[0..]);
    comp.background = gfx.rgb(10, 14, 20);
    _ = try comp.addLayer(Layer.full(&red, 4, 4));
    _ = try comp.addLayer(.{
        .surface = &blue,
        .source = blue.bounds(),
        .dest = .{ .x = 0, .y = 0, .w = 16, .h = 16 },
        .opacity = 128,
    });
    _ = comp.render();
    _ = comp.present();
    // The clipped blue layer is blended over red; outside the red card the
    // compositor background remains.
    try testing.expectEqual(gfx.rgb(10, 14, 20), comp.front.pixelAt(30, 30));
    const blended = comp.front.pixelAt(10, 10);
    try testing.expect((blended & 0xFF) > 80 and (blended & 0xFF) < 200);
    try testing.expectEqual(@as(u32, 200), (comp.front.pixelAt(22, 22) >> 16) & 0xFF);
}

test "double buffering leaves the front stale until present" {
    var front_buf = [_]u8{0} ** (40 * 30 * 4);
    var back_buf = [_]u8{0} ** (40 * 30 * 4);
    var card_buf = [_]u8{0} ** (10 * 10 * 4);
    const front = try testSurface(&front_buf, 40, 30, .bgrx8888);
    var card = try testSurface(&card_buf, 10, 10, .bgrx8888);
    card.clear(gfx.rgb(30, 180, 90));
    var comp = try Compositor.init(front, back_buf[0..]);
    comp.background = gfx.rgb(8, 12, 16);
    const index = try comp.addLayer(Layer.full(&card, 2, 2));
    const first = comp.render();
    try testing.expect(first >= 40 * 30);
    try testing.expectEqual(gfx.rgb(0, 0, 0), comp.front.pixelAt(30, 20));
    _ = comp.present();
    try testing.expectEqual(gfx.rgb(8, 12, 16), comp.front.pixelAt(30, 20));
    try testing.expectEqual(gfx.rgb(30, 180, 90), comp.front.pixelAt(5, 5));
    try testing.expect(comp.synchronized());

    try comp.setLayerPosition(index, 25, 15);
    const old_front = comp.front.pixelAt(30, 20);
    _ = comp.render();
    try testing.expectEqual(old_front, comp.front.pixelAt(30, 20));
    try testing.expectEqual(gfx.rgb(30, 180, 90), comp.back.pixelAt(30, 20));
    try testing.expect(!comp.synchronized());
    const damage = comp.damage.pixels();
    try testing.expect(damage > 0 and damage < 40 * 30);
    _ = comp.present();
    try testing.expectEqual(gfx.rgb(8, 12, 16), comp.front.pixelAt(4, 4));
    try testing.expectEqual(gfx.rgb(30, 180, 90), comp.front.pixelAt(30, 20));
    try testing.expect(comp.synchronized());
}

test "cursor invalidation restores a layer underneath and the layer tree" {
    var front_buf = [_]u8{0} ** (24 * 24 * 4);
    var back_buf = [_]u8{0} ** (24 * 24 * 4);
    var card_buf = [_]u8{0} ** (10 * 10 * 4);
    var cursor_buf = [_]u8{0} ** (4 * 4 * 4);
    const front = try testSurface(&front_buf, 24, 24, .bgrx8888);
    var card = try testSurface(&card_buf, 10, 10, .bgrx8888);
    card.clear(gfx.rgb(200, 30, 30));
    var cursor = try testSurface(&cursor_buf, 4, 4, .rgba8888);
    cursor.clear(gfx.rgba(0, 0, 0, 0));
    cursor.setPixel(1, 1, gfx.rgba(255, 255, 255, 255));
    var comp = try Compositor.init(front, back_buf[0..]);
    comp.background = gfx.rgb(5, 7, 9);
    _ = try comp.addLayer(Layer.full(&card, 8, 8));
    comp.setCursor(&cursor, 16, 12, true);
    _ = comp.render();
    _ = comp.present();
    try testing.expectEqual(gfx.rgb(255, 255, 255), comp.front.pixelAt(17, 13));
    try testing.expectEqual(gfx.rgb(200, 30, 30), comp.front.pixelAt(10, 10));
    comp.setCursor(&cursor, 0, 0, true);
    _ = comp.render();
    try testing.expectEqual(gfx.rgb(255, 255, 255), comp.back.pixelAt(1, 1));
    _ = comp.present();
    // The old cursor centre was over the card, not the compositor background.
    try testing.expectEqual(gfx.rgb(200, 30, 30), comp.front.pixelAt(17, 13));
    try testing.expectEqual(gfx.rgb(255, 255, 255), comp.front.pixelAt(1, 1));
    try testing.expectEqual(@as(u32, 2), comp.stats.cursor_moves);
}

test "front stride and row padding are honored" {
    const width: u32 = 20;
    const height: u32 = 10;
    const stride: u32 = width * 4 + 12;
    var front_buf = [_]u8{0xA5} ** (stride * height);
    var back_buf = [_]u8{0} ** (stride * height);
    var card_buf = [_]u8{0} ** (6 * 4 * 4);
    const front = try gfx.Surface.init(&front_buf, width, height, stride, .bgrx8888);
    var card = try testSurface(&card_buf, 6, 4, .bgrx8888);
    card.clear(gfx.rgb(12, 190, 80));
    var comp = try Compositor.init(front, back_buf[0..]);
    comp.background = gfx.rgb(2, 4, 6);
    _ = try comp.addLayer(Layer.full(&card, 4, 3));
    _ = comp.render();
    _ = comp.present();
    try testing.expectEqual(gfx.rgb(12, 190, 80), comp.front.pixelAt(5, 4));
    try testing.expectEqual(gfx.rgb(2, 4, 6), comp.front.pixelAt(19, 9));
    // Every byte after the visible row is padding and must survive present.
    try testing.expectEqual(@as(u8, 0xA5), front_buf[stride + width * 4]);
    try testing.expectEqual(@as(u8, 0xA5), front_buf[stride * 9 + width * 4 + 11]);
    try testing.expectEqual(stride, comp.front.stride);
}

fn scrollHook(context: ?*anyopaque, _: *const Layer, delta: i32) bool {
    const counter: *u32 = @ptrCast(@alignCast(context.?));
    counter.* += @intCast(@abs(delta));
    return true;
}

test "scroll clamps its source and reports the hook path" {
    var front_buf = [_]u8{0} ** (12 * 12 * 4);
    var back_buf = [_]u8{0} ** (12 * 12 * 4);
    var list_buf = [_]u8{0} ** (12 * 40 * 4);
    const front = try testSurface(&front_buf, 12, 12, .bgrx8888);
    var list = try testSurface(&list_buf, 12, 40, .bgrx8888);
    list.clear(gfx.rgb(40, 60, 80));
    var comp = try Compositor.init(front, back_buf[0..]);
    comp.background = gfx.rgb(0, 0, 0);
    const index = try comp.addLayer(.{
        .surface = &list,
        .source = .{ .x = 0, .y = 0, .w = 12, .h = 12 },
        .dest = .{ .x = 0, .y = 0, .w = 12, .h = 12 },
    });
    var moved: u32 = 0;
    comp.setScrollHook(scrollHook, &moved);
    comp.damage.reset();
    try testing.expectEqual(ScrollOutcome.hardware, try comp.scrollTo(index, 7));
    try testing.expectEqual(@as(u32, 7), moved);
    try testing.expectEqual(@as(u32, 1), comp.stats.hardware_scrolls);
    try testing.expectEqual(@as(i32, 7), comp.layers[index].source.y);
    // The hardware path owns the scanout shift and must not queue a viewport copy.
    try testing.expectEqual(@as(u8, 0), comp.damage.count);
    try testing.expectEqual(ScrollOutcome.unchanged, try comp.scrollTo(index, 7));
    comp.setScrollHook(null, null);
    try testing.expectEqual(ScrollOutcome.software, try comp.scrollTo(index, 100));
    try testing.expectEqual(@as(i32, 28), comp.layers[index].source.y);
    try testing.expectEqual(@as(u32, 1), comp.stats.software_scrolls);
    try testing.expect(comp.damage.count > 0);
}

test "layer limits and invalid geometry are refused without allocation" {
    var buf = [_]u8{0} ** (8 * 8 * 4);
    var front = try testSurface(&buf, 8, 8, .bgrx8888);
    var back_buf = [_]u8{0} ** (8 * 8 * 4);
    var comp = try Compositor.init(front, back_buf[0..]);
    var empty = Layer.full(&front, 0, 0);
    empty.dest.w = 0;
    try testing.expectError(error.InvalidLayer, comp.addLayer(empty));
    var invalid_front = front;
    invalid_front.width = 0;
    try testing.expectError(error.InvalidGeometry, Compositor.init(invalid_front, back_buf[0..]));
    invalid_front = front;
    invalid_front.pixels = front.pixels[0..1];
    try testing.expectError(error.InvalidGeometry, Compositor.init(invalid_front, back_buf[0..]));
    invalid_front = front;
    invalid_front.stride = 4;
    try testing.expectError(error.InvalidGeometry, Compositor.init(invalid_front, back_buf[0..]));
    invalid_front = front;
    invalid_front.clip_rect.w = 7;
    try testing.expectError(error.InvalidGeometry, Compositor.init(invalid_front, back_buf[0..]));
    var layers: [max_layers + 1]Layer = undefined;
    for (&layers) |*l| {
        l.* = Layer.full(&front, 0, 0);
        l.dest.w = 1;
        l.dest.h = 1;
        l.source.w = 1;
        l.source.h = 1;
    }
    for (layers[0..max_layers]) |l| _ = try comp.addLayer(l);
    try testing.expectError(error.TooManyLayers, comp.addLayer(layers[max_layers]));
    try testing.expectError(error.NoSuchLayer, comp.removeLayer(99));
}

test "frame clock counts a 60 Hz cadence" {
    var clock = try FrameClock.init(16_667_000, 1_000_000_000);
    clock.record(1_000_000_000);
    clock.record(1_016_667_000);
    clock.record(1_033_334_000);
    clock.record(1_050_000_000);
    try testing.expectEqual(@as(u32, 4), clock.frames);
    try testing.expectEqual(@as(u64, 16_666_666), clock.averageIntervalNs());
    try testing.expectEqual(@as(u32, 600), clock.fpsTenths());
    try testing.expectEqual(@as(u32, 0), clock.late_frames);
    clock.record(1_100_000_000);
    try testing.expectEqual(@as(u32, 1), clock.late_frames);
    try testing.expect(clock.max_interval_ns >= 49_999_000);
}

test "damage is clipped to the target and present is a no-op without damage" {
    var front_buf = [_]u8{0} ** (10 * 10 * 4);
    var back_buf = [_]u8{0} ** (10 * 10 * 4);
    const front = try testSurface(&front_buf, 10, 10, .bgrx8888);
    var comp = try Compositor.init(front, back_buf[0..]);
    comp.background = gfx.rgb(1, 2, 3);
    comp.damage.reset();
    comp.invalidate(.{ .x = -5, .y = -5, .w = 4, .h = 4 });
    try testing.expectEqual(@as(u64, 0), comp.render());
    try testing.expectEqual(@as(u64, 0), comp.present());
    comp.invalidate(.{ .x = -5, .y = -5, .w = 20, .h = 20 });
    try testing.expectEqual(@as(u8, 1), comp.damage.count);
    try testing.expectEqual(@as(i32, 0), comp.damage.rects[0].x);
    try testing.expectEqual(@as(i32, 10), comp.damage.rects[0].w);
    try testing.expectEqual(@as(u64, 100), comp.render());
    try testing.expectEqual(@as(u64, 100), comp.present());
    try testing.expectEqual(gfx.rgb(1, 2, 3), comp.front.pixelAt(9, 9));

    // A later partial present must not copy the whole front buffer over a
    // sentinel pixel outside the damaged rectangle.
    comp.front.setPixel(8, 8, gfx.rgb(9, 8, 7));
    comp.damage.reset();
    comp.invalidate(.{ .x = 2, .y = 2, .w = 3, .h = 3 });
    try testing.expectEqual(@as(u64, 9), comp.render());
    try testing.expectEqual(@as(u64, 9), comp.present());
    try testing.expectEqual(gfx.rgb(9, 8, 7), comp.front.pixelAt(8, 8));
    try testing.expectEqual(gfx.rgb(1, 2, 3), comp.front.pixelAt(3, 3));
}

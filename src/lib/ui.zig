//! Phase 55 UI toolkit core.
//!
//! The toolkit is a small retained widget tree with a flex-like constraint
//! layout, styles and themes, keyboard/pointer focus routing, event dispatch,
//! and bounded damage invalidation. It is allocation-free: every node, text
//! run, damage rectangle and focus slot lives in the `Ui` value. The caller
//! supplies a phase-53 `font.Renderer` for text measurement and drawing, and a
//! phase-51 `gfx.Surface` for rendering.
//!
//! Nodes are immutable after construction except through checked setters.
//! Layout is computed from the root bounds down; every container receives a
//! rectangle and lays its visible children out inside its padding. The scene
//! proof in `src/kernel/ui55.zig` therefore contains no absolute pixel
//! positions: it names styles and constraint roles, never coordinates.

const std = @import("std");
const gfx = @import("gfx.zig");
const font = @import("font.zig");
const raster = @import("raster2d.zig");

pub const max_nodes: usize = 64;
pub const max_text: usize = 96;
pub const max_damage_rects: usize = 16;
pub const max_dimension: i32 = 4096;
pub const max_grow: u32 = 1024;

pub const NodeId = u16;
pub const none: NodeId = 0xffff;

pub const Error = error{
    InvalidGeometry,
    InvalidNode,
    InvalidParent,
    TooManyNodes,
    TextTooLong,
    InvalidText,
    InvalidConfig,
    OutOfRange,
    InvalidFocus,
};

pub const ThemeId = enum { dark, light };

pub const Kind = enum { column, row, label, button, spacer, divider };

fn isContainer(kind: Kind) bool {
    return switch (kind) {
        .column, .row => true,
        else => false,
    };
}

pub const Action = enum(u16) {
    none = 0,
    save = 1,
    cancel = 2,
    toggle_theme = 3,
};

pub const StyleId = enum {
    screen,
    header,
    header_title,
    header_sub,
    body,
    sidebar,
    sidebar_item,
    sidebar_item_active,
    card,
    section,
    row,
    label,
    value,
    button,
    button_primary,
    divider,
    footer,
    status,
};

pub const Align = enum { start, center, end, stretch };

pub const Palette = struct {
    background: gfx.Color,
    surface: gfx.Color,
    surface_alt: gfx.Color,
    text: gfx.Color,
    muted: gfx.Color,
    accent: gfx.Color,
    accent_text: gfx.Color,
    border: gfx.Color,
    focus: gfx.Color,
    success: gfx.Color,
    warning: gfx.Color,
    danger: gfx.Color,
};

pub const Metrics = struct {
    screen_pad: i32 = 32,
    gap: i32 = 20,
    header_h: i32 = 96,
    header_pad: i32 = 24,
    sidebar_w: i32 = 280,
    sidebar_pad: i32 = 20,
    sidebar_gap: i32 = 8,
    sidebar_item_h: i32 = 44,
    card_pad: i32 = 24,
    row_h: i32 = 52,
    row_pad: i32 = 14,
    row_gap: i32 = 12,
    button_pad: i32 = 16,
    button_h: i32 = 52,
    footer_h: i32 = 84,
    radius: i32 = 12,
    small_radius: i32 = 8,
    hairline: i32 = 1,
    focus_ring: i32 = 3,
    title_px: u16 = 26,
    body_px: u16 = 15,
    small_px: u16 = 12,
};

pub const Theme = struct {
    palette: Palette,
    metrics: Metrics,
};

pub fn getTheme(id: ThemeId) Theme {
    const metrics = Metrics{};
    return switch (id) {
        .dark => .{
            .metrics = metrics,
            .palette = .{
                .background = gfx.rgb(12, 17, 22),
                .surface = gfx.rgb(20, 28, 36),
                .surface_alt = gfx.rgb(27, 38, 49),
                .text = gfx.rgb(240, 245, 250),
                .muted = gfx.rgb(159, 176, 192),
                .accent = gfx.rgb(47, 120, 220),
                .accent_text = gfx.rgb(255, 255, 255),
                .border = gfx.rgb(42, 58, 72),
                .focus = gfx.rgb(255, 206, 84),
                .success = gfx.rgb(76, 210, 168),
                .warning = gfx.rgb(246, 178, 66),
                .danger = gfx.rgb(230, 96, 92),
            },
        },
        .light => .{
            .metrics = metrics,
            .palette = .{
                .background = gfx.rgb(242, 245, 248),
                .surface = gfx.rgb(255, 255, 255),
                .surface_alt = gfx.rgb(232, 238, 244),
                .text = gfx.rgb(18, 32, 44),
                .muted = gfx.rgb(88, 106, 120),
                .accent = gfx.rgb(31, 100, 200),
                .accent_text = gfx.rgb(255, 255, 255),
                .border = gfx.rgb(200, 212, 222),
                .focus = gfx.rgb(179, 92, 0),
                .success = gfx.rgb(23, 122, 91),
                .warning = gfx.rgb(157, 99, 10),
                .danger = gfx.rgb(178, 52, 48),
            },
        },
    };
}

const zero_rect = gfx.Rect{ .x = 0, .y = 0, .w = 0, .h = 0 };

pub const ResolvedStyle = struct {
    bg: ?gfx.Color,
    fg: gfx.Color,
    border: ?gfx.Color,
    padding: i32,
    gap: i32,
    radius: i32,
    font_px: u16,
    min_h: i32,
    align_center: bool,
};

pub fn resolveStyle(theme: Theme, id: StyleId) ResolvedStyle {
    const p = theme.palette;
    const m = theme.metrics;
    return switch (id) {
        .screen => .{
            .bg = p.background,
            .fg = p.text,
            .border = null,
            .padding = m.screen_pad,
            .gap = m.gap,
            .radius = 0,
            .font_px = m.body_px,
            .min_h = 0,
            .align_center = false,
        },
        .header => .{
            .bg = p.surface,
            .fg = p.text,
            .border = p.border,
            .padding = m.header_pad,
            .gap = m.header_pad,
            .radius = m.small_radius,
            .font_px = m.body_px,
            .min_h = m.header_h,
            .align_center = false,
        },
        .header_title => .{
            .bg = null,
            .fg = p.text,
            .border = null,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .font_px = m.title_px,
            .min_h = 0,
            .align_center = false,
        },
        .header_sub => .{
            .bg = null,
            .fg = p.muted,
            .border = null,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .font_px = m.small_px,
            .min_h = 0,
            .align_center = false,
        },
        .body => .{
            .bg = null,
            .fg = p.text,
            .border = null,
            .padding = 0,
            .gap = m.gap,
            .radius = 0,
            .font_px = m.body_px,
            .min_h = 0,
            .align_center = false,
        },
        .sidebar => .{
            .bg = p.surface_alt,
            .fg = p.text,
            .border = p.border,
            .padding = m.sidebar_pad,
            .gap = m.sidebar_gap,
            .radius = m.radius,
            .font_px = m.body_px,
            .min_h = 0,
            .align_center = false,
        },
        .sidebar_item => .{
            .bg = null,
            .fg = p.muted,
            .border = null,
            .padding = m.hairline * 2,
            .gap = 0,
            .radius = m.small_radius,
            .font_px = m.body_px,
            .min_h = m.sidebar_item_h,
            .align_center = false,
        },
        .sidebar_item_active => .{
            .bg = p.accent,
            .fg = p.accent_text,
            .border = null,
            .padding = m.hairline * 2,
            .gap = 0,
            .radius = m.small_radius,
            .font_px = m.body_px,
            .min_h = m.sidebar_item_h,
            .align_center = false,
        },
        .card => .{
            .bg = p.surface,
            .fg = p.text,
            .border = p.border,
            .padding = m.card_pad,
            .gap = m.row_gap,
            .radius = m.radius,
            .font_px = m.body_px,
            .min_h = 0,
            .align_center = false,
        },
        .section => .{
            .bg = null,
            .fg = p.muted,
            .border = null,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .font_px = m.small_px,
            .min_h = 0,
            .align_center = false,
        },
        .row => .{
            .bg = p.surface_alt,
            .fg = p.text,
            .border = null,
            .padding = m.row_pad,
            .gap = m.row_gap,
            .radius = m.small_radius,
            .font_px = m.body_px,
            .min_h = m.row_h,
            .align_center = false,
        },
        .label => .{
            .bg = null,
            .fg = p.muted,
            .border = null,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .font_px = m.body_px,
            .min_h = 0,
            .align_center = false,
        },
        .value => .{
            .bg = null,
            .fg = p.text,
            .border = null,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .font_px = m.body_px,
            .min_h = 0,
            .align_center = false,
        },
        .button => .{
            .bg = p.surface_alt,
            .fg = p.text,
            .border = p.border,
            .padding = m.button_pad,
            .gap = 0,
            .radius = m.small_radius,
            .font_px = m.body_px,
            .min_h = m.button_h,
            .align_center = true,
        },
        .button_primary => .{
            .bg = p.accent,
            .fg = p.accent_text,
            .border = null,
            .padding = m.button_pad,
            .gap = 0,
            .radius = m.small_radius,
            .font_px = m.body_px,
            .min_h = m.button_h,
            .align_center = true,
        },
        .divider => .{
            .bg = p.border,
            .fg = p.border,
            .border = null,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .font_px = m.small_px,
            .min_h = m.hairline,
            .align_center = false,
        },
        .footer => .{
            .bg = null,
            .fg = p.text,
            .border = null,
            .padding = 0,
            .gap = m.row_gap,
            .radius = 0,
            .font_px = m.body_px,
            .min_h = m.footer_h,
            .align_center = false,
        },
        .status => .{
            .bg = null,
            .fg = p.success,
            .border = null,
            .padding = 0,
            .gap = 0,
            .radius = 0,
            .font_px = m.small_px,
            .min_h = 0,
            .align_center = false,
        },
    };
}

pub const Widget = struct {
    kind: Kind,
    style: StyleId,
    text_buf: [max_text]u8 = undefined,
    text_len: u8 = 0,
    action: Action = .none,
    parent: NodeId = none,
    first_child: NodeId = none,
    last_child: NodeId = none,
    next_sibling: NodeId = none,
    grow: u16 = 0,
    basis_w: i32 = 0,
    basis_h: i32 = 0,
    min_w: i32 = 0,
    min_h: i32 = 0,
    max_w: i32 = 0,
    max_h: i32 = 0,
    align_self: Align = .stretch,
    visible: bool = true,
    enabled: bool = true,
    focusable: bool = false,
    rect: gfx.Rect = zero_rect,
    intrinsic_w: i32 = 0,
    intrinsic_h: i32 = 0,
};

pub const Config = struct {
    grow: u16 = 0,
    basis_w: i32 = 0,
    basis_h: i32 = 0,
    min_w: i32 = 0,
    min_h: i32 = 0,
    max_w: i32 = 0,
    max_h: i32 = 0,
    align_self: Align = .stretch,
};

pub const RenderStats = struct {
    nodes: u16 = 0,
    rects: u8 = 0,
    pixels: u64 = 0,
    damage: gfx.Damage = .{},
};

pub const Event = union(enum) {
    pointer_down: Point,
    pointer_up: Point,
    key: Key,
};

pub const Point = struct { x: i32, y: i32 };

pub const Key = enum { tab, shift_tab, enter, space, escape, up, down, left, right };

pub const EventResult = struct {
    handled: bool = false,
    action: Action = .none,
};

pub const Ui = struct {
    renderer: *font.Renderer,
    theme_id: ThemeId,
    bounds: gfx.Rect,
    nodes: [max_nodes]Widget = undefined,
    node_count: usize = 0,
    root: NodeId = none,
    focused: NodeId = none,
    pressed: NodeId = none,
    damage: gfx.Damage = .{},
    layout_dirty: bool = true,

    pub fn init(renderer: *font.Renderer, theme_id: ThemeId, bounds: gfx.Rect) Error!Ui {
        if (bounds.isEmpty() or bounds.w > 4096 or bounds.h > 4096) return error.InvalidGeometry;
        var self = Ui{
            .renderer = renderer,
            .theme_id = theme_id,
            .bounds = bounds,
        };
        self.nodes[0] = .{
            .kind = .column,
            .style = .screen,
            .parent = none,
            .first_child = none,
            .last_child = none,
            .next_sibling = none,
        };
        self.node_count = 1;
        self.root = 0;
        self.damage.add(bounds);
        return self;
    }

    pub fn node(self: *const Ui, id: NodeId) *const Widget {
        return &self.nodes[id];
    }

    pub fn text(self: *const Ui, id: NodeId) []const u8 {
        const n = &self.nodes[id];
        return n.text_buf[0..n.text_len];
    }

    pub fn isEffectivelyVisible(self: *const Ui, id: NodeId) bool {
        var cursor = id;
        while (cursor != none) {
            if (cursor >= self.node_count) return false;
            const n = &self.nodes[cursor];
            if (!n.visible) return false;
            cursor = n.parent;
        }
        return true;
    }

    pub fn isEffectivelyEnabled(self: *const Ui, id: NodeId) bool {
        var cursor = id;
        while (cursor != none) {
            if (cursor >= self.node_count) return false;
            const n = &self.nodes[cursor];
            if (!n.enabled) return false;
            cursor = n.parent;
        }
        return true;
    }

    pub fn add(
        self: *Ui,
        parent: NodeId,
        kind: Kind,
        style: StyleId,
        text_in: []const u8,
        action: Action,
    ) Error!NodeId {
        if (self.node_count >= max_nodes) return error.TooManyNodes;
        if (parent == none or parent >= self.node_count) return error.InvalidParent;
        if (!isContainer(self.nodes[parent].kind)) return error.InvalidParent;
        if (text_in.len > max_text) return error.TextTooLong;
        if (!std.unicode.utf8ValidateSlice(text_in)) return error.InvalidText;
        const button_style = style == .button or style == .button_primary;
        if ((kind == .button) != button_style) return error.InvalidConfig;
        if (kind != .button and action != .none) return error.InvalidConfig;
        if (kind != .label and kind != .button and text_in.len != 0) return error.InvalidText;
        const id: NodeId = @intCast(self.node_count);
        var w = Widget{
            .kind = kind,
            .style = style,
            .action = action,
            .parent = parent,
            .first_child = none,
            .last_child = none,
            .next_sibling = none,
        };
        if (text_in.len != 0) {
            @memcpy(w.text_buf[0..text_in.len], text_in);
            w.text_len = @intCast(text_in.len);
        }
        w.focusable = kind == .button;
        const p = &self.nodes[parent];
        if (p.last_child == none) {
            p.first_child = id;
        } else {
            self.nodes[p.last_child].next_sibling = id;
        }
        p.last_child = id;
        self.nodes[id] = w;
        self.node_count += 1;
        self.layout_dirty = true;
        self.invalidateAll();
        return id;
    }

    pub fn configure(self: *Ui, id: NodeId, config: Config) Error!void {
        if (id >= self.node_count) return error.InvalidNode;
        if (config.basis_w < 0 or config.basis_h < 0 or config.min_w < 0 or
            config.min_h < 0 or config.max_w < 0 or config.max_h < 0)
        {
            return error.InvalidConfig;
        }
        if (config.basis_w > max_dimension or config.basis_h > max_dimension or
            config.min_w > max_dimension or config.min_h > max_dimension or
            config.max_w > max_dimension or config.max_h > max_dimension or
            config.grow > max_grow)
        {
            return error.OutOfRange;
        }
        if ((config.max_w != 0 and config.max_w < config.min_w) or
            (config.max_h != 0 and config.max_h < config.min_h))
        {
            return error.InvalidConfig;
        }
        const w = &self.nodes[id];
        w.grow = config.grow;
        w.basis_w = config.basis_w;
        w.basis_h = config.basis_h;
        w.min_w = config.min_w;
        w.min_h = config.min_h;
        w.max_w = config.max_w;
        w.max_h = config.max_h;
        w.align_self = config.align_self;
        self.layout_dirty = true;
        self.invalidateAll();
    }

    pub fn setText(self: *Ui, id: NodeId, text_in: []const u8) Error!void {
        if (id >= self.node_count) return error.InvalidNode;
        if (text_in.len > max_text) return error.TextTooLong;
        if (!std.unicode.utf8ValidateSlice(text_in)) return error.InvalidText;
        const w = &self.nodes[id];
        if (w.kind != .label and w.kind != .button) return error.InvalidText;
        @memset(w.text_buf[0..], 0);
        @memcpy(w.text_buf[0..text_in.len], text_in);
        w.text_len = @intCast(text_in.len);
        self.layout_dirty = true;
        self.invalidateAll();
    }

    pub fn setTheme(self: *Ui, id: ThemeId) void {
        if (self.theme_id == id) return;
        self.theme_id = id;
        self.invalidateAll();
    }

    pub fn theme(self: *const Ui) Theme {
        return getTheme(self.theme_id);
    }

    pub fn setVisible(self: *Ui, id: NodeId, visible: bool) Error!void {
        if (id >= self.node_count) return error.InvalidNode;
        const w = &self.nodes[id];
        if (w.visible == visible) return;
        w.visible = visible;
        if (self.focused != none and !self.isEffectivelyVisible(self.focused)) self.focused = none;
        if (self.pressed != none and !self.isEffectivelyVisible(self.pressed)) self.pressed = none;
        self.layout_dirty = true;
        self.invalidateAll();
    }

    pub fn setEnabled(self: *Ui, id: NodeId, enabled: bool) Error!void {
        if (id >= self.node_count) return error.InvalidNode;
        const w = &self.nodes[id];
        if (w.enabled == enabled) return;
        w.enabled = enabled;
        if (self.focused != none and !self.isEffectivelyEnabled(self.focused)) self.focused = none;
        if (self.pressed != none and !self.isEffectivelyEnabled(self.pressed)) self.pressed = none;
        self.invalidateAll();
    }

    pub fn setFocus(self: *Ui, id: NodeId) Error!void {
        if (id != none) {
            if (id >= self.node_count) return error.InvalidFocus;
            const w = &self.nodes[id];
            if (!w.focusable or !self.isEffectivelyVisible(id) or !self.isEffectivelyEnabled(id)) return error.InvalidFocus;
        }
        if (self.focused == id) return;
        if (self.focused != none) self.invalidateNode(self.focused);
        self.focused = id;
        if (id != none) self.invalidateNode(id);
    }

    pub fn focusedNode(self: *const Ui) NodeId {
        return self.focused;
    }

    pub fn focusNext(self: *Ui, backwards: bool) bool {
        if (self.node_count == 0) return false;
        const start: usize = if (self.focused == none) 0 else @as(usize, self.focused);
        var step: usize = 0;
        while (step < self.node_count) : (step += 1) {
            var index: usize = undefined;
            if (backwards) {
                index = if (step == 0 and self.focused != none) (start + self.node_count - 1) % self.node_count else (start + self.node_count - step) % self.node_count;
            } else {
                const offset: usize = if (self.focused == none) 0 else 1;
                index = (start + step + offset) % self.node_count;
            }
            const w = &self.nodes[index];
            if (w.focusable and self.isEffectivelyVisible(@intCast(index)) and self.isEffectivelyEnabled(@intCast(index))) {
                self.setFocus(@intCast(index)) catch return false;
                return true;
            }
        }
        return false;
    }

    pub fn invalidateAll(self: *Ui) void {
        self.damage.reset();
        self.damage.add(self.bounds);
    }

    pub fn invalidateNode(self: *Ui, id: NodeId) void {
        if (id >= self.node_count) return;
        const w = &self.nodes[id];
        if (w.rect.isEmpty()) return;
        const ring = self.theme().metrics.focus_ring;
        const expanded = gfx.Rect{
            .x = w.rect.x - ring,
            .y = w.rect.y - ring,
            .w = w.rect.w + 2 * ring,
            .h = w.rect.h + 2 * ring,
        };
        self.damage.add(expanded);
    }

    pub fn hitTest(self: *const Ui, x: i32, y: i32) NodeId {
        var i: usize = self.node_count;
        while (i > 0) {
            i -= 1;
            const w = &self.nodes[i];
            if (!w.focusable or !self.isEffectivelyVisible(@intCast(i)) or
                !self.isEffectivelyEnabled(@intCast(i))) continue;
            if (x >= w.rect.x and x < w.rect.right() and y >= w.rect.y and y < w.rect.bottom()) {
                return @intCast(i);
            }
        }
        return none;
    }

    pub fn dispatch(self: *Ui, event: Event) EventResult {
        return switch (event) {
            .pointer_down => |point| blk: {
                const hit = self.hitTest(point.x, point.y);
                self.pressed = hit;
                if (hit == none) break :blk .{ .handled = false };
                self.setFocus(hit) catch break :blk .{ .handled = false };
                break :blk .{ .handled = true };
            },
            .pointer_up => |point| blk: {
                const hit = self.hitTest(point.x, point.y);
                const pressed = self.pressed;
                self.pressed = none;
                if (hit == none or hit != pressed) break :blk .{ .handled = false };
                break :blk self.activate(hit);
            },
            .key => |key| switch (key) {
                .tab => .{ .handled = self.focusNext(false) },
                .shift_tab => .{ .handled = self.focusNext(true) },
                .up, .left => .{ .handled = self.focusNext(true) },
                .down, .right => .{ .handled = self.focusNext(false) },
                .enter, .space => if (self.focused != none) self.activate(self.focused) else .{ .handled = false },
                .escape => blk: {
                    if (self.focused == none) break :blk .{ .handled = false };
                    self.setFocus(none) catch {};
                    break :blk .{ .handled = true };
                },
            },
        };
    }

    fn activate(self: *Ui, id: NodeId) EventResult {
        if (id >= self.node_count) return .{ .handled = false };
        const w = &self.nodes[id];
        if (!w.focusable or !self.isEffectivelyVisible(id) or !self.isEffectivelyEnabled(id)) return .{ .handled = false };
        return .{ .handled = true, .action = w.action };
    }

    /// Lay the tree out inside a new root rectangle. Returns true when the
    /// layout changed. All constraints were validated by `configure`.
    pub fn layout(self: *Ui, bounds: gfx.Rect) Error!bool {
        if (bounds.isEmpty() or bounds.w > max_dimension or bounds.h > max_dimension) return error.InvalidGeometry;
        if (std.meta.eql(bounds, self.bounds) and !self.layout_dirty) return false;
        self.bounds = bounds;
        self.layoutNode(self.root, bounds);
        self.layout_dirty = false;
        self.invalidateAll();
        return true;
    }

    fn measureText(self: *Ui, text_in: []const u8, px: u16) i32 {
        if (text_in.len == 0) return 0;
        const m = font.measure(self.renderer, text_in, px, .{});
        return @max(1, @divTrunc(m.width_q16 + 65_535, 65_536));
    }

    fn lineHeight(self: *Ui, px: u16) i32 {
        const q = self.renderer.font.lineHeightQ16(px);
        return @max(1, @divTrunc(q + 65_535, 65_536));
    }

    fn clampSize(value_in: i32, min_value: i32, max_value: i32) i32 {
        var value = @max(value_in, min_value);
        if (max_value != 0) value = @min(value, max_value);
        return @max(0, value);
    }

    const Size = struct { w: i32, h: i32 };

    fn measureNode(self: *Ui, id: NodeId, avail_w: i32, avail_h: i32) Size {
        const w = &self.nodes[id];
        const st = resolveStyle(self.theme(), w.style);
        var size = Size{ .w = 0, .h = 0 };
        switch (w.kind) {
            .label, .button => {
                const tw = self.measureText(self.text(id), st.font_px);
                const lh = self.lineHeight(st.font_px);
                size.w = tw + 2 * st.padding;
                size.h = @max(st.min_h, lh + 2 * st.padding);
            },
            .divider => {
                size.w = 0;
                size.h = @max(st.min_h, 1);
            },
            .spacer => {},
            .column, .row => {
                const inner_w = @max(0, avail_w - 2 * st.padding);
                const inner_h = @max(0, avail_h - 2 * st.padding);
                var child = w.first_child;
                var main: i32 = 0;
                var cross: i32 = 0;
                var count: i32 = 0;
                while (child != none) : (child = self.nodes[child].next_sibling) {
                    const c = &self.nodes[child];
                    if (!self.isEffectivelyVisible(child)) continue;
                    const cs = self.measureNode(child, inner_w, inner_h);
                    const cmain = if (w.kind == .row) (if (c.basis_w != 0) c.basis_w else cs.w) else (if (c.basis_h != 0) c.basis_h else cs.h);
                    const ccross = if (w.kind == .row) (if (c.basis_h != 0) c.basis_h else cs.h) else (if (c.basis_w != 0) c.basis_w else cs.w);
                    main += @max(0, cmain);
                    cross = @max(cross, @max(0, ccross));
                    count += 1;
                }
                if (count > 1) main += (count - 1) * st.gap;
                size.w = if (w.kind == .row) main + 2 * st.padding else cross + 2 * st.padding;
                size.h = if (w.kind == .row) cross + 2 * st.padding else main + 2 * st.padding;
            },
        }
        size.w = clampSize(size.w, w.min_w, w.max_w);
        size.h = clampSize(size.h, w.min_h, w.max_h);
        w.intrinsic_w = size.w;
        w.intrinsic_h = size.h;
        return size;
    }

    fn layoutNode(self: *Ui, id: NodeId, rect_in: gfx.Rect) void {
        var rect = rect_in;
        rect.w = @max(0, rect.w);
        rect.h = @max(0, rect.h);
        const w = &self.nodes[id];
        w.rect = rect;
        if (w.kind != .column and w.kind != .row) return;
        const st = resolveStyle(self.theme(), w.style);
        const inner = gfx.Rect{
            .x = rect.x + st.padding,
            .y = rect.y + st.padding,
            .w = @max(0, rect.w - 2 * st.padding),
            .h = @max(0, rect.h - 2 * st.padding),
        };
        if (inner.isEmpty()) return;
        var count: i32 = 0;
        var fixed: i32 = 0;
        var grow_total: u32 = 0;
        var child = w.first_child;
        while (child != none) : (child = self.nodes[child].next_sibling) {
            const c = &self.nodes[child];
            if (!self.isEffectivelyVisible(child)) continue;
            const size = self.measureNode(child, inner.w, inner.h);
            const main = if (w.kind == .row)
                (if (c.basis_w != 0) c.basis_w else size.w)
            else
                (if (c.basis_h != 0) c.basis_h else size.h);
            fixed += @max(0, main);
            grow_total += c.grow;
            count += 1;
        }
        const inner_main = if (w.kind == .row) inner.w else inner.h;
        const gaps = if (count > 1) (count - 1) * st.gap else 0;
        const remaining = @max(0, inner_main - fixed - gaps);
        const extra_pool = remaining;
        var cursor = if (w.kind == .row) inner.x else inner.y;
        child = w.first_child;
        while (child != none) : (child = self.nodes[child].next_sibling) {
            const c = &self.nodes[child];
            if (!self.isEffectivelyVisible(child)) continue;
            const size = Size{ .w = c.intrinsic_w, .h = c.intrinsic_h };
            var main = if (w.kind == .row)
                (if (c.basis_w != 0) c.basis_w else size.w)
            else
                (if (c.basis_h != 0) c.basis_h else size.h);
            if (c.grow != 0 and grow_total != 0 and remaining > 0) {
                main += @intCast(@as(u64, @intCast(extra_pool)) * c.grow / grow_total);
            }
            main = clampSize(main, if (w.kind == .row) c.min_w else c.min_h, if (w.kind == .row) c.max_w else c.max_h);
            const inner_cross = if (w.kind == .row) inner.h else inner.w;
            var cross = if (c.align_self == .stretch) inner_cross else if (w.kind == .row)
                (if (c.basis_h != 0) c.basis_h else size.h)
            else
                (if (c.basis_w != 0) c.basis_w else size.w);
            cross = clampSize(cross, if (w.kind == .row) c.min_h else c.min_w, if (w.kind == .row) c.max_h else c.max_w);
            cross = @min(cross, inner_cross);
            var child_rect = zero_rect;
            if (w.kind == .row) {
                child_rect.x = cursor;
                child_rect.y = switch (c.align_self) {
                    .stretch, .start => inner.y,
                    .center => inner.y + @divTrunc(inner_cross - cross, 2),
                    .end => inner.y + inner_cross - cross,
                };
                child_rect.w = main;
                child_rect.h = cross;
            } else {
                child_rect.x = switch (c.align_self) {
                    .stretch, .start => inner.x,
                    .center => inner.x + @divTrunc(inner_cross - cross, 2),
                    .end => inner.x + inner_cross - cross,
                };
                child_rect.y = cursor;
                child_rect.w = cross;
                child_rect.h = main;
            }
            self.layoutNode(child, child_rect);
            cursor += main + st.gap;
        }
    }

    pub fn render(self: *Ui, surface: *gfx.Surface) RenderStats {
        if (self.layout_dirty) {
            _ = self.layout(surface.bounds()) catch false;
        }
        var stats = RenderStats{ .nodes = @intCast(self.node_count) };
        if (self.damage.count == 0) return stats;
        stats.damage = self.damage;
        const dirty = self.damage;
        self.damage.reset();
        const th = self.theme();
        var i: usize = 0;
        while (i < dirty.count) : (i += 1) {
            const rect = gfx.Rect.intersect(dirty.rects[i], surface.bounds()) orelse continue;
            surface.setClip(rect);
            surface.fillRect(rect.x, rect.y, rect.w, rect.h, th.palette.background);
            var id: usize = 0;
            while (id < self.node_count) : (id += 1) {
                const w = &self.nodes[id];
                if (!self.isEffectivelyVisible(@intCast(id)) or w.rect.isEmpty()) continue;
                if (gfx.Rect.intersect(w.rect, rect) == null) continue;
                self.drawNode(surface, @intCast(id), th);
            }
            if (self.focused != none and self.isEffectivelyVisible(self.focused) and
                self.isEffectivelyEnabled(self.focused)) self.drawFocus(surface, self.focused, th);
            surface.resetClip();
            stats.rects += 1;
            stats.pixels += @as(u64, @intCast(rect.w)) * @as(u64, @intCast(rect.h));
        }
        return stats;
    }

    fn drawNode(self: *Ui, surface: *gfx.Surface, id: NodeId, th: Theme) void {
        const w = &self.nodes[id];
        const st = resolveStyle(th, w.style);
        switch (w.kind) {
            .spacer => {},
            .divider => {
                if (st.bg) |bg| surface.fillRect(w.rect.x, w.rect.y, w.rect.w, @max(1, st.min_h), bg);
            },
            .column, .row => drawBox(surface, w.rect, st, th.metrics.hairline),
            .label => {
                drawBox(surface, w.rect, st, th.metrics.hairline);
                self.drawText(surface, id, st, false);
            },
            .button => {
                drawBox(surface, w.rect, st, th.metrics.hairline);
                self.drawText(surface, id, st, true);
            },
        }
    }

    fn fillSurface(surface: *gfx.Surface, rect: gfx.Rect, radius: i32, color: gfx.Color) void {
        raster.fillRoundedRect(surface, rect, @intCast(@max(0, radius)), color);
    }

    fn drawBox(surface: *gfx.Surface, rect: gfx.Rect, st: ResolvedStyle, width: i32) void {
        if (st.border != null and st.bg != null and width > 0 and
            rect.w > 2 * width and rect.h > 2 * width)
        {
            fillSurface(surface, rect, st.radius, st.border.?);
            const inner = gfx.Rect{
                .x = rect.x + width,
                .y = rect.y + width,
                .w = rect.w - 2 * width,
                .h = rect.h - 2 * width,
            };
            fillSurface(surface, inner, @max(0, st.radius - width), st.bg.?);
        } else if (st.bg) |bg| {
            fillSurface(surface, rect, st.radius, bg);
        } else if (st.border) |border| {
            // A bordered transparent node has no inner fill to carve; draw the
            // four straight strips rather than inventing a background colour.
            surface.fillRect(rect.x, rect.y, rect.w, width, border);
            surface.fillRect(rect.x, rect.bottom() - width, rect.w, width, border);
            surface.fillRect(rect.x, rect.y + width, width, rect.h - 2 * width, border);
            surface.fillRect(rect.right() - width, rect.y + width, width, rect.h - 2 * width, border);
        }
    }

    fn drawText(self: *Ui, surface: *gfx.Surface, id: NodeId, st: ResolvedStyle, centered: bool) void {
        const w = &self.nodes[id];
        const text_in = self.text(id);
        if (text_in.len == 0) return;
        const tw = self.measureText(text_in, st.font_px);
        const ascent = @divTrunc(self.renderer.font.ascentQ16(st.font_px) + 65_535, 65_536);
        const baseline = w.rect.y + @divTrunc(w.rect.h + ascent, 2);
        const x = if (centered or st.align_center)
            w.rect.x + @divTrunc(w.rect.w - tw, 2)
        else
            w.rect.x + st.padding;
        _ = font.drawText(self.renderer, surface, text_in, x << 16, baseline, st.font_px, st.fg, .{});
    }

    fn drawFocus(self: *Ui, surface: *gfx.Surface, id: NodeId, th: Theme) void {
        const w = &self.nodes[id];
        if (w.rect.isEmpty()) return;
        const ring = th.metrics.focus_ring;
        const r = gfx.Rect{
            .x = w.rect.x - ring,
            .y = w.rect.y - ring,
            .w = w.rect.w + 2 * ring,
            .h = w.rect.h + 2 * ring,
        };
        const c = th.palette.focus;
        surface.fillRect(r.x, r.y, r.w, ring, c);
        surface.fillRect(r.x, r.bottom() - ring, r.w, ring, c);
        surface.fillRect(r.x, r.y + ring, ring, r.h - 2 * ring, c);
        surface.fillRect(r.right() - ring, r.y + ring, ring, r.h - 2 * ring, c);
    }

    pub fn countFocusable(self: *const Ui) u16 {
        var n: u16 = 0;
        var i: usize = 0;
        while (i < self.node_count) : (i += 1) {
            const w = &self.nodes[i];
            if (w.focusable and self.isEffectivelyVisible(@intCast(i)) and
                self.isEffectivelyEnabled(@intCast(i))) n += 1;
        }
        return n;
    }

    pub fn boundsOk(self: *const Ui) bool {
        var i: usize = 1;
        while (i < self.node_count) : (i += 1) {
            const w = &self.nodes[i];
            if (!self.isEffectivelyVisible(@intCast(i))) continue;
            const p = &self.nodes[w.parent];
            if (w.rect.x < p.rect.x or w.rect.y < p.rect.y or
                w.rect.right() > p.rect.right() or w.rect.bottom() > p.rect.bottom())
            {
                return false;
            }
        }
        return true;
    }
};

// ---------------------------------------------------------------------------
// Host tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn initTest(renderer: *font.Renderer, app: *Ui, theme_id: ThemeId) !void {
    try renderer.initInPlace(font.embedded_font);
    app.* = try Ui.init(renderer, theme_id, .{ .x = 0, .y = 0, .w = 800, .h = 600 });
}

test "flex row and column honor padding, gaps, basis, grow and cross stretch" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const row = try app.add(app.root, .row, .body, "", .none);
    try app.configure(row, .{ .basis_h = 100, .align_self = .stretch });
    const a = try app.add(row, .button, .button, "A", .save);
    const b = try app.add(row, .button, .button_primary, "B", .cancel);
    try app.configure(a, .{ .basis_w = 100, .align_self = .center });
    try app.configure(b, .{ .basis_w = 120, .align_self = .stretch });
    const spacer = try app.add(row, .spacer, .body, "", .none);
    try app.configure(spacer, .{ .grow = 1 });
    _ = try app.layout(.{ .x = 0, .y = 0, .w = 800, .h = 600 });
    try testing.expectEqual(@as(i32, 32), app.node(row).rect.x);
    try testing.expectEqual(@as(i32, 100), app.node(a).rect.w);
    try testing.expectEqual(@as(i32, 52), app.node(a).rect.h);
    try testing.expect(app.node(b).rect.x > app.node(a).rect.x);
    try testing.expect(app.node(b).rect.h > app.node(a).rect.h);
    try testing.expect(app.boundsOk());

    const col = try app.add(app.root, .column, .card, "", .none);
    const c = try app.add(col, .label, .label, "one", .none);
    const d = try app.add(col, .label, .label, "two", .none);
    try app.configure(c, .{ .basis_h = 30 });
    try app.configure(d, .{ .basis_h = 20 });
    _ = try app.layout(.{ .x = 0, .y = 0, .w = 800, .h = 600 });
    try testing.expect(app.node(d).rect.y > app.node(c).rect.y);
}

test "invalid parent, overlong text, malformed config and bad focus are refused" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    try testing.expectError(error.InvalidParent, app.add(7, .label, .label, "x", .none));
    try testing.expectError(error.TextTooLong, app.add(app.root, .label, .label, "x" ** (max_text + 1), .none));
    try testing.expectError(error.InvalidText, app.add(app.root, .row, .body, "text on a container", .none));
    try testing.expectError(error.InvalidConfig, app.add(app.root, .label, .button, "not a button", .none));
    const label = try app.add(app.root, .label, .label, "leaf", .none);
    try testing.expectError(error.InvalidParent, app.add(label, .label, .label, "child", .none));
    try testing.expectError(error.InvalidConfig, app.add(app.root, .label, .label, "action", .save));
    const b = try app.add(app.root, .button, .button, "OK", .save);
    try testing.expectError(error.InvalidConfig, app.configure(b, .{ .min_w = 20, .max_w = 10 }));
    try testing.expectError(error.InvalidConfig, app.configure(b, .{ .basis_w = -1 }));
    try testing.expectError(error.OutOfRange, app.configure(b, .{ .basis_w = max_dimension + 1 }));
    try testing.expectError(error.OutOfRange, app.configure(b, .{ .grow = max_grow + 1 }));
    try testing.expectError(error.InvalidGeometry, app.layout(.{ .x = 0, .y = 0, .w = max_dimension + 1, .h = 10 }));
    try testing.expectError(error.InvalidFocus, app.setFocus(0));
    try testing.expectError(error.InvalidFocus, app.setFocus(99));
}

test "hidden and disabled containers hide their descendants from focus, hit and layout" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const card = try app.add(app.root, .column, .card, "", .none);
    const a = try app.add(card, .button, .button, "A", .save);
    const b = try app.add(card, .button, .button, "B", .cancel);
    const sibling = try app.add(app.root, .label, .label, "BELOW", .none);
    try app.configure(card, .{ .basis_h = 200 });
    _ = try app.layout(.{ .x = 0, .y = 0, .w = 800, .h = 600 });
    const card_rect = app.node(card).rect;
    const sibling_before = app.node(sibling).rect.y;
    try app.setFocus(a);
    try testing.expectEqual(a, app.hitTest(app.node(a).rect.x + 2, app.node(a).rect.y + 2));
    try app.setVisible(card, false);
    try testing.expectEqual(none, app.focusedNode());
    try testing.expectEqual(@as(u16, 0), app.countFocusable());
    try testing.expectEqual(none, app.hitTest(app.node(a).rect.x + 2, app.node(a).rect.y + 2));
    try testing.expectError(error.InvalidFocus, app.setFocus(b));
    _ = try app.layout(.{ .x = 0, .y = 0, .w = 800, .h = 600 });
    try testing.expect(app.node(sibling).rect.y < sibling_before);
    try testing.expect(app.boundsOk());
    var pixels = [_]u8{0} ** (800 * 600 * 4);
    var surface = try gfx.Surface.init(&pixels, 800, 600, 800 * 4, .bgrx8888);
    _ = app.render(&surface);
    try testing.expectEqual(app.theme().palette.background, surface.pixelAt(card_rect.x + 20, card_rect.y + 100));
    try app.setVisible(card, true);
    try app.setEnabled(card, false);
    try testing.expectEqual(@as(u16, 0), app.countFocusable());
    try testing.expectEqual(none, app.hitTest(app.node(b).rect.x + 2, app.node(b).rect.y + 2));
    try app.setEnabled(card, true);
    try testing.expectEqual(@as(u16, 2), app.countFocusable());
    try app.setFocus(b);
    try testing.expectEqual(b, app.focusedNode());
    try testing.expect(app.boundsOk());
}

test "focus cycles only visible enabled controls and wraps" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const a = try app.add(app.root, .button, .button, "A", .save);
    const hidden = try app.add(app.root, .button, .button, "H", .cancel);
    const b = try app.add(app.root, .button, .button, "B", .cancel);
    const disabled = try app.add(app.root, .button, .button, "D", .toggle_theme);
    try app.setVisible(hidden, false);
    try app.setEnabled(disabled, false);
    try app.setFocus(a);
    try testing.expect(app.focusNext(false));
    try testing.expectEqual(b, app.focusedNode());
    try testing.expect(app.focusNext(false));
    try testing.expectEqual(a, app.focusedNode());
    try testing.expect(app.focusNext(true));
    try testing.expectEqual(b, app.focusedNode());
    try testing.expectEqual(@as(u16, 2), app.countFocusable());
    try app.setFocus(b);
    try app.setEnabled(b, false);
    try testing.expectEqual(none, app.focusedNode());
}

test "pointer hit and keyboard activation dispatch actions" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const b = try app.add(app.root, .button, .button, "SAVE", .save);
    try app.configure(b, .{ .basis_w = 120, .basis_h = 50, .align_self = .start });
    _ = try app.layout(.{ .x = 0, .y = 0, .w = 800, .h = 600 });
    const center = Point{ .x = app.node(b).rect.x + 10, .y = app.node(b).rect.y + 10 };
    try testing.expectEqual(b, app.hitTest(center.x, center.y));
    const down = app.dispatch(.{ .pointer_down = center });
    try testing.expect(down.handled);
    try testing.expectEqual(b, app.focusedNode());
    const up = app.dispatch(.{ .pointer_up = center });
    try testing.expectEqual(Action.save, up.action);
    const enter = app.dispatch(.{ .key = .enter });
    try testing.expectEqual(Action.save, enter.action);
    const esc = app.dispatch(.{ .key = .escape });
    try testing.expect(esc.handled);
    try testing.expectEqual(none, app.focusedNode());
}

test "themes resolve distinct palettes and invalidate the whole tree" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const dark = app.theme();
    app.setTheme(.light);
    const light = app.theme();
    try testing.expect(dark.palette.background != light.palette.background);
    try testing.expect(dark.palette.text != light.palette.text);
    try testing.expectEqual(@as(u8, 1), app.damage.count);
    try testing.expectEqual(@as(u64, 800 * 600), app.damage.pixels());
}

test "layout and focus invalidation are bounded and render clears damage" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const b = try app.add(app.root, .button, .button, "SAVE", .save);
    try app.configure(b, .{ .basis_w = 140, .basis_h = 52, .align_self = .start });
    _ = try app.layout(.{ .x = 0, .y = 0, .w = 800, .h = 600 });
    var pixels = [_]u8{0} ** (800 * 600 * 4);
    var surface = try gfx.Surface.init(&pixels, 800, 600, 800 * 4, .bgrx8888);
    const first = app.render(&surface);
    try testing.expect(first.rects > 0 and first.pixels == 800 * 600);
    const idle = app.render(&surface);
    try testing.expectEqual(@as(u8, 0), idle.rects);
    try app.setFocus(b);
    const focused = app.render(&surface);
    try testing.expect(focused.rects > 0);
    try testing.expect(focused.pixels < 800 * 600);
    try testing.expectEqual(@as(i32, 140), app.node(b).rect.w);
}

test "invalid geometry, bad text mutation and the node cap are refused" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    try testing.expectError(error.InvalidGeometry, Ui.init(&r, .dark, .{ .x = 0, .y = 0, .w = 0, .h = 10 }));
    try testing.expectError(error.InvalidGeometry, Ui.init(&r, .dark, .{ .x = 0, .y = 0, .w = 4097, .h = 10 }));
    const label = try app.add(app.root, .label, .label, "ok", .none);
    try testing.expectError(error.TextTooLong, app.setText(label, "x" ** (max_text + 1)));
    try testing.expectError(error.InvalidText, app.setText(label, "\xff"));
    try testing.expectError(error.InvalidText, app.setText(app.root, "container"));
    while (app.node_count < max_nodes) {
        _ = try app.add(app.root, .label, .label, "n", .none);
    }
    try testing.expectError(error.TooManyNodes, app.add(app.root, .label, .label, "n", .none));
}

test "padded BGRX surface renders only its visible rows and leaves stride padding" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const width: u32 = 200;
    const height: u32 = 120;
    const stride: u32 = width * 4 + 12;
    var pixels = [_]u8{0xA5} ** (stride * height);
    var surface = try gfx.Surface.init(&pixels, width, height, stride, .bgrx8888);
    const button = try app.add(app.root, .button, .button, "OK", .save);
    try app.configure(button, .{ .basis_w = 500, .max_w = 120, .min_h = 40 });
    _ = try app.layout(.{ .x = 0, .y = 0, .w = width, .h = height });
    try testing.expect(app.node(button).rect.w == 120);
    const stats = app.render(&surface);
    try testing.expect(stats.pixels > 0);
    try testing.expectEqual(gfx.rgb(12, 17, 22), surface.pixelAt(@intCast(width - 1), @intCast(height - 1)));
    try testing.expectEqual(@as(u8, 0xA5), pixels[stride + width * 4]);
    try testing.expectEqual(@as(u8, 0xA5), pixels[stride * (height - 1) + width * 4 + 11]);
}

test "row clipping keeps a label inside its assigned cross size" {
    var r: font.Renderer = undefined;
    var app: Ui = undefined;
    try initTest(&r, &app, .dark);
    const row = try app.add(app.root, .row, .row, "", .none);
    const label = try app.add(row, .label, .label, "CLIPPED", .none);
    try app.configure(row, .{ .basis_h = 60 });
    try app.configure(label, .{ .align_self = .start });
    _ = try app.layout(.{ .x = 0, .y = 0, .w = 300, .h = 100 });
    try testing.expect(app.node(label).rect.w <= app.node(row).rect.w);
    try testing.expect(app.node(label).rect.h <= app.node(row).rect.h);
    try testing.expect(app.boundsOk());
}

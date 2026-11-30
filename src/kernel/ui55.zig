//! Phase 55 kernel proof: a settings screen described entirely with the
//! retained UI toolkit, laid out from constraints and styles, rendered through
//! the phase-54 compositor layer, then exercised through focus, events,
//! invalidation and a theme switch. The test-only `inject` fault skips the
//! final light-theme transition so the panel visibly stays dark and the
//! harness can reject it; `repair` clears the fault.

const std = @import("std");
const uart = @import("../devices/pl011.zig");
const fb = @import("fb.zig");
const gfx = @import("../lib/gfx.zig");
const font = @import("../lib/font.zig");
const ui = @import("../lib/ui.zig");
const compositor = @import("../lib/compositor.zig");
const heap = @import("heap.zig");

const W: u32 = 1280;
const H: u32 = 800;

var renderer: font.Renderer = undefined;
var renderer_ready: bool = false;
var app: ui.Ui = undefined;
var fault_armed: bool = false;

const Ids = struct {
    root: ui.NodeId,
    header: ui.NodeId,
    title: ui.NodeId,
    subtitle: ui.NodeId,
    phase: ui.NodeId,
    body: ui.NodeId,
    sidebar: ui.NodeId,
    nav_section: ui.NodeId,
    general: ui.NodeId,
    receipts: ui.NodeId,
    payments: ui.NodeId,
    display: ui.NodeId,
    devices: ui.NodeId,
    card: ui.NodeId,
    profile_section: ui.NodeId,
    store_row: ui.NodeId,
    store_label: ui.NodeId,
    store_value: ui.NodeId,
    terminal_row: ui.NodeId,
    terminal_label: ui.NodeId,
    terminal_value: ui.NodeId,
    receipt_row: ui.NodeId,
    receipt_label: ui.NodeId,
    receipt_value: ui.NodeId,
    divider: ui.NodeId,
    appearance_section: ui.NodeId,
    theme_row: ui.NodeId,
    theme_label: ui.NodeId,
    theme_value: ui.NodeId,
    theme_button: ui.NodeId,
    density_row: ui.NodeId,
    density_label: ui.NodeId,
    density_value: ui.NodeId,
    spacer: ui.NodeId,
    footer: ui.NodeId,
    footer_status: ui.NodeId,
    cancel: ui.NodeId,
    save: ui.NodeId,
};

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

fn ensureRenderer() bool {
    if (renderer_ready) return true;
    renderer.initInPlace(font.embedded_font) catch return false;
    renderer_ready = true;
    return true;
}

fn configure(ui_app: *ui.Ui, id: ui.NodeId, config: ui.Config) void {
    ui_app.configure(id, config) catch {};
}

fn buildSettings(ui_app: *ui.Ui, ids: *Ids) !void {
    const m = ui.getTheme(ui_app.theme_id).metrics;
    const root = ui_app.root;
    const header = try ui_app.add(root, .row, .header, "", .none);
    try ui_app.configure(header, .{ .basis_h = m.header_h });
    const title = try ui_app.add(header, .label, .header_title, "TERMINAL SETTINGS", .none);
    try ui_app.configure(title, .{ .align_self = .center });
    const subtitle = try ui_app.add(header, .label, .header_sub, "CASSA POS / STORE 07 / TERMINAL 07", .none);
    try ui_app.configure(subtitle, .{ .grow = 1, .align_self = .center });
    const phase = try ui_app.add(header, .label, .header_sub, "PHASE 55 / UI TOOLKIT", .none);
    try ui_app.configure(phase, .{ .align_self = .center });

    const body = try ui_app.add(root, .row, .body, "", .none);
    try ui_app.configure(body, .{ .grow = 1 });

    const sidebar = try ui_app.add(body, .column, .sidebar, "", .none);
    try ui_app.configure(sidebar, .{ .basis_w = m.sidebar_w });
    const nav_section = try ui_app.add(sidebar, .label, .section, "NAVIGATION", .none);
    const general = try ui_app.add(sidebar, .label, .sidebar_item, "GENERAL", .none);
    const receipts = try ui_app.add(sidebar, .label, .sidebar_item, "RECEIPTS", .none);
    const payments = try ui_app.add(sidebar, .label, .sidebar_item, "PAYMENTS", .none);
    const display = try ui_app.add(sidebar, .label, .sidebar_item_active, "DISPLAY", .none);
    const devices = try ui_app.add(sidebar, .label, .sidebar_item, "DEVICES", .none);

    const card = try ui_app.add(body, .column, .card, "", .none);
    try ui_app.configure(card, .{ .grow = 1 });
    const profile_section = try ui_app.add(card, .label, .section, "STORE PROFILE", .none);

    const store_row = try ui_app.add(card, .row, .row, "", .none);
    const store_label = try ui_app.add(store_row, .label, .label, "Store name", .none);
    try ui_app.configure(store_label, .{ .grow = 1 });
    const store_value = try ui_app.add(store_row, .label, .value, "CASSA MARKET 07", .none);

    const terminal_row = try ui_app.add(card, .row, .row, "", .none);
    const terminal_label = try ui_app.add(terminal_row, .label, .label, "Terminal ID", .none);
    try ui_app.configure(terminal_label, .{ .grow = 1 });
    const terminal_value = try ui_app.add(terminal_row, .label, .value, "T-07", .none);

    const receipt_row = try ui_app.add(card, .row, .row, "", .none);
    const receipt_label = try ui_app.add(receipt_row, .label, .label, "Receipt footer", .none);
    try ui_app.configure(receipt_label, .{ .grow = 1 });
    const receipt_value = try ui_app.add(receipt_row, .label, .value, "THANK YOU", .none);

    const divider = try ui_app.add(card, .divider, .divider, "", .none);
    const appearance_section = try ui_app.add(card, .label, .section, "APPEARANCE", .none);

    const theme_row = try ui_app.add(card, .row, .row, "", .none);
    const theme_label = try ui_app.add(theme_row, .label, .label, "Theme", .none);
    try ui_app.configure(theme_label, .{ .grow = 1 });
    const theme_value = try ui_app.add(theme_row, .label, .value, "DARK", .none);
    const theme_button = try ui_app.add(theme_row, .button, .button, "TOGGLE THEME", .toggle_theme);
    try ui_app.configure(theme_button, .{ .align_self = .center });

    const density_row = try ui_app.add(card, .row, .row, "", .none);
    const density_label = try ui_app.add(density_row, .label, .label, "Density", .none);
    try ui_app.configure(density_label, .{ .grow = 1 });
    const density_value = try ui_app.add(density_row, .label, .value, "COMFORTABLE", .none);

    const spacer = try ui_app.add(card, .spacer, .body, "", .none);
    try ui_app.configure(spacer, .{ .grow = 1 });

    const footer = try ui_app.add(card, .row, .footer, "", .none);
    try ui_app.configure(footer, .{ .basis_h = m.footer_h });
    const footer_status = try ui_app.add(footer, .label, .status, "LOCAL SETTINGS / READY", .none);
    try ui_app.configure(footer_status, .{ .grow = 1, .align_self = .center });
    const cancel = try ui_app.add(footer, .button, .button, "CANCEL", .cancel);
    try ui_app.configure(cancel, .{ .align_self = .center });
    const save = try ui_app.add(footer, .button, .button_primary, "SAVE SETTINGS", .save);
    try ui_app.configure(save, .{ .align_self = .center });

    ids.* = .{
        .root = root,
        .header = header,
        .title = title,
        .subtitle = subtitle,
        .phase = phase,
        .body = body,
        .sidebar = sidebar,
        .nav_section = nav_section,
        .general = general,
        .receipts = receipts,
        .payments = payments,
        .display = display,
        .devices = devices,
        .card = card,
        .profile_section = profile_section,
        .store_row = store_row,
        .store_label = store_label,
        .store_value = store_value,
        .terminal_row = terminal_row,
        .terminal_label = terminal_label,
        .terminal_value = terminal_value,
        .receipt_row = receipt_row,
        .receipt_label = receipt_label,
        .receipt_value = receipt_value,
        .divider = divider,
        .appearance_section = appearance_section,
        .theme_row = theme_row,
        .theme_label = theme_label,
        .theme_value = theme_value,
        .theme_button = theme_button,
        .density_row = density_row,
        .density_label = density_label,
        .density_value = density_value,
        .spacer = spacer,
        .footer = footer,
        .footer_status = footer_status,
        .cancel = cancel,
        .save = save,
    };
}

fn colorHex(c: gfx.Color) u32 {
    return c & 0x00FF_FFFF;
}

fn probeLine(name: []const u8, color: gfx.Color, x: i32, y: i32) void {
    write("  ui pixel   : {s} 0x{x:0>6} at {d},{d}\n", .{ name, colorHex(color), x, y });
}

fn presentStats(comp: *compositor.Compositor, stats: ui.RenderStats) void {
    var i: usize = 0;
    while (i < stats.damage.count) : (i += 1) comp.invalidate(stats.damage.rects[i]);
    _ = comp.render();
    _ = comp.present();
}

fn focusName(id: ui.NodeId, ids: *const Ids) []const u8 {
    if (id == ids.save) return "save";
    if (id == ids.cancel) return "cancel";
    if (id == ids.theme_button) return "toggle_theme";
    return "none";
}

fn testSettings(heap_ptr: *heap.Heap) void {
    if (!ensureRenderer()) {
        write("  ui font     : FAIL (embedded face)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    }
    const screen = fb.screen() orelse {
        write("  ui target   : FAIL (no framebuffer)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    if (screen.mode.width != W or screen.mode.height != H or
        screen.mode.stride != W * 4 or mapFormat(screen.mode.format) != .bgrx8888)
    {
        write("  ui target   : FAIL (proof requires 1280x800 bgrx8888, stride 5120)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    }
    const layer_mem = heap_ptr.alloc(W * H * 4, 16) orelse {
        write("  ui target   : FAIL (cannot allocate UI layer)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(layer_mem);
    const back_mem = heap_ptr.alloc(W * H * 4, 16) orelse {
        write("  ui target   : FAIL (cannot allocate compositor back buffer)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    defer heap_ptr.free(back_mem);
    var layer_surface = gfx.Surface.init(layer_mem[0 .. W * H * 4], W, H, W * 4, .bgrx8888) catch {
        write("  ui target   : FAIL (UI layer geometry)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    const front = gfx.Surface.init(screen.rawBytes(), screen.mode.width, screen.mode.height, screen.mode.stride, mapFormat(screen.mode.format)) catch {
        write("  ui target   : FAIL (framebuffer geometry)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    var comp = compositor.Compositor.init(front, back_mem[0 .. W * H * 4]) catch {
        write("  ui target   : FAIL (compositor geometry)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    app = ui.Ui.init(&renderer, .dark, .{ .x = 0, .y = 0, .w = W, .h = H }) catch {
        write("  ui target   : FAIL (UI geometry)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    var ids: Ids = undefined;
    buildSettings(&app, &ids) catch {
        write("  ui build    : FAIL (tree)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    comp.background = ui.getTheme(.dark).palette.background;
    _ = comp.addLayer(compositor.Layer.full(&layer_surface, 0, 0)) catch {
        write("  ui target   : FAIL (UI layer)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    app.setFocus(ids.save) catch {
        write("  ui focus    : FAIL (initial focus)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    _ = app.layout(.{ .x = 0, .y = 0, .w = W, .h = H }) catch {
        write("  ui layout   : FAIL (tree)\n", .{});
        write("  ui verdict  : FAIL\n", .{});
        return;
    };
    const full = app.render(&layer_surface);
    comp.invalidateAll();
    _ = comp.render();
    _ = comp.present();
    const first_synced = comp.synchronized();

    const build_ok = app.node_count == 38;
    const layout_ok = build_ok and app.boundsOk() and full.pixels == W * H;

    // Focus and pointer routing.
    const focus_count = app.countFocusable();
    var focus_seen: [3]ui.NodeId = undefined;
    var focus_n: usize = 0;
    app.setFocus(ids.save) catch {};
    var cycle: usize = 0;
    while (cycle < 3) : (cycle += 1) {
        focus_seen[focus_n] = app.focusedNode();
        focus_n += 1;
        _ = app.focusNext(false);
    }
    const focus_cycle_ok = focus_count == 3 and focus_n == 3;
    const focus_distinct_ok = focus_seen[0] != focus_seen[1] and focus_seen[1] != focus_seen[2] and focus_seen[0] != focus_seen[2];

    app.setFocus(ids.save) catch {};
    const tab_event = app.dispatch(.{ .key = .tab });
    const after_tab = app.focusedNode();
    var event_ok = tab_event.handled and after_tab == ids.theme_button;
    const theme_rect = app.node(ids.theme_button).rect;
    const theme_point = ui.Point{ .x = theme_rect.x + @divTrunc(theme_rect.w, 2), .y = theme_rect.y + @divTrunc(theme_rect.h, 2) };
    const down = app.dispatch(.{ .pointer_down = theme_point });
    const up = app.dispatch(.{ .pointer_up = theme_point });
    event_ok = event_ok and down.handled and up.action == .toggle_theme and app.focusedNode() == ids.theme_button;
    app.setFocus(ids.cancel) catch {};
    const cancel_event = app.dispatch(.{ .key = .enter });
    event_ok = event_ok and cancel_event.action == .cancel;
    app.setFocus(ids.save) catch {};

    // A focus move must damage only the old/new ring regions, not the frame.
    const first_focus = app.focusNext(false);
    const partial = app.render(&layer_surface);
    presentStats(&comp, partial);
    const inval_ok = first_focus and partial.pixels > 0 and partial.pixels < @as(u64, W) * H;
    app.setFocus(ids.save) catch {};
    const back_to_save = app.render(&layer_surface);
    presentStats(&comp, back_to_save);

    const focus_ok = focus_cycle_ok and focus_distinct_ok and focus_count == 3 and
        app.node(ids.save).rect.w > 0 and app.node(ids.theme_button).rect.w > 0;

    var theme_ok = true;
    if (!fault_armed) {
        app.setTheme(.light);
        app.setText(ids.theme_value, "LIGHT") catch {};
        const switched = app.render(&layer_surface);
        presentStats(&comp, switched);
        theme_ok = app.theme_id == .light and app.node(ids.theme_value).text_len == 5;
    } else {
        // Deliberately leave the dark theme active. The normal transition is
        // skipped, so the panel remains visibly dark while the proof asks for
        // the light palette.
        const stale = app.render(&layer_surface);
        presentStats(&comp, stale);
        theme_ok = false;
    }
    const th = app.theme();
    const light = ui.getTheme(.light);
    const final_ok = !fault_armed and app.theme_id == .light and
        front.pixelAt(2, 2) == light.palette.background;
    if (!final_ok) theme_ok = false;

    const snapshot = front.snapshot();
    const card_rect = app.node(ids.card).rect;
    const header_rect = app.node(ids.header).rect;
    const active_rect = app.node(ids.display).rect;
    const save_rect = app.node(ids.save).rect;
    const ring_x = save_rect.x - app.theme().metrics.focus_ring;
    const ring_y = save_rect.y + @divTrunc(save_rect.h, 2);

    const bg_ok = front.pixelAt(2, 2) == th.palette.background;
    const header_ok = front.pixelAt(header_rect.x + 16, header_rect.y + 16) == th.palette.surface;
    const card_ok = front.pixelAt(card_rect.x + 16, card_rect.y + 16) == th.palette.surface;
    const active_ok = front.pixelAt(active_rect.right() - 8, active_rect.y + @divTrunc(active_rect.h, 2)) == th.palette.accent;
    const save_ok = front.pixelAt(save_rect.x + 4, save_rect.y + @divTrunc(save_rect.h, 2)) == th.palette.accent;
    const ring_ok = front.pixelAt(ring_x, ring_y) == th.palette.focus;
    const pixels_ok = bg_ok and header_ok and card_ok and active_ok and save_ok and ring_ok;
    const present_ok = comp.synchronized() and first_synced;

    write("  ui build    : {s} {d} nodes, retained tree, 3 actions\n", .{
        if (build_ok) "PASS" else "FAIL", app.node_count,
    });
    write("  ui layout   : {s} 1280x800, root inset, {s}\n", .{
        if (layout_ok) "PASS" else "FAIL",
        if (app.boundsOk()) "0 overflow" else "overflow",
    });
    write("  ui focus    : {s} {d} focusables, {s} -> {s} -> {s}, ring {d} px\n", .{
        if (focus_ok) "PASS" else "FAIL",
        focus_count,
        focusName(focus_seen[0], &ids),
        focusName(focus_seen[1], &ids),
        focusName(focus_seen[2], &ids),
        app.theme().metrics.focus_ring,
    });
    write("  ui event    : {s} tab {s}, pointer {s}, enter {s}\n", .{
        if (event_ok) "PASS" else "FAIL",
        if (tab_event.handled) "handled" else "missed",
        if (up.action == .toggle_theme) "toggle_theme" else "missed",
        if (cancel_event.action == .cancel) "cancel" else "missed",
    });
    write("  ui inval    : {s} focus damage {d} px / {d} rects, frame {d} px\n", .{
        if (inval_ok) "PASS" else "FAIL", partial.pixels, partial.rects, W * H,
    });
    write("  ui theme    : {s} {s} palette, toggle text {s}\n", .{
        if (theme_ok) "PASS" else "FAIL",
        if (app.theme_id == .light) "light" else "dark",
        if (std.mem.eql(u8, app.text(ids.theme_value), "LIGHT")) "LIGHT" else "DARK",
    });
    write("  ui present  : {s} layer 1280x800, synchronized {s}, snapshot 0x{x:0>8}\n", .{
        if (present_ok) "PASS" else "FAIL",
        if (comp.synchronized()) "yes" else "no",
        snapshot,
    });
    probeLine("bg", th.palette.background, 2, 2);
    probeLine("header", th.palette.surface, header_rect.x + 16, header_rect.y + 16);
    probeLine("card", th.palette.surface, card_rect.x + 16, card_rect.y + 16);
    probeLine("active", th.palette.accent, active_rect.right() - 8, active_rect.y + @divTrunc(active_rect.h, 2));
    probeLine("save", th.palette.accent, save_rect.x + 4, save_rect.y + @divTrunc(save_rect.h, 2));
    probeLine("ring", th.palette.focus, ring_x, ring_y);
    write("  ui pixels   : {s} {s}{s}{s}{s}{s}{s}\n", .{
        if (pixels_ok) "PASS" else "FAIL",
        if (bg_ok) "" else "bg ",
        if (header_ok) "" else "header ",
        if (card_ok) "" else "card ",
        if (active_ok) "" else "active ",
        if (save_ok) "" else "save ",
        if (ring_ok) "" else "ring ",
    });
    const passed = build_ok and layout_ok and focus_ok and event_ok and inval_ok and
        theme_ok and present_ok and pixels_ok;
    write("  ui verdict  : {s}\n", .{if (passed) "PASS" else "FAIL"});
}

pub fn command(heap_ptr: *heap.Heap, tokens: *std.mem.TokenIterator(u8, .scalar)) void {
    const sub = tokens.next() orelse "test";
    if (std.mem.eql(u8, sub, "inject")) {
        fault_armed = true;
        write("  ui inject   : armed; the next test skips the light-theme transition\n", .{});
        return;
    }
    if (std.mem.eql(u8, sub, "repair")) {
        fault_armed = false;
        write("  ui inject   : cleared\n", .{});
        return;
    }
    if (std.mem.eql(u8, sub, "info")) {
        write("  ui tree     : bounded 64-node retained tree, no allocation\n", .{});
        write("  ui layout   : row/column flex with padding, gap, basis, grow, min/max\n", .{});
        write("  ui style    : token styles and dark/light themes\n", .{});
        write("  ui focus    : tab/arrow routing, focus ring, visible/enabled filtering\n", .{});
        write("  ui event    : pointer hit-test and key activation to action ids\n", .{});
        write("  ui inval    : bounded damage from layout, focus and theme changes\n", .{});
        return;
    }
    if (!std.mem.eql(u8, sub, "test")) {
        write("  usage: ui [test|inject|repair|info]\n", .{});
        return;
    }
    testSettings(heap_ptr);
}

//! HID keyboard state aggregator.
//!
//! HID input value events arrive one transition at a time (key X
//! went down, key Y went up). The vhidd `post_keyboard_input_report`
//! protocol takes a *snapshot* — the current modifier byte plus the
//! list of all currently-held non-modifier keys.
//!
//! This struct keeps the state and emits the snapshot on demand.
//!
//! Caps-lock is treated like any other HID key; macOS's special
//! caps-lock state-machine semantics are bypassed because we're
//! injecting through the virtual HID keyboard, which is what
//! "consumes" caps_lock at the hardware level. (D4 will remap
//! caps_lock to escape/ctrl before it reaches this aggregator.)

const std = @import("std");

const Vhidd = @import("Vhidd.zig");
const KeyOwnership = @import("KeyOwnership.zig");

const log = std.log.scoped(.kbstate);

/// HID Usage Page 0x07 modifier usages.
const usage_left_control = 0xE0;
const usage_left_shift = 0xE1;
const usage_left_option = 0xE2;
const usage_left_command = 0xE3;
const usage_right_control = 0xE4;
const usage_right_shift = 0xE5;
const usage_right_option = 0xE6;
const usage_right_command = 0xE7;

/// A non-modifier key slot, kept in insertion order so reports are
/// stable. Empty slot = 0.
const max_keys = 32;

modifiers: Vhidd.Modifier = .{},
keys: [max_keys]u16 = @splat(0),
owners: KeyOwnership.Set = .{},

const Self = @This();

/// Apply one resolved HID keyboard usage from a distinct input owner.
/// Returns true only when the virtual report changes. Reject capacity
/// failures before adding an owner that the report cannot represent.
pub fn applyKeyboardEvent(self: *Self, owner: KeyOwnership.Owner, usage: u16, pressed: bool) !bool {
    if (pressed and modifierFor(usage) == null and !self.owners.containsUsage(usage)) {
        if (std.mem.indexOfScalar(u16, &self.keys, 0) == null) return error.KeyCapacity;
    }
    const transition = try self.owners.apply(owner, usage, pressed);
    const active = switch (transition) {
        .down => true,
        .up => false,
        .unchanged, .acquired_shared, .released_shared => return false,
    };
    if (modifierFor(usage)) |bit| return self.applyModifier(bit, active);
    return if (active) self.insertKey(usage) else self.eraseKey(usage);
}

/// Drop all held keys / modifiers (used at startup and when seize is
/// released so we don't leave phantom keys held in the virtual HID).
pub fn clear(self: *Self) void {
    self.* = .{};
}

/// Compact the keys array into a contiguous prefix and return it.
/// Mutates `self.keys` to keep slots packed at the front so the
/// returned slice is suitable for `Vhidd.Client.postKeyboardReport`.
pub fn compactedKeys(self: *Self) []const u16 {
    var write: usize = 0;
    for (self.keys) |k| {
        if (k != 0) {
            self.keys[write] = k;
            write += 1;
        }
    }
    while (write < self.keys.len) : (write += 1) {
        self.keys[write] = 0;
    }
    var n: usize = 0;
    for (self.keys) |k| {
        if (k == 0) break;
        n += 1;
    }
    return self.keys[0..n];
}

fn modifierFor(usage: u16) ?Modifier {
    return switch (usage) {
        usage_left_control => .left_control,
        usage_left_shift => .left_shift,
        usage_left_option => .left_option,
        usage_left_command => .left_command,
        usage_right_control => .right_control,
        usage_right_shift => .right_shift,
        usage_right_option => .right_option,
        usage_right_command => .right_command,
        else => null,
    };
}

const Modifier = enum {
    left_control,
    left_shift,
    left_option,
    left_command,
    right_control,
    right_shift,
    right_option,
    right_command,
};

fn applyModifier(self: *Self, m: Modifier, pressed: bool) bool {
    const before = self.modifiers;
    switch (m) {
        .left_control => self.modifiers.left_control = pressed,
        .left_shift => self.modifiers.left_shift = pressed,
        .left_option => self.modifiers.left_option = pressed,
        .left_command => self.modifiers.left_command = pressed,
        .right_control => self.modifiers.right_control = pressed,
        .right_shift => self.modifiers.right_shift = pressed,
        .right_option => self.modifiers.right_option = pressed,
        .right_command => self.modifiers.right_command = pressed,
    }
    return @as(u8, @bitCast(before)) != @as(u8, @bitCast(self.modifiers));
}

fn insertKey(self: *Self, key: u16) bool {
    for (self.keys) |k| {
        if (k == key) return false; // already held
    }
    for (&self.keys) |*k| {
        if (k.* == 0) {
            k.* = key;
            return true;
        }
    }
    log.warn("keys[] overflow — dropping insert of usage 0x{X:0>2}", .{key});
    return false;
}

fn eraseKey(self: *Self, key: u16) bool {
    var changed = false;
    for (&self.keys) |*k| {
        if (k.* == key) {
            k.* = 0;
            changed = true;
        }
    }
    return changed;
}

/// State for a HID page that has no modifiers — Consumer (0x0C),
/// Apple Vendor Top Case (0xFF), Apple Vendor Keyboard (0xFF01).
/// Same insert/erase/compact pattern as the keyboard page above, just
/// without the modifier byte.
pub const PageState = struct {
    keys: [max_keys]u16 = @splat(0),

    pub fn apply(self: *PageState, usage: u16, pressed: bool) bool {
        return if (pressed) insertInto(&self.keys, usage) else eraseFrom(&self.keys, usage);
    }

    pub fn compacted(self: *PageState) []const u16 {
        var write: usize = 0;
        for (self.keys) |k| {
            if (k != 0) {
                self.keys[write] = k;
                write += 1;
            }
        }
        while (write < self.keys.len) : (write += 1) {
            self.keys[write] = 0;
        }
        var n: usize = 0;
        for (self.keys) |k| {
            if (k == 0) break;
            n += 1;
        }
        return self.keys[0..n];
    }

    pub fn clear(self: *PageState) void {
        self.* = .{};
    }
};

fn insertInto(arr: *[max_keys]u16, key: u16) bool {
    for (arr) |k| if (k == key) return false;
    for (arr) |*k| {
        if (k.* == 0) {
            k.* = key;
            return true;
        }
    }
    log.warn("page-keys[] overflow — dropping insert of usage 0x{X:0>2}", .{key});
    return false;
}

fn eraseFrom(arr: *[max_keys]u16, key: u16) bool {
    var changed = false;
    for (arr) |*k| {
        if (k.* == key) {
            k.* = 0;
            changed = true;
        }
    }
    return changed;
}

test "modifier press/release flips the bit" {
    var s: Self = .{};
    try std.testing.expect(try s.applyKeyboardEvent(.{ .source_usage = 0xE0 }, 0xE0, true)); // lctrl down
    try std.testing.expect(s.modifiers.left_control);

    try std.testing.expect(try s.applyKeyboardEvent(.{ .source_usage = 0xE0 }, 0xE0, false));
    try std.testing.expect(!s.modifiers.left_control);
}

test "key insert and erase" {
    var s: Self = .{};
    _ = try s.applyKeyboardEvent(.{ .source_usage = 0x04 }, 0x04, true); // 'a'
    _ = try s.applyKeyboardEvent(.{ .source_usage = 0x05 }, 0x05, true); // 'b'
    const held = s.compactedKeys();
    try std.testing.expectEqual(@as(usize, 2), held.len);
    try std.testing.expectEqual(@as(u16, 0x04), held[0]);
    try std.testing.expectEqual(@as(u16, 0x05), held[1]);

    _ = try s.applyKeyboardEvent(.{ .source_usage = 0x04 }, 0x04, false);
    const held2 = s.compactedKeys();
    try std.testing.expectEqual(@as(usize, 1), held2.len);
    try std.testing.expectEqual(@as(u16, 0x05), held2[0]);
}

test "double-press is idempotent" {
    var s: Self = .{};
    try std.testing.expect(try s.applyKeyboardEvent(.{ .source_usage = 0x04 }, 0x04, true));
    try std.testing.expect(!(try s.applyKeyboardEvent(.{ .source_usage = 0x04 }, 0x04, true)));
}

test "physical and tap-hold modifier owners survive either release order" {
    for ([_]u16{ 0xE0, 0xE4 }) |usage| {
        for ([_]bool{ false, true }) |physical_first| {
            var state: Self = .{};
            const physical: KeyOwnership.Owner = .{ .device_id = 1, .source_usage = usage };
            const hold: KeyOwnership.Owner = .{ .device_id = 1, .source_usage = 0x39, .role = .hold };
            const first = if (physical_first) physical else hold;
            const last = if (physical_first) hold else physical;
            try std.testing.expect(try state.applyKeyboardEvent(first, usage, true));
            try std.testing.expect(!(try state.applyKeyboardEvent(last, usage, true)));
            try std.testing.expect(!(try state.applyKeyboardEvent(first, usage, false)));
            try std.testing.expect(if (usage == 0xE0) state.modifiers.left_control else state.modifiers.right_control);
            try std.testing.expect(try state.applyKeyboardEvent(last, usage, false));
            try std.testing.expectEqual(@as(u8, 0), @as(u8, @bitCast(state.modifiers)));
        }
    }
}

test "distinct synthetic owners and tap modifier do not release a physical key" {
    var state: Self = .{};
    const physical: KeyOwnership.Owner = .{ .source_usage = 0xE0 };
    const caps: KeyOwnership.Owner = .{ .source_usage = 0x39, .slot_id = 1, .role = .hold };
    const tab: KeyOwnership.Owner = .{ .source_usage = 0x2b, .slot_id = 2, .role = .hold };
    const tap_modifier: KeyOwnership.Owner = .{ .source_usage = 0xe7, .slot_id = 3, .role = .tap_modifier };
    try std.testing.expect(try state.applyKeyboardEvent(physical, 0xE0, true));
    for ([_]KeyOwnership.Owner{ caps, tab, tap_modifier }) |owner| {
        try std.testing.expect(!(try state.applyKeyboardEvent(owner, 0xE0, true)));
    }
    for ([_]KeyOwnership.Owner{ tab, tap_modifier, caps }) |owner| {
        try std.testing.expect(!(try state.applyKeyboardEvent(owner, 0xE0, false)));
        try std.testing.expect(state.modifiers.left_control);
    }
    try std.testing.expect(try state.applyKeyboardEvent(physical, 0xE0, false));
}

test "ordinary key aliases and capacity failures retain report ownership" {
    var state: Self = .{};
    const a: KeyOwnership.Owner = .{ .device_id = 1, .source_usage = 4 };
    const b: KeyOwnership.Owner = .{ .device_id = 2, .source_usage = 9, .role = .tap };
    try std.testing.expect(try state.applyKeyboardEvent(a, 4, true));
    try std.testing.expect(!(try state.applyKeyboardEvent(b, 4, true)));
    try std.testing.expect(!(try state.applyKeyboardEvent(a, 4, false)));
    try std.testing.expectEqualSlices(u16, &.{4}, state.compactedKeys());
    try std.testing.expect(try state.applyKeyboardEvent(b, 4, false));
    for (4..4 + max_keys) |usage| {
        const key: u16 = @intCast(usage);
        try std.testing.expect(try state.applyKeyboardEvent(.{ .source_usage = key }, key, true));
    }
    try std.testing.expectError(error.KeyCapacity, state.applyKeyboardEvent(.{ .source_usage = 100 }, 100, true));
    try std.testing.expectEqual(max_keys, state.owners.len);
    try std.testing.expect(try state.applyKeyboardEvent(.{ .source_usage = 4 }, 4, false));
    try std.testing.expect(try state.applyKeyboardEvent(.{ .source_usage = 100 }, 100, true));
    state.clear();
    try std.testing.expectEqual(@as(usize, 0), state.owners.len);
    try std.testing.expectEqual(@as(usize, 0), state.compactedKeys().len);
    try std.testing.expect(!(try state.applyKeyboardEvent(.{ .source_usage = 100 }, 100, false)));
}

test "opposite Control holds independently update the virtual modifier byte" {
    const left: KeyOwnership.Owner = .{ .source_usage = 0x2b, .role = .hold };
    const right: KeyOwnership.Owner = .{ .source_usage = 0x39, .role = .hold };
    for ([_]bool{ false, true }) |release_right_first| {
        var state: Self = .{};
        try std.testing.expect(try state.applyKeyboardEvent(left, 0xe0, true));
        try std.testing.expect(try state.applyKeyboardEvent(right, 0xe4, true));
        try std.testing.expectEqual(@as(u8, 0x11), @as(u8, @bitCast(state.modifiers)));
        if (release_right_first) {
            try std.testing.expect(try state.applyKeyboardEvent(right, 0xe4, false));
            try std.testing.expectEqual(@as(u8, 0x01), @as(u8, @bitCast(state.modifiers)));
            try std.testing.expect(try state.applyKeyboardEvent(left, 0xe0, false));
        } else {
            try std.testing.expect(try state.applyKeyboardEvent(left, 0xe0, false));
            try std.testing.expectEqual(@as(u8, 0x10), @as(u8, @bitCast(state.modifiers)));
            try std.testing.expect(try state.applyKeyboardEvent(right, 0xe4, false));
        }
        try std.testing.expectEqual(@as(u8, 0), @as(u8, @bitCast(state.modifiers)));
    }
}

test "tap-hold alias and raw modifier share the real report state" {
    const TapHold = @import("TapHold.zig");
    const Sink = struct {
        state: *Self,
        fn emit(ctx: ?*anyopaque, event: TapHold.Event) void {
            const sink: *@This() = @ptrCast(@alignCast(ctx.?));
            _ = sink.state.applyKeyboardEvent(event.owner, @intCast(event.usage), event.pressed) catch unreachable;
        }
    };
    var owners: KeyOwnership.Set = .{};
    var state: Self = .{};
    var sink: Sink = .{ .state = &state };
    var engine = TapHold.init(.{ .src_usage = 0x2b, .tap_usage = 0x2b, .hold = .{ .hid_usage = 0xe0 } }, Sink.emit, &sink);
    const physical_ctrl: KeyOwnership.Owner = .{ .source_usage = 0xe0 };
    const raw_tab: KeyOwnership.Owner = .{ .source_usage = 0x2b };
    const alias: KeyOwnership.Owner = .{ .source_usage = 0x04 };
    try std.testing.expect(try state.applyKeyboardEvent(physical_ctrl, 0xe0, true));
    const down = (try owners.routeInput(raw_tab, 0x2b, true, true)).?;
    _ = engine.feed(.{ .usage_page = 7, .usage = 0x2b, .pressed = true, .owner = down });
    _ = engine.timerFired();
    try std.testing.expectEqual(@as(?KeyOwnership.Owner, null), try owners.routeInput(alias, 0x2b, true, true));
    try std.testing.expectEqual(@as(?KeyOwnership.Owner, null), try owners.routeInput(raw_tab, 0x2b, false, true));
    try std.testing.expect(!(try state.applyKeyboardEvent(physical_ctrl, 0xe0, false)));
    try std.testing.expect(state.modifiers.left_control);
    const up = (try owners.routeInput(alias, 0x2b, false, true)).?;
    _ = engine.feed(.{ .usage_page = 7, .usage = 0x2b, .pressed = false, .owner = up });
    try std.testing.expect(!state.modifiers.left_control);
    try std.testing.expectEqual(@as(usize, 0), state.owners.len);
}

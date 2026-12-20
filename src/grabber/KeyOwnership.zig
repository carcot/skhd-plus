//! Allocation-free ownership of resolved keyboard usages. Each physical or
//! synthesized source can own one usage. Reports change only on the first
//! acquisition and the final release of a shared usage.

const std = @import("std");

pub const Role = enum {
    physical,
    coalesced_source,
    tap,
    tap_modifier,
    hold,
    caps_neutralizer,
};

pub const Owner = struct {
    device_id: u64 = 0,
    source_usage: u16 = 0,
    slot_id: usize = 0,
    role: Role = .physical,
};

const Entry = struct {
    owner: Owner,
    usage: u16,
};

pub const Transition = enum { unchanged, down, up, acquired_shared, released_shared };

pub const Set = struct {
    // One entry per active source, including concurrent synthesized owners.
    // Fail explicitly rather than evict a held key on capacity exhaustion.
    entries: [256]Entry = undefined,
    len: usize = 0,

    pub fn containsOwner(self: *const Set, owner: Owner) bool {
        for (self.entries[0..self.len]) |entry| {
            if (std.meta.eql(entry.owner, owner)) return true;
        }
        return false;
    }

    pub fn containsUsage(self: *const Set, usage: u16) bool {
        for (self.entries[0..self.len]) |entry| {
            if (entry.usage == usage) return true;
        }
        return false;
    }

    pub fn apply(self: *Set, owner: Owner, usage: u16, pressed: bool) !Transition {
        var index: ?usize = null;
        for (self.entries[0..self.len], 0..) |entry, i| {
            if (std.meta.eql(entry.owner, owner)) {
                if (entry.usage != usage) return error.OwnerUsageMismatch;
                index = i;
                break;
            }
        }
        if (pressed) {
            if (index != null) return .unchanged;
            if (self.len == self.entries.len) return error.OwnerCapacity;
            const already_held = self.containsUsage(usage);
            self.entries[self.len] = .{ .owner = owner, .usage = usage };
            self.len += 1;
            return if (already_held) .acquired_shared else .down;
        }

        const i = index orelse return .unchanged;
        self.len -= 1;
        self.entries[i] = self.entries[self.len];
        return if (self.containsUsage(usage)) .released_shared else .up;
    }

    /// Before tap/hold routing, merge physical aliases of a shared rule
    /// source into one logical press. Ordinary keys retain their raw
    /// identity so buffered events and output aggregation can distinguish
    /// them. Duplicated physical transitions never reach the engines.
    pub fn routeInput(self: *Set, owner: Owner, usage: u16, pressed: bool, is_rule_source: bool) !?Owner {
        const transition = try self.apply(owner, usage, pressed);
        if (transition == .unchanged) return null;
        if (!is_rule_source) return owner;
        if (transition == .acquired_shared or transition == .released_shared) return null;
        return .{ .source_usage = usage, .role = .coalesced_source };
    }

    pub fn clear(self: *Set) void {
        self.len = 0;
    }
};

/// Preserve the route selected at physical key-down until its matching up.
/// Selection itself is read-only; the caller updates the returned owner set.
pub const InputRoutes = struct {
    keyboard: Set = .{},
    passthrough: Set = .{},
    media: Set = .{},

    pub const Route = enum { keyboard, passthrough, media };

    pub fn select(self: *const InputRoutes, owner: Owner, requested: Route, pressed: bool) !?Route {
        if (self.passthrough.containsOwner(owner)) return .passthrough;
        const held: ?Route = if (self.keyboard.containsOwner(owner)) .keyboard else if (self.media.containsOwner(owner)) .media else null;
        if (held) |route| {
            // A scoped device lost its matching metadata. Release capture
            // short of delivering an up through a different rule.
            if (requested == .passthrough) return error.DeviceIdentityChanged;
            return route;
        }
        return if (pressed) requested else null;
    }

    pub fn clear(self: *InputRoutes) void {
        self.keyboard.clear();
        self.passthrough.clear();
        self.media.clear();
    }
};

test "two physical aliases share one resolved usage through final release" {
    var owners: Set = .{};
    const a: Owner = .{ .device_id = 1, .source_usage = 0x04 };
    const b: Owner = .{ .device_id = 2, .source_usage = 0x05 };
    try std.testing.expectEqual(Transition.down, try owners.apply(a, 0xe0, true));
    try std.testing.expectEqual(Transition.acquired_shared, try owners.apply(b, 0xe0, true));
    try std.testing.expectEqual(Transition.unchanged, try owners.apply(a, 0xe0, true));
    try std.testing.expectEqual(Transition.released_shared, try owners.apply(a, 0xe0, false));
    try std.testing.expect(owners.containsUsage(0xe0));
    try std.testing.expectEqual(Transition.unchanged, try owners.apply(a, 0xe0, false));
    try std.testing.expectEqual(Transition.up, try owners.apply(b, 0xe0, false));
    try std.testing.expect(!owners.containsUsage(0xe0));
}

test "owner overflow and mismatched usage preserve held entries" {
    var owners: Set = .{};
    for (0..owners.entries.len) |i| {
        _ = try owners.apply(.{ .device_id = i + 1, .source_usage = 4 }, 4, true);
    }
    try std.testing.expectError(error.OwnerCapacity, owners.apply(.{ .device_id = 999, .source_usage = 4 }, 4, true));
    try std.testing.expectError(error.OwnerUsageMismatch, owners.apply(.{ .device_id = 1, .source_usage = 4 }, 5, false));
    try std.testing.expectEqual(owners.entries.len, owners.len);
    owners.clear();
    try std.testing.expectEqual(Transition.unchanged, try owners.apply(.{ .device_id = 1, .source_usage = 4 }, 4, false));
    try std.testing.expectEqual(Transition.down, try owners.apply(.{ .device_id = 1, .source_usage = 4 }, 4, true));
}

test "aliases share a tap-hold source but ordinary inputs keep physical identity" {
    const first: Owner = .{ .device_id = 1, .source_usage = 0x04 };
    const second: Owner = .{ .device_id = 1, .source_usage = 0x05 };
    for ([_]bool{ false, true }) |rule_source| {
        var owners: Set = .{};
        const first_down = (try owners.routeInput(first, 0x2b, true, rule_source)).?;
        const second_down = try owners.routeInput(second, 0x2b, true, rule_source);
        const first_up = try owners.routeInput(first, 0x2b, false, rule_source);
        const second_up = (try owners.routeInput(second, 0x2b, false, rule_source)).?;
        if (rule_source) {
            try std.testing.expectEqual(@as(?Owner, null), second_down);
            try std.testing.expectEqual(@as(?Owner, null), first_up);
            try std.testing.expectEqual(Owner{ .source_usage = 0x2b, .role = .coalesced_source }, first_down);
            try std.testing.expectEqual(first_down, second_up);
        } else {
            try std.testing.expectEqual(first, first_down);
            try std.testing.expectEqual(second, second_down.?);
            try std.testing.expectEqual(first, first_up.?);
            try std.testing.expectEqual(second, second_up);
        }
    }
}

test "input routes remain latched through identity and Fn changes" {
    var routes: InputRoutes = .{};
    const owner: Owner = .{ .device_id = 1, .source_usage = 0x3a };
    try std.testing.expectEqual(InputRoutes.Route.passthrough, (try routes.select(owner, .passthrough, true)).?);
    _ = try routes.passthrough.apply(owner, 0x3a, true);
    try std.testing.expectEqual(InputRoutes.Route.passthrough, (try routes.select(owner, .keyboard, false)).?);
    _ = try routes.passthrough.apply(owner, 0x3a, false);
    try std.testing.expectEqual(@as(?InputRoutes.Route, null), try routes.select(owner, .keyboard, false));

    for ([_]InputRoutes.Route{ .keyboard, .media }) |route| {
        try std.testing.expectEqual(route, (try routes.select(owner, route, true)).?);
        const set = if (route == .keyboard) &routes.keyboard else &routes.media;
        _ = try set.apply(owner, 0x3a, true);
        const changed: InputRoutes.Route = if (route == .keyboard) .media else .keyboard;
        try std.testing.expectEqual(route, (try routes.select(owner, changed, false)).?);
        try std.testing.expectError(error.DeviceIdentityChanged, routes.select(owner, .passthrough, false));
        try std.testing.expectEqual(Transition.up, try set.apply(owner, 0x3a, false));
    }
    routes.clear();
    try std.testing.expectEqual(@as(?InputRoutes.Route, null), try routes.select(owner, .keyboard, false));
}

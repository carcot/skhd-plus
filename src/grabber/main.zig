//! `skhd-grabber` — system daemon, root-only.
//!
//! D1 scope: socket plumbing only. The daemon binds a Unix domain
//! socket, accepts one client connection at a time, and processes the
//! `hello` / `apply_rules` / `bye` IPC protocol. No HID seizing, no
//! virtual HID injection, no rule execution yet — those land in D2–D4.
//!
//! Run modes:
//!   skhd-grabber                            (listens on default socket)
//!   skhd-grabber --socket-path /tmp/x.sock  (dev override, no root needed)
//!   skhd-grabber --foreground               (log to stderr; otherwise
//!                                            launchd captures stdout/stderr
//!                                            via the plist)

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const c = @import("c.zig");
const protocol = @import("grabber_protocol");
const HidSeize = @import("HidSeize.zig");
const HidSystem = @import("HidSystem.zig");
const Ipc = @import("Ipc.zig");
const ForegroundUpdate = @import("ForegroundUpdate.zig");
const AppRuleSelector = @import("AppRuleSelector.zig");
const KbState = @import("KbState.zig");
const KeyOwnership = @import("KeyOwnership.zig");
const DeviceNotify = @import("DeviceNotify.zig");
const PowerNotify = @import("PowerNotify.zig");
const PowerSourceNotify = @import("PowerSourceNotify.zig");
const TapHold = @import("TapHold.zig");
const Vhidd = @import("Vhidd.zig");

const log = std.log.scoped(.grabber);

/// Build-stamped version (VERSION file + git hash + build mode), shared
/// with the agent. Reported by `--version` and in the hello-ok reply so
/// `skhd --status` can show the running grabber's version.
pub const version = std.mem.trimEnd(u8, @embedFile("VERSION"), "\n\r\t ");

/// `-P/--profile` instrumentation is compiled in for Debug and
/// ReleaseSafe only — matching `Tracer.zig` in the user-agent. In
/// ReleaseFast/ReleaseSmall every profile branch folds away at
/// comptime so the seize hot path pays nothing for it.
const profile_supported = builtin.mode == .Debug or builtin.mode == .ReleaseSafe;

pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .Debug => .debug,
        .ReleaseSafe => .info,
        .ReleaseFast, .ReleaseSmall => .warn,
    },
    .logFn = grabberLog,
};

/// Like the default log function but prefixes each line with a local
/// wall-clock `[HH:MM:SS]` so grabber events correlate directly with
/// `pmset -g log` sleep/wake times when chasing a seize recurrence.
fn grabberLog(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);
    var buffer: [64]u8 = undefined;
    const t = std.debug.lockStderr(&buffer).terminal();
    defer std.debug.unlockStderr();
    var now: c.time_t = c.time(null);
    var tm: c.Tm = undefined;
    if (c.localtime_r(&now, &tm) != null) {
        // Full local date+time (matches `pmset -g log` format) so a sleep
        // span across days is unambiguous — the daemon can be idle for days.
        t.writer.print("[{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}] ", .{
            @as(u32, @intCast(@max(0, tm.tm_year + 1900))),
            @as(u32, @intCast(@max(0, tm.tm_mon + 1))),
            @as(u32, @intCast(@max(0, tm.tm_mday))),
            @as(u32, @intCast(@max(0, tm.tm_hour))),
            @as(u32, @intCast(@max(0, tm.tm_min))),
            @as(u32, @intCast(@max(0, tm.tm_sec))),
        }) catch {};
    }
    std.log.defaultLogFileTerminal(level, scope, format, args, t) catch {};
}

pub fn main(init: std.process.Init) !void {
    _ = c.setvbuf(c.__stderrp, null, c._IONBF, 0);
    _ = c.setvbuf(c.__stdoutp, null, c._IONBF, 0);

    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    // io plumbed through Daemon + Vhidd.Client.connect. Other helpers
    // still rely on the legacy posix layer until they need filesystem
    // / async work.

    var socket_path: []const u8 = protocol.default_socket_path;
    var seize_test_vendor: ?u32 = null;
    var seize_test_product: ?u32 = null;
    var seize_test_duration_ms: u32 = 30_000;
    var seize_test_observe: bool = false;
    // Single inline tap-hold rule for the --seize-test debug harness.
    // The daemon path takes rules from the IPC RuleSet instead; this
    // slot only feeds seizeTest() for standalone HID-pipeline bring-up.
    var seize_test_rule: ?TapHold.Rule = null;
    var experimental_app_scoped_rules = false;
    // -P/--profile: emit one stderr line per HID-in / timer-sched /
    // timer-fire / vhidd-post boundary so cold-start lag and steady-
    // state cost can be measured. No effect on the no-profile path.
    var profile = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--socket-path")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --socket-path requires a path\n", .{});
                std.process.exit(2);
            }
            socket_path = args[i];
        } else if (std.mem.eql(u8, a, "--foreground")) {
            // launchd's plist handles redirection in production; flag
            // accepted for symmetry with other daemons but unused at
            // D1. D6 will hook it up to a stderr redirect.
        } else if (std.mem.eql(u8, a, "--experimental-app-scoped-rules")) {
            experimental_app_scoped_rules = true;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            std.debug.print("skhd-grabber v{s}\n", .{version});
            return;
        } else if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printHelp();
            return;
        } else if (std.mem.eql(u8, a, "--vhidd-probe")) {
            var client = Vhidd.Client.connect(gpa, io) catch |err| {
                log.err("vhidd connection failed: {s}", .{@errorName(err)});
                std.process.exit(1);
            };
            client.close();
            log.info("vhidd connection succeeded (no keyboard initialized or captured)", .{});
            return;
        } else if (std.mem.eql(u8, a, "--vhidd-ready-probe")) {
            var client = Vhidd.Client.connect(gpa, io) catch |err| {
                log.err("vhidd readiness connection failed: {s}", .{@errorName(err)});
                std.process.exit(1);
            };
            defer client.close();
            try client.initializeKeyboard(.{});
            defer client.sendRequest(.virtual_hid_keyboard_terminate) catch {};
            try client.waitForBoolTrue(.virtual_hid_keyboard_ready, 5000);
            log.info("vhidd virtual keyboard ready (no key injected or physical keyboard captured)", .{});
            return;
        } else if (std.mem.eql(u8, a, "--vhidd-post-probe")) {
            var client = try Vhidd.Client.connect(gpa, io);
            defer client.close();
            try client.initializeKeyboard(.{});
            defer client.sendRequest(.virtual_hid_keyboard_terminate) catch {};
            try client.waitForBoolTrue(.virtual_hid_keyboard_ready, 5000);
            try client.postKeyboardReport(.{}, &.{0x73});
            errdefer client.postKeyboardReport(.{}, &.{}) catch {};
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            try client.postKeyboardReport(.{}, &.{});
            std.Io.sleep(io, .fromMilliseconds(50), .awake) catch {};
            log.info("vhidd F24 down/up reports sent (no physical keyboard captured)", .{});
            return;
        } else if (std.mem.eql(u8, a, "--inject-test-key")) {
            injectTestKey(gpa, io) catch |err| {
                log.err("inject-test-key failed: {s}", .{@errorName(err)});
                std.process.exit(1);
            };
            return;
        } else if (std.mem.eql(u8, a, "--match-probe")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --match-probe requires V:P\n", .{});
                std.process.exit(2);
            }
            const pair = parseVendorProduct(args[i]) catch {
                std.debug.print("error: --match-probe arg must be VEND:PROD\n", .{});
                std.process.exit(2);
            };
            matchProbe(gpa, .{ .vendor = pair[0], .product = pair[1] }) catch |err| {
                log.err("match-probe failed: {s}", .{@errorName(err)});
                std.process.exit(1);
            };
            return;
        } else if (std.mem.eql(u8, a, "--seize-test")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --seize-test requires <vendor>:<product> (hex)\n", .{});
                std.process.exit(2);
            }
            const pair = parseVendorProduct(args[i]) catch {
                std.debug.print("error: --seize-test arg must be VEND:PROD (e.g. 0x05AC:0x0342)\n", .{});
                std.process.exit(2);
            };
            seize_test_vendor = pair[0];
            seize_test_product = pair[1];
        } else if (std.mem.eql(u8, a, "--seize-test-observe")) {
            seize_test_observe = true;
        } else if (std.mem.eql(u8, a, "--rule")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --rule requires SRC:TAP:HOLD[@TIMEOUT_MS]\n", .{});
                std.process.exit(2);
            }
            seize_test_rule = parseRule(args[i]) catch {
                std.debug.print("error: --rule must be VEND:PROD form like 0x39:0x29:0xE0@200\n", .{});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--permissive-hold")) {
            if (seize_test_rule) |*r| r.permissive_hold = true;
        } else if (std.mem.eql(u8, a, "--hold-on-other-key-press")) {
            if (seize_test_rule) |*r| r.hold_on_other_key_press = true;
        } else if (std.mem.eql(u8, a, "-P") or std.mem.eql(u8, a, "--profile")) {
            if (comptime profile_supported) {
                profile = true;
            } else {
                log.warn("--profile ignored: this binary was built in {s} mode (compiled out for zero overhead)", .{@tagName(builtin.mode)});
            }
        } else if (std.mem.eql(u8, a, "--seize-test-duration")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --seize-test-duration requires seconds\n", .{});
                std.process.exit(2);
            }
            const duration_seconds = std.fmt.parseInt(u32, args[i], 10) catch {
                std.debug.print("error: invalid seconds: {s}\n", .{args[i]});
                std.process.exit(2);
            };
            if (duration_seconds < 1 or duration_seconds > 60) {
                std.debug.print("error: --seize-test-duration must be 1–60 seconds\n", .{});
                std.process.exit(2);
            }
            seize_test_duration_ms = duration_seconds * 1000;
        } else {
            std.debug.print("error: unknown argument: {s}\n", .{a});
            std.process.exit(2);
        }
    }

    if (seize_test_observe and seize_test_vendor == null) {
        std.debug.print("error: --seize-test-observe requires --seize-test V:P\n", .{});
        std.process.exit(2);
    }
    if (experimental_app_scoped_rules and (seize_test_vendor != null or std.mem.eql(u8, socket_path, protocol.default_socket_path))) {
        std.debug.print("error: --experimental-app-scoped-rules requires a separate --socket-path and no --seize-test\n", .{});
        std.process.exit(2);
    }
    if (seize_test_vendor) |vendor| {
        const product = seize_test_product.?;
        const mode: HidSeize.Mode = if (seize_test_observe) .observe else .seize;
        seizeTest(gpa, io, .{ .vendor = vendor, .product = product }, seize_test_duration_ms, mode, seize_test_rule, profile) catch |err| {
            log.err("seize-test failed: {s}", .{@errorName(err)});
            std.process.exit(1);
        };
        return;
    }

    log.info("skhd-grabber starting (socket={s}, pid={d})", .{ socket_path, std.c.getpid() });

    var daemon = Daemon.init(gpa, io, socket_path, profile, experimental_app_scoped_rules) catch |err| {
        log.err("daemon init failed: {s}", .{@errorName(err)});
        return err;
    };
    defer daemon.deinit();

    ignoreSigpipe();
    daemon.run();

    log.info("shutting down", .{});
}

/// Long-lived daemon state. The IPC listener stays alive for the
/// process's whole life so the agent can re-apply rules without
/// restarting the grabber. vhidd connection / HID seize / engine
/// slots are all rebuilt from scratch on each apply_rules — that's
/// the simple-and-correct policy until rule churn is high enough
/// that a diff-and-patch path would be a meaningful win.
/// One agent-grabber connection. The grabber keeps the socket open
/// for the lifetime of the agent, both for `mode_change` push and
/// for EOS detection: when the agent dies, our CFFileDescriptor on
/// `fd` fires and the daemon drops this subscription, falling back
/// to whatever earlier subscription was sitting underneath.
///
/// Heap-allocated so callbacks have a stable address.
const Subscription = struct {
    daemon: *Daemon,
    fd: c_int,
    uid: u32,
    stream: std.Io.net.Stream,
    rules: []protocol.Rule,
    remaps: []protocol.Remap,
    app_id: ?[]const u8,
    recv_buffer: [ForegroundUpdate.max_frame_bytes]u8 = undefined,
    recv_len: usize = 0,
    /// Mirror of NSGlobalDomain `com.apple.keyboard.fnState` as read by
    /// the agent. Drives whether bare F-row should translate to media
    /// (false, OS default) or stay literal (true).
    fkeys_as_standard: bool,
    cf_fd: c.CFFileDescriptorRef,
    cf_source: c.CFRunLoopSourceRef,
};

const Daemon = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    socket_path: []const u8,
    allow_app_scoped_rules: bool,
    server: std.Io.net.Server,

    /// One per live agent connection. Most-recently-pushed apply_rules
    /// from the active console uid wins. When a subscription's socket
    /// goes EOS we drop it and fall back to the next-most-recent.
    /// Heap-allocated entries so callbacks have stable addresses.
    subscriptions: std.ArrayListUnmanaged(*Subscription) = .empty,

    /// CFFileDescriptor wrapping `server.stream.handle`. Drives the
    /// listener callback off the same CFRunLoop that handles HID
    /// seize events, so accept() and seize callbacks don't compete.
    cf_listener: c.CFFileDescriptorRef = null,
    cf_listener_source: c.CFRunLoopSourceRef = null,

    /// Lazy: connected on the first apply_rules so a daemon with no
    /// rules pending doesn't spend 3s probing vhidd at startup.
    vhidd: ?*Vhidd.Client = null,
    /// A report-construction error cannot be repaired by reconnecting.
    /// Keep physical input uncaptured until the daemon is restarted.
    capture_disabled: bool = false,
    /// Lazy: created on first apply_rules, recreated each rebuild.
    seize: ?*HidSeize = null,
    /// Slot array owned by the Daemon, sized to the current rule list.
    slots: []EngineSlot = &.{},

    /// Stable-address state for callbacks. Kept on the Daemon so the
    /// CFFileDescriptor / CFRunLoopTimer / IOHIDManager callbacks have
    /// a fixed `info` pointer across rebuilds.
    seize_ctx: SeizeCtx,
    layer_ctx: LayerPushCtx,

    /// Active console user (foreground session). Subscriptions from
    /// agents running in *other* sessions get stored but not applied
    /// — only this uid's most-recent subscription drives seize/vhidd.
    /// Null means "no console user" (login window). D5.
    active_uid: ?u32 = null,
    /// CFRunLoopTimer that re-queries the console user every few
    /// seconds. On change, applyLatestRules re-evaluates which
    /// subscription should be active.
    console_user_timer: c.CFRunLoopTimerRef = null,

    /// Event-driven keyboard (re-)enumeration watch. The seize silently
    /// dies when the built-in keyboard re-enumerates across a DarkWake
    /// (old IORegistry entry terminates, new one appears) — the process
    /// stays healthy but no keystrokes flow, and a wake-driven re-seize
    /// can't catch it because that DarkWake never delivers a full system
    /// power-on. DeviceNotify fires on the IOKit matched/terminated
    /// notification, so onDeviceChange re-seizes exactly when a keyboard
    /// appears/disappears — no polling, zero steady-state overhead.
    device_notify: ?*DeviceNotify = null,

    /// System sleep/wake hook. Holding the seize across sleep leaves it
    /// stale on wake (same device id, matched_count=1, dead event pipe);
    /// re-seizing in place can't revive it — only a device re-enumeration
    /// does. So we release the seize on will-sleep and re-acquire on
    /// wake, never spanning the power transition (Karabiner's pattern).
    power_notify: ?*PowerNotify = null,
    /// Power-source hook: cord-flip master restore trigger (all builds)
    /// + battery diagnostics (Debug/ReleaseSafe, gated in the module).
    power_source_notify: ?*PowerSourceNotify = null,
    /// True between will-sleep and power-on. While set, the seize is kept
    /// torn down — applyLatestRules and onDeviceChange must not re-seize
    /// (the device is powering down/up and a seize would go stale).
    sleeping: bool = false,

    /// Post-wake seize verifier. The wake re-seize can grab the built-in
    /// keyboard *before its HID stack finishes re-initializing* — the
    /// seize opens (matched_count=1) but delivers no events, and since the
    /// registry id is unchanged nothing re-triggers a re-seize (dead until
    /// manual restart). After a wake we verify the seize is actually
    /// delivering (`seize_ctx.input_seen`); if it stays silent we re-seize
    /// — a later attempt lands on a now-ready device. Bounded to a short
    /// window after wake, then stops. One-shot timer, re-armed per attempt.
    post_wake_timer: c.CFRunLoopTimerRef = null,
    /// Which post-wake verify attempt we're on (index into
    /// post_wake_verify_gaps_s). Reset to 0 on each wake.
    post_wake_attempt: u32 = 0,

    /// Pending vhidd recovery timer, non-null while the daemon is in
    /// the "vhidd is broken, retrying" state. One-shot — the callback
    /// releases it and either schedules a new one (on failure) or
    /// clears the flag (on success).
    vhidd_recovery_timer: c.CFRunLoopTimerRef = null,
    /// Backoff for the *next* recovery attempt, in ms. 0 means "this
    /// is the first attempt, fire immediately". Doubles each failure,
    /// capped at vhidd_recovery_backoff_max_ms.
    vhidd_recovery_backoff_ms: u32 = 0,

    /// vhidd heartbeat watchdog. The server heartbeats every connected
    /// client (frame type=0 carrying the next-heartbeat deadline). A
    /// wedged server session — the confirmed mid-session dead-keyboard
    /// cause: posts succeed, ready-probe answers, nothing injects —
    /// stops heartbeating, so a runloop read source drains the socket
    /// as frames arrive and re-arms a one-shot deadline timer per
    /// heartbeat. Deadline missed → full vhidd+seize rebuild. Also
    /// reacts to a live `virtual_hid_keyboard_ready=false` push (the
    /// virtual device went away server-side). Event-driven: the timer
    /// is armed by protocol traffic, never polled.
    vhidd_watch_fd: c.CFFileDescriptorRef = null,
    vhidd_watch_source: c.CFRunLoopSourceRef = null,
    vhidd_deadline_timer: c.CFRunLoopTimerRef = null,
    /// One "heartbeats flowing (deadline=Nms)" info line per connection.
    vhidd_hb_logged: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, socket_path: []const u8, profile: bool, allow_app_scoped_rules: bool) !Daemon {
        try ensureSocketParentDir(socket_path);
        // Stale socket from a crashed previous run: bind() would EADDRINUSE.
        // libc unlink — Daemon.init runs before io is fully wired.
        var sock_z: [std.fs.max_path_bytes]u8 = undefined;
        if (socket_path.len >= sock_z.len) return error.PathTooLong;
        @memcpy(sock_z[0..socket_path.len], socket_path);
        sock_z[socket_path.len] = 0;
        const ulrc = std.c.unlink(@ptrCast(&sock_z));
        if (ulrc != 0 and std.c.errno(ulrc) != .NOENT) return error.UnlinkFailed;

        const addr = try std.Io.net.UnixAddress.init(socket_path);
        var server = try addr.listen(io, .{});
        errdefer server.deinit(io);

        // Mode 0666 so any logged-in user's agent can connect. Per-uid
        // auth lands in D5 (uid is already carried in `hello`).
        chmodPath(socket_path, 0o666) catch |err| {
            log.warn("chmod {s} failed: {s}", .{ socket_path, @errorName(err) });
        };

        // Best-effort open of IOHIDSystem. If this fails (unlikely as
        // root) we keep running — only the caps_lock force-off
        // behaviour is unavailable.
        const hidsystem: ?HidSystem = HidSystem.init() catch |err| blk: {
            log.warn("IOHIDSystem connect failed ({s}); caps_lock state won't be forced off", .{@errorName(err)});
            break :blk null;
        };

        const initial_uid = currentConsoleUid();
        if (initial_uid) |u| {
            log.info("active console user: uid={d}", .{u});
        } else {
            log.info("no active console user at startup (login window?)", .{});
        }

        return .{
            .allocator = allocator,
            .io = io,
            .socket_path = socket_path,
            .allow_app_scoped_rules = allow_app_scoped_rules,
            .server = server,
            .seize_ctx = .{
                .state = .{},
                // vhidd pointer set on lazy connect.
                .vhidd = undefined,
                .hidsystem = hidsystem,
                .profile = profile,
                .profile_timer = if (comptime profile_supported)
                    (if (profile) ProfileTimer.start(io) else undefined)
                else
                    undefined,
            },
            .layer_ctx = .{ .stream = null, .allocator = allocator, .io = io },
            .active_uid = initial_uid,
        };
    }

    pub fn deinit(self: *Daemon) void {
        if (self.device_notify) |dn| {
            dn.deinit();
            self.device_notify = null;
        }
        if (self.power_notify) |pn| {
            pn.deinit();
            self.power_notify = null;
        }
        if (self.power_source_notify) |psn| {
            psn.deinit();
            self.power_source_notify = null;
        }
        self.stopConsoleUserTimer();
        self.stopPostWakeVerify();
        self.cancelVhiddRecoveryTimer();
        self.stopVhiddWatch();
        self.teardownSeize();
        if (self.vhidd) |v| {
            v.close();
            self.allocator.destroy(v);
            self.vhidd = null;
        }
        // Drop every live subscription — closes their sockets, frees
        // their owned rules, releases CFFileDescriptors.
        while (self.subscriptions.items.len > 0) {
            const s = self.subscriptions.pop().?;
            self.freeSubscription(s);
        }
        self.subscriptions.deinit(self.allocator);
        if (self.cf_listener_source) |src| {
            c.CFRunLoopRemoveSource(c.CFRunLoopGetCurrent(), src, c.kCFRunLoopDefaultMode);
            c.CFRelease(src);
            self.cf_listener_source = null;
        }
        if (self.cf_listener) |fd| {
            c.CFFileDescriptorInvalidate(fd);
            c.CFRelease(fd);
            self.cf_listener = null;
        }
        if (self.seize_ctx.hidsystem) |*h| h.deinit();
        self.server.deinit(self.io);
        std.Io.Dir.deleteFileAbsolute(self.io, self.socket_path) catch {};
    }

    /// Release everything a Subscription owns. Called from
    /// handleConnectionClose and from deinit. Safe even if the
    /// CFFileDescriptor already invalidated itself.
    fn freeSubscription(self: *Daemon, s: *Subscription) void {
        c.CFRunLoopRemoveSource(c.CFRunLoopGetCurrent(), s.cf_source, c.kCFRunLoopDefaultMode);
        c.CFRelease(s.cf_source);
        c.CFFileDescriptorInvalidate(s.cf_fd);
        c.CFRelease(s.cf_fd);
        s.stream.close(self.io);
        for (s.rules) |r| {
            if (r.hold_layer) |l| self.allocator.free(l);
            if (r.app_id) |app_id| self.allocator.free(app_id);
        }
        self.allocator.free(s.rules);
        self.allocator.free(s.remaps);
        if (s.app_id) |app_id| self.allocator.free(app_id);
        self.allocator.destroy(s);
    }

    pub fn run(self: *Daemon) void {
        // Set the back-pointer now, before any seize callback can fire.
        // Daemon lives on main()'s stack so &self is stable for the
        // process lifetime.
        self.seize_ctx.daemon = self;

        self.startListenerSource() catch |err| {
            log.err("failed to start IPC listener: {s}", .{@errorName(err)});
            return;
        };
        self.startConsoleUserTimer();
        // Event-driven keyboard re-enumeration watch — recovers a seize
        // that goes dead when the built-in keyboard re-enumerates across
        // a DarkWake/hibernate (old IORegistry entry terminates, new one
        // appears). Best-effort: if registration fails the grabber still
        // works in steady state, only the auto-reseize is lost. Kept at
        // warn (fires once, only on failure) because a disarmed recovery
        // path is worth knowing about even in a release build.
        self.device_notify = DeviceNotify.init(self.allocator, onDeviceChange, self) catch |err| blk: {
            log.warn("DeviceNotify init failed ({s}); keyboard re-enumeration auto-reseize disabled", .{@errorName(err)});
            break :blk null;
        };
        // Release-on-sleep / re-acquire-on-wake. Without it the seize
        // held across sleep goes stale and the keyboard dies on wake.
        self.power_notify = PowerNotify.init(self.allocator, onWillSleep, onSystemWake, self) catch |err| blk: {
            log.warn("PowerNotify init failed ({s}); seize will not be released across sleep", .{@errorName(err)});
            break :blk null;
        };
        // Power-source hook: the cord-flip master restore trigger (all
        // builds — unplug/replug the charger 2x within 10s forces a full
        // vhidd+seize rebuild even when all key input is dead) plus
        // battery diagnostics (Debug/ReleaseSafe only, gated inside the
        // module). Best-effort.
        self.power_source_notify = PowerSourceNotify.init(self.allocator, self.io, onRestoreKeyTrigger, self) catch |err| blk: {
            log.warn("PowerSourceNotify init failed ({s}); cord-flip restore + battery diagnostics disabled", .{@errorName(err)});
            break :blk null;
        };

        log.info("listening on {s}", .{self.socket_path});

        while (true) {
            const rc = c.CFRunLoopRunInMode(c.kCFRunLoopDefaultMode, 60.0, 0);
            switch (rc) {
                c.kCFRunLoopRunStopped, c.kCFRunLoopRunFinished => break,
                else => {},
            }
        }
    }

    fn startListenerSource(self: *Daemon) !void {
        var ctx: c.CFFileDescriptorContext = .{
            .version = 0,
            .info = self,
            .retain = null,
            .release = null,
            .copyDescription = null,
        };
        const cf_fd = c.CFFileDescriptorCreate(
            c.kCFAllocatorDefault,
            self.server.socket.handle,
            0, // closeOnInvalidate=false: server owns the fd
            listenerCallback,
            &ctx,
        );
        if (cf_fd == null) return error.CFFileDescriptorCreateFailed;
        errdefer c.CFRelease(cf_fd);
        self.cf_listener = cf_fd;

        const src = c.CFFileDescriptorCreateRunLoopSource(c.kCFAllocatorDefault, cf_fd, 0);
        if (src == null) return error.RunLoopSourceCreateFailed;
        self.cf_listener_source = src;

        c.CFRunLoopAddSource(c.CFRunLoopGetCurrent(), src, c.kCFRunLoopDefaultMode);
        c.CFFileDescriptorEnableCallBacks(cf_fd, c.kCFFileDescriptorReadCallBack);
    }

    fn handleListener(self: *Daemon) void {
        const conn = self.server.accept(self.io) catch |err| {
            log.warn("accept failed: {s}", .{@errorName(err)});
            return;
        };

        const result = Ipc.serve(self.allocator, self.io, conn, self.allow_app_scoped_rules) catch |err| blk: {
            log.warn("client session ended: {s}", .{@errorName(err)});
            break :blk Ipc.ServeResult.closed;
        };

        switch (result) {
            .closed => conn.close(self.io),
            .rules_applied => |applied| {
                self.addSubscription(conn, applied) catch |err| {
                    log.err("addSubscription failed: {s}", .{@errorName(err)});
                    applied.free(self.allocator);
                    conn.close(self.io);
                    return;
                };
                self.applyLatestRules() catch |err| {
                    log.err("applyLatestRules failed: {s}", .{@errorName(err)});
                };
            },
        }
    }

    /// Take ownership of a fresh apply_rules: wrap in a Subscription
    /// (with a CFFileDescriptor watching the socket for EOS) and add
    /// to the stack. The most recent subscription wins for active
    /// rules; on EOS its entry is dropped and the next-most-recent
    /// takes over. Subscriptions from non-active uids stay parked in
    /// the list — silenced now, candidate for "active" if the
    /// console user switches.
    fn addSubscription(self: *Daemon, stream: std.Io.net.Stream, applied: Ipc.AppliedRules) !void {
        const sub = try self.allocator.create(Subscription);
        errdefer self.allocator.destroy(sub);
        sub.* = .{
            .daemon = self,
            .fd = stream.socket.handle,
            .uid = applied.uid,
            .stream = stream,
            .rules = applied.rules,
            .remaps = applied.remaps,
            .app_id = applied.app_id,
            .fkeys_as_standard = applied.fkeys_as_standard,
            .cf_fd = undefined,
            .cf_source = undefined,
        };

        var ctx: c.CFFileDescriptorContext = .{
            .version = 0,
            .info = sub,
            .retain = null,
            .release = null,
            .copyDescription = null,
        };
        const cf_fd = c.CFFileDescriptorCreate(
            c.kCFAllocatorDefault,
            stream.socket.handle,
            0,
            subscriptionCallback,
            &ctx,
        );
        if (cf_fd == null) return error.CFFileDescriptorCreateFailed;
        errdefer c.CFRelease(cf_fd);

        const src = c.CFFileDescriptorCreateRunLoopSource(c.kCFAllocatorDefault, cf_fd, 0);
        if (src == null) {
            c.CFFileDescriptorInvalidate(cf_fd);
            return error.RunLoopSourceCreateFailed;
        }
        errdefer c.CFRelease(src);

        sub.cf_fd = cf_fd;
        sub.cf_source = src;

        c.CFRunLoopAddSource(c.CFRunLoopGetCurrent(), src, c.kCFRunLoopDefaultMode);
        c.CFFileDescriptorEnableCallBacks(cf_fd, c.kCFFileDescriptorReadCallBack);

        try self.subscriptions.append(self.allocator, sub);
        log.info("subscription added: uid={d} rules={d} remaps={d} (total subs={d})", .{ applied.uid, applied.rules.len, applied.remaps.len, self.subscriptions.items.len });
    }

    /// Called from subscriptionCallback when an agent's socket goes
    /// EOS or returns an unrecoverable error. Removes the entry and
    /// re-evaluates active rules (which falls back to the prior
    /// most-recent subscription, or tears down if none remain for
    /// the active uid).
    fn handleConnectionClose(self: *Daemon, sub: *Subscription) void {
        var idx: ?usize = null;
        for (self.subscriptions.items, 0..) |s, i| {
            if (s == sub) {
                idx = i;
                break;
            }
        }
        if (idx) |i| _ = self.subscriptions.orderedRemove(i);
        log.info("subscription closed: uid={d} (total subs={d})", .{ sub.uid, self.subscriptions.items.len });
        self.freeSubscription(sub);
        self.applyLatestRules() catch |err| {
            log.warn("apply after close failed: {s}", .{@errorName(err)});
        };
    }

    /// Most recent subscription owned by the active console user, or
    /// null if no subscription matches (login window, or only
    /// background-user agents are connected). D5: lets fast-user-
    /// switching toggle who drives seize without dropping anyone's
    /// stored rules.
    fn activeSubscription(self: *Daemon) ?*Subscription {
        const uid = self.active_uid orelse return null;
        var i = self.subscriptions.items.len;
        while (i > 0) : (i -= 1) {
            const s = self.subscriptions.items[i - 1];
            if (s.uid == uid) return s;
        }
        return null;
    }

    /// (Re)build vhidd / seize / engine slots from the active
    /// subscription's rules. Called whenever the active state
    /// changes: a new agent connected, an existing one disconnected,
    /// or the console user switched. The active subscription's
    /// stream becomes the layer-push target.
    fn applyLatestRules(self: *Daemon) !void {
        if (self.capture_disabled) {
            self.teardownSeize();
            return error.CaptureDisabled;
        }
        // While the system is asleep the seize must stay torn down: the
        // device is powering down/up and a seize taken across that
        // transition goes stale. onSystemWake re-runs this after clearing
        // `sleeping`. Rule/subscription state is already stored by the
        // caller, so the latest rules apply on wake.
        if (self.sleeping) {
            self.teardownSeize();
            return;
        }
        const sub = self.activeSubscription() orelse {
            log.info("no active subscription — keeping seize torn down", .{});
            self.teardownSeize();
            self.layer_ctx.stream = null;
            return;
        };
        const rules = sub.rules;
        const remaps = sub.remaps;

        var has_layer_rule = false;
        var matches: std.ArrayList(HidSeize.Match) = .empty;
        defer matches.deinit(self.allocator);

        const addMatch = struct {
            fn call(allocator: std.mem.Allocator, list: *std.ArrayList(HidSeize.Match), dev: protocol.Device) !void {
                for (list.items) |m| {
                    if (m.vendor == dev.vendor and m.product == dev.product) return;
                }
                try list.append(allocator, .{ .vendor = dev.vendor, .product = dev.product });
            }
        }.call;

        for (rules) |rule| {
            const dev = rule.device orelse {
                log.err("rule src=0x{X:0>2} has no device match — global seize not supported yet", .{rule.src_usage});
                return error.MissingDevice;
            };
            if (rule.hold_layer != null) has_layer_rule = true;
            try addMatch(self.allocator, &matches, dev);
        }
        for (remaps) |rm| {
            try addMatch(self.allocator, &matches, rm.device);
        }

        log.info("apply_rules: {d} rule(s), {d} remap(s) across {d} device(s) layer_push={}", .{ rules.len, remaps.len, matches.items.len, has_layer_rule });
        for (rules, 0..) |rule, i| {
            const hold_str: []const u8 = if (rule.hold_layer) |l| l else "<hid_usage>";
            log.info(
                "  rule[{d}]: src=0x{X:0>2} tap=0x{X:0>2} hold={s} timeout={d}ms perm={} hokp={}",
                .{ i, rule.src_usage, rule.tap_usage, hold_str, rule.timeout_ms, rule.permissive_hold, rule.hold_on_other_key_press },
            );
        }
        for (remaps, 0..) |rm, i| {
            log.info("  remap[{d}]: src=0x{X:0>2} → dst=0x{X:0>2}", .{ i, rm.src_usage, rm.dst_usage });
        }

        // Release the physical keyboard FIRST. The seize must never be
        // held across the (potentially blocking, up-to-5s) vhidd connect
        // below: a stale or dead vhidd would otherwise leave every
        // keystroke captured-but-undeliverable — a dead keyboard. With
        // the seize torn down the keyboard falls back to the real HID
        // path until we re-seize at the end of this function. HidSeize is
        // also a one-process singleton, so it must be released before the
        // HidSeize.init below runs again.
        self.teardownSeize();

        // Lazy vhidd init on first apply (or after a recovery nulled it).
        if (self.vhidd == null) {
            log.info("connecting to vhidd_server", .{});
            const v = try self.allocator.create(Vhidd.Client);
            errdefer self.allocator.destroy(v);
            v.* = try Vhidd.Client.connect(self.allocator, self.io);
            errdefer v.close();
            log.info("initializing virtual keyboard", .{});
            try v.initializeKeyboard(.{});
            try v.waitForBoolTrue(.virtual_hid_keyboard_ready, 5000);
            log.info("virtual keyboard ready", .{});
            try std.Io.sleep(self.io, .fromMilliseconds(500), .awake);
            try self.startVhiddWatch(v);
            self.vhidd = v;
            self.seize_ctx.vhidd = v;
        }

        // Layer push target = the active subscription's stream
        // (always live now thanks to per-connection tracking — the
        // grabber doesn't close subscriptions out from under their
        // owners any more).
        self.layer_ctx.stream = if (has_layer_rule) sub.stream else null;

        // (Seize already torn down above, before the vhidd connect.)

        // Build slots and seize as locals first. Don't expose to
        // `self` until everything's wired up — otherwise a failure
        // partway through (e.g. seize.start returning NotPermitted
        // because TCC denied us) leaves self.slots pointing at memory
        // that errdefer just freed, and the next teardownSeize crashes
        // iterating it.
        const slots = try self.allocator.alloc(EngineSlot, rules.len);
        errdefer self.allocator.free(slots);
        const candidates = try self.allocator.alloc(AppRuleSelector.Candidate, rules.len);
        errdefer self.allocator.free(candidates);
        var has_app_rules = false;

        for (rules, 0..) |rule, i| {
            const device = rule.device.?;
            candidates[i] = .{
                .src_usage = rule.src_usage,
                .device_vendor = device.vendor,
                .device_product = device.product,
                .app_id = rule.app_id,
                .passthrough = rule.passthrough,
            };
            if (rule.app_id != null or rule.passthrough) has_app_rules = true;
            const hold_action: TapHold.HoldAction = if (rule.hold_layer) |layer_name| .{ .layer = layer_name } else .{
                .hid_usage = std.math.cast(u16, rule.hold_usage) orelse return error.HoldUsageOverflow,
            };
            const th_rule: TapHold.Rule = .{
                .src_usage = std.math.cast(u16, rule.src_usage) orelse return error.SourceUsageOverflow,
                .tap_usage = std.math.cast(u16, rule.tap_usage) orelse return error.TapUsageOverflow,
                .tap_modifier_usage = std.math.cast(u16, rule.tap_modifier_usage) orelse return error.TapModifierUsageOverflow,
                .hold = hold_action,
                .timeout_ms = rule.timeout_ms,
                .permissive_hold = rule.permissive_hold,
                .hold_on_other_key_press = rule.hold_on_other_key_press,
                .retro_tap = rule.retro_tap,
            };
            slots[i] = .{
                .seize_ctx = &self.seize_ctx,
                .engine = TapHold.initWithLayerSink(
                    th_rule,
                    emitToVhidd,
                    &self.seize_ctx,
                    layerPushSink,
                    &self.layer_ctx,
                ),
            };
            slots[i].engine.owner_slot = i + 1;
            slots[i].engine.arbitration_hook = arbitrateHoldCommit;
            slots[i].engine.arbitration_ctx = &self.seize_ctx;
        }

        const seize = try HidSeize.init(self.allocator, seizeInputCallback, &self.seize_ctx);
        errdefer seize.deinit();
        try seize.setMatches(matches.items);
        try seize.start(.seize);
        if (has_app_rules and (matches.items.len != 1 or seize.matchedCount() != 1)) return error.AppScopedRequiresSingleKeyboard;

        // Past the failure boundary: commit ownership atomically.
        self.slots = slots;
        self.seize_ctx.slots = slots;
        self.seize_ctx.candidates = candidates;
        self.seize_ctx.scoped_rules_active = has_app_rules;
        self.seize_ctx.latches.clear();
        self.seize = seize;

        // Cache: do we have any caps_lock remap? Drives the per-event
        // force-off in seizeInputCallback.
        var caps_active = false;
        for (slots) |*s| {
            if (s.engine.rule.src_usage == 0x39) {
                caps_active = true;
                break;
            }
        }
        self.seize_ctx.caps_remap_active = caps_active;
        self.seize_ctx.fkeys_as_standard = sub.fkeys_as_standard;
        // Fresh seize: reset the liveness signal so the post-wake verifier
        // and the "seize live" log key off *this* seize's first event.
        self.seize_ctx.input_seen = false;

        // Rebuild the colon-form remap table. Reset to all-zero first
        // so a previously-installed rule that's no longer present is
        // forgotten.
        self.seize_ctx.remap_table = @splat(0);
        for (remaps) |rm| {
            if (rm.src_usage >= self.seize_ctx.remap_table.len) {
                log.warn("remap src=0x{X} out of HID page-7 range — skipping", .{rm.src_usage});
                continue;
            }
            const dst16 = std.math.cast(u16, rm.dst_usage) orelse {
                log.warn("remap dst=0x{X} out of u16 range — skipping", .{rm.dst_usage});
                continue;
            };
            self.seize_ctx.remap_table[rm.src_usage] = dst16;
        }

        log.info("seize active — re-apply by sending another apply_rules over the IPC socket", .{});
    }

    fn teardownSeize(self: *Daemon) void {
        if (self.seize) |s| {
            s.stop();
            s.deinit();
            self.seize = null;
        }
        for (self.slots) |*slot| cancelTapHoldTimer(slot);
        if (self.slots.len > 0) self.allocator.free(self.slots);
        self.slots = &.{};
        self.seize_ctx.slots = &.{};
        if (self.seize_ctx.candidates.len > 0) self.allocator.free(self.seize_ctx.candidates);
        self.seize_ctx.candidates = &.{};
        self.seize_ctx.scoped_rules_active = false;
        self.seize_ctx.latches.clear();
        self.seize_ctx.caps_remap_active = false;
        self.seize_ctx.remap_table = @splat(0);
        // Drop physical and virtual ownership after the old callbacks/timers
        // have stopped, so a new seize cannot inherit held state.
        self.seize_ctx.physical_routes.clear();
        self.seize_ctx.state.clear();
        self.seize_ctx.consumer_state.clear();
        self.seize_ctx.apple_top_case_state.clear();
        self.seize_ctx.apple_keyboard_state.clear();
        self.seize_ctx.generic_desktop_state.clear();
        if (self.vhidd) |v| {
            v.postKeyboardReport(.{}, &.{}) catch {};
            v.postConsumerReport(&.{}) catch {};
            v.postAppleVendorTopCaseReport(&.{}) catch {};
            v.postAppleVendorKeyboardReport(&.{}) catch {};
            v.postGenericDesktopReport(&.{}) catch {};
        }
    }

    /// Poll the active console user every 3 seconds. On change, log
    /// the transition and rebuild seize from the new uid's stored
    /// rules (or tear down if they have none). Polling is much
    /// simpler than SCDynamicStore notification subscription and the
    /// 3s latency is well within human-noticeable limits for a
    /// fast-user-switch.
    fn startConsoleUserTimer(self: *Daemon) void {
        if (self.console_user_timer != null) return;
        var ctx: c.CFRunLoopTimerContext = .{
            .version = 0,
            .info = self,
            .retain = null,
            .release = null,
            .copyDescription = null,
        };
        const interval: f64 = 3.0;
        const fire_at = c.CFAbsoluteTimeGetCurrent() + interval;
        self.console_user_timer = c.CFRunLoopTimerCreate(
            c.kCFAllocatorDefault,
            fire_at,
            interval,
            0,
            0,
            consoleUserTimerCallback,
            &ctx,
        );
        if (self.console_user_timer == null) {
            log.warn("could not create console_user timer; fast-user-switching may not be picked up", .{});
            return;
        }
        c.CFRunLoopAddTimer(c.CFRunLoopGetCurrent(), self.console_user_timer, c.kCFRunLoopDefaultMode);
    }

    fn stopConsoleUserTimer(self: *Daemon) void {
        if (self.console_user_timer) |t| {
            c.CFRunLoopTimerInvalidate(t);
            c.CFRelease(t);
            self.console_user_timer = null;
        }
    }

    /// Arm the next post-wake verify check at
    /// `post_wake_verify_gaps_s[post_wake_attempt]` seconds from now.
    fn schedulePostWakeVerify(self: *Daemon) void {
        self.stopPostWakeVerify();
        if (self.post_wake_attempt >= post_wake_verify_gaps_s.len) return;
        var ctx: c.CFRunLoopTimerContext = .{
            .version = 0,
            .info = self,
            .retain = null,
            .release = null,
            .copyDescription = null,
        };
        const fire_at = c.CFAbsoluteTimeGetCurrent() + post_wake_verify_gaps_s[self.post_wake_attempt];
        const timer = c.CFRunLoopTimerCreate(
            c.kCFAllocatorDefault,
            fire_at,
            0, // one-shot
            0,
            0,
            postWakeVerifyCallback,
            &ctx,
        );
        if (timer == null) {
            log.err("post-wake verify timer create failed — releasing seize", .{});
            self.teardownSeize();
            return;
        }
        self.post_wake_timer = timer;
        c.CFRunLoopAddTimer(c.CFRunLoopGetCurrent(), timer, c.kCFRunLoopDefaultMode);
    }

    fn stopPostWakeVerify(self: *Daemon) void {
        if (self.post_wake_timer) |t| {
            c.CFRunLoopTimerInvalidate(t);
            c.CFRelease(t);
            self.post_wake_timer = null;
        }
    }

    /// Entry point from the seize callback when a vhidd send fails.
    /// Latches `vhidd_broken` and queues a recovery pass for the next
    /// runloop iteration. Idempotent — concurrent failures collapse
    /// onto a single recovery pass.
    ///
    /// Why not release seize here? markVhiddBroken runs inside the
    /// IOHIDManager value callback, and teardownSeize calls
    /// IOHIDManagerClose / IOHIDManagerUnscheduleFromRunLoop on the
    /// same manager that's mid-dispatch — Apple's docs don't promise
    /// that's safe. Defer the teardown to the timer callback, which
    /// fires *between* runloop sources. The vhidd_broken flag
    /// short-circuits further posts in the meantime so we don't spam
    /// the log on any events delivered in the same runloop pass.
    /// Attach the heartbeat watchdog to a freshly-handshaked vhidd
    /// connection. Must be called AFTER the synchronous connect
    /// handshake (waitForBoolTrue) — once the read source exists, no
    /// synchronous recv may run on this fd again until stopVhiddWatch.
    fn startVhiddWatch(self: *Daemon, v: *Vhidd.Client) !void {
        self.stopVhiddWatch();

        var ctx: c.CFFileDescriptorContext = .{
            .version = 0,
            .info = self,
            .retain = null,
            .release = null,
            .copyDescription = null,
        };
        const cf_fd = c.CFFileDescriptorCreate(
            c.kCFAllocatorDefault,
            v.fd,
            0, // closeOnInvalidate=false: the Client owns the fd
            vhiddWatchCallback,
            &ctx,
        );
        if (cf_fd == null) {
            return error.VhiddWatchCreateFailed;
        }
        const src = c.CFFileDescriptorCreateRunLoopSource(c.kCFAllocatorDefault, cf_fd, 0);
        if (src == null) {
            c.CFFileDescriptorInvalidate(cf_fd);
            c.CFRelease(cf_fd);
            return error.VhiddWatchSourceCreateFailed;
        }
        self.vhidd_watch_fd = cf_fd;
        self.vhidd_watch_source = src;
        errdefer self.stopVhiddWatch();
        self.vhidd_hb_logged = false;
        c.CFRunLoopAddSource(c.CFRunLoopGetCurrent(), src, c.kCFRunLoopDefaultMode);
        c.CFFileDescriptorEnableCallBacks(cf_fd, c.kCFFileDescriptorReadCallBack);
        // Grace window for the first heartbeat. A server that never
        // heartbeats this session is indistinguishable from a wedged
        // one — rebuild.
        try self.armVhiddDeadline(vhidd_deadline_default_ms);
    }

    fn stopVhiddWatch(self: *Daemon) void {
        self.cancelVhiddDeadline();
        if (self.vhidd_watch_source) |src| {
            c.CFRunLoopRemoveSource(c.CFRunLoopGetCurrent(), src, c.kCFRunLoopDefaultMode);
            c.CFRelease(src);
            self.vhidd_watch_source = null;
        }
        if (self.vhidd_watch_fd) |fd| {
            c.CFFileDescriptorInvalidate(fd);
            c.CFRelease(fd);
            self.vhidd_watch_fd = null;
        }
    }

    /// (Re-)arm the heartbeat deadline. No-op while sleeping —
    /// heartbeats pause with the machine, and a deadline armed before
    /// sleep would fire spuriously on wake.
    ///
    /// The timer is created once and slid forward in place with
    /// CFRunLoopTimerSetNextFireDate — this runs on every heartbeat
    /// (~5s, forever), so no per-heartbeat create/destroy churn. It's
    /// nominally repeating with an effectively-infinite interval so a
    /// fire doesn't invalidate it; teardown is cancelVhiddDeadline.
    fn armVhiddDeadline(self: *Daemon, deadline_ms: u32) !void {
        if (self.sleeping) return;
        const total_ms = deadline_ms + vhidd_deadline_grace_ms;
        const fire_at = c.CFAbsoluteTimeGetCurrent() + @as(f64, @floatFromInt(total_ms)) / 1000.0;
        if (self.vhidd_deadline_timer) |t| {
            c.CFRunLoopTimerSetNextFireDate(t, fire_at);
            return;
        }
        var ctx: c.CFRunLoopTimerContext = .{
            .version = 0,
            .info = self,
            .retain = null,
            .release = null,
            .copyDescription = null,
        };
        const timer = c.CFRunLoopTimerCreate(
            c.kCFAllocatorDefault,
            fire_at,
            1e9, // ~31 years — never actually repeats; keeps a fire from invalidating it
            0,
            0,
            vhiddDeadlineCallback,
            &ctx,
        );
        if (timer == null) return error.VhiddDeadlineCreateFailed;
        self.vhidd_deadline_timer = timer;
        c.CFRunLoopAddTimer(c.CFRunLoopGetCurrent(), timer, c.kCFRunLoopDefaultMode);
    }

    fn cancelVhiddDeadline(self: *Daemon) void {
        if (self.vhidd_deadline_timer) |t| {
            c.CFRunLoopTimerInvalidate(t);
            c.CFRelease(t);
            self.vhidd_deadline_timer = null;
        }
    }

    /// Drain every pending stream frame (non-blocking) and react:
    /// heartbeat → re-arm the deadline; ready=false push → rebuild.
    fn handleVhiddReadable(self: *Daemon) void {
        const v = self.vhidd orelse return;
        while (true) {
            const incoming = v.receive() catch |err| {
                log.warn("vhidd stream read failed: {s}", .{@errorName(err)});
                self.markVhiddBroken();
                return;
            } orelse break;
            switch (incoming.message_type) {
                .heartbeat => {
                    self.armVhiddDeadline(vhidd_deadline_default_ms) catch |err| {
                        log.warn("vhidd deadline re-arm failed: {s}", .{@errorName(err)});
                        self.markVhiddBroken();
                        return;
                    };
                    if (!self.vhidd_hb_logged) {
                        self.vhidd_hb_logged = true;
                        log.info("vhidd stream heartbeats flowing", .{});
                    }
                    v.sendHeartbeat() catch |err| {
                        log.warn("vhidd heartbeat send failed: {s}", .{@errorName(err)});
                        self.markVhiddBroken();
                        return;
                    };
                },
                .request, .response => {
                    if (incoming.message_type == .request) {
                        v.sendResponse(incoming.request_id.?) catch |err| {
                            log.warn("vhidd response send failed: {s}", .{@errorName(err)});
                            self.markVhiddBroken();
                            return;
                        };
                    }
                    var offset: usize = 0;
                    while (offset + 1 < incoming.payload.len) : (offset += 2) {
                        if (incoming.payload[offset] == @intFromEnum(Vhidd.Response.driver_version_mismatched) and incoming.payload[offset + 1] != 0) {
                            log.warn("vhidd reported driver version mismatch — releasing seize", .{});
                            self.markVhiddBroken();
                            return;
                        }
                        if (incoming.payload[offset] == @intFromEnum(Vhidd.Response.virtual_hid_keyboard_ready) and incoming.payload[offset + 1] == 0) {
                            log.warn("vhidd pushed keyboard_ready=false — virtual device gone, rebuilding", .{});
                            self.markVhiddBroken();
                            return;
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn markVhiddBroken(self: *Daemon) void {
        if (self.seize_ctx.vhidd_broken) return;
        self.seize_ctx.vhidd_broken = true;
        log.warn("vhidd transport broken — releasing seize, will retry connect", .{});
        self.scheduleVhiddRecovery(0);
    }

    fn disableCapture(self: *Daemon) void {
        if (self.capture_disabled) return;
        self.capture_disabled = true;
        self.seize_ctx.vhidd_broken = true;
        log.err("unrecoverable vhidd report error — releasing seize; restart required", .{});
        self.scheduleVhiddRecovery(0);
    }

    fn scheduleVhiddRecovery(self: *Daemon, delay_ms: u32) void {
        self.cancelVhiddRecoveryTimer();
        var ctx: c.CFRunLoopTimerContext = .{
            .version = 0,
            .info = self,
            .retain = null,
            .release = null,
            .copyDescription = null,
        };
        const fire_at = c.CFAbsoluteTimeGetCurrent() + @as(f64, @floatFromInt(delay_ms)) / 1000.0;
        const timer = c.CFRunLoopTimerCreate(
            c.kCFAllocatorDefault,
            fire_at,
            0, // one-shot
            0,
            0,
            vhiddRecoveryTimerCallback,
            &ctx,
        );
        if (timer == null) {
            log.err("vhidd recovery timer create failed — releasing seize; manual restart required", .{});
            if (self.seize) |seize| seize.stop();
            return;
        }
        self.vhidd_recovery_timer = timer;
        c.CFRunLoopAddTimer(c.CFRunLoopGetCurrent(), timer, c.kCFRunLoopDefaultMode);
    }

    fn cancelVhiddRecoveryTimer(self: *Daemon) void {
        if (self.vhidd_recovery_timer) |t| {
            c.CFRunLoopTimerInvalidate(t);
            c.CFRelease(t);
            self.vhidd_recovery_timer = null;
        }
    }

    /// Body of the recovery timer callback. Release seize (so real
    /// keystrokes flow to the OS), close the dead client, then run
    /// applyLatestRules (which lazy-connects vhidd and re-seizes).
    /// On failure, reschedule with backoff.
    fn attemptVhiddRecovery(self: *Daemon) void {
        // Safe to tear down here — the timer callback is invoked
        // between runloop sources, not from inside a seize callback.
        self.teardownSeize();
        self.stopVhiddWatch(); // before closing the fd it watches
        if (self.vhidd) |v| {
            v.close();
            self.allocator.destroy(v);
            self.vhidd = null;
            // Leave seize_ctx.vhidd alone — applyLatestRules will
            // overwrite it on successful reconnect. Reading it before
            // then would be unsafe, but the seize is torn down so no
            // callback can do that.
        }
        if (self.capture_disabled) return;
        self.applyLatestRules() catch |err| {
            const next = Vhidd.nextBackoffMs(self.vhidd_recovery_backoff_ms);
            log.warn("vhidd reconnect failed: {s} — retrying in {d}ms", .{ @errorName(err), next });
            self.vhidd_recovery_backoff_ms = next;
            self.scheduleVhiddRecovery(next);
            return;
        };
        log.info("vhidd reconnected — seize reactivated", .{});
        self.seize_ctx.vhidd_broken = false;
        self.vhidd_recovery_backoff_ms = 0;
    }
};

fn consoleUserTimerCallback(_: c.CFRunLoopTimerRef, info: ?*anyopaque) callconv(.c) void {
    const d: *Daemon = @ptrCast(@alignCast(info orelse return));
    const new_uid = currentConsoleUid();
    if (new_uid == d.active_uid) return; // no change

    log.info("active console user changed: {?d} → {?d}", .{ d.active_uid, new_uid });
    d.active_uid = new_uid;
    // Rebuild from the (possibly new) uid's rules. No agent_conn
    // because this rebuild isn't triggered by an agent message —
    // when the new user's agent next sends apply_rules, that path
    // wires up layer push.
    d.applyLatestRules() catch |err| {
        log.warn("rebuild after console user change failed: {s}", .{@errorName(err)});
    };
}

/// DeviceNotify callback: a keyboard (re-)enumerated or terminated.
/// Re-seize against the current device set. applyLatestRules tears down
/// and rebuilds the seize, so this both grabs a freshly-appeared keyboard
/// and replaces a stale ref to one that re-enumerated under us. Runs
/// between run-loop sources (not inside a seize callback), so the
/// teardown is safe — same context as the console-user and power
/// callbacks. Re-seizing does not itself re-enumerate the device, so
/// there is no feedback loop.
fn onDeviceChange(ctx: ?*anyopaque) void {
    const d: *Daemon = @ptrCast(@alignCast(ctx orelse return));
    if (d.sleeping) return; // seize stays released until wake
    if (d.seize == null and d.activeSubscription() == null) return;
    // info: routine recovery, fires on every wake/plug — compiled out of
    // ReleaseFast. The FAILURE below stays warn (a real anomaly).
    log.info("keyboard enumeration changed — re-seizing", .{});
    d.applyLatestRules() catch |err| {
        log.warn("device-change rebuild failed: {s}", .{@errorName(err)});
    };
}

/// Master restore trigger (cord-flip): the user deliberately flipped the
/// power cord — force the same full rebuild the vhidd-broken path does
/// (teardown seize → reconnect vhidd → re-seize). Covers both a stale
/// seize and a dead injection path, since both ends are rebuilt.
/// markVhiddBroken no-ops if a recovery is already in flight, so
/// repeated triggers are safe. Runs between run-loop sources (the IOPS
/// source), same safe context as onDeviceChange.
fn onRestoreKeyTrigger(ctx: ?*anyopaque) void {
    const d: *Daemon = @ptrCast(@alignCast(ctx orelse return));
    if (d.sleeping) return; // wake path re-seizes anyway
    if (d.seize == null) return; // nothing seized → nothing to restore
    log.warn("master restore triggered — rebuilding vhidd connection and seize", .{});
    d.markVhiddBroken();
}

/// PowerNotify: the system is about to sleep. Release the seize so the
/// keyboard sleeps as a normal HID device — a seize held across the
/// power transition goes stale (dead event pipe, unrecoverable in place).
/// `sleeping` keeps it released until wake.
fn onWillSleep(ctx: ?*anyopaque) void {
    const d: *Daemon = @ptrCast(@alignCast(ctx orelse return));
    d.sleeping = true;
    d.stopPostWakeVerify(); // no verifying while asleep
    // Heartbeats pause with the machine — a deadline armed now would
    // fire spuriously on wake. The read source stays attached; arming
    // is gated on !sleeping.
    d.cancelVhiddDeadline();
    d.teardownSeize();
    log.info("seize released for sleep", .{});
}

/// Seconds *between* successive post-wake verify checks (gaps, not
/// absolute). First check ~3s after wake (fast recovery of a dead seize),
/// last around ~20s (device is certainly ready by then). One re-seize per
/// silent check; stops as soon as input is seen.
const post_wake_verify_gaps_s = [_]f64{ 3, 5, 12 };

/// vhidd heartbeat-deadline bounds (ms). The server announces its own
/// deadline per heartbeat; grace absorbs runloop scheduling jitter, and
/// the clamp guards against a malformed announcement disarming or
/// hair-triggering the watchdog. Default covers the first-heartbeat
/// grace window after attach/wake.
const vhidd_deadline_grace_ms: u32 = 3_000;
const vhidd_deadline_default_ms: u32 = 10_000;
const vhidd_deadline_min_ms: u32 = 1_000;
const vhidd_deadline_max_ms: u32 = 60_000;

/// PowerNotify: the system finished waking. Re-acquire a fresh seize, then
/// verify it actually delivers input — the wake re-seize can grab the
/// keyboard before its HID stack is ready (opens fine, no events), and
/// with an unchanged registry id nothing else would re-trigger a re-seize.
fn onSystemWake(ctx: ?*anyopaque) void {
    const d: *Daemon = @ptrCast(@alignCast(ctx orelse return));
    d.sleeping = false;
    d.applyLatestRules() catch |err| {
        log.warn("post-wake re-seize failed: {s}", .{@errorName(err)});
    };
    // Output side: re-arm the heartbeat watchdog with a fresh grace
    // window. If the vhidd server session died across sleep (or was
    // already wedged — the confirmed silent-dead-keyboard cause), no
    // heartbeat arrives and the deadline forces a full rebuild within
    // seconds of lid-open, no user action needed. (An in-place ready
    // probe was tried and removed: a wedged session still answers
    // ready=true — 2026-07-11 incident.)
    if (d.vhidd != null) d.armVhiddDeadline(vhidd_deadline_default_ms) catch |err| {
        log.warn("post-wake vhidd deadline re-arm failed: {s}", .{@errorName(err)});
        d.markVhiddBroken();
    };
    // Kick off verification — did that seize actually come up live?
    d.post_wake_attempt = 0;
    d.schedulePostWakeVerify();
}

/// Fires `post_wake_verify_gaps_s[attempt]` seconds after the previous
/// step. If the current seize has delivered input it's confirmed live and
/// we stop. Otherwise the seize may be dead (device wasn't ready) — re-seize
/// and, if attempts remain, verify again; the last attempt lands on a
/// device that's certainly ready by now.
fn postWakeVerifyCallback(_: c.CFRunLoopTimerRef, info: ?*anyopaque) callconv(.c) void {
    const d: *Daemon = @ptrCast(@alignCast(info orelse return));
    // One-shot: release this timer before doing work.
    if (d.post_wake_timer) |t| {
        c.CFRunLoopTimerInvalidate(t);
        c.CFRelease(t);
        d.post_wake_timer = null;
    }
    if (d.sleeping or d.seize == null) return; // slept again / nothing seized

    if (d.seize_ctx.input_seen) {
        log.info("post-wake verify: seize confirmed live after {d} check(s)", .{d.post_wake_attempt + 1});
        return;
    }

    const attempt = d.post_wake_attempt;
    log.info("post-wake verify: no input yet (check {d}/{d}) — re-seizing", .{ attempt + 1, post_wake_verify_gaps_s.len });
    d.applyLatestRules() catch |err| {
        log.warn("post-wake verify re-seize failed: {s}", .{@errorName(err)});
    };
    d.post_wake_attempt += 1;
    if (d.post_wake_attempt < post_wake_verify_gaps_s.len) {
        d.schedulePostWakeVerify();
    } else {
        // Exhausted. The final re-seize just ran on a device that should be
        // ready now; if it's still silent the user was simply idle.
        log.info("post-wake verify: done after {d} re-seizes (seize now on a ready device)", .{post_wake_verify_gaps_s.len});
    }
}

fn vhiddRecoveryTimerCallback(_: c.CFRunLoopTimerRef, info: ?*anyopaque) callconv(.c) void {
    const d: *Daemon = @ptrCast(@alignCast(info orelse return));
    // The timer is one-shot — release its ref before doing work so a
    // re-schedule from attemptVhiddRecovery doesn't fight with it.
    if (d.vhidd_recovery_timer) |t| {
        c.CFRunLoopTimerInvalidate(t);
        c.CFRelease(t);
        d.vhidd_recovery_timer = null;
    }
    d.attemptVhiddRecovery();
}

/// vhidd watchdog read source: frames arrived on the client socket.
fn vhiddWatchCallback(
    cf_fd: c.CFFileDescriptorRef,
    callback_types: c.CFOptionFlags,
    info: ?*anyopaque,
) callconv(.c) void {
    _ = callback_types;
    const d: *Daemon = @ptrCast(@alignCast(info orelse return));
    d.handleVhiddReadable();
    // CFFileDescriptor is one-shot: re-arm for the next frame. Harmless
    // if recovery is tearing this watch down — invalidation wins.
    c.CFFileDescriptorEnableCallBacks(cf_fd, c.kCFFileDescriptorReadCallBack);
}

/// vhidd heartbeat deadline missed: the server session is presumed
/// wedged (the confirmed silent-dead-keyboard cause) — full rebuild.
/// The timer is nominally repeating (see armVhiddDeadline) so it stays
/// valid after firing; recovery tears it down via stopVhiddWatch, and
/// the early-return paths leave it parked ~31 years out until the next
/// heartbeat slides it back.
fn vhiddDeadlineCallback(_: c.CFRunLoopTimerRef, info: ?*anyopaque) callconv(.c) void {
    const d: *Daemon = @ptrCast(@alignCast(info orelse return));
    if (d.sleeping or d.vhidd == null) return;
    log.warn("vhidd heartbeat deadline missed — connection presumed dead, rebuilding", .{});
    d.markVhiddBroken();
}

fn listenerCallback(
    cf_fd: c.CFFileDescriptorRef,
    callback_types: c.CFOptionFlags,
    info: ?*anyopaque,
) callconv(.c) void {
    _ = callback_types;
    const d: *Daemon = @ptrCast(@alignCast(info orelse return));
    d.handleListener();
    // CFFileDescriptor is one-shot: re-arm so the next pending
    // accept fires another callback.
    c.CFFileDescriptorEnableCallBacks(cf_fd, c.kCFFileDescriptorReadCallBack);
}

fn subscriptionCallback(
    cf_fd: c.CFFileDescriptorRef,
    callback_types: c.CFOptionFlags,
    info: ?*anyopaque,
) callconv(.c) void {
    _ = callback_types;
    const sub: *Subscription = @ptrCast(@alignCast(info orelse return));

    while (true) {
        if (sub.recv_len == sub.recv_buffer.len) {
            sub.daemon.handleConnectionClose(sub);
            return;
        }
        const target = sub.recv_buffer[sub.recv_len..];
        const received = c.recv(sub.fd, target.ptr, target.len, c.MSG_DONTWAIT);
        if (received < 0) {
            const errno = std.c._errno().*;
            if (errno == @intFromEnum(std.c.E.AGAIN)) break;
            log.info("subscription recv error (errno={d}) — dropping", .{errno});
            sub.daemon.handleConnectionClose(sub);
            return;
        }
        if (received == 0) {
            sub.daemon.handleConnectionClose(sub);
            return;
        }
        sub.recv_len += @intCast(received);

        while (true) {
            const update = ForegroundUpdate.decode(sub.daemon.allocator, sub.recv_buffer[0..sub.recv_len]) catch |err| {
                log.warn("subscription uid={d}: invalid foreground update: {s}", .{ sub.uid, @errorName(err) });
                sub.daemon.handleConnectionClose(sub);
                return;
            } orelse break;
            const new_app_id: ?[]const u8 = if (update.bundleId()) |id|
                sub.daemon.allocator.dupe(u8, id) catch {
                    sub.daemon.handleConnectionClose(sub);
                    return;
                }
            else
                null;
            if (sub.app_id) |old_id| sub.daemon.allocator.free(old_id);
            sub.app_id = new_app_id;
            const remaining = sub.recv_len - update.total_bytes;
            std.mem.copyForwards(u8, sub.recv_buffer[0..remaining], sub.recv_buffer[update.total_bytes..sub.recv_len]);
            sub.recv_len = remaining;
        }
    }
    c.CFFileDescriptorEnableCallBacks(cf_fd, c.kCFFileDescriptorReadCallBack);
}

/// Read the current foreground console user uid, or null at the
/// login window (no user logged in graphically). Calls
/// SCDynamicStoreCopyConsoleUser with a null store, the canonical
/// "just give me the current value, no subscription" form.
fn currentConsoleUid() ?u32 {
    var uid: c.uid_t = 0;
    const name = c.SCDynamicStoreCopyConsoleUser(null, &uid, null);
    if (name == null) return null;
    c.CFRelease(name);
    // SCDynamicStoreCopyConsoleUser returns "loginwindow" with uid=0
    // at the login screen. Treat any uid < 500 (system uids) as
    // "no console user" — real users on macOS start at 501.
    if (uid < 500) return null;
    return @intCast(uid);
}

fn ensureSocketParentDir(socket_path: []const u8) !void {
    const dir = std.fs.path.dirname(socket_path) orelse return;
    var stack: [std.fs.max_path_bytes]u8 = undefined;
    if (dir.len >= stack.len) return error.PathTooLong;
    @memcpy(stack[0..dir.len], dir);
    stack[dir.len] = 0;
    if (std.c.mkdir(@ptrCast(&stack), 0o755) != 0) {
        if (std.c.errno(@as(c_int, -1)) != .EXIST) return error.MkdirFailed;
    }
}

fn chmodPath(path: []const u8, mode: u32) !void {
    var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const rc = std.c.chmod(&path_buf, @intCast(mode));
    if (rc != 0) return error.ChmodFailed;
}

fn ignoreSigpipe() void {
    var ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.PIPE, &ignore, null);
}

/// Connect to vhidd_server, initialize the virtual keyboard, wait for
/// the ready signal, then send Escape keydown + keyup. Used to verify
/// the Karabiner DriverKit injection path end-to-end (D2 phase).
fn injectTestKey(allocator: std.mem.Allocator, io: std.Io) !void {
    log.info("connecting to vhidd_server…", .{});
    var client = try Vhidd.Client.connect(allocator, io);
    defer client.close();

    log.info("initializing virtual keyboard…", .{});
    try client.initializeKeyboard(.{});

    log.info("waiting for virtual_hid_keyboard_ready=true…", .{});
    try client.waitForBoolTrue(.virtual_hid_keyboard_ready, 5000);
    log.info("keyboard ready", .{});

    // Brief settle; in practice the ready signal is enough but Apple
    // Silicon DriverKit sometimes needs a beat before injection lands
    // reliably (matches the example client's 500ms post-ready sleep).
    std.Io.sleep(io, .fromMilliseconds(500), .awake) catch {};

    // 'a' (HID 0x04). Picked over Escape because Escape is invisible in
    // most terminals — 'a' shows up on screen so injection success is
    // self-evident. The test only proves the wire path; the choice of
    // key is irrelevant.
    const test_usage: u16 = 0x04;
    log.info("posting keydown (a, HID 0x{X:0>2})", .{test_usage});
    try client.postKeyboardReport(.{}, &.{test_usage});

    std.Io.sleep(io, .fromMilliseconds(200), .awake) catch {};

    log.info("posting keyup (empty)", .{});
    try client.postKeyboardReport(.{}, &.{});

    // Keep the test client alive while the daemon's asynchronous
    // report posts reach the kernel before the socket is closed.
    std.Io.sleep(io, .fromMilliseconds(2000), .awake) catch {};
    log.info("done", .{});
}

/// One TapHold engine + its currently-active CFRunLoopTimer. The
/// timer's `info` points back at the slot so the timer callback can
/// drive `engine.timerFired()` and apply the next action without
/// scanning a list.
const EngineSlot = struct {
    seize_ctx: *SeizeCtx,
    engine: TapHold,
    timer: c.CFRunLoopTimerRef = null,
    /// Profile-only: ns-since-Timer-start when this slot's hold timer
    /// is supposed to fire. Set in applyTapHoldTimer when scheduling
    /// `start_in_ms`; read in tapHoldTimerCallback to compute drift
    /// (actual fire − requested fire). Unread when profile is off.
    profile_pending_fire_ns: u64 = 0,
};

/// State carried into the HidSeize input value callback. We can't
/// closure-capture, so callers stash whatever the callback needs into
/// a struct and pass its address as the void* context.
const SeizeCtx = struct {
    state: KbState,
    /// Raw input owners in the current seize generation, before remap.
    physical_routes: KeyOwnership.InputRoutes = .{},
    /// Per-page snapshot state for the non-keyboard HID pages we
    /// forward through vhidd. Apple's built-in keyboard reports
    /// media keys (volume, brightness, play/pause, …) on these pages
    /// when the "Use F1, F2… as standard function keys" setting is
    /// off, and seize captures them alongside the keyboard page —
    /// so we have to forward them ourselves or the user loses every
    /// F-row default action.
    consumer_state: KbState.PageState = .{},
    apple_top_case_state: KbState.PageState = .{},
    apple_keyboard_state: KbState.PageState = .{},
    generic_desktop_state: KbState.PageState = .{},
    vhidd: *Vhidd.Client,
    /// One slot per active rule. Empty in --inject-test-key /
    /// --seize-test pass-through paths; populated in the daemon
    /// loop after apply_rules.
    slots: []EngineSlot = &.{},
    candidates: []AppRuleSelector.Candidate = &.{},
    scoped_rules_active: bool = false,
    latches: AppRuleSelector.Latches = .{},
    forwarded: u64 = 0,
    skipped_other_pages: u64 = 0,
    /// IOHIDSystem connection used to force caps_lock state off after
    /// Apple firmware would otherwise toggle it. Null when the open
    /// failed (we still process events; only the caps_lock-neutralize
    /// behaviour is skipped).
    hidsystem: ?HidSystem = null,
    /// Cached: any active rule has src_usage = 0x39. When false, we
    /// skip the per-event caps_lock force-off so we don't interfere
    /// with users who haven't remapped caps_lock.
    caps_remap_active: bool = false,
    /// Set true by seizeInputCallback on the first input event after a
    /// (re)seize; reset to false each time applyLatestRules establishes a
    /// seize. Lets the post-wake verifier tell a *live* seize (events
    /// flowing) from a dead one (device wasn't ready when we grabbed it
    /// on wake — same registry id, matched_count=1, but no events). The
    /// only cheap, reliable "is this seize actually delivering?" signal.
    input_seen: bool = false,
    /// Mirror of NSGlobalDomain `com.apple.keyboard.fnState` from the
    /// active subscription. Decides whether bare F-row should run
    /// `translateFRow` (false → media keys) or pass through as a
    /// literal F<i> keyboard-page event (true → F-keys are the OS
    /// default, fn-modifier flips back to media). Read on each
    /// `applyLatestRules`.
    fkeys_as_standard: bool = false,
    /// Colon-form `.remap` table. Indexed by HID usage (page 0x07
    /// only). Zero means "no remap"; any nonzero value rewrites the
    /// source usage on its way in. Sized to 0x100 — covers every
    /// keyboard usage. Allocated once and reused on each rule
    /// rebuild. We don't device-key this in v1 — typical user has
    /// one seized device and remaps target it by alias anyway.
    remap_table: [0x100]u16 = @splat(0),
    /// -P/--profile: emit timeline traces. Off-path is unaffected.
    profile: bool = false,
    /// Monotonic clock anchor used by profile traces. Only valid when
    /// `profile` is true; left undefined otherwise so the no-profile
    /// path doesn't pay for the syscall.
    profile_timer: ProfileTimer = undefined,
    /// Back-pointer for the seize callback to reach Daemon helpers
    /// (specifically markVhiddBroken on a vhidd send failure). Set
    /// once in Daemon.run() before any callback can fire — Daemon
    /// lives on main()'s stack so its address is stable for the
    /// process lifetime.
    daemon: ?*Daemon = null,
    /// Latched once vhidd post fails, cleared when recovery succeeds.
    /// Reads in the seize callback short-circuit further post attempts
    /// while a recovery is pending, so we don't burn cycles + log
    /// noise on every event between the first failure and the timer
    /// firing on the next runloop tick.
    vhidd_broken: bool = false,
};

/// std.time.Timer was removed in Zig 0.16. `std.Io.Clock.Timestamp.now(io,
/// .awake)` is the monotonic-clock replacement (`.awake` excludes time
/// the system was suspended; on macOS this maps to `CLOCK_UPTIME_RAW`).
/// Subtracting two reads gives ns-since-start for the profile traces.
const ProfileTimer = struct {
    io: std.Io,
    start_ns: i128 = 0,

    pub fn start(io: std.Io) ProfileTimer {
        const ts = std.Io.Clock.Timestamp.now(io, .awake);
        return .{ .io = io, .start_ns = ts.raw.nanoseconds };
    }

    pub fn read(self: *ProfileTimer) u64 {
        const ts = std.Io.Clock.Timestamp.now(self.io, .awake);
        const delta = ts.raw.nanoseconds - self.start_ns;
        return if (delta < 0) 0 else @intCast(delta);
    }
};

/// Profile-trace helper: ns-since-`profile_timer.start()` cast to
/// microseconds for compact stderr output. Caller is responsible for
/// gating with `cx.profile` so the cost is paid only when enabled.
inline fn profUs(cx: *SeizeCtx) u64 {
    return cx.profile_timer.read() / std.time.ns_per_us;
}

/// State for the layer-hold sink: a borrowed agent IPC stream + the
/// allocator we use to build outbound JSON payloads.
const LayerPushCtx = struct {
    stream: ?std.Io.net.Stream,
    allocator: std.mem.Allocator,
    io: std.Io,
};

/// TapHold layer sink: write a `mode_change` message back to the
/// agent over the live IPC connection. Failures are logged but
/// don't propagate — the seize loop must keep running even if the
/// agent has disconnected. (D6 will detect that and reset state.)
fn layerPushSink(ctx_ptr: ?*anyopaque, layer: []const u8, entering: bool) void {
    const lctx: *LayerPushCtx = @ptrCast(@alignCast(ctx_ptr orelse return));
    const stream = lctx.stream orelse {
        log.warn("layer transition '{s}' entering={} dropped — no agent connection", .{ layer, entering });
        return;
    };

    // On exit, an empty mode name tells the agent "fall back to
    // default". Push the layer name on enter so multi-layer setups
    // can target named modes individually.
    const target: []const u8 = if (entering) layer else "";
    var wbuf: [256]u8 = undefined;
    var sw = stream.writer(lctx.io, &wbuf);
    protocol.writeMessage(&sw.interface, lctx.allocator, .{
        .type = "mode_change",
        .mode = target,
    }) catch |err| {
        log.warn("mode_change push failed: {s}", .{@errorName(err)});
        return;
    };
    sw.interface.flush() catch |err| {
        log.warn("mode_change flush failed: {s}", .{@errorName(err)});
    };
}

/// TapHold arbitration hook. Invoked from a slot's
/// `doHoldCommit` (permissive_hold / hold_on_other_key_press /
/// timer-fire). Repro: holding space (→ fn_layer, layer rule) AND
/// caps_lock (→ lctrl, permissive_hold) and tapping h would
/// occasionally land a bare ctrl-h at the OS — caps's
/// permissive_hold fires on h-up while space is still in pending
/// and pushes the modifier replay before the layer ever gets
/// pushed. Here we look for any other slot that is in pending and
/// is a layer rule, and force it to push its layer first. The
/// layer slot's buffered events are split: events that the
/// committing slot also has are dropped (its flushBuffer will
/// replay them under the modifier), and any unique prefix
/// (events that arrived before the committing slot started
/// pending) is replayed now under the layer.
fn arbitrateHoldCommit(ctx_ptr: ?*anyopaque, committing: *TapHold) void {
    const cx: *SeizeCtx = @ptrCast(@alignCast(ctx_ptr orelse return));
    const committing_buf = committing.bufferedCount();
    for (cx.slots) |*slot| {
        if (&slot.engine == committing) continue;
        if (slot.engine.state != .pending) continue;
        if (!slot.engine.isLayer()) continue;

        const layer_len = slot.engine.bufferedCount();
        const unique_prefix = if (layer_len > committing_buf) layer_len - committing_buf else 0;

        slot.engine.forceLayerEnter();
        cancelTapHoldTimer(slot);
        slot.engine.flushPrefixAndDiscardRest(unique_prefix);
    }
}

/// Sink for both real HID events and TapHold-synthesized events.
/// Aggregates the transition into KbState and posts a vhidd report.
fn emitToVhidd(ctx_ptr: ?*anyopaque, ev: TapHold.Event) void {
    const cx: *SeizeCtx = @ptrCast(@alignCast(ctx_ptr orelse return));
    if (cx.vhidd_broken or ev.usage_page != 0x07) return;
    const usage16 = std.math.cast(u16, ev.usage) orelse return;
    if (usage16 < 0x04) return;
    const changed = cx.state.applyKeyboardEvent(ev.owner, usage16, ev.pressed) catch |err| {
        handleOwnershipError(cx, err);
        return;
    };
    if (!changed) return;

    log.debug("emit: usage=0x{X:0>2} pressed={}", .{ usage16, ev.pressed });

    const held = cx.state.compactedKeys();
    const t_pre: u64 = if (comptime profile_supported) (if (cx.profile) cx.profile_timer.read() else 0) else 0;
    cx.vhidd.postKeyboardReport(cx.state.modifiers, held) catch |err| {
        handleVhiddPostError(cx, err);
        return;
    };
    if (comptime profile_supported) {
        if (cx.profile) {
            const t_post = cx.profile_timer.read();
            std.debug.print("[prof] vhidd-post t={d}us cost={d}us usage=0x{X:0>2} pressed={}\n", .{
                t_post / std.time.ns_per_us, (t_post - t_pre) / std.time.ns_per_us, usage16, ev.pressed,
            });
        }
    }
    cx.forwarded += 1;
}

fn handleOwnershipError(cx: *SeizeCtx, err: anyerror) void {
    log.err("keyboard ownership failed: {s}", .{@errorName(err)});
    if (cx.daemon) |daemon| daemon.disableCapture();
}

fn handleVhiddPostError(cx: *SeizeCtx, err: anyerror) void {
    log.warn("vhidd post failed: {s}", .{@errorName(err)});
    if (cx.daemon) |daemon| {
        if (Vhidd.isTransportError(err)) {
            daemon.markVhiddBroken();
        } else {
            daemon.disableCapture();
        }
    }
}

fn applyTapHoldTimer(slot: *EngineSlot, action: TapHold.TimerAction) void {
    switch (action) {
        .none => {},
        .cancel => cancelTapHoldTimer(slot),
        .start_in_ms => |ms| {
            cancelTapHoldTimer(slot);
            if (comptime profile_supported) {
                if (slot.seize_ctx.profile) {
                    const now_ns = slot.seize_ctx.profile_timer.read();
                    slot.profile_pending_fire_ns = now_ns + @as(u64, ms) * std.time.ns_per_ms;
                    std.debug.print("[prof] timer-sched t={d}us src=0x{X:0>2} fire-after={d}ms\n", .{
                        now_ns / std.time.ns_per_us, slot.engine.rule.src_usage, ms,
                    });
                }
            }
            slot.timer = makeTapHoldTimer(ms, slot);
            c.CFRunLoopAddTimer(c.CFRunLoopGetCurrent(), slot.timer, c.kCFRunLoopDefaultMode);
        },
    }
}

fn cancelTapHoldTimer(slot: *EngineSlot) void {
    if (slot.timer != null) {
        // Invalidate first so the run loop drops its strong ref AND
        // so the timer never fires (otherwise CFRelease alone would
        // keep the timer scheduled — the run loop still owns its own
        // retain via CFRunLoopAddTimer, and the timer would later fire
        // a stale callback that could mis-commit a hold during the
        // next tap's pending state).
        c.CFRunLoopTimerInvalidate(slot.timer);
        c.CFRelease(slot.timer);
        slot.timer = null;
    }
}

fn tapHoldTimerCallback(_: c.CFRunLoopTimerRef, info: ?*anyopaque) callconv(.c) void {
    const slot: *EngineSlot = @ptrCast(@alignCast(info orelse return));
    if (comptime profile_supported) {
        if (slot.seize_ctx.profile) {
            const now_ns = slot.seize_ctx.profile_timer.read();
            // Drift = actual fire − requested fire, in microseconds.
            // Positive means the runloop fired late; large positive on
            // the first hold after startup would be the cold-start
            // signal we're hunting.
            const now_us: i128 = @intCast(now_ns / std.time.ns_per_us);
            const want_us: i128 = @intCast(slot.profile_pending_fire_ns / std.time.ns_per_us);
            std.debug.print("[prof] timer-fire t={d}us src=0x{X:0>2} drift={d}us\n", .{
                now_ns / std.time.ns_per_us, slot.engine.rule.src_usage, now_us - want_us,
            });
        }
    }
    const action = slot.engine.timerFired();
    // The timer that just fired is now expired — drop our handle
    // before applying any new timer action so we don't try to
    // CFRelease a freed-by-runloop reference if the engine asks
    // for cancel.
    if (slot.timer != null) {
        c.CFRunLoopTimerInvalidate(slot.timer);
        c.CFRelease(slot.timer);
        slot.timer = null;
    }
    applyTapHoldTimer(slot, action);
}

fn makeTapHoldTimer(after_ms: u32, slot: *EngineSlot) c.CFRunLoopTimerRef {
    const fire_date = c.CFAbsoluteTimeGetCurrent() + @as(f64, @floatFromInt(after_ms)) / 1000.0;
    var context: c.CFRunLoopTimerContext = .{
        .version = 0,
        .info = slot,
        .retain = null,
        .release = null,
        .copyDescription = null,
    };
    return c.CFRunLoopTimerCreate(
        c.kCFAllocatorDefault,
        fire_date,
        0,
        0,
        0,
        tapHoldTimerCallback,
        &context,
    );
}

/// Where to route a translated F-row press. Indexes into the
/// non-keyboard-page states owned by SeizeCtx.
const FRowTarget = union(enum) {
    consumer: u16,
    apple_vendor_keyboard: u16,
    generic_desktop: u16,
};

/// F1..F12 → media-key translation, matches Karabiner's defaults
/// for Apple built-in keyboards (see fn_function_keys_manipulator).
/// Indexed by `usage - 0x3A`.
const f_row_translation = [12]FRowTarget{
    .{ .consumer = 0x70 }, // F1  display_brightness_decrement
    .{ .consumer = 0x6F }, // F2  display_brightness_increment
    .{ .apple_vendor_keyboard = 0x10 }, // F3  mission_control
    .{ .apple_vendor_keyboard = 0x01 }, // F4  spotlight
    .{ .consumer = 0xCF }, // F5  voice_command (dictation)
    .{ .generic_desktop = 0x9B }, // F6  do_not_disturb
    .{ .consumer = 0xB4 }, // F7  rewind
    .{ .consumer = 0xCD }, // F8  play_or_pause
    .{ .consumer = 0xB3 }, // F9  fast_forward
    .{ .consumer = 0xE2 }, // F10 mute
    .{ .consumer = 0xEA }, // F11 volume_decrement
    .{ .consumer = 0xE9 }, // F12 volume_increment
};

fn translateFRow(cx: *SeizeCtx, raw_usage16: u16, pressed: bool) void {
    const idx: usize = raw_usage16 - 0x3A;
    const target = f_row_translation[idx];
    switch (target) {
        .consumer => |u| {
            if (!cx.consumer_state.apply(u, pressed)) return;
            cx.vhidd.postConsumerReport(cx.consumer_state.compacted()) catch |err| {
                handleVhiddPostError(cx, err);
            };
        },
        .apple_vendor_keyboard => |u| {
            if (!cx.apple_keyboard_state.apply(u, pressed)) return;
            cx.vhidd.postAppleVendorKeyboardReport(cx.apple_keyboard_state.compacted()) catch |err| {
                handleVhiddPostError(cx, err);
            };
        },
        .generic_desktop => |u| {
            if (!cx.generic_desktop_state.apply(u, pressed)) return;
            cx.vhidd.postGenericDesktopReport(cx.generic_desktop_state.compacted()) catch |err| {
                handleVhiddPostError(cx, err);
            };
        },
    }
}

fn seizeInputCallback(ctx: ?*anyopaque, ev: HidSeize.Event) void {
    const cx: *SeizeCtx = @ptrCast(@alignCast(ctx orelse return));

    // First event since this (re)seize: the seize is confirmed delivering.
    // One info line per seize (not per keystroke), so a dead seize is
    // obvious in the log — a `seized device entry_id=…` with no following
    // `seize live` line means events never flowed. Also clears the
    // post-wake verifier's retry loop.
    if (!cx.input_seen) {
        cx.input_seen = true;
        log.info("seize live: first input received (page=0x{X:0>2} usage=0x{X:0>4})", .{ ev.usage_page, ev.usage });
    }

    if (comptime profile_supported) {
        if (cx.profile) {
            std.debug.print("[prof] hid-in t={d}us page=0x{X:0>2} usage=0x{X:0>4} pressed={}\n", .{
                profUs(cx), ev.usage_page, ev.usage, ev.pressed,
            });
        }
    }

    log.debug("hid event: page=0x{X:0>2} usage=0x{X:0>4} pressed={}", .{
        ev.usage_page,
        ev.usage,
        ev.pressed,
    });

    if (cx.vhidd_broken) return;

    // Forward non-keyboard pages straight through vhidd so the F-row
    // default media actions (volume, brightness, play/pause, …) keep
    // working on the seized device. These pages don't run through
    // tap-hold or the colon-form remap table — they're pass-through
    // only.
    if (ev.usage_page != 0x07) {
        cx.skipped_other_pages += 1;
        const usage16 = std.math.cast(u16, ev.usage) orelse return;
        switch (ev.usage_page) {
            0x0C => {
                if (!cx.consumer_state.apply(usage16, ev.pressed)) return;
                cx.vhidd.postConsumerReport(cx.consumer_state.compacted()) catch |err| {
                    handleVhiddPostError(cx, err);
                };
            },
            0xFF => {
                if (!cx.apple_top_case_state.apply(usage16, ev.pressed)) return;
                cx.vhidd.postAppleVendorTopCaseReport(cx.apple_top_case_state.compacted()) catch |err| {
                    handleVhiddPostError(cx, err);
                };
            },
            0xFF01 => {
                if (!cx.apple_keyboard_state.apply(usage16, ev.pressed)) return;
                cx.vhidd.postAppleVendorKeyboardReport(cx.apple_keyboard_state.compacted()) catch |err| {
                    handleVhiddPostError(cx, err);
                };
            },
            else => {}, // unknown page; ignore
        }
        return;
    }

    // Guard the truncation: HID 0x07 usages in normal use are
    // 0x04..0xE7, but the kernel emits the keys[] array element
    // itself with a sentinel usage (0xFFFFFFFF) carrying the
    // per-slot value, plus status codes 0x00..0x03 (no event /
    // ErrorRollOver / POSTFail / ErrorUndefined). None of those
    // should drive our state machine.
    const raw_usage16 = std.math.cast(u16, ev.usage) orelse return;
    if (raw_usage16 < 0x04) return;
    const raw_owner: KeyOwnership.Owner = .{
        .device_id = ev.device_id,
        .source_usage = raw_usage16,
    };

    // Seizing the keyboard silences Apple's separate F-row media path.
    // Choose literal F-key versus media once at down, preserving the
    // matching release even if Fn or the device lookup changes meanwhile.
    const fn_held = std.mem.indexOfScalar(u16, &cx.apple_top_case_state.keys, 0x03) != null;
    const want_media = if (cx.fkeys_as_standard) fn_held else !fn_held;
    const requested: KeyOwnership.InputRoutes.Route = if (cx.scoped_rules_active and !ev.device_known)
        .passthrough
    else if (raw_usage16 >= 0x3A and raw_usage16 <= 0x45 and want_media)
        .media
    else
        .keyboard;
    const input_route = (cx.physical_routes.select(raw_owner, requested, ev.pressed) catch |err| {
        handleOwnershipError(cx, err);
        return;
    }) orelse return;
    switch (input_route) {
        .passthrough => {
            const owner = (cx.physical_routes.passthrough.routeInput(raw_owner, raw_usage16, ev.pressed, false) catch |err| {
                handleOwnershipError(cx, err);
                return;
            }) orelse return;
            emitToVhidd(@ptrCast(cx), .{
                .usage_page = 0x07,
                .usage = raw_usage16,
                .pressed = ev.pressed,
                .owner = owner,
            });
            return;
        },
        .media => {
            const transition = cx.physical_routes.media.apply(raw_owner, raw_usage16, ev.pressed) catch |err| {
                handleOwnershipError(cx, err);
                return;
            };
            switch (transition) {
                .down => translateFRow(cx, raw_usage16, true),
                .up => translateFRow(cx, raw_usage16, false),
                else => {},
            }
            return;
        },
        .keyboard => {},
    }

    // Apply colon-form `.remap` rewrites BEFORE the slots see the
    // event — hidutil's UserKeyMapping doesn't reach seized devices
    // (kIOHIDOptionsTypeSeizeDevice bypasses the IOHIDLib filter
    // chain), so the grabber has to do the substitution itself.
    const usage16: u16 = blk: {
        if (raw_usage16 < cx.remap_table.len) {
            const dst = cx.remap_table[raw_usage16];
            if (dst != 0) break :blk dst;
        }
        break :blk raw_usage16;
    };

    // If this event is the source of some slot's tap-hold rule,
    // only deliver it to that slot — never to other slots. Letting
    // a foreign slot buffer a fellow source leads to double-emit
    // pathologies: user presses caps+space, caps_slot (still
    // pending) snapshots space-down into its buffer, and on caps's
    // hold-commit replays space-down to the OS, which then sees
    // space held under ctrl and autorepeats.
    //
    // The check has to be "is this any slot's source?", not "is
    // this a *currently-pending* slot's source?": at the moment
    // space-down arrives, space_slot hasn't yet transitioned to
    // pending (this event is what triggers it), so the pending-
    // state-filtered version of the check would miss this case.
    const event_is_some_slot_source = blk: for (cx.slots) |*slot| {
        if (slot.engine.rule.src_usage == usage16) break :blk true;
    } else false;

    const owner = (cx.physical_routes.keyboard.routeInput(raw_owner, usage16, ev.pressed, event_is_some_slot_source) catch |err| {
        handleOwnershipError(cx, err);
        return;
    }) orelse return;
    const taphold_event: TapHold.Event = .{
        .usage_page = 0x07,
        .usage = usage16,
        .pressed = ev.pressed,
        .owner = owner,
    };

    var any_consumed = false;
    var scoped_route: AppRuleSelector.Route = .{ .is_source = false, .scoped_source = false, .selected = null };
    if (cx.scoped_rules_active) {
        var active_app_id: ?[]const u8 = null;
        if (cx.daemon) |daemon| {
            if (daemon.activeSubscription()) |sub| active_app_id = sub.app_id;
        }
        scoped_route = AppRuleSelector.route(cx.candidates, &cx.latches, ev.device_id, ev.device_vendor, ev.device_product, usage16, ev.pressed, active_app_id);
        for (cx.slots, 0..) |*slot, index| {
            if (!AppRuleSelector.shouldFeed(cx.candidates, &cx.latches, scoped_route, ev.device_id, ev.device_vendor, ev.device_product, usage16, index, slot.engine.state != .idle)) continue;
            const result = slot.engine.feed(taphold_event);
            applyTapHoldTimer(slot, result.timer);
            if (result.disposition == .consumed) any_consumed = true;
        }
    } else {
        for (cx.slots) |*slot| {
            if (event_is_some_slot_source and slot.engine.rule.src_usage != usage16) continue;
            const result = slot.engine.feed(taphold_event);
            applyTapHoldTimer(slot, result.timer);
            if (result.disposition == .consumed) any_consumed = true;
        }
    }

    // Apple firmware caps_lock neutralization. The proper fix
    // (HIDKeyboardCapsLockDelayOverride=0 via IOHIDServiceClient or
    // IOHIDSetModifierLockState) is gated on a real Apple Developer
    // ID signature — both fail silently on self-signed binaries.
    // Fallback: read the OS-level caps_lock state via the still-open
    // CGEventSource API and, if Apple's firmware has toggled it,
    // inject a vhidd caps_lock toggle to flip it back. Visible as a
    // brief LED flash on long holds; clean otherwise.
    if (usage16 == 0x39 and cx.caps_remap_active and (!scoped_route.scoped_source or scoped_route.selected != null)) {
        if (cx.hidsystem) |*hs| hs.setCapsLockState(false); // no-op when unsigned
        const flags = c.CGEventSourceFlagsState(c.kCGEventSourceStateHIDSystemState);
        if ((flags & c.kCGEventFlagMaskAlphaShift) != 0) {
            log.info("caps_lock toggled by firmware — injecting vhidd toggle to flip off", .{});
            // Give the correction pulse its own owner so it cannot
            // release a physical or remapped Caps Lock owner.
            var pulse: TapHold.Event = .{
                .usage_page = 0x07,
                .usage = 0x39,
                .pressed = true,
                .owner = .{ .source_usage = 0x39, .role = .caps_neutralizer },
            };
            emitToVhidd(@ptrCast(cx), pulse);
            pulse.pressed = false;
            emitToVhidd(@ptrCast(cx), pulse);
        }
    }

    if (any_consumed) return;

    emitToVhidd(@ptrCast(cx), taphold_event);
}

fn matchProbe(allocator: std.mem.Allocator, match: HidSeize.Match) !void {
    const noop = struct {
        fn callback(_: ?*anyopaque, _: HidSeize.Event) void {}
    };
    const matcher = try HidSeize.init(allocator, noop.callback, null);
    defer matcher.deinit();
    try matcher.setMatches(&.{match});
    const count = matcher.previewMatchedCount();
    log.info("match-probe: {d} matching keyboard(s) for 0x{X:0>4}:0x{X:0>4} (no device opened)", .{ count, match.vendor, match.product });
}

/// Open the vhidd virtual keyboard, seize the matched physical
/// keyboard, run the CFRunLoop with everything-passes-through for
/// `duration_ms`, then release. Used to verify D3 end-to-end before
/// any rules are wired up.
fn seizeTest(
    allocator: std.mem.Allocator,
    io: std.Io,
    match: HidSeize.Match,
    duration_ms: u32,
    mode: HidSeize.Mode,
    rule: ?TapHold.Rule,
    profile: bool,
) !void {
    if (mode == .observe) {
        if (rule != null) return error.RuleNotSupportedInObserveMode;
        const noop = struct {
            fn callback(_: ?*anyopaque, _: HidSeize.Event) void {}
        };
        const observer = try HidSeize.init(allocator, noop.callback, null);
        defer observer.deinit();
        try observer.setMatches(&.{match});
        try observer.start(.observe);
        log.info("observe-only: {d} matching keyboard(s); no virtual keyboard or key reposting", .{observer.matchedCount()});
        _ = c.CFRunLoopRunInMode(c.kCFRunLoopDefaultMode, @as(f64, @floatFromInt(duration_ms)) / 1000.0, 0);
        return;
    }
    log.info("seize-test: device 0x{X:0>4}:0x{X:0>4} for {d}ms (mode={s})", .{
        match.vendor,
        match.product,
        duration_ms,
        @tagName(mode),
    });
    if (rule) |r| {
        const hold_str: []const u8 = switch (r.hold) {
            .hid_usage => "<hid_usage>",
            .layer => |n| n,
        };
        log.info(
            "  taphold rule: src=0x{X:0>2} tap=0x{X:0>2} hold={s} timeout={d}ms perm={} hokp={}",
            .{ r.src_usage, r.tap_usage, hold_str, r.timeout_ms, r.permissive_hold, r.hold_on_other_key_press },
        );
    }

    if (c.geteuid() != 0) {
        log.err("seize-test needs root (sudo)", .{});
        return error.NotPrivileged;
    }

    log.info("connecting to vhidd_server", .{});
    var vhidd = try Vhidd.Client.connect(allocator, io);
    defer vhidd.close();

    log.info("initializing virtual keyboard", .{});
    try vhidd.initializeKeyboard(.{});
    defer vhidd.sendRequest(.virtual_hid_keyboard_terminate) catch {};
    try vhidd.waitForBoolTrue(.virtual_hid_keyboard_ready, 5000);
    log.info("virtual keyboard ready", .{});

    var ctx = SeizeCtx{
        .state = .{},
        .vhidd = &vhidd,
        .hidsystem = HidSystem.init() catch |err| blk: {
            log.warn("IOHIDSystem connect failed ({s}); caps_lock force-off skipped", .{@errorName(err)});
            break :blk null;
        },
        .profile = profile,
        .profile_timer = if (comptime profile_supported)
            (if (profile) ProfileTimer.start(io) else undefined)
        else
            undefined,
    };
    defer if (ctx.hidsystem) |*h| h.deinit();

    // Single inline rule for --seize-test. The slot must outlive the
    // run loop, so we keep it on the stack and slice into it.
    var slot_storage: [1]EngineSlot = undefined;
    if (rule) |r| {
        slot_storage[0] = .{
            .seize_ctx = &ctx,
            .engine = TapHold.init(r, emitToVhidd, &ctx),
        };
        ctx.slots = slot_storage[0..1];
        if (r.src_usage == 0x39) ctx.caps_remap_active = true;
    }
    defer for (ctx.slots) |*s| cancelTapHoldTimer(s);

    var seize = try HidSeize.init(allocator, seizeInputCallback, &ctx);
    defer seize.deinit();
    try seize.setMatches(&.{match});
    try seize.start(mode);

    // Schedule a timer on the same run loop so we exit on duration.
    var timer_ctx = TimerCtx{};
    const timer = makeTimer(duration_ms, &timer_ctx);
    defer c.CFRelease(timer);
    c.CFRunLoopAddTimer(c.CFRunLoopGetCurrent(), timer, c.kCFRunLoopDefaultMode);

    log.info("seize active — typing on the seized keyboard should still work via vhidd pass-through", .{});

    // CFRunLoopRunInMode returns kCFRunLoopRunStopped when the timer
    // calls CFRunLoopStop. We loop in case of spurious wake-ups.
    while (!timer_ctx.stop) {
        const r = c.CFRunLoopRunInMode(c.kCFRunLoopDefaultMode, 60.0, 0);
        switch (r) {
            c.kCFRunLoopRunStopped, c.kCFRunLoopRunFinished => break,
            else => {},
        }
    }

    seize.stop();

    // Belt-and-braces: post an empty report to drop any virtual keys
    // we left held when the test ended (e.g. user kept the source
    // key pressed through the timeout, which committed hold but
    // never saw the corresponding source-up to emit hold-up).
    vhidd.postKeyboardReport(.{}, &.{}) catch {};

    log.info("seize-test done — events forwarded={d} other-pages-skipped={d}", .{
        ctx.forwarded,
        ctx.skipped_other_pages,
    });
}

const TimerCtx = struct {
    stop: bool = false,
};

fn timerCallback(_: c.CFRunLoopTimerRef, info: ?*anyopaque) callconv(.c) void {
    const ctx: *TimerCtx = @ptrCast(@alignCast(info orelse return));
    ctx.stop = true;
    c.CFRunLoopStop(c.CFRunLoopGetCurrent());
}

fn makeTimer(after_ms: u32, ctx: *TimerCtx) c.CFRunLoopTimerRef {
    const fire_date = c.CFAbsoluteTimeGetCurrent() + @as(f64, @floatFromInt(after_ms)) / 1000.0;
    var context: c.CFRunLoopTimerContext = .{
        .version = 0,
        .info = ctx,
        .retain = null,
        .release = null,
        .copyDescription = null,
    };
    return c.CFRunLoopTimerCreate(
        c.kCFAllocatorDefault,
        fire_date,
        0,
        0,
        0,
        timerCallback,
        &context,
    );
}

/// Parse a tap-hold rule of the form `SRC:TAP:HOLD[@TIMEOUT_MS]`.
/// Each usage may be hex (0x...) or decimal. Timeout defaults to
/// 200ms if omitted. Modifier flags (--permissive-hold etc.) are
/// applied separately by the CLI parser after this returns.
fn parseRule(s: []const u8) !TapHold.Rule {
    const at_pos = std.mem.indexOfScalar(u8, s, '@');
    const usages_part = if (at_pos) |p| s[0..p] else s;
    const timeout_part = if (at_pos) |p| s[p + 1 ..] else "";

    var it = std.mem.splitScalar(u8, usages_part, ':');
    const src_s = it.next() orelse return error.MissingSource;
    const tap_s = it.next() orelse return error.MissingTap;
    const hold_s = it.next() orelse return error.MissingHold;
    if (it.next() != null) return error.TooManyParts;

    const src = try parseHexOrDec(src_s);
    const tap = try parseHexOrDec(tap_s);
    const hold = try parseHexOrDec(hold_s);

    const timeout: u32 = if (timeout_part.len > 0) try parseHexOrDec(timeout_part) else 200;

    return .{
        .src_usage = std.math.cast(u16, src) orelse return error.SourceUsageOverflow,
        .tap_usage = std.math.cast(u16, tap) orelse return error.TapUsageOverflow,
        .hold = .{ .hid_usage = std.math.cast(u16, hold) orelse return error.HoldUsageOverflow },
        .timeout_ms = timeout,
    };
}

fn parseVendorProduct(s: []const u8) ![2]u32 {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return error.MissingColon;
    const vendor = try parseHexOrDec(s[0..colon]);
    const product = try parseHexOrDec(s[colon + 1 ..]);
    return .{ vendor, product };
}

fn parseHexOrDec(s: []const u8) !u32 {
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) {
        return std.fmt.parseInt(u32, s[2..], 16);
    }
    return std.fmt.parseInt(u32, s, 10);
}

fn printHelp() void {
    std.debug.print(
        \\skhd-grabber - system daemon for caps-class tap-hold remaps
        \\
        \\Usage: skhd-grabber [options]
        \\
        \\Options:
        \\  --socket-path <path>   Override IPC socket path
        \\                         (default: /var/run/skhd/grabber.sock)
        \\  --foreground           Run in foreground (logs to stderr)
        \\  --experimental-app-scoped-rules
        \\                         Allow app-scoped remaps on a separate --socket-path
        \\  -v, --version          Print version
        \\  -h, --help             Show this help
        \\
        \\Debug:
        \\  --vhidd-probe          Connect to vhidd_server and disconnect without
        \\                         initializing, injecting, or seizing a keyboard.
        \\  --vhidd-ready-probe    Initialize and wait for virtual-keyboard
        \\                         readiness without injecting or seizing keys.
        \\  --vhidd-post-probe     Send F24 down/up through the virtual keyboard
        \\                         without seizing the physical keyboard.
        \\  --inject-test-key      Connect to Karabiner vhidd_server, init the
        \\                         virtual keyboard, send a single 'a'
        \\                         keydown/up. Verifies the D2 injection path.
        \\  --match-probe V:P      Count matching keyboards without opening,
        \\                         seizing, or observing any device.
        \\  --seize-test V:P       Seize keyboard with vendor V product P (hex
        \\                         like 0x05AC:0x0342) and pass every keyboard
        \\                         event through vhidd unchanged. Auto-releases
        \\                         after --seize-test-duration seconds (default
        \\                         30). Verifies the D3 seize+pass-through path.
        \\  --seize-test-observe   Run --seize-test in passive observe mode
        \\                         without root, virtual HID, key reposting,
        \\                         or a tap-hold rule.
        \\  --seize-test-duration N
        \\                         Seconds before --seize-test auto-releases
        \\                         (1–60, default 30).
        \\  --rule SRC:TAP:HOLD[@TIMEOUT_MS]
        \\                         Add one tap-hold rule active during
        \\                         --seize-test. Usages are HID page-7 codes
        \\                         (e.g. 0x39 caps_lock, 0x29 escape, 0xE0
        \\                         lctrl). Timeout defaults to 200ms.
        \\  --permissive-hold      Tweak --rule's tap-hold semantics (QMK
        \\                         permissive_hold).
        \\  --hold-on-other-key-press
        \\                         Tweak --rule's tap-hold semantics (QMK
        \\                         hold_on_other_key_press).
        \\  -P, --profile          Emit one stderr line per HID-in /
        \\                         timer-sched / timer-fire / vhidd-post
        \\                         boundary, with monotonic timestamps in
        \\                         microseconds and timer drift. Use it
        \\                         to investigate cold-start lag.
        \\                         Debug + ReleaseSafe builds only;
        \\                         compiled out of ReleaseFast / Small.
        \\
        \\This daemon is normally started by launchd via
        \\  /Library/LaunchDaemons/com.jackielii.skhd.grabber.plist
        \\Install it with: skhd --install-grabber
        \\
    , .{});
}

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const linux = std.os.linux;
const posix = std.posix;

const CONTROL_PATH = "/dev/ublk-control";

const CtrlCmd = extern struct {
    dev_id: u32 = 0,
    queue_id: u16 = 0,
    len: u16 = 0,
    addr: u64 = 0,
    data: [1]u64 = .{0},
    dev_path_len: u16 = 0,
    pad: u16 = 0,
    reserved: u32 = 0,
};

const DevInfo = extern struct {
    nr_hw_queues: u16 = 0,
    queue_depth: u16 = 0,
    state: u16 = 0,
    pad0: u16 = 0,
    max_io_buf_bytes: u32 = 0,
    dev_id: u32 = 0,
    ublksrv_pid: i32 = -1,
    pad1: u32 = 0,
    flags: u64 = 0,
    ublksrv_flags: u64 = 0,
    owner_uid: u32 = 0,
    owner_gid: u32 = 0,
    reserved1: u64 = 0,
    reserved2: u64 = 0,
};

const IOC_NRBITS = 8;
const IOC_TYPEBITS = 8;
const IOC_SIZEBITS = 14;
const IOC_DIRBITS = 2;

const IOC_NRSHIFT = 0;
const IOC_TYPESHIFT = IOC_NRSHIFT + IOC_NRBITS;
const IOC_SIZESHIFT = IOC_TYPESHIFT + IOC_TYPEBITS;
const IOC_DIRSHIFT = IOC_SIZESHIFT + IOC_SIZEBITS;

const IOC_NONE: u32 = 0;
const IOC_WRITE: u32 = 1;
const IOC_READ: u32 = 2;

fn ioc(dir: u32, typ: u8, nr: u8, size: u32) u32 {
    return (dir << IOC_DIRSHIFT) |
        (@as(u32, typ) << IOC_TYPESHIFT) |
        (@as(u32, nr) << IOC_NRSHIFT) |
        (size << IOC_SIZESHIFT);
}

fn iowr(typ: u8, nr: u8, comptime T: type) u32 {
    return ioc(IOC_READ | IOC_WRITE, typ, nr, @sizeOf(T));
}

fn ior(typ: u8, nr: u8, comptime T: type) u32 {
    return ioc(IOC_READ, typ, nr, @sizeOf(T));
}

fn ublkControlIoctl(cmd: u32, comptime T: type) u32 {
    const typ: u8 = 'u';
    return iowr(typ, @intCast(cmd), T);
}

const UBLK_U_CMD_ADD_DEV: u32 = 0x04;
const UBLK_U_CMD_GET_DEV_INFO: u32 = 0x02;
const UBLK_U_CMD_DEL_DEV: u32 = 0x05;

const ADD_DEV_IOCTL = ublkControlIoctl(UBLK_U_CMD_ADD_DEV, CtrlCmd);
const GET_DEV_INFO_IOCTL = ublkControlIoctl(UBLK_U_CMD_GET_DEV_INFO, CtrlCmd);
const DEL_DEV_IOCTL = ublkControlIoctl(UBLK_U_CMD_DEL_DEV, CtrlCmd);

const USE_LIBURING = build_options.use_liburing;
const IoUring = if (USE_LIBURING) LibUring else StdIoUring;


// ============================================================================
// liburing bindings

const LibUring = if (USE_LIBURING) struct {
    const c = struct {
        extern "c" fn io_uring_queue_init_params(entries: c_uint, ring: *linux.IoUring, p: *linux.io_uring_params) c_int;
        extern "c" fn io_uring_queue_exit(ring: *linux.IoUring) void;
        extern "c" fn io_uring_get_sqe(ring: *linux.IoUring) ?*linux.io_uring_sqe;
        extern "c" fn io_uring_submit_and_wait(ring: *linux.IoUring, wait_nr: c_uint) c_int;
        extern "c" fn ublk_io_uring_peek_cqe(ring: *linux.IoUring, cqe_ptr: **linux.io_uring_cqe) c_int;
        extern "c" fn ublk_io_uring_cqe_seen(ring: *linux.IoUring, cqe: *linux.io_uring_cqe) void;
    };

    ring: *linux.IoUring,
    allocator: std.mem.Allocator,

    fn init(allocator: std.mem.Allocator, entries: u32, params: *linux.io_uring_params) !@This() {
        const ring = try allocator.create(linux.IoUring);
        errdefer allocator.destroy(ring);

        const ret = c.io_uring_queue_init_params(entries, ring, params);
        if (ret < 0) {
            allocator.destroy(ring);
            return error.InitFailed;
        }
        return .{ .ring = ring, .allocator = allocator };
    }

    fn deinit(self: *@This()) void {
        c.io_uring_queue_exit(self.ring);
        self.allocator.destroy(self.ring);
    }

    fn getSqe(self: *@This()) !*linux.io_uring_sqe {
        return c.io_uring_get_sqe(self.ring) orelse error.OutOfSQEs;
    }

    fn submitAndWait(self: *@This(), wait_nr: u32) !u32 {
        const ret = c.io_uring_submit_and_wait(self.ring, wait_nr);
        if (ret < 0) {
            const err: posix.E = @enumFromInt(-ret);
            return posix.unexpectedErrno(err);
        }
        return @intCast(ret);
    }

    fn peekCqe(self: *@This()) ?*linux.io_uring_cqe {
        var cqe_ptr: *linux.io_uring_cqe = undefined;
        const ret = c.ublk_io_uring_peek_cqe(self.ring, &cqe_ptr);
        if (ret == 0) return cqe_ptr;
        return null;
    }

    fn cqeSeen(self: *@This(), cqe: *linux.io_uring_cqe) void {
        c.ublk_io_uring_cqe_seen(self.ring, cqe);
    }
} else struct {
    dummy: void = {}, // Dummy type when not using liburing
};


// ============================================================================
// std.os.linux.IoUring wrapper

const StdIoUring = struct {
    ring: linux.IoUring,
    // Storage for CQE returned by peekCqe
    temp_cqe: ?linux.io_uring_cqe = null,

    fn init(allocator: std.mem.Allocator, entries: u32, params: *linux.io_uring_params) !StdIoUring {
        _ = allocator;
        const ring = try linux.IoUring.init_params(@intCast(entries), params);
        return .{ .ring = ring, .temp_cqe = null };
    }

    fn deinit(self: *StdIoUring) void {
        self.ring.deinit();
    }

    fn getSqe(self: *StdIoUring) !*linux.io_uring_sqe {
        return self.ring.get_sqe();
    }

    fn submitAndWait(self: *StdIoUring, wait_nr: u32) !u32 {
        return self.ring.submit_and_wait(wait_nr);
    }

    fn peekCqe(self: *StdIoUring) ?*linux.io_uring_cqe {
        // Use copy_cqes with wait_nr=0 for non-blocking peek
        const head_before = @atomicLoad(u32, self.ring.cq.head, .acquire);
        const tail_before = @atomicLoad(u32, self.ring.cq.tail, .acquire);
        std.debug.print("    [peekCqe] BEFORE copy_cqes: head={d} tail={d} ready={d}\n", .{
            head_before,
            tail_before,
            tail_before -% head_before,
        });

        var cqes: [1]linux.io_uring_cqe = undefined;
        const count = self.ring.copy_cqes(&cqes, 0) catch return null;
        if (count == 0) return null;

        const head_after = @atomicLoad(u32, self.ring.cq.head, .acquire);
        std.debug.print("    [peekCqe] AFTER copy_cqes: head={d} (advanced by {d})\n", .{
            head_after,
            head_after -% head_before,
        });
        std.debug.print("    [peekCqe] Copied CQE: user_data={d} res={d}\n", .{
            cqes[0].user_data,
            cqes[0].res,
        });

        // Store in temp_cqe and return pointer to it
        self.temp_cqe = cqes[0];
        return &self.temp_cqe.?;
    }

    fn cqeSeen(self: *StdIoUring, cqe: *linux.io_uring_cqe) void {
        _ = self;
        _ = cqe;
        // copy_cqes already advances the head, nothing to do
    }
};


fn runNopStrideTest(allocator: std.mem.Allocator, use_sqe128: bool, use_cqe32: bool) !bool {
    const flags = (if (use_sqe128) linux.IORING_SETUP_SQE128 else @as(u32, 0)) |
        (if (use_cqe32) linux.IORING_SETUP_CQE32 else @as(u32, 0));
    const mode_name = if (use_sqe128 and use_cqe32)
        "SQE128+CQE32"
    else if (use_sqe128)
        "SQE128 only"
    else if (use_cqe32)
        "CQE32 only"
    else
        "standard";

    std.debug.print("\n--- NOP Stride Test ({s}) ---\n", .{mode_name});

    if (USE_LIBURING) {
        var ring_params = std.mem.zeroInit(linux.io_uring_params, .{ .flags = flags });
        var ring = LibUring.init(allocator, 4, &ring_params) catch |err| {
            std.debug.print("io_uring init failed: {} (need kernel 5.19+)\n", .{err});
            return err;
        };
        defer ring.deinit();

        // Submit 3 NOPs
        for (0..3) |i| {
            const sqe = try ring.getSqe();
            sqe.* = std.mem.zeroInit(linux.io_uring_sqe, .{});
            sqe.opcode = .NOP;
            sqe.user_data = i;
        }

        _ = try ring.submitAndWait(3);

        // Collect completions
        var seen: [3]bool = .{ false, false, false };
        var count: u32 = 0;
        while (count < 3) {
            const cqe = ring.peekCqe() orelse break;
            std.debug.print("  cqe[{d}]: user_data={d}, res={d}\n", .{ count, cqe.user_data, cqe.res });
            if (cqe.user_data < 3) {
                seen[@intCast(cqe.user_data)] = true;
            }
            ring.cqeSeen(cqe);
            count += 1;
        }

        const all_seen = seen[0] and seen[1] and seen[2];
        if (count == 3 and all_seen) {
            std.debug.print("  PASS: {s} stride handling works correctly\n", .{mode_name});
            return true;
        } else {
            std.debug.print("  FAIL: count={d}, seen[0]={}, seen[1]={}, seen[2]={}\n", .{ count, seen[0], seen[1], seen[2] });
            return false;
        }
    } else {
        var ring = linux.IoUring.init(4, flags) catch |err| {
            std.debug.print("io_uring init failed: {} (need kernel 5.19+)\n", .{err});
            return err;
        };
        defer ring.deinit();

        // Submit 3 NOPs
        for (0..3) |i| {
            const sqe = try ring.get_sqe();
            sqe.prep_nop();
            sqe.user_data = i;
        }

        _ = try ring.submit();

        // Wait for and check completions
        var cqes: [3]linux.io_uring_cqe = undefined;
        const count = try ring.copy_cqes(&cqes, 3);

        var seen: [3]bool = .{ false, false, false };
        for (cqes[0..count], 0..) |cqe, i| {
            std.debug.print("  cqe[{d}]: user_data={d}, res={d}\n", .{ i, cqe.user_data, cqe.res });
            if (cqe.user_data < 3) {
                seen[@intCast(cqe.user_data)] = true;
            }
        }

        const all_seen = seen[0] and seen[1] and seen[2];
        if (count == 3 and all_seen) {
            std.debug.print("  PASS: {s} stride handling works correctly\n", .{mode_name});
            return true;
        } else {
            std.debug.print("  FAIL: count={d}, seen[0]={}, seen[1]={}, seen[2]={}\n", .{ count, seen[0], seen[1], seen[2] });
            return false;
        }
    }
}

fn submitUblkControlCmd(
    ring: *IoUring,
    control_fd: posix.fd_t,
    ioctl_cmd: u32,
    ctrl_cmd: *CtrlCmd,
    user_data: u64,
) !i32 {
    std.debug.print("Submitting command: ioctl=0x{x:0>8} dev_id={d} fd={d} user_data={d}\n", .{
        ioctl_cmd,
        ctrl_cmd.dev_id,
        control_fd,
        user_data,
    });

    // Get an SQE
    const sqe = try ring.getSqe();
    sqe.* = .{
        .opcode = .URING_CMD,
        .flags = 0,
        .ioprio = 0,
        .fd = control_fd,
        .off = 0,
        .addr = 0,
        .len = 0,
        .rw_flags = 0,
        .user_data = user_data,
        .buf_index = 0,
        .personality = 0,
        .splice_fd_in = 0,
        .addr3 = 0,
        .resv = 0,
    };

    sqe.off = ioctl_cmd;

    const ctrl_cmd_bytes = std.mem.asBytes(ctrl_cmd);
    const sqe_addr3_ptr: [*]u8 = @ptrCast(&sqe.addr3);
    @memcpy(sqe_addr3_ptr[0..ctrl_cmd_bytes.len], ctrl_cmd_bytes);

    std.debug.print("  Submitting SQE...\n", .{});
    _ = try ring.submitAndWait(1);
    std.debug.print("  Submitted successfully, submit_and_wait returned\n", .{});

    // Debug: check head/tail immediately after submit_and_wait
    if (USE_LIBURING) {
        // Can't easily access liburing internals from Zig
    } else {
        const head_after = @atomicLoad(u32, ring.ring.cq.head, .acquire);
        const tail_after = @atomicLoad(u32, ring.ring.cq.tail, .acquire);
        std.debug.print("  After submit_and_wait: head={d} tail={d}\n", .{ head_after, tail_after });
    }

    // Peek for completion
    std.debug.print("  Peeking for CQE...\n", .{});
    const cqe_ptr = ring.peekCqe() orelse {
        std.debug.print("  ERROR: No CQE available!\n", .{});
        return error.NoCQE;
    };

    std.debug.print("  CQE: res={d} user_data={d} (expected={d})\n", .{
        cqe_ptr.res,
        cqe_ptr.user_data,
        user_data,
    });

    // Check user_data matches
    if (cqe_ptr.user_data != user_data) {
        std.debug.print("  ERROR: CQE user_data mismatch! Got {d}, expected {d}\n", .{
            cqe_ptr.user_data,
            user_data,
        });
        ring.cqeSeen(cqe_ptr);
        return error.UserDataMismatch;
    }

    const result = cqe_ptr.res;
    const err_code = cqe_ptr.err();
    ring.cqeSeen(cqe_ptr);

    if (err_code != .SUCCESS) {
        std.debug.print("  ERROR: CQE error: {s}\n", .{@tagName(err_code)});
        return error.CommandFailed;
    }

    return result;
}

fn checkForPhantomCqes(ring: *IoUring) u32 {
    var count: u32 = 0;
    while (count < 100) {
        const cqe = ring.peekCqe() orelse break;
        count += 1;
        std.debug.print("  PHANTOM CQE #{d}: res={d} user_data={d}\n", .{
            count,
            cqe.res,
            cqe.user_data,
        });
        ring.cqeSeen(cqe);
    }
    return count;
}

fn runUblkPhantomCqeTest(allocator: std.mem.Allocator, use_cqe32: bool) !bool {
    const impl_name = comptime if (USE_LIBURING) "liburing" else "std.os.linux.IoUring";
    const mode_name = if (use_cqe32) "SQE128+CQE32" else "SQE128 only";

    std.debug.print("\n", .{});
    std.debug.print("=========================================================\n", .{});
    std.debug.print("UBLK Phantom CQE Test ({s}, {s})\n", .{ impl_name, mode_name });
    std.debug.print("=========================================================\n", .{});

    // Open control device
    std.debug.print("Opening {s}...\n", .{CONTROL_PATH});
    const control_fd = posix.open(
        CONTROL_PATH,
        .{ .ACCMODE = .RDWR },
        0,
    ) catch |err| {
        std.debug.print("  Cannot open {s}: {s}\n", .{ CONTROL_PATH, @errorName(err) });
        std.debug.print("  (Requires root and ublk kernel module)\n", .{});
        return err;
    };
    defer posix.close(control_fd);
    std.debug.print("  fd={d}\n\n", .{control_fd});

    // Initialize io_uring
    const flags = linux.IORING_SETUP_SQE128 |
        linux.IORING_SETUP_CQSIZE |
        if (use_cqe32) linux.IORING_SETUP_CQE32 else @as(u32, 0);

    std.debug.print("Initializing io_uring (32 entries, {s})...\n", .{mode_name});
    var ring_params = std.mem.zeroInit(linux.io_uring_params, .{
        .flags = flags,
        .cq_entries = 32,
    });
    var ring = try IoUring.init(allocator, 32, &ring_params);
    defer ring.deinit();
    std.debug.print("  Initialized successfully\n\n", .{});

    // Check for phantom CQEs before any operations
    std.debug.print("Checking for phantom CQEs before any operations...\n", .{});
    const phantom_before = checkForPhantomCqes(&ring);
    std.debug.print("  Found {d} phantom CQEs\n\n", .{phantom_before});

    // Prepare ADD_DEV command
    std.debug.print("Preparing ADD_DEV command...\n", .{});
    var ctrl_cmd = std.mem.zeroes(CtrlCmd);
    ctrl_cmd.dev_id = @bitCast(@as(i32, -1)); // Auto-assign
    ctrl_cmd.queue_id = 0xFFFF;

    var dev_info = std.mem.zeroes(DevInfo);
    dev_info.dev_id = ctrl_cmd.dev_id;
    dev_info.nr_hw_queues = 1;
    dev_info.queue_depth = 64;
    dev_info.max_io_buf_bytes = 512 * 1024;
    dev_info.flags = 0x6042; // Typical ublk flags

    ctrl_cmd.addr = @intFromPtr(&dev_info);
    ctrl_cmd.len = @sizeOf(DevInfo);

    std.debug.print("  dev_id={d} nr_hw_queues={d} queue_depth={d}\n\n", .{
        ctrl_cmd.dev_id,
        dev_info.nr_hw_queues,
        dev_info.queue_depth,
    });

    // Submit ADD_DEV
    std.debug.print("=== SUBMITTING ADD_DEV ===\n", .{});
    const add_result = try submitUblkControlCmd(
        &ring,
        control_fd,
        ADD_DEV_IOCTL,
        &ctrl_cmd,
        1000,
    );
    std.debug.print("  ADD_DEV result: {d}\n", .{add_result});
    std.debug.print("  Assigned dev_id: {d}\n\n", .{dev_info.dev_id});

    const dev_id = dev_info.dev_id;

    // *** THIS IS WHERE THE BUG MANIFESTS ***
    std.debug.print("=== CHECKING FOR PHANTOM CQEs AFTER ADD_DEV ===\n", .{});
    const phantom_after_add = checkForPhantomCqes(&ring);
    std.debug.print("  Found {d} phantom CQEs after ADD_DEV\n\n", .{phantom_after_add});

    // Try GET_DEV_INFO
    std.debug.print("=== SUBMITTING GET_DEV_INFO ===\n", .{});
    var get_ctrl_cmd = std.mem.zeroes(CtrlCmd);
    get_ctrl_cmd.dev_id = dev_id;
    get_ctrl_cmd.queue_id = 0xFFFF;

    var get_dev_info = std.mem.zeroes(DevInfo);
    get_ctrl_cmd.addr = @intFromPtr(&get_dev_info);
    get_ctrl_cmd.len = @sizeOf(DevInfo);

    const get_result = submitUblkControlCmd(
        &ring,
        control_fd,
        GET_DEV_INFO_IOCTL,
        &get_ctrl_cmd,
        2000,
    ) catch |err| {
        std.debug.print("  GET_DEV_INFO FAILED: {s}\n", .{@errorName(err)});
        std.debug.print("  This is the symptom of the bug!\n\n", .{});

        // Cleanup before returning
        var del_ctrl_cmd = std.mem.zeroes(CtrlCmd);
        del_ctrl_cmd.dev_id = dev_id;
        del_ctrl_cmd.queue_id = 0xFFFF;
        _ = submitUblkControlCmd(&ring, control_fd, DEL_DEV_IOCTL, &del_ctrl_cmd, 3000) catch {};

        return false;
    };
    std.debug.print("  GET_DEV_INFO result: {d}\n", .{get_result});
    std.debug.print("  Device state: {d}\n\n", .{get_dev_info.state});

    // Final phantom check
    std.debug.print("=== FINAL PHANTOM CQE CHECK ===\n", .{});
    const phantom_final = checkForPhantomCqes(&ring);
    std.debug.print("  Found {d} phantom CQEs\n\n", .{phantom_final});

    // Cleanup - delete device
    std.debug.print("Cleaning up: deleting device {d}...\n", .{dev_id});
    var del_ctrl_cmd = std.mem.zeroes(CtrlCmd);
    del_ctrl_cmd.dev_id = dev_id;
    del_ctrl_cmd.queue_id = 0xFFFF;

    _ = try submitUblkControlCmd(
        &ring,
        control_fd,
        DEL_DEV_IOCTL,
        &del_ctrl_cmd,
        3000,
    );
    std.debug.print("  Device deleted\n\n", .{});

    // Summary
    const passed = phantom_before == 0 and phantom_after_add == 0 and phantom_final == 0;
    std.debug.print("Phantom CQEs: before={d}, after_add={d}, final={d} => {s}\n", .{
        phantom_before,
        phantom_after_add,
        phantom_final,
        if (passed) "PASS" else "FAIL",
    });

    return passed;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const impl_name = comptime if (USE_LIBURING) "liburing" else "std.os.linux.IoUring";

    std.debug.print("\n", .{});
    std.debug.print("=========================================================\n", .{});
    std.debug.print("io_uring SQE128/CQE32 Bug Reproduction Tests\n", .{});
    std.debug.print("Implementation: {s}\n", .{impl_name});
    std.debug.print("=========================================================\n", .{});

    var all_passed = true;
    var tests_run: u32 = 0;
    var tests_passed: u32 = 0;

    // NOP stride tests - all 4 combinations
    const nop_configs = [_]struct { sqe128: bool, cqe32: bool }{
        .{ .sqe128 = false, .cqe32 = false }, // standard
        .{ .sqe128 = false, .cqe32 = true }, // CQE32 only
        .{ .sqe128 = true, .cqe32 = false }, // SQE128 only
        .{ .sqe128 = true, .cqe32 = true }, // SQE128+CQE32
    };

    for (nop_configs) |cfg| {
        tests_run += 1;
        const passed = runNopStrideTest(allocator, cfg.sqe128, cfg.cqe32) catch false;
        if (passed) tests_passed += 1 else all_passed = false;
    }

    // UBLK phantom CQE tests (SQE128 required for ublk, test with/without CQE32)
    const ublk_cqe32_modes = [_]bool{ false, true };

    for (ublk_cqe32_modes) |use_cqe32| {
        tests_run += 1;
        const passed = runUblkPhantomCqeTest(allocator, use_cqe32) catch |err| blk: {
            if (err == error.AccessDenied) {
                std.debug.print("  (Skipped - need root)\n", .{});
                tests_run -= 1; // Don't count skipped tests
                break :blk true;
            }
            break :blk false;
        };
        if (passed) tests_passed += 1 else all_passed = false;
    }

    // Final summary
    std.debug.print("\n", .{});
    std.debug.print("=========================================================\n", .{});
    std.debug.print("FINAL SUMMARY\n", .{});
    std.debug.print("=========================================================\n", .{});
    std.debug.print("Tests passed: {d}/{d}\n", .{ tests_passed, tests_run });

    if (all_passed) {
        std.debug.print("\nALL TESTS PASSED\n", .{});
    } else {
        std.debug.print("\nSOME TESTS FAILED - Bug detected!\n", .{});
        return error.TestFailed;
    }
}

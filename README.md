This demonstrates a state corruption bug in Zig's `std.os.linux.IoUring` when
using SQE128 or CQE32 modes (larger submission/completion queue entries).

## The Bug

When io_uring is initialized with `IORING_SETUP_SQE128` or `IORING_SETUP_CQE32`
flags, Zig's `std.os.linux.IoUring` uses incorrect stride values when iterating
the queues, causing:

1. Phantom CQEs appear in the completion queue after operations
2. Wrong CQEs are returned (user_data doesn't match submitted operations)
3. Subsequent commands fail because they receive completions from wrong operations

The bug manifests in two test scenarios:
- **NOP stride test**: Simple NOP operations with SQE128/CQE32 modes
- **UBLK phantom CQE test**: Real-world ublk device operations (requires SQE128)


### Build

```bash
zig build
```

This creates two executables:
- `zig-out/bin/test-liburing` - Uses liburing (works correctly)
- `zig-out/bin/test-std` - Uses std.os.linux.IoUring (shows the bug)

### Run Both Tests

```bash
./test.sh
```

Or run individually:

### Run with liburing (correct behavior)

```bash
sudo ./zig-out/bin/test-liburing
```

Expected output:
```
Tests passed: 6/6

ALL TESTS PASSED
```

### Run with std.os.linux.IoUring (bug reproduction)

```bash
sudo ./zig-out/bin/test-std
```

Expected output:
```
Tests passed: X/6

SOME TESTS FAILED - Bug detected!
```

The tests cover 4 NOP stride configurations (standard, CQE32-only, SQE128-only,
SQE128+CQE32) plus 2 UBLK phantom CQE tests (with/without CQE32).

You can also use the build commands directly:

```bash
sudo zig build run-liburing
sudo zig build run-std
```

## What The Code Does

### NOP Stride Tests
Tests all 4 combinations of SQE128/CQE32 modes with simple NOP operations:
1. Standard (neither SQE128 nor CQE32)
2. CQE32 only
3. SQE128 only
4. SQE128 + CQE32

Each test submits 3 NOPs and verifies all 3 completions are received correctly.

### UBLK Phantom CQE Tests
1. Opens `/dev/ublk-control`
2. Initializes io_uring with SQE128 (required for ublk), with/without CQE32
3. Checks for phantom CQEs (should be 0)
4. Submits an ADD_DEV command via URING_CMD
5. **Checks for phantom CQEs again** - with std lib, finds unexpected CQEs
6. Submits GET_DEV_INFO
   - With liburing: succeeds (correct CQE with matching user_data)
   - With std lib: fails (phantom CQE with wrong user_data)

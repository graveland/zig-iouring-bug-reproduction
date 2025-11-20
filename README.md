This demonstrates a state corruption bug in Zig's `std.os.linux.IoUring` where
phantom CQEs (completion queue entries) appear after a ublk ADD_DEV operation,
and subsequent commands fail because they receive the wrong CQE.

## The Bug

After submitting a ublk ADD_DEV command via io_uring using 
std.os.linux.IoUring, the io_uring state becomes corrupted:

1. Phantom CQEs appear in the completion queue
2. Subsequent commands (like GET_DEV_INFO) receive these phantom CQEs instead of the actual completion for their operation
3. The `user_data` field doesn't match, indicating the CQE is from the wrong operation
4. Commands timeout or fail because they never receive their actual completion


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
SUCCESS: No phantom CQEs detected.
```

### Run with std.os.linux.IoUring (bug reproduction)

```bash
sudo ./zig-out/bin/test-std
```

Expected output:
```
BUG DETECTED: Phantom CQEs found!
   This indicates io_uring state corruption.
```

You can also use the build commands directly:

```bash
sudo zig build run-liburing
sudo zig build run-std
```

## What The Code Does

1. Opens `/dev/ublk-control`
2. Initializes an io_uring with SQE128 (128-byte SQE entries, required for ublk)
3. Checks for phantom CQEs (should be 0)
4. Submits an ADD_DEV command via URING_CMD
5. **Checks for phantom CQEs again** - with std lib, finds unexpected CQEs
6. Tries to submit GET_DEV_INFO
   - With liburing: succeeds (gets correct CQE with matching user_data)
   - With std lib: fails (gets phantom CQE with wrong user_data)

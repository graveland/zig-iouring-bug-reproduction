#!/bin/bash
set -e

ZIG="${ZIG:-zig}"

echo "=================================================="
echo "Building test executables..."
echo "=================================================="
"${ZIG}" build

echo ""
echo "=================================================="
echo "Testing with liburing (expected: SUCCESS)"
echo "=================================================="
sudo ./zig-out/bin/test-liburing || echo "FAILED with exit code $?"

echo ""
echo ""
echo "=================================================="
echo "Testing with std.os.linux.IoUring (expected: BUG)"
echo "=================================================="
sudo ./zig-out/bin/test-std || echo "FAILED with exit code $?"

echo ""
echo "=================================================="
echo "Test complete!"
echo "=================================================="

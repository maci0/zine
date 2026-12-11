//! Atomic claim counter for the fuzz worker pool.
//!
//! `runWorker` in `../fuzz_main.zig` hands targets out one at a time
//! through this counter, so a worker that finishes a fast target takes
//! the next one instead of waiting behind the slowest. Split out so the
//! claim protocol has a test that runs under `zig build test`: the
//! driver itself needs the `fuzz_options` build option, which only the
//! fuzz executable carries.

const std = @import("std");

/// Monotonic claim counter: each `claim` returns the next index exactly
/// once across every worker, and indices at or past `total` mean the
/// pool is drained.
pub const ClaimCounter = struct {
    next: std.atomic.Value(usize) = .init(0),

    pub fn init() ClaimCounter {
        return .{};
    }

    /// Hand out the next job index, or null once every index is taken.
    pub fn claim(self: *ClaimCounter, total: usize) ?usize {
        const index = self.next.fetchAdd(1, .monotonic);
        if (index >= total) return null;
        return index;
    }
};

test "pool claim: every index claimed exactly once across workers and batch sizes" {
    // The pool's contract: for every batch size and worker count, the
    // claimed indices are exactly 0..total-1, each once. A claim that
    // repeated or skipped an index would run a target twice or never.
    const BatchSizes = [_]usize{ 0, 1, 2, 3, 7, 16, 21 };
    for (BatchSizes) |total| {
        for ([_]usize{ 1, 2, 4, 8 }) |workers| {
            var counter = ClaimCounter.init();
            const claimed = try std.testing.allocator.alloc(usize, total);
            defer std.testing.allocator.free(claimed);
            @memset(claimed, std.math.maxInt(usize));

            const Ctx = struct {
                counter: *ClaimCounter,
                total: usize,
                claimed: []usize,
                count: *std.atomic.Value(usize),
                fn run(ctx: *@This()) void {
                    while (ctx.counter.claim(ctx.total)) |index| {
                        const slot = ctx.count.fetchAdd(1, .monotonic);
                        ctx.claimed[slot] = index;
                    }
                }
            };
            const count = std.atomic.Value(usize).init(0);
            var ctxs: [8]Ctx = undefined;
            var threads: [8]std.Thread = undefined;
            var spawned: usize = 0;
            for (0..workers) |w| {
                ctxs[w] = .{ .counter = &counter, .total = total, .claimed = claimed, .count = @constCast(&count) };
                threads[w] = try std.Thread.spawn(.{}, Ctx.run, .{&ctxs[w]});
                spawned += 1;
            }
            for (threads[0..spawned]) |*thread| thread.join();

            try std.testing.expectEqual(total, count.load(.monotonic));
            // Sorted claims must be exactly 0..total-1: any repeat or
            // skip breaks the sequence.
            std.mem.sort(usize, claimed, {}, std.sort.asc(usize));
            for (claimed, 0..) |index, expected| {
                try std.testing.expectEqual(expected, index);
            }
        }
    }
}

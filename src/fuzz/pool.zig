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
///
/// `runWorker` keeps claiming until it sees null, so a worker that
/// overshoots `total` keeps returning null: claim only ever runs ahead
/// of `total` by at most one per worker that polls past the end. A
/// second batch over the same counter needs a fresh counter (see
/// `resetForNextBatch`); reusing one batch's counter without resetting
/// would hand every later claim the drained reply.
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

    /// Restart the counter for a following batch over the same workers.
    /// Call only when no worker is claiming (after every worker has
    /// finished the previous batch); claiming concurrently with the
    /// reset is the race the batch-barrier note in `runWorker` warns
    /// about, and no ordering here makes that safe.
    pub fn resetForNextBatch(self: *ClaimCounter) void {
        self.next.store(0, .monotonic);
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

test "pool claim: reused counter claims every index exactly once in the next batch" {
    // A pool that runs batch after batch over one counter must reset
    // between batches: without the reset every claim in batch 2 still
    // reads past its total and returns null, so the batch silently
    // runs nothing. Pin both directions: batch 1 claims each index
    // once, batch 2 (same counter, after reset) claims each index
    // once again, and a claim with no reset in between stays drained.
    const total = 7;
    const workers = 4;
    var counter = ClaimCounter.init();
    var claimed: [total]usize = @splat(std.math.maxInt(usize));
    var count = std.atomic.Value(usize).init(0);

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

    const run_batch = struct {
        fn f(counter_arg: *ClaimCounter, claimed_arg: []usize, count_arg: *std.atomic.Value(usize)) !void {
            var ctxs: [workers]Ctx = undefined;
            var threads: [workers]std.Thread = undefined;
            for (0..workers) |w| {
                ctxs[w] = .{ .counter = counter_arg, .total = total, .claimed = claimed_arg, .count = count_arg };
                threads[w] = try std.Thread.spawn(.{}, Ctx.run, .{&ctxs[w]});
            }
            for (&threads) |*thread| thread.join();
        }
    }.f;

    try run_batch(&counter, &claimed, &count);
    try std.testing.expectEqual(@as(usize, total), count.load(.monotonic));
    std.mem.sort(usize, &claimed, {}, std.sort.asc(usize));
    for (claimed, 0..) |index, expected| {
        try std.testing.expectEqual(expected, index);
    }

    // No reset: the counter is drained, so the next batch's first
    // claim is null (a worker polling in batch 2 without the reset
    // would run no job at all).
    try std.testing.expectEqual(@as(?usize, null), counter.claim(total));

    // Reset only after every worker joined batch 1: batch 2 over the
    // same counter then claims each index exactly once again.
    counter.resetForNextBatch();
    @memset(&claimed, std.math.maxInt(usize));
    count.store(0, .monotonic);
    try run_batch(&counter, &claimed, &count);
    try std.testing.expectEqual(@as(usize, total), count.load(.monotonic));
    std.mem.sort(usize, &claimed, {}, std.sort.asc(usize));
    for (claimed, 0..) |index, expected| {
        try std.testing.expectEqual(expected, index);
    }
}

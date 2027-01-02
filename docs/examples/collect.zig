const std = @import("std");
const Io = std.Io;
const metrics = @import("metrics");

const Writer = metrics.prometheus.Writer;
const Error = Io.Writer.Error;

const Histogram = metrics.histogram.Fixed(metrics.counter.Local(u64), &.{ 10, 100 });

const Worker = struct {
    requests: metrics.counter.Local(u64) = .zero,
    latency: Histogram = .zero,
};

const worker_requests_metric: metrics.prometheus.Metric = .{
    .name = "worker_requests_total",
    .kind = .counter,
    .help = "Requests across workers.",
};

const worker_latency_metric: metrics.prometheus.Metric = .{
    .name = "worker_latency_seconds",
    .kind = .histogram,
    .help = "Observed worker latency.",
};

fn collectWorkers(w: *Writer, workers: []const Worker) Error!void {
    var requests: u64 = 0;
    var latency: Histogram.Snapshot = .zero;
    for (workers) |*worker| {
        requests +%= worker.requests.get();
        var snap: Histogram.Snapshot = undefined;
        worker.latency.snapshot(&snap);
        latency.merge(&snap);
    }

    const family = try w.writeFamily(worker_requests_metric);
    try family.write(.{}, requests);
    try w.writeHistogram(
        worker_latency_metric,
        .{},
        Histogram.limits,
        &latency.buckets,
        latency.total,
        latency.observed,
    );
}

const Role = enum(u2) { reader, writer };

const Tenant = struct {
    id: u8,
    name: []const u8,
};

const Key = struct {
    tenant: *const Tenant,
    role: Role,
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u32 {
        const tenant: u32 = @intCast(key.tenant.id);
        const role: u32 = @intCast(@backingInt(key.role));
        return (tenant << 8) | role;
    }

    pub fn eql(_: KeyContext, a: Key, b: Key, _: usize) bool {
        return a.tenant == b.tenant and a.role == b.role;
    }
};

const Value = struct {
    requests: metrics.counter.Local(u64) = .zero,
    latency: Histogram = .zero,
};

const KeyMap = std.array_hash_map.Custom(Key, Value, KeyContext, false);

const keyed_requests_metric: metrics.prometheus.Metric = .{
    .name = "tenant_requests_total",
    .kind = .counter,
    .help = "Requests by tenant and role.",
};

const keyed_latency_metric: metrics.prometheus.Metric = .{
    .name = "tenant_latency_seconds",
    .kind = .histogram,
    .help = "Latency by tenant and role.",
};

const RequestFamily = metrics.prometheus.FamilyWriter(keyed_requests_metric);
const LatencyFamily = metrics.prometheus.FamilyWriter(keyed_latency_metric);

const Labels = struct { tenant: []const u8, role: []const u8 };

fn labels(key: *const Key) Labels {
    return .{ .tenant = key.tenant.name, .role = @tagName(key.role) };
}

fn writeRequests(
    family: RequestFamily,
    _: *Writer,
    key: *const Key,
    value: *const Value,
) Error!void {
    try family.write(labels(key), value.requests.get());
}

fn writeLatency(
    family: LatencyFamily,
    _: *Writer,
    key: *const Key,
    value: *const Value,
) Error!void {
    try family.writeHistogramSeries(
        labels(key),
        Histogram.limits,
        value.latency.counts(),
        value.latency.total.get(),
        value.latency.observed.get(),
    );
}

fn collectKeyed(w: *Writer, map: *const KeyMap) Error!void {
    const view = map.*;
    const requests = try w.writeFamily(keyed_requests_metric);
    var entries = view.iterator();
    while (entries.next()) |entry| {
        try writeRequests(requests, w, entry.key_ptr, entry.value_ptr);
    }
    const latency = try w.writeFamily(keyed_latency_metric);
    entries = view.iterator();
    while (entries.next()) |entry| {
        try writeLatency(latency, w, entry.key_ptr, entry.value_ptr);
    }
}

const HookContext = union(enum) {
    workers: []const Worker,
    entries: *const KeyMap,
};

const Hook = struct {
    context: HookContext,
    run: *const fn (HookContext, *Writer) Error!void,
};

fn collectWorkersHook(context: HookContext, w: *Writer) Error!void {
    return collectWorkers(w, context.workers);
}

fn collectKeyedHook(context: HookContext, w: *Writer) Error!void {
    return collectKeyed(w, context.entries);
}

fn collectAll(w: *Writer, hooks: []const Hook) Error!void {
    for (hooks) |hook| try hook.run(hook.context, w);
}

test "two collectors write one document through ordinary calls and a hook list" {
    const gpa = std.testing.allocator;
    var workers: [2]Worker = .{ .{}, .{} };
    workers[0].requests.add(3);
    workers[0].latency.observe(5);
    workers[0].latency.observe(50);
    workers[1].requests.add(4);
    workers[1].latency.observe(20);
    workers[1].latency.observe(100);
    workers[1].latency.observe(200);

    const tenants = [_]Tenant{
        .{ .id = 0, .name = "alpha" },
        .{ .id = 1, .name = "beta" },
    };
    var map: KeyMap = .empty;
    defer map.deinit(gpa);
    const alpha_reader = (try map.getOrPutValue(
        gpa,
        .{ .tenant = &tenants[0], .role = .reader },
        .{},
    )).value_ptr;
    alpha_reader.requests.add(2);
    alpha_reader.latency.observe(5);
    alpha_reader.latency.observe(50);
    const alpha_writer = (try map.getOrPutValue(
        gpa,
        .{ .tenant = &tenants[0], .role = .writer },
        .{},
    )).value_ptr;
    alpha_writer.requests.add(1);
    alpha_writer.latency.observe(100);
    const beta_reader = (try map.getOrPutValue(
        gpa,
        .{ .tenant = &tenants[1], .role = .reader },
        .{},
    )).value_ptr;
    beta_reader.requests.add(7);
    beta_reader.latency.observe(20);
    beta_reader.latency.observe(200);

    var plain_buffer: [4096]u8 = undefined;
    var plain_out: Io.Writer = .fixed(&plain_buffer);
    var plain_writer: Writer = .init(&plain_out);
    try collectWorkers(&plain_writer, workers[0..]);
    try collectKeyed(&plain_writer, &map);

    var hook_buffer: [4096]u8 = undefined;
    var hook_out: Io.Writer = .fixed(&hook_buffer);
    var hook_writer: Writer = .init(&hook_out);
    const hooks = [_]Hook{
        .{ .context = .{ .workers = workers[0..] }, .run = collectWorkersHook },
        .{ .context = .{ .entries = &map }, .run = collectKeyedHook },
    };
    try collectAll(&hook_writer, &hooks);

    const expected =
        \\# HELP worker_requests_total Requests across workers.
        \\# TYPE worker_requests_total counter
        \\worker_requests_total 7
        \\# HELP worker_latency_seconds Observed worker latency.
        \\# TYPE worker_latency_seconds histogram
        \\worker_latency_seconds_bucket{le="10"} 1
        \\worker_latency_seconds_bucket{le="100"} 4
        \\worker_latency_seconds_bucket{le="+Inf"} 5
        \\worker_latency_seconds_sum 375
        \\worker_latency_seconds_count 5
        \\# HELP tenant_requests_total Requests by tenant and role.
        \\# TYPE tenant_requests_total counter
        \\tenant_requests_total{tenant="alpha",role="reader"} 2
        \\tenant_requests_total{tenant="alpha",role="writer"} 1
        \\tenant_requests_total{tenant="beta",role="reader"} 7
        \\# HELP tenant_latency_seconds Latency by tenant and role.
        \\# TYPE tenant_latency_seconds histogram
        \\tenant_latency_seconds_bucket{tenant="alpha",role="reader",le="10"} 1
        \\tenant_latency_seconds_bucket{tenant="alpha",role="reader",le="100"} 2
        \\tenant_latency_seconds_bucket{tenant="alpha",role="reader",le="+Inf"} 2
        \\tenant_latency_seconds_sum{tenant="alpha",role="reader"} 55
        \\tenant_latency_seconds_count{tenant="alpha",role="reader"} 2
        \\tenant_latency_seconds_bucket{tenant="alpha",role="writer",le="10"} 0
        \\tenant_latency_seconds_bucket{tenant="alpha",role="writer",le="100"} 1
        \\tenant_latency_seconds_bucket{tenant="alpha",role="writer",le="+Inf"} 1
        \\tenant_latency_seconds_sum{tenant="alpha",role="writer"} 100
        \\tenant_latency_seconds_count{tenant="alpha",role="writer"} 1
        \\tenant_latency_seconds_bucket{tenant="beta",role="reader",le="10"} 0
        \\tenant_latency_seconds_bucket{tenant="beta",role="reader",le="100"} 1
        \\tenant_latency_seconds_bucket{tenant="beta",role="reader",le="+Inf"} 2
        \\tenant_latency_seconds_sum{tenant="beta",role="reader"} 220
        \\tenant_latency_seconds_count{tenant="beta",role="reader"} 2
        \\
    ;
    try std.testing.expectEqualStrings(expected, plain_out.buffered());
    try std.testing.expectEqualStrings(expected, hook_out.buffered());
}

test "the map context keeps colliding interned keys apart by pointer" {
    const gpa = std.testing.allocator;
    var map: KeyMap = .empty;
    defer map.deinit(gpa);

    var alpha: Tenant = .{ .id = 1, .name = "alpha" };
    var alias: Tenant = .{ .id = 1, .name = "alpha" };
    const first_key: Key = .{ .tenant = &alpha, .role = .reader };
    const second_key: Key = .{ .tenant = &alias, .role = .reader };

    const first = try map.getOrPutValue(gpa, first_key, .{});
    first.value_ptr.requests.add(3);
    const second = try map.getOrPutValue(gpa, second_key, .{});
    second.value_ptr.requests.add(5);

    try std.testing.expectEqual(@as(usize, 2), map.count());
    try std.testing.expectEqual(@as(u64, 3), map.getPtr(first_key).?.requests.get());
    try std.testing.expectEqual(@as(u64, 5), map.getPtr(second_key).?.requests.get());
}

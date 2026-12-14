//! The Prometheus text exposition format.

const writer = @import("writer.zig");

pub const FamilyWriter = writer.FamilyWriter;
pub const Kind = writer.Kind;
pub const Metric = writer.Metric;
pub const Writer = writer.Writer;

test {
    _ = writer;
}

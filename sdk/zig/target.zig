//! What Wraith and its plugins are built for.

const std = @import("std");

const x86 = std.Target.x86;

/// x86-64-v3's features, for 32-bit code too. Haswell and Zen were the first with them.
const features = x86.featureSet(&.{ .sse3, .ssse3, .sse4_1, .sse4_2, .popcnt, .crc32, .avx, .avx2, .f16c, .fma, .bmi, .bmi2, .lzcnt, .movbe });

/// Windows on `arch`.
pub fn target(b: *std.Build, arch: std.Target.Cpu.Arch) std.Build.ResolvedTarget {
    return with(b, .{ .cpu_arch = arch, .os_tag = .windows });
}

/// Adds those features unless `query` names a CPU, and GNU unless it names an ABI.
pub fn with(b: *std.Build, query: std.Target.Query) std.Build.ResolvedTarget {
    var q = query;
    const arch = q.cpu_arch orelse return b.resolveTargetQuery(q);
    if (q.os_tag == .windows and q.abi == null) q.abi = .gnu;
    if (arch.isX86() and q.cpu_model == .determined_by_arch_os) q.cpu_features_add.addFeatureSet(features);
    return b.resolveTargetQuery(q);
}

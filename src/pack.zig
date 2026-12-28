//! `chonk pack` (direction.md §5, §7 step 5): read a ZON config describing
//! variants + payload binaries, validate everything the stub will later
//! trust, and concatenate stub + payloads + conditions + entry table +
//! footer into one executable fat binary. All wire bytes come from
//! format.zig — the single source of truth shared with the stub.
//!
//! Output layout:
//!
//!   [ stub ][ pad→page ][ payload_0 ][ pad ][ payload_1 ] ...
//!   [ Condition blob ][ Name blob ][ VariantEntry[0..N] ][ Footer ]
//!                                                          ↑ table_offset
//!
//! File mode writes the same records with no payload bytes: the shim
//! carries the variant table and the payloads are separate files beside it
//! (`<shim>.d/<variant name>`), so dispatch can be a plain `execve` of a
//! path instead of a memfd + `execveat`.
//!
//! The packer is arch-blind: it stamps the footer's `machine` from the
//! stub's own ELF header and refuses payloads whose machines disagree.

const std = @import("std");
const assert = std.debug.assert;
const elf = std.elf;
const Wyhash = std.hash.Wyhash;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;
const zon = std.zon;

const cli = @import("cli");

const format = @import("format.zig");
const stdio = @import("stdio.zig");
const stderr = stdio.err;
const stdout = stdio.out;

/// Not a format rule — a refusal to concatenate something absurd.
const max_file_size: u64 = 1 << 30;

// ---------------------------------------------------------------------------
// Config schema — what chonk.zon parses into.
// ---------------------------------------------------------------------------

/// Where the payloads live: embedded in the output or beside it. Re-exported
/// for the build API, which picks the stub artifact by mode.
pub const Mode = format.Mode;

/// The parsed config file.
pub const Config = struct {
    variants: []const Variant,
};

pub const Variant = struct {
    /// Display name — pure metadata, never on the wire, never read by the
    /// stub. Defaults to the payload basename; duplicates among EXPLICIT
    /// names are rejected (derived ones may collide legally: two variants
    /// pointing at the same payload with different conditions is the OR
    /// pattern).
    name: ?[]const u8 = null,
    /// Payload binary path, relative to the config file's directory.
    binary: []const u8,
    /// Conditions ANDed together. First variant in file order whose
    /// conditions all pass wins. THE VARIANT WITH NO MATCH IS THE
    /// FALLBACK — exactly one such variant per config.
    match: []const Match = &.{},
};

pub const Match = struct {
    /// Kernel hwcap bit that must be set. Implies its source; excludes
    /// the raw fields below.
    bit: ?Bit = null,
    /// Raw form: `(source & mask) == expected`. All three fields required;
    /// excludes `bit`.
    source: ?format.Source = null,
    mask: ?u64 = null,
    expected: ?u64 = null,
    /// x86_64 form: the CPUID leaf/subleaf/register/bit that must be set.
    /// Excludes everything above.
    cpuid: ?Cpuid = null,
};

/// One CPUID feature-present test (x86_64).
pub const Cpuid = struct {
    /// CPUID leaf (EAX input).
    leaf: u32,
    /// CPUID subleaf (ECX input), where the leaf uses one.
    subleaf: u32 = 0,
    /// Which output register carries the bit.
    register: Register,
    /// The bit, 0-31, that must be set.
    bit: u5,

    pub const Register = enum(u8) { eax, ebx, ecx, edx };
};

/// Renders `config` as the ZON text `chonk pack` reads.
///
/// The build-system integration copies the payloads into one generated
/// directory with this file beside them and hands the pair to the CLI, so
/// the field names have one definition — here, next to the types they name —
/// and the writer cannot drift from the parser.
pub fn configZon(arena: Allocator, config: Config) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.print(arena, ".{{ .variants = .{{\n", .{}) catch @panic("OOM");
    for (config.variants) |v| {
        out.print(arena, "    .{{ .binary = {q}", .{v.binary}) catch @panic("OOM");
        if (v.name) |name| out.print(arena, ", .name = {q}", .{name}) catch @panic("OOM");
        if (v.match.len > 0) {
            out.print(arena, ", .match = .{{", .{}) catch @panic("OOM");
            for (v.match) |m| writeMatch(arena, &out, m);
            out.print(arena, " }}", .{}) catch @panic("OOM");
        }
        out.print(arena, " }},\n", .{}) catch @panic("OOM");
    }
    out.print(arena, "}} }}\n", .{}) catch @panic("OOM");
    return out.toOwnedSlice(arena) catch @panic("OOM");
}

/// One condition, in the raw form the parser validates: a missing mask or
/// expected value is a build-script bug, not a value to paper over with 0.
fn writeMatch(arena: Allocator, out: *std.ArrayList(u8), m: Match) void {
    if (m.bit) |bit| {
        out.print(arena, " .{{ .bit = .{t} }},", .{bit}) catch @panic("OOM");
    } else if (m.cpuid) |c| {
        out.print(
            arena,
            " .{{ .cpuid = .{{ .leaf = {d}, .subleaf = {d}, .register = .{t}, .bit = {d} }} }},",
            .{ c.leaf, c.subleaf, c.register, c.bit },
        ) catch @panic("OOM");
    } else if (m.source) |source| {
        out.print(
            arena,
            " .{{ .source = .{t}, .mask = {d}, .expected = {d} }},",
            .{
                source,
                m.mask orelse @panic("chonk: raw match without a mask"),
                m.expected orelse @panic("chonk: raw match without an expected value"),
            },
        ) catch @panic("OOM");
    } else {
        @panic("chonk: match with no condition");
    }
}

/// One x86_64 vocabulary entry: the Zig target feature and the CPUID
/// location that advertises it. The CPUID locations are hand-pinned from
/// the x86-64 psABI / Intel SDM — Zig carries no CPUID table, so comptime
/// cannot derive them. What comptime DOES enforce: every feature appears
/// exactly once, so inference (build) and display (inspect) read one table.
pub const X86Entry = struct {
    feature: std.Target.x86.Feature,
    cpuid: Cpuid,
};

/// The one x86_64 table: every CPUID-advertised feature Zig names. The
/// first block is the psABI levels (x86-64 v2/v3/v4); the rest are the
/// extensions a model such as sapphirerapids or znver4 enables. Locations
/// follow the Intel SDM / AMD APM and match the detector in baskingspot/arch.
pub const x86_table = [_]X86Entry{
    // CPUID.1H:ECX
    .{ .feature = .sse3, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 0 } },
    .{ .feature = .pclmul, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 1 } },
    .{ .feature = .ssse3, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 9 } },
    .{ .feature = .fma, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 12 } },
    .{ .feature = .cx16, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 13 } },
    .{ .feature = .sse4_1, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 19 } },
    .{ .feature = .sse4_2, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 20 } },
    .{ .feature = .movbe, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 22 } },
    .{ .feature = .popcnt, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 23 } },
    .{ .feature = .aes, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 25 } },
    .{ .feature = .xsave, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 26 } },
    .{ .feature = .avx, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 28 } },
    .{ .feature = .f16c, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 29 } },
    .{ .feature = .rdrnd, .cpuid = .{ .leaf = 1, .register = .ecx, .bit = 30 } },
    // CPUID.7H.0H:EBX
    .{ .feature = .fsgsbase, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 0 } },
    .{ .feature = .bmi, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 3 } },
    .{ .feature = .avx2, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 5 } },
    .{ .feature = .bmi2, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 8 } },
    .{ .feature = .rtm, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 11 } },
    .{ .feature = .avx512f, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 16 } },
    .{ .feature = .avx512dq, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 17 } },
    .{ .feature = .rdseed, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 18 } },
    .{ .feature = .adx, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 19 } },
    .{ .feature = .avx512ifma, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 21 } },
    .{ .feature = .clflushopt, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 23 } },
    .{ .feature = .clwb, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 24 } },
    .{ .feature = .avx512cd, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 28 } },
    .{ .feature = .sha, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 29 } },
    .{ .feature = .avx512bw, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 30 } },
    .{ .feature = .avx512vl, .cpuid = .{ .leaf = 7, .register = .ebx, .bit = 31 } },
    // CPUID.7H.0H:ECX
    .{ .feature = .avx512vbmi, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 1 } },
    .{ .feature = .pku, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 4 } },
    .{ .feature = .waitpkg, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 5 } },
    .{ .feature = .avx512vbmi2, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 6 } },
    .{ .feature = .shstk, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 7 } },
    .{ .feature = .gfni, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 8 } },
    .{ .feature = .vaes, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 9 } },
    .{ .feature = .vpclmulqdq, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 10 } },
    .{ .feature = .avx512vnni, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 11 } },
    .{ .feature = .avx512bitalg, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 12 } },
    .{ .feature = .avx512vpopcntdq, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 14 } },
    .{ .feature = .rdpid, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 22 } },
    .{ .feature = .kl, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 23 } },
    .{ .feature = .cldemote, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 25 } },
    .{ .feature = .movdiri, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 27 } },
    .{ .feature = .movdir64b, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 28 } },
    .{ .feature = .enqcmd, .cpuid = .{ .leaf = 7, .register = .ecx, .bit = 29 } },
    // CPUID.7H.0H:EDX
    .{ .feature = .uintr, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 5 } },
    .{ .feature = .avx512vp2intersect, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 8 } },
    .{ .feature = .serialize, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 14 } },
    .{ .feature = .tsxldtrk, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 16 } },
    .{ .feature = .pconfig, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 18 } },
    .{ .feature = .amx_bf16, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 22 } },
    .{ .feature = .avx512fp16, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 23 } },
    .{ .feature = .amx_tile, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 24 } },
    .{ .feature = .amx_int8, .cpuid = .{ .leaf = 7, .register = .edx, .bit = 25 } },
    // CPUID.7H.1H:EAX
    .{ .feature = .sha512, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 0 } },
    .{ .feature = .sm3, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 1 } },
    .{ .feature = .sm4, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 2 } },
    .{ .feature = .raoint, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 3 } },
    .{ .feature = .avxvnni, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 4 } },
    .{ .feature = .avx512bf16, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 5 } },
    .{ .feature = .cmpccxadd, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 7 } },
    .{ .feature = .amx_fp16, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 21 } },
    .{ .feature = .hreset, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 22 } },
    .{ .feature = .avxifma, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .eax, .bit = 23 } },
    // CPUID.7H.1H:EDX
    .{ .feature = .avxvnniint8, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 4 } },
    .{ .feature = .avxneconvert, .cpuid = .{
        .leaf = 7,
        .subleaf = 1,
        .register = .edx,
        .bit = 5,
    } },
    .{ .feature = .amx_complex, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 8 } },
    .{ .feature = .avxvnniint16, .cpuid = .{
        .leaf = 7,
        .subleaf = 1,
        .register = .edx,
        .bit = 10,
    } },
    .{ .feature = .prefetchi, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 14 } },
    .{ .feature = .usermsr, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 15 } },
    // CPUID.7H.1H:EDX[21] (APX_F) enables every APX tag. Inference adds
    // one condition for the shared bit.
    .{ .feature = .egpr, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    .{ .feature = .push2pop2, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    .{ .feature = .ppx, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    .{ .feature = .ndd, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    .{ .feature = .ccmp, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    .{ .feature = .nf, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    .{ .feature = .cf, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    .{ .feature = .zu, .cpuid = .{ .leaf = 7, .subleaf = 1, .register = .edx, .bit = 21 } },
    // CPUID.80000001H:ECX
    .{ .feature = .sahf, .cpuid = .{ .leaf = 0x8000_0001, .register = .ecx, .bit = 0 } },
    .{ .feature = .lzcnt, .cpuid = .{ .leaf = 0x8000_0001, .register = .ecx, .bit = 5 } },
    .{ .feature = .sse4a, .cpuid = .{ .leaf = 0x8000_0001, .register = .ecx, .bit = 6 } },
    .{ .feature = .prfchw, .cpuid = .{ .leaf = 0x8000_0001, .register = .ecx, .bit = 8 } },
    .{ .feature = .xop, .cpuid = .{ .leaf = 0x8000_0001, .register = .ecx, .bit = 11 } },
    .{ .feature = .fma4, .cpuid = .{ .leaf = 0x8000_0001, .register = .ecx, .bit = 16 } },
    .{ .feature = .tbm, .cpuid = .{ .leaf = 0x8000_0001, .register = .ecx, .bit = 21 } },
    // CPUID.80000008H:EBX
    .{ .feature = .clzero, .cpuid = .{ .leaf = 0x8000_0008, .register = .ebx, .bit = 0 } },
    .{ .feature = .rdpru, .cpuid = .{ .leaf = 0x8000_0008, .register = .ebx, .bit = 4 } },
    .{ .feature = .wbnoinvd, .cpuid = .{ .leaf = 0x8000_0008, .register = .ebx, .bit = 9 } },
    // CPUID.0DH.1H:EAX
    .{ .feature = .xsaveopt, .cpuid = .{ .leaf = 0xD, .subleaf = 1, .register = .eax, .bit = 0 } },
    .{ .feature = .xsavec, .cpuid = .{ .leaf = 0xD, .subleaf = 1, .register = .eax, .bit = 1 } },
    .{ .feature = .xsaves, .cpuid = .{ .leaf = 0xD, .subleaf = 1, .register = .eax, .bit = 3 } },
    // CPUID.14H.0H:EBX
    .{ .feature = .ptwrite, .cpuid = .{ .leaf = 0x14, .register = .ebx, .bit = 4 } },
    // CPUID.19H.0H:EBX
    .{ .feature = .widekl, .cpuid = .{ .leaf = 0x19, .register = .ebx, .bit = 2 } },
};

comptime {
    @setEvalBranchQuota(100_000);
    for (x86_table, 0..) |a, i| {
        for (x86_table[i + 1 ..]) |b| {
            assert(a.feature != b.feature);
        }
    }
}

// ---------------------------------------------------------------------------
// Bit vocabulary — the only place chonk knows what "sve2" means.
// ---------------------------------------------------------------------------

/// Kernel hwcap bits the config accepts, pinned from
/// arch/arm64/include/uapi/asm/hwcap.h (torvalds master, 2026-09-27). A
/// name implies its source — that is the whole reason named bits exist:
/// the config never says "hwcap2", the enum does.
/// The aarch64 vocabulary enum — one tag per kernel hwcap bit chonk
/// knows. The wire positions and Zig feature mappings live in
/// `aarch64_table`, one entry per tag, checked at comptime.
pub const Bit = enum {
    // The base HWCAP word: the pre-SVE tiers and the v8.x feature bits.
    asimd,
    aes,
    pmull,
    sha1,
    sha2,
    crc32,
    atomics,
    fphp,
    asimdhp,
    asimdrdm,
    jscvt,
    fcma,
    lrcpc,
    dcpop,
    sha3,
    sm3,
    sm4,
    asimddp,
    sha512,
    sve,
    asimdfhm,
    dit,
    ilrcpc,
    flagm,
    ssbs,
    sb,
    paca,
    pacg,
    gcs,
    cmpbr,
    fprcvt,
    svebfscale,
    sve2p2,
    sme2p2,

    // The SVE era: the HWCAP2 word plus SVE itself.
    sve2,
    sveaes,
    svepmull,
    svebitperm,
    svesha3,
    svesm4,
    rng,
    bti,
    mte,
    svei8mm,
    svebf16,
    i8mm,
    bf16,
    sme,
    wfxt,
    cssc,
    sve2p1,
    sme2,
    sme2p1,
    mops,
    hbc,
    sveb16b16,
    rcpc3,
    lse128,
    lut,
    faminmax,
};

/// One aarch64 vocabulary entry: the kernel wire form AND the Zig target
/// feature that implies it, where Zig has one. The kernel bit positions are
/// hand-pinned from arch/arm64/include/uapi/asm/hwcap.h (torvalds master,
/// 2026-09-27) — Zig carries no kernel hwcap table, so comptime cannot
/// derive them. What comptime DOES enforce: every Bit tag has exactly one
/// entry here, so `spec`, inference, and display all read one table and
/// cannot drift apart.
pub const Aarch64Entry = struct {
    bit: Bit,
    source: format.Source,
    mask: u64,
    /// The Zig aarch64 feature that implies the bit. Null = explicit-only
    /// (Zig has no target feature for pmull, sha1, fcma, dcpop, sm3,
    /// sha512, svepmull, svei8mm, svebf16). `asimd` is in the arch
    /// baseline, so it never distinguishes anything in inference.
    feature: ?std.Target.aarch64.Feature,
};

/// The one aarch64 table: kernel wire positions from the UAPI header,
/// Zig feature names verified against std.Target.aarch64.
pub const aarch64_table = [_]Aarch64Entry{
    .{ .bit = .asimd, .source = .hwcap, .mask = 1 << 1, .feature = .neon },
    .{ .bit = .aes, .source = .hwcap, .mask = 1 << 3, .feature = .aes },
    .{ .bit = .pmull, .source = .hwcap, .mask = 1 << 4, .feature = null },
    .{ .bit = .sha1, .source = .hwcap, .mask = 1 << 5, .feature = null },
    .{ .bit = .sha2, .source = .hwcap, .mask = 1 << 6, .feature = .sha2 },
    .{ .bit = .crc32, .source = .hwcap, .mask = 1 << 7, .feature = .crc },
    .{ .bit = .atomics, .source = .hwcap, .mask = 1 << 8, .feature = .lse },
    // Zig names FEAT_FP16 as one feature; the kernel splits scalar and
    // vector into two hwcap bits, so both conditions are required.
    .{ .bit = .fphp, .source = .hwcap, .mask = 1 << 9, .feature = .fullfp16 },
    .{ .bit = .asimdhp, .source = .hwcap, .mask = 1 << 10, .feature = .fullfp16 },
    .{ .bit = .asimdrdm, .source = .hwcap, .mask = 1 << 12, .feature = .rdm },
    .{ .bit = .jscvt, .source = .hwcap, .mask = 1 << 13, .feature = .jsconv },
    .{ .bit = .fcma, .source = .hwcap, .mask = 1 << 14, .feature = null },
    .{ .bit = .lrcpc, .source = .hwcap, .mask = 1 << 15, .feature = .rcpc },
    .{ .bit = .dcpop, .source = .hwcap, .mask = 1 << 16, .feature = null },
    .{ .bit = .sha3, .source = .hwcap, .mask = 1 << 17, .feature = .sha3 },
    .{ .bit = .sm3, .source = .hwcap, .mask = 1 << 18, .feature = null },
    .{ .bit = .sm4, .source = .hwcap, .mask = 1 << 19, .feature = .sm4 },
    .{ .bit = .asimddp, .source = .hwcap, .mask = 1 << 20, .feature = .dotprod },
    .{ .bit = .sha512, .source = .hwcap, .mask = 1 << 21, .feature = null },
    .{ .bit = .sve, .source = .hwcap, .mask = 1 << 22, .feature = .sve },
    .{ .bit = .asimdfhm, .source = .hwcap, .mask = 1 << 23, .feature = .fp16fml },
    .{ .bit = .dit, .source = .hwcap, .mask = 1 << 24, .feature = .dit },
    .{ .bit = .ilrcpc, .source = .hwcap, .mask = 1 << 26, .feature = .rcpc_immo },
    .{ .bit = .flagm, .source = .hwcap, .mask = 1 << 27, .feature = .flagm },
    // SSBS is a PSTATE/speculation property and MTE is an opt-in memory
    // tagging extension; neither changes ordinary codegen, and virtualized
    // hosts hide them. Requiring them would dump a V3 host to generic, so
    // they stay vocabulary-only: add an explicit match if a payload uses
    // them.
    .{ .bit = .ssbs, .source = .hwcap, .mask = 1 << 28, .feature = null },
    .{ .bit = .sb, .source = .hwcap, .mask = 1 << 29, .feature = .sb },
    .{ .bit = .paca, .source = .hwcap, .mask = 1 << 30, .feature = .pauth },
    .{ .bit = .pacg, .source = .hwcap, .mask = 1 << 31, .feature = .pauth },
    .{ .bit = .gcs, .source = .hwcap, .mask = 1 << 32, .feature = .gcs },
    .{ .bit = .cmpbr, .source = .hwcap, .mask = 1 << 33, .feature = .cmpbr },
    .{ .bit = .fprcvt, .source = .hwcap, .mask = 1 << 34, .feature = .fprcvt },
    .{ .bit = .svebfscale, .source = .hwcap, .mask = 1 << 40, .feature = .sve_bfscale },
    .{ .bit = .sve2p2, .source = .hwcap, .mask = 1 << 41, .feature = .sve2p2 },
    .{ .bit = .sme2p2, .source = .hwcap, .mask = 1 << 42, .feature = .sme2p2 },

    .{ .bit = .sve2, .source = .hwcap2, .mask = 1 << 1, .feature = .sve2 },
    // Map the SVE2-era bits to the base SVE feature tags. Zig's sve2_aes,
    // sve2_bitperm, sve2_sha3, and sve2_sm4 are shorthands that depend on
    // the sve_* tags; a model that enables only the base tag would
    // otherwise infer no condition.
    .{ .bit = .sveaes, .source = .hwcap2, .mask = 1 << 2, .feature = .sve_aes },
    .{ .bit = .svepmull, .source = .hwcap2, .mask = 1 << 3, .feature = null },
    .{ .bit = .svebitperm, .source = .hwcap2, .mask = 1 << 4, .feature = .sve_bitperm },
    .{ .bit = .svesha3, .source = .hwcap2, .mask = 1 << 5, .feature = .sve_sha3 },
    .{ .bit = .svesm4, .source = .hwcap2, .mask = 1 << 6, .feature = .sve_sm4 },
    .{ .bit = .svei8mm, .source = .hwcap2, .mask = 1 << 9, .feature = null },
    .{ .bit = .svebf16, .source = .hwcap2, .mask = 1 << 12, .feature = null },
    .{ .bit = .i8mm, .source = .hwcap2, .mask = 1 << 13, .feature = .i8mm },
    .{ .bit = .bf16, .source = .hwcap2, .mask = 1 << 14, .feature = .bf16 },
    .{ .bit = .rng, .source = .hwcap2, .mask = 1 << 16, .feature = .rand },
    .{ .bit = .bti, .source = .hwcap2, .mask = 1 << 17, .feature = .bti },
    .{ .bit = .mte, .source = .hwcap2, .mask = 1 << 18, .feature = null },
    .{ .bit = .sme, .source = .hwcap2, .mask = 1 << 23, .feature = .sme },
    .{ .bit = .wfxt, .source = .hwcap2, .mask = 1 << 31, .feature = .wfxt },
    .{ .bit = .cssc, .source = .hwcap2, .mask = 1 << 34, .feature = .cssc },
    .{ .bit = .sve2p1, .source = .hwcap2, .mask = 1 << 36, .feature = .sve2p1 },
    .{ .bit = .sme2, .source = .hwcap2, .mask = 1 << 37, .feature = .sme2 },
    .{ .bit = .sme2p1, .source = .hwcap2, .mask = 1 << 38, .feature = .sme2p1 },
    .{ .bit = .mops, .source = .hwcap2, .mask = 1 << 43, .feature = .mops },
    .{ .bit = .hbc, .source = .hwcap2, .mask = 1 << 44, .feature = .hbc },
    .{ .bit = .sveb16b16, .source = .hwcap2, .mask = 1 << 45, .feature = .sve_b16b16 },
    .{ .bit = .rcpc3, .source = .hwcap2, .mask = 1 << 46, .feature = .rcpc3 },
    .{ .bit = .lse128, .source = .hwcap2, .mask = 1 << 47, .feature = .lse128 },
    .{ .bit = .lut, .source = .hwcap2, .mask = 1 << 49, .feature = .lut },
    .{ .bit = .faminmax, .source = .hwcap2, .mask = 1 << 50, .feature = .faminmax },
};

comptime {
    // Every Bit tag: exactly one table entry.
    @setEvalBranchQuota(100_000);
    assert(aarch64_table.len == std.enums.values(Bit).len);
    for (aarch64_table, 0..) |a, i| {
        for (aarch64_table[i + 1 ..]) |b| {
            assert(a.bit != b.bit);
        }
    }
}

/// The table entry for one bit. Comptime-unique (checked above).
pub fn bitEntry(bit: Bit) Aarch64Entry {
    inline for (aarch64_table) |e| {
        if (e.bit == bit) return e;
    }
    unreachable;
}

/// The wire form: which source word, which bit.
pub fn spec(bit: Bit) struct { source: format.Source, mask: u64 } {
    const e = bitEntry(bit);
    return .{ .source = e.source, .mask = e.mask };
}

/// An MIDR_EL1 part-number match — the tiebreak for same-hwcap silicon
/// (Neoverse V3 advertises the same HWCAP/HWCAP2 as V2 on many hosts, but
/// the part number is exact: V1 0xd40, N1 0xd0c, V2 0xd4f, V3 0xd84,
/// Cortex-A72 0xd08). Matches implementer (bits 31-24) and part number
/// (bits 15-4); variant/revision are masked out, the architecture field
/// (always 0xf on aarch64) is included. Verify part numbers from the
/// silicon's TRM or a live `mrs` dump before adding a tier.
pub fn midrPart(implementer: u8, part: u12) Match {
    return .{
        .source = .midr,
        .mask = 0xFF0F_FFF0,
        .expected = (@as(u64, implementer) << 24) | (0xF << 16) | (@as(u64, part) << 4),
    };
}

// ---------------------------------------------------------------------------
// run — the `chonk pack <stub> <config.zon> <output>` subcommand.
// ---------------------------------------------------------------------------

const pack_usage = "usage: chonk pack [--files] [--no-copy] <stub> <config.zon> <output>\n";

const pack_help = pack_usage ++
    \\  stub        chonk stub for the target architecture
    \\  config.zon  variant and payload config
    \\  output      path for the fat binary; with --files, the shim
    \\  --files     write a file-mode shim: the payloads stay separate files
    \\              and resolve beside the shim as <output>.d/<variant name>
    \\  --no-copy   with --files: write only the shim, not the payload copies
    \\
;

const Paths = struct {
    stub: []const u8,
    config: []const u8,
    out: []const u8,
    mode: Mode = .embedded,
    copy_payloads: bool = true,
};

/// `chonk pack [--files] <stub> <config.zon> <output>` — the human door. The
/// build system calls `packAll` in-process as a module instead. args is the
/// cursor positioned after the subcommand word; stdio is initialized by the
/// front door.
pub fn run(io: Io, arena: Allocator, args: *cli.Args) !u8 {
    const cwd = Io.Dir.cwd();

    const paths = (try parsePaths(args)) orelse return 0;

    // Parse the config. ZON errors print with line:column from diag.
    const config_bytes = try readFile(io, arena, cwd, paths.config);
    const source = try arena.allocSentinel(u8, config_bytes.len, 0);
    @memcpy(source, config_bytes);
    var diag: zon.parse.Diagnostics = undefined;
    const config = zon.parse.fromSlice(Config, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &diag,
    }) catch |err| {
        if (err == error.ParseZon) {
            stderr.print("chonk: {f}\n", .{diag.fmt(paths.config)});
        }
        return error.Config;
    };

    // Payload paths are relative to the config's own directory.
    const config_dir: Io.Dir = if (Io.Dir.path.dirname(paths.config)) |dir_name|
        try cwd.openDir(io, dir_name, .{})
    else
        cwd;

    return packAll(
        io,
        arena,
        cwd,
        config_dir,
        paths.out,
        paths.stub,
        config,
        paths.mode,
        paths.copy_payloads,
    );
}

/// Read the three fixed positionals and the switches. `-h`/`--help` prints
/// and returns null; every other error prints the usage and fails with
/// `error.Usage`.
fn parsePaths(args: *cli.Args) !?Paths {
    var paths: [3][]const u8 = undefined;
    var count: usize = 0;
    var mode: Mode = .embedded;
    var copy_payloads = true;

    while (args.next()) |tok| switch (tok) {
        .positional => |path| {
            if (count == paths.len) {
                stderr.print("chonk: unexpected argument '{s}'\n", .{path});
                stderr.writeAll(pack_usage);
                return error.Usage;
            }
            paths[count] = path;
            count += 1;
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                stdout.writeAll(pack_help);
                return null;
            }
            if (opt.isSwitch("files", null)) {
                mode = .files;
                continue;
            }
            if (opt.isSwitch("no-copy", null)) {
                copy_payloads = false;
                continue;
            }
            stderr.print("chonk: unknown option '{f}'\n", .{opt});
            stderr.writeAll(pack_usage);
            return error.Usage;
        },
    };

    if (mode == .embedded and !copy_payloads) {
        stderr.writeAll("chonk: --no-copy applies only to --files\n");
        stderr.writeAll(pack_usage);
        return error.Usage;
    }
    if (count != paths.len) {
        stderr.writeAll(pack_usage);
        return error.Usage;
    }
    return .{
        .stub = paths[0],
        .config = paths[1],
        .out = paths[2],
        .mode = mode,
        .copy_payloads = copy_payloads,
    };
}

/// The shared tail of both pack forms: read + check the stub, validate the
/// config, load + compile variants, write the output, report.
pub fn packAll(
    io: Io,
    arena: Allocator,
    cwd: Io.Dir,
    config_dir: Io.Dir,
    out_path: []const u8,
    stub_path: []const u8,
    config: Config,
    mode: Mode,
    copy_payloads: bool,
) !u8 {
    const stub = try readFile(io, arena, cwd, stub_path);
    const stub_machine = (try elfCheck(stub_path, stub)).machine;

    try validateConfig(config);
    const named = try normalizeConfig(arena, config);
    try validateNames(named, mode);
    const loaded = try loadVariants(io, arena, config_dir, named, stub_machine);

    const lay = try writeOutput(
        io,
        arena,
        cwd,
        config_dir,
        out_path,
        stub,
        stub_machine,
        mode,
        loaded,
        copy_payloads,
    );

    if (mode == .files) {
        stdout.print("linked: {d} variants, shim {d} bytes{s}\n", .{
            loaded.len,
            lay.size,
            if (copy_payloads) " with payloads beside it" else "",
        });
    } else {
        var unique_count: usize = 0;
        for (loaded) |v| unique_count = @max(unique_count, v.payload_index + 1);
        stdout.print("packed: {d} variants ({d} unique payload(s)), total {d}\n", .{
            loaded.len, unique_count, lay.size,
        });
    }
    for (loaded, 0..) |v, i| {
        const suffix: []const u8 = if (v.cfg.match.len == 0) ", fallback" else "";
        switch (mode) {
            .embedded => {
                const offset = lay.payload_offsets[v.payload_index];
                var shared = false;
                for (loaded[0..i]) |prev| {
                    if (prev.payload_index == v.payload_index) shared = true;
                }
                stdout.print(
                    "  {s}: payload @ {d} ({d} byte(s), {d} condition(s){s}{s})\n",
                    .{
                        v.cfg.name,
                        offset,
                        v.payload.size,
                        v.conditions.len,
                        suffix,
                        if (shared) ", shared" else "",
                    },
                );
            },
            .files => if (copy_payloads) stdout.print(
                "  {s}.d/{s}: {d} byte(s), {d} condition(s){s}\n",
                .{
                    Io.Dir.path.basename(out_path),
                    v.cfg.name,
                    v.payload.size,
                    v.conditions.len,
                    suffix,
                },
            ) else stdout.print(
                "  {s}: {d} byte(s), {d} condition(s){s}\n",
                .{ v.cfg.name, v.payload.size, v.conditions.len, suffix },
            ),
        }
    }
    return 0;
}

/// Config-level checks that need no filesystem: variant count, exactly one
/// default, unique names.
fn validateConfig(config: Config) !void {
    if (config.variants.len == 0) return configFail("config has no variants", .{});
    var fallback_count: usize = 0;
    for (config.variants) |v| {
        if (v.match.len == 0) fallback_count += 1;
    }
    if (fallback_count != 1) {
        return configFail(
            "exactly one variant must have no match (the fallback) — found {d}",
            .{fallback_count},
        );
    }
    for (config.variants, 0..) |a, i| {
        for (config.variants[i + 1 ..]) |b| {
            if (a.name != null and b.name != null and mem.eql(u8, a.name.?, b.name.?)) {
                return configFail("duplicate variant name '{s}'", .{a.name.?});
            }
        }
    }
}

/// Variant after normalization — the display name is guaranteed.
const NamedVariant = struct {
    name: []const u8,
    binary: []const u8,
    match: []const Match,
};

/// Fill optional names with derived ones — the payload basename. Display
/// only in embedded mode; a file name in file mode.
fn normalizeConfig(arena: Allocator, config: Config) Allocator.Error![]NamedVariant {
    const variants = try arena.alloc(NamedVariant, config.variants.len);
    for (config.variants, 0..) |v, i| {
        variants[i] = .{
            .name = v.name orelse Io.Dir.path.basename(v.binary),
            .binary = v.binary,
            .match = v.match,
        };
    }
    return variants;
}

/// The shim accepts nothing longer; keep the wire and the stack buffer in
/// agreement.
pub const max_name_len = format.max_name_len;

/// Names are display metadata in embedded mode, but in file mode they are
/// path components the shim appends to `<shim>.d/`. Reject anything that is
/// not a safe single file name there — a config is not allowed to point
/// dispatch at an arbitrary path.
fn validateNames(variants: []const NamedVariant, mode: Mode) !void {
    for (variants) |v| {
        if (v.name.len == 0) {
            return configFail("variant '{s}' has an empty name", .{v.binary});
        }
        if (v.name.len > max_name_len) {
            return configFail("variant name '{s}' exceeds {d} bytes", .{ v.name, max_name_len });
        }
        if (mode == .embedded) continue;
        for (v.name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') {
                return configFail(
                    "variant name '{s}': in file mode the name is a file name " ++
                        "— use only letters, digits, '.', '_', '-'",
                    .{v.name},
                );
            }
        }
        if (mem.eql(u8, v.name, ".") or mem.eql(u8, v.name, "..")) {
            return configFail("variant name '{s}' is a path component", .{v.name});
        }
    }
    if (mode == .files) {
        for (variants, 0..) |a, i| {
            for (variants[i + 1 ..]) |b| {
                if (mem.eql(u8, a.name, b.name)) {
                    return configFail(
                        "duplicate variant name '{s}': in file mode names are file names",
                        .{a.name},
                    );
                }
            }
        }
    }
}

/// One validated variant: config + payload bytes + compiled conditions.
/// `payload_index` indexes the unique-payload list — variants with
/// identical payload bytes share a slot and a `payload_offset` in the fat
/// binary (a size optimization; dispatch is unchanged).
/// A payload file by reference — never resident. `digest` is the
/// streaming Wyhash of the load-time bytes; the copy pass re-hashes and
/// verifies it, so a payload that changed between dedup and write fails
/// the pack instead of shipping unverified bytes.
const PayloadRef = struct {
    /// As written in the config — resolved against `config_dir`.
    path: []const u8,
    size: u64,
    digest: u64,
};

const LoadedVariant = struct {
    cfg: NamedVariant,
    payload: PayloadRef,
    payload_index: usize,
    conditions: []const format.Condition,
};

/// The ELF header is 64 bytes; elfCheck needs none past e_entry (offset
/// 24 + 8). Positioned read, no residency.
const header_len = 64;

fn loadVariants(
    io: Io,
    arena: Allocator,
    config_dir: Io.Dir,
    variants: []const NamedVariant,
    stub_machine: u16,
) ![]LoadedVariant {
    const loaded = try arena.alloc(LoadedVariant, variants.len);
    var unique_payloads: std.ArrayList(PayloadRef) = .empty;
    for (variants, 0..) |v, i| {
        var file = config_dir.openFile(io, v.binary, .{}) catch |err| {
            logFail(v.binary, "open", err);
            return err;
        };
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > max_file_size) {
            logFail(v.binary, "size", error.FileTooBig);
            return error.FileTooBig;
        }

        var header: [header_len]u8 = @splat(0);
        _ = try file.readPositionalAll(io, &header, 0);
        const header_slice = header[0..@intCast(@min(@as(u64, header_len), stat.size))];
        const ident = try elfCheck(v.binary, header_slice);
        if (ident.machine != stub_machine) {
            return configFail("{s}: machine mismatch with stub", .{v.binary});
        }
        if (!ident.is_program) {
            return configFail("{s}: not an executable — a library or no entry", .{v.binary});
        }

        // Dedup identical payload bytes: streaming hash first, then a full
        // streaming compare on a hit (a hash collision must never merge two
        // different binaries). Neither pass holds the file resident.
        const digest = try hashFile(io, file);
        const ref: PayloadRef = .{ .path = v.binary, .size = stat.size, .digest = digest };
        var payload_index: usize = unique_payloads.items.len;
        for (unique_payloads.items, 0..) |u, j| {
            if (u.digest == digest and u.size == stat.size and
                try filesEql(io, config_dir, u.path, v.binary))
            {
                payload_index = j;
                break;
            }
        }
        if (payload_index == unique_payloads.items.len) {
            unique_payloads.append(arena, ref) catch @panic("OOM");
        }
        loaded[i] = .{
            .cfg = v,
            .payload = ref,
            .payload_index = payload_index,
            .conditions = try compileMatches(arena, v),
        };
    }
    try assertSeparation(loaded);
    return loaded;
}

/// Streaming hash of an open file from its current position to EOF.
fn hashFile(io: Io, file: Io.File) !u64 {
    var fr = file.reader(io, &.{});
    var hasher: Wyhash = .init(0);
    var buf: [16384]u8 = undefined;
    while (true) {
        const amt = try fr.interface.readSliceShort(&buf);
        if (amt == 0) break;
        hasher.update(buf[0..amt]);
    }
    return hasher.final();
}

/// Chunk-wise file equality — no residency. Callers pre-check size.
fn filesEql(io: Io, config_dir: Io.Dir, a_path: []const u8, b_path: []const u8) !bool {
    var fa = config_dir.openFile(io, a_path, .{}) catch return false;
    defer fa.close(io);
    var fb = config_dir.openFile(io, b_path, .{}) catch return false;
    defer fb.close(io);
    var ra = fa.reader(io, &.{});
    var rb = fb.reader(io, &.{});
    var buf_a: [16384]u8 = undefined;
    var buf_b: [16384]u8 = undefined;
    while (true) {
        const na = try ra.interface.readSliceShort(&buf_a);
        const nb = try rb.interface.readSliceShort(&buf_b);
        if (na != nb) return false;
        if (na == 0) return true;
        if (!mem.eql(u8, buf_a[0..na], buf_b[0..nb])) return false;
    }
}

/// Identical conditions + different payload bytes is the V3/V2 hazard:
/// first-match hands the earlier tier's binary to the later tier's
/// machines, and if that binary uses an instruction those machines lack,
/// the dispatch SIGILLs. Identical conditions + identical bytes (the OR
/// pattern) is legal — the entries are dead weight, not a hazard.
fn assertSeparation(loaded: []const LoadedVariant) !void {
    for (loaded, 0..) |a, i| {
        for (loaded[i + 1 ..]) |b| {
            if (a.payload_index != b.payload_index and
                conditionsEql(a.conditions, b.conditions))
            {
                return configFail(
                    "variants '{s}' and '{s}' have identical conditions but " ++
                        "different binaries — the later can never match; add a " ++
                        "midrPart tiebreak or an explicit match to separate them",
                    .{ a.cfg.name, b.cfg.name },
                );
            }
        }
    }
}

fn conditionsEql(a: []const format.Condition, b: []const format.Condition) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.source != y.source or x.mask != y.mask or x.expected != y.expected) {
            return false;
        }
    }
    return true;
}

/// Translate config matches into wire conditions. Every failure is a
/// config error with the variant's name attached.
fn compileMatches(arena: Allocator, v: NamedVariant) ![]const format.Condition {
    const out = try arena.alloc(format.Condition, v.match.len);
    for (v.match, 0..) |m, i| {
        if (m.cpuid) |c| {
            if (m.bit != null or m.source != null or m.mask != null or m.expected != null) {
                return configFail(
                    "variant '{s}': cpuid form excludes bit/source/mask/expected",
                    .{v.name},
                );
            }
            // Transport: mask = (leaf << 32) | subleaf,
            // expected = (register << 5) | bit. The stub requires the bit set.
            out[i] = .{
                .mask = (@as(u64, c.leaf) << 32) | c.subleaf,
                .expected = (@as(u64, @backingInt(c.register)) << 5) | c.bit,
                .source = .cpuid,
            };
        } else if (m.bit) |bit| {
            if (m.source != null or m.mask != null or m.expected != null) {
                return configFail(
                    "variant '{s}': bit form excludes source/mask/expected",
                    .{v.name},
                );
            }
            const e = bitEntry(bit);
            out[i] = .{ .mask = e.mask, .expected = e.mask, .source = e.source };
        } else {
            const mask = m.mask orelse {
                return configFail("variant '{s}': raw match needs a mask", .{v.name});
            };
            const expected = m.expected orelse {
                return configFail("variant '{s}': raw match needs an expected", .{v.name});
            };
            const source = m.source orelse {
                return configFail("variant '{s}': raw match needs a source", .{v.name});
            };
            if (mask == 0) {
                return configFail("variant '{s}': mask 0 checks nothing", .{v.name});
            }
            out[i] = .{ .mask = mask, .expected = expected, .source = source };
        }
    }
    return out;
}

/// Report a config problem and hand back the config error — mapped to
/// exit 1 by the front door.
fn configFail(comptime fmt: []const u8, args: anytype) error{Config} {
    stderr.print("chonk: " ++ fmt ++ "\n", args);
    return error.Config;
}

// ---------------------------------------------------------------------------
// File + ELF helpers.
// ---------------------------------------------------------------------------

/// Read a whole file. Logs the path on failure — "error.FileNotFound" with
/// no path is hostile from a CLI.
pub fn readFile(io: Io, gpa: Allocator, dir: Io.Dir, path: []const u8) ![]u8 {
    var file = dir.openFile(io, path, .{}) catch |err| {
        logFail(path, "open", err);
        return err;
    };
    defer file.close(io);
    var file_reader = file.reader(io, &.{});
    return file_reader.interface.allocRemaining(gpa, .limited(max_file_size)) catch |err| {
        logFail(path, "read", err);
        return err;
    };
}

const ElfIdentity = struct {
    machine: u16,
    /// e_type is EXEC or DYN with a nonzero entry — the file survives
    /// execve. Libraries (DYN with no entry) and relocatables do not.
    is_program: bool,
};

/// Validate ELF magic and extract what the packer needs. This is how the
/// packer stays arch-blind while keeping species from mixing.
fn elfCheck(path: []const u8, bytes: []const u8) error{NotAnElf}!ElfIdentity {
    const e_type_off = @offsetOf(elf.Elf64_Ehdr, "e_type");
    const e_machine_off = @offsetOf(elf.Elf64_Ehdr, "e_machine");
    const e_entry_off = @offsetOf(elf.Elf64_Ehdr, "e_entry");
    if (bytes.len < e_entry_off + @sizeOf(u64) or !mem.eql(u8, bytes[0..4], elf.MAGIC)) {
        logFail(path, "elf-check", error.NotAnElf);
        return error.NotAnElf;
    }
    const e_type = format.readInt(u16, bytes[e_type_off..][0..2]);
    const entry = format.readInt(u64, bytes[e_entry_off..][0..8]);
    return .{
        .machine = format.readInt(u16, bytes[e_machine_off..][0..2]),
        .is_program = (e_type == @backingInt(elf.ET.EXEC) or
            e_type == @backingInt(elf.ET.DYN)) and entry != 0,
    };
}

/// Stream one unique payload file into the output writer, hashing as it
/// copies. The digest must match the load-time digest — a payload that
/// changed between dedup and write fails the pack instead of shipping
/// unverified bytes.
fn streamPayload(io: Io, config_dir: Io.Dir, w: *Io.Writer, ref: PayloadRef) !void {
    var file = config_dir.openFile(io, ref.path, .{}) catch |err| {
        logFail(ref.path, "open", err);
        return err;
    };
    defer file.close(io);

    var fr = file.reader(io, &.{});
    var hasher: Wyhash = .init(0);
    var buf: [32768]u8 = undefined;
    var total: u64 = 0;
    while (true) {
        const amt = try fr.interface.readSliceShort(&buf);
        if (amt == 0) break;
        hasher.update(buf[0..amt]);
        try w.writeAll(buf[0..amt]);
        total += amt;
    }
    if (total != ref.size or hasher.final() != ref.digest) {
        return configFail("{s}: payload changed during pack", .{ref.path});
    }
}

fn logFail(path: []const u8, action: []const u8, err: anyerror) void {
    stderr.print("packer: {s} {s}: {s}\n", .{ action, path, @errorName(err) });
}

// ---------------------------------------------------------------------------
// Layout + write.
// ---------------------------------------------------------------------------

/// Output offsets for N variants. Pure math over lengths — testable
/// without touching a file.
pub const Layout = struct {
    /// Per-variant absolute page-aligned payload offsets. Empty in file mode.
    payload_offsets: []u64,
    /// Per-variant absolute offsets of the variant's first Condition in
    /// the condition blob.
    condition_offsets: []u32,
    /// Per-variant absolute offsets of the variant's name in the name blob.
    name_offsets: []u32,
    /// Absolute offset of `VariantEntry[0]`.
    table_offset: u64,
    /// Total output size.
    size: u64,
};

pub fn layout(
    arena: Allocator,
    stub_len: u64,
    payload_lens: []const u64,
    condition_counts: []const u32,
    name_lens: []const u32,
) Allocator.Error!Layout {
    const payload_offsets = try arena.alloc(u64, payload_lens.len);
    const condition_offsets = try arena.alloc(u32, condition_counts.len);
    const name_offsets = try arena.alloc(u32, name_lens.len);

    var cursor: u64 = stub_len;
    for (payload_lens, 0..) |payload_len, i| {
        cursor = mem.alignForward(u64, cursor, format.page_size);
        payload_offsets[i] = cursor;
        cursor += payload_len;
    }

    // Condition blob: right after the last payload (or the stub). No
    // alignment needed — the stub reads conditions through the decoder, not
    // mmap.
    const blob_start = cursor;
    var running: u64 = 0;
    for (condition_counts, 0..) |count, i| {
        condition_offsets[i] = @intCast(blob_start + running);
        running += @as(u64, count) * @sizeOf(format.Condition);
    }
    cursor += running;

    // Name blob: concatenated variant names, no terminators; each entry
    // carries its offset and length.
    for (name_lens, 0..) |name_len, i| {
        name_offsets[i] = @intCast(cursor);
        cursor += name_len;
    }

    const table_offset = cursor;
    // NOTE: entries are per-VARIANT (condition_counts.len), not per
    // unique payload — deduped payloads share offsets but each variant
    // still owns an entry.
    cursor += @as(u64, condition_counts.len) * @sizeOf(format.VariantEntry) +
        @sizeOf(format.Footer);

    return .{
        .payload_offsets = payload_offsets,
        .condition_offsets = condition_offsets,
        .name_offsets = name_offsets,
        .table_offset = table_offset,
        .size = cursor,
    };
}

/// Write the output: stub, page-padded payloads (embedded mode only),
/// condition blob, name blob, entry table, footer. Output mode 0755. In
/// file mode the payloads are separate files beside the output, copied as
/// `<output>.d/<name>` unless `copy_payloads` is false.
fn writeOutput(
    io: Io,
    arena: Allocator,
    dir: Io.Dir,
    config_dir: Io.Dir,
    out_path: []const u8,
    stub: []const u8,
    machine: u16,
    mode: Mode,
    variants: []const LoadedVariant,
    copy_payloads: bool,
) !Layout {
    // One unique-payload slot per distinct byte set; variants with
    // identical bytes share a slot and its offset. File mode embeds
    // nothing, so it has no slots.
    var unique_count: usize = 0;
    if (mode == .embedded) {
        for (variants) |v| unique_count = @max(unique_count, v.payload_index + 1);
    }
    const unique: []const LoadedVariant = blk: {
        const u = try arena.alloc(LoadedVariant, unique_count);
        if (mode == .embedded) {
            for (variants) |v| u[v.payload_index] = v;
        }
        break :blk u;
    };

    const payload_lens = try arena.alloc(u64, unique_count);
    const condition_counts = try arena.alloc(u32, variants.len);
    const name_lens = try arena.alloc(u32, variants.len);
    for (unique, 0..) |v, i| payload_lens[i] = v.payload.size;
    for (variants, 0..) |v, i| {
        condition_counts[i] = @intCast(v.conditions.len);
        name_lens[i] = @intCast(v.cfg.name.len);
    }
    const lay = try layout(arena, stub.len, payload_lens, condition_counts, name_lens);

    const entries = try arena.alloc(format.VariantEntry, variants.len);
    for (variants, 0..) |v, i| {
        entries[i] = .{
            .payload_offset = if (mode == .embedded) lay.payload_offsets[v.payload_index] else 0,
            // File mode keeps the size for the table (inspect, diagnostics);
            // the shim reads the file itself and ignores it.
            .payload_size = v.payload.size,
            .condition_offset = lay.condition_offsets[i],
            .condition_count = @intCast(v.conditions.len),
            .name_offset = lay.name_offsets[i],
            .name_len = @intCast(v.cfg.name.len),
            .is_default = if (v.cfg.match.len == 0) 1 else 0,
        };
    }
    const footer: format.Footer = .{
        .magic = format.magic,
        .table_offset = lay.table_offset,
        .variant_count = @intCast(variants.len),
        .format_version = format.format_version,
        .machine = machine,
        .mode = mode,
    };

    var out_file = dir.createFile(io, out_path, .{
        .permissions = .fromMode(0o755),
    }) catch |err| {
        logFail(out_path, "create", err);
        return err;
    };
    defer out_file.close(io);

    var out_buffer: [4096]u8 = undefined;
    var out: Io.File.Writer = .init(out_file, io, &out_buffer);
    const w = &out.interface;

    try w.writeAll(stub);
    // Each pad is < page_size: alignForward rounds up by at most one page.
    const zero_page: [format.page_size]u8 = @splat(0);
    var cursor: u64 = stub.len;
    for (unique, 0..) |v, i| {
        try w.writeAll(zero_page[0..@intCast(lay.payload_offsets[i] - cursor)]);
        try streamPayload(io, config_dir, w, v.payload);
        cursor = lay.payload_offsets[i] + v.payload.size;
    }
    for (variants) |v| {
        for (v.conditions) |c| {
            const condition_bytes = format.encode(format.Condition, c);
            try w.writeAll(&condition_bytes);
        }
    }
    for (variants) |v| {
        try w.writeAll(v.cfg.name);
    }
    for (entries) |e| {
        const entry_bytes = format.encode(format.VariantEntry, e);
        try w.writeAll(&entry_bytes);
    }
    const footer_bytes = format.encode(format.Footer, footer);
    try w.writeAll(&footer_bytes);
    try w.flush();

    if (mode == .files and copy_payloads) {
        try copyPayloads(io, arena, dir, config_dir, out_path, variants);
    }

    return lay;
}

/// File mode's materialized half: copy each variant's payload beside the
/// shim as `<output>.d/<variant name>`, mode 0755. The stream re-hashes and
/// checks the digest — a payload that changed after load fails the pack.
fn copyPayloads(
    io: Io,
    arena: Allocator,
    dir: Io.Dir,
    config_dir: Io.Dir,
    out_path: []const u8,
    variants: []const LoadedVariant,
) !void {
    const payload_dir_path = try arena.print("{s}.d", .{out_path});
    dir.createDirPath(io, payload_dir_path) catch |err| {
        logFail(payload_dir_path, "create dir", err);
        return err;
    };
    var payload_dir = dir.openDir(io, payload_dir_path, .{}) catch |err| {
        logFail(payload_dir_path, "open dir", err);
        return err;
    };
    defer payload_dir.close(io);

    for (variants) |v| {
        var dest = payload_dir.createFile(io, v.cfg.name, .{
            .permissions = .fromMode(0o755),
        }) catch |err| {
            logFail(v.cfg.name, "create", err);
            return err;
        };
        defer dest.close(io);

        var buffer: [4096]u8 = undefined;
        var dest_writer: Io.File.Writer = .init(dest, io, &buffer);
        try streamPayload(io, config_dir, &dest_writer.interface, v.payload);
        try dest_writer.flush();
    }
}

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

test "layout: single variant matches the v0 math" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lay = try layout(arena, 100, &.{0x2000}, &.{0}, &.{3});
    try testing.expectEqual(@as(u64, 4096), lay.payload_offsets[0]);
    // The 3-byte name sits between the conditions and the table.
    try testing.expectEqual(@as(u64, 4096 + 0x2000 + 3), lay.table_offset);
    try testing.expectEqual(
        @as(u64, 4096 + 0x2000 + 3 + @sizeOf(format.VariantEntry) + @sizeOf(format.Footer)),
        lay.size,
    );
    // One pad between stub and payload.
    try testing.expectEqual(@as(u64, 4096 - 100), lay.payload_offsets[0] - 100);
}

test "layout: two variants with conditions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // stub 100B, payload_0 0x2000B starting at 4096, payload_1 10B at
    // 4096+0x2000 (already page-aligned), conditions 2 then 0, names 2 and
    // 7 bytes.
    const lay = try layout(arena, 100, &.{ 0x2000, 10 }, &.{ 2, 0 }, &.{ 2, 7 });
    try testing.expectEqual(@as(u64, 4096), lay.payload_offsets[0]);
    try testing.expectEqual(@as(u64, 4096 + 0x2000), lay.payload_offsets[1]);
    const blob_start: u64 = 4096 + 0x2000 + 10;
    try testing.expectEqual(@as(u32, @intCast(blob_start)), lay.condition_offsets[0]);
    // Zero-count variant points at the start of the name blob.
    const after_two: u64 = blob_start + 2 * @sizeOf(format.Condition);
    try testing.expectEqual(@as(u32, @intCast(after_two)), lay.condition_offsets[1]);
    // Names follow the conditions: "v2" then "generic".
    const names_start: u64 = blob_start + 2 * @sizeOf(format.Condition);
    try testing.expectEqual(@as(u32, @intCast(names_start)), lay.name_offsets[0]);
    try testing.expectEqual(@as(u32, @intCast(names_start + 2)), lay.name_offsets[1]);
    const table_offset: u64 = names_start + 9;
    try testing.expectEqual(table_offset, lay.table_offset);
    try testing.expectEqual(
        table_offset + 2 * @sizeOf(format.VariantEntry) + @sizeOf(format.Footer),
        lay.size,
    );
}

test "config parses from ZON" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source =
        \\.{ .variants = .{
        \\    .{ .name = "neoverse-v2", .binary = "bin/app-v2", .match = .{
        \\        .{ .bit = .sve2 },
        \\        .{ .source = .hwcap, .mask = 0x400000, .expected = 0x400000 },
        \\    } },
        \\    // The fallback: no match at all, and no name — it derives
        \\    // from the payload basename.
        \\    .{ .binary = "bin/app-generic" },
        \\} }
    ;
    const buf = try arena.allocSentinel(u8, source.len, 0);
    @memcpy(buf, source);
    var diag: zon.parse.Diagnostics = undefined;
    const config = zon.parse.fromSlice(Config, .{
        .gpa = arena,
        .arena = arena,
        .source = buf,
        .diagnostics = &diag,
    }) catch |err| {
        stderr.print("parse failed: {f}\n", .{diag.fmt("config.zon")});
        return err;
    };

    try testing.expectEqual(@as(usize, 2), config.variants.len);
    try testing.expectEqualStrings("neoverse-v2", config.variants[0].name.?);
    try testing.expectEqual(@as(usize, 2), config.variants[0].match.len);
    try testing.expectEqual(Bit.sve2, config.variants[0].match[0].bit.?);
    try testing.expectEqual(format.Source.hwcap, config.variants[0].match[1].source.?);
    // No match = the fallback; no name in the file = null until derived.
    try testing.expect(config.variants[1].name == null);
    try testing.expectEqual(@as(usize, 0), config.variants[1].match.len);

    // Normalization fills the derived name (payload basename).
    const named = try normalizeConfig(arena, config);
    try testing.expectEqualStrings("app-generic", named[1].name);
    try testing.expectEqualStrings("neoverse-v2", named[0].name);
}

test "configZon writes a config the parser reads back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const written = configZon(arena, .{
        .variants = &.{
            .{
                .name = "neoverse-v2",
                .binary = "payload-0",
                .match = &.{
                    .{ .bit = .sve2 },
                    .{ .source = .hwcap, .mask = 0x400000, .expected = 0x400000 },
                },
            },
            .{
                .name = "turin",
                .binary = "payload-1",
                .match = &.{
                    .{ .cpuid = .{ .leaf = 7, .subleaf = 0, .register = .ebx, .bit = 16 } },
                    .{ .source = .xcr0, .mask = 0xe6, .expected = 0xe6 },
                },
            },
            .{ .binary = "payload-2" },
        },
    });
    const source = try arena.allocSentinel(u8, written.len, 0);
    @memcpy(source, written);
    var diag: zon.parse.Diagnostics = undefined;
    const config = zon.parse.fromSlice(Config, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &diag,
    }) catch |err| {
        stderr.print("parse failed: {f}\n", .{diag.fmt("config.zon")});
        return err;
    };

    try testing.expectEqual(@as(usize, 3), config.variants.len);
    try testing.expectEqualStrings("neoverse-v2", config.variants[0].name.?);
    try testing.expectEqualStrings("payload-0", config.variants[0].binary);
    try testing.expectEqual(Bit.sve2, config.variants[0].match[0].bit.?);
    try testing.expectEqual(@as(u64, 0x400000), config.variants[0].match[1].mask.?);
    try testing.expectEqual(@as(u32, 7), config.variants[1].match[0].cpuid.?.leaf);
    try testing.expectEqual(Cpuid.Register.ebx, config.variants[1].match[0].cpuid.?.register);
    try testing.expectEqual(@as(u5, 16), config.variants[1].match[0].cpuid.?.bit);
    try testing.expectEqual(format.Source.xcr0, config.variants[1].match[1].source.?);
    // The fallback keeps no name and no conditions.
    try testing.expect(config.variants[2].name == null);
    try testing.expectEqual(@as(usize, 0), config.variants[2].match.len);
}

test "compileMatches: bit name implies source and expected" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v: NamedVariant = .{
        .name = "v2",
        .binary = "bin/app-v2",
        .match = &.{.{ .bit = .sve2 }},
    };
    const conditions = try compileMatches(arena, v);
    try testing.expectEqual(@as(usize, 1), conditions.len);
    try testing.expectEqual(@as(u64, 1 << 1), conditions[0].mask);
    try testing.expectEqual(@as(u64, 1 << 1), conditions[0].expected);
    try testing.expectEqual(format.Source.hwcap2, conditions[0].source);
}

test "compileMatches: XCR0 retains its mask and expected state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const conditions = try compileMatches(arena, .{
        .name = "v4",
        .binary = "bin/app-v4",
        .match = &.{.{ .source = .xcr0, .mask = 0xe6, .expected = 0xe6 }},
    });
    try testing.expectEqual(@as(u32, 1), conditions.len);
    try testing.expectEqual(format.Condition{
        .source = .xcr0,
        .mask = 0xe6,
        .expected = 0xe6,
    }, conditions[0]);
}

test "ZON rejects unknown bits at parse time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A bad bit name is a type error now — line:column from the parser,
    // not a runtime configFail.
    const source =
        \\.{ .variants = .{
        \\    .{ .name = "x", .binary = "b", .match = .{ .{ .bit = .totally_real } } },
        \\    .{ .name = "generic", .binary = "g" },
        \\} }
    ;
    const buf = try arena.allocSentinel(u8, source.len, 0);
    @memcpy(buf, source);
    var diag: zon.parse.Diagnostics = undefined;
    try testing.expectError(error.ParseZon, zon.parse.fromSlice(Config, .{
        .gpa = arena,
        .arena = arena,
        .source = buf,
        .diagnostics = &diag,
    }));
}

test "compileMatches: rejects mixed and incomplete forms" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Bit form with raw fields set.
    try testing.expectError(error.Config, compileMatches(arena, .{
        .name = "v",
        .binary = "b",
        .match = &.{.{ .bit = .sve2, .mask = 1 }},
    }));
    // Raw form missing expected.
    try testing.expectError(error.Config, compileMatches(arena, .{
        .name = "v",
        .binary = "b",
        .match = &.{.{ .source = .hwcap2, .mask = 1 }},
    }));
    // No form at all.
    try testing.expectError(error.Config, compileMatches(arena, .{
        .name = "v",
        .binary = "b",
        .match = &.{.{}},
    }));
    // MIDR compiles now (step 7): the part-number tiebreak.
    const midr_conditions = try compileMatches(arena, .{
        .name = "v",
        .binary = "b",
        .match = &.{midrPart(0x41, 0xd84)},
    });
    try testing.expectEqual(@as(u64, 0xFF0F_FFF0), midr_conditions[0].mask);
    try testing.expectEqual(@as(u64, 0x410F_D840), midr_conditions[0].expected);
    try testing.expectEqual(format.Source.midr, midr_conditions[0].source);
}

test "elfCheck: machine + program-ness" {
    const e_type_off = @offsetOf(elf.Elf64_Ehdr, "e_type");
    const e_machine_off = @offsetOf(elf.Elf64_Ehdr, "e_machine");
    const e_entry_off = @offsetOf(elf.Elf64_Ehdr, "e_entry");

    // EXEC with an entry: a program.
    var prog: [64]u8 = @splat(0xAA);
    prog[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, prog[e_type_off..][0..2], @backingInt(elf.ET.EXEC));
    format.writeInt(u16, prog[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, prog[e_entry_off..][0..8], 0x1000);
    const ident = try elfCheck("prog", &prog);
    try testing.expectEqual(@backingInt(elf.EM.AARCH64), ident.machine);
    try testing.expect(ident.is_program);

    // DYN (shared object) with no entry: not a program — the libm lesson.
    var lib: [64]u8 = @splat(0xBB);
    lib[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, lib[e_type_off..][0..2], @backingInt(elf.ET.DYN));
    format.writeInt(u16, lib[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, lib[e_entry_off..][0..8], 0);
    try testing.expect(!(try elfCheck("lib", &lib)).is_program);

    const not_elf: [64]u8 = @splat(0);
    try testing.expectError(error.NotAnElf, elfCheck("payload", &not_elf));
}

test "writeOutput: dedups identical payload bytes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const e_type_off = @offsetOf(elf.Elf64_Ehdr, "e_type");
    const e_machine_off = @offsetOf(elf.Elf64_Ehdr, "e_machine");
    const e_entry_off = @offsetOf(elf.Elf64_Ehdr, "e_entry");
    var payload: [64]u8 = @splat(0xCC);
    payload[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, payload[e_type_off..][0..2], @backingInt(elf.ET.EXEC));
    format.writeInt(u16, payload[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, payload[e_entry_off..][0..8], 0x1000);

    var payload_other: [64]u8 = @splat(0xDD);
    payload_other[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, payload_other[e_type_off..][0..2], @backingInt(elf.ET.EXEC));
    format.writeInt(u16, payload_other[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, payload_other[e_entry_off..][0..8], 0x1000);

    // Write the payloads to real files — the writer streams from paths.
    try tmp.dir.writeFile(io, .{ .sub_path = "same", .data = &payload });
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = &payload_other });
    const same_ref: PayloadRef = .{
        .path = "same",
        .size = payload.len,
        .digest = Wyhash.hash(0, &payload),
    };
    const other_ref: PayloadRef = .{
        .path = "other",
        .size = payload_other.len,
        .digest = Wyhash.hash(0, &payload_other),
    };

    // Two variants pointing at identical bytes plus one distinct.
    const loaded = [_]LoadedVariant{
        .{
            .cfg = .{ .name = "a", .binary = "same", .match = &.{} },
            .payload = same_ref,
            .payload_index = 0,
            .conditions = &.{},
        },
        .{
            .cfg = .{ .name = "b", .binary = "same", .match = &.{} },
            .payload = same_ref,
            .payload_index = 0,
            .conditions = &.{},
        },
        .{
            .cfg = .{ .name = "c", .binary = "other", .match = &.{} },
            .payload = other_ref,
            .payload_index = 1,
            .conditions = &.{},
        },
    };

    const lay = try writeOutput(
        io,
        arena,
        tmp.dir,
        tmp.dir,
        "fat.bin",
        &payload,
        @backingInt(elf.EM.AARCH64),
        .embedded,
        &loaded,
        true,
    );
    var arena2: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena2.deinit();
    const fat = try readFile(io, arena2.allocator(), tmp.dir, "fat.bin");

    const footer = try format.findFooter(fat);
    try testing.expectEqual(@as(u32, 3), footer.variant_count);
    // Entries a and b share the offset; c is distinct.
    const entry_a = try format.decode(format.VariantEntry, fat[@intCast(footer.table_offset)..]);
    const entry_b_at: usize = @intCast(footer.table_offset + @sizeOf(format.VariantEntry));
    const entry_b = try format.decode(format.VariantEntry, fat[entry_b_at..]);
    const entry_c_at: usize = @intCast(footer.table_offset + 2 * @sizeOf(format.VariantEntry));
    const entry_c = try format.decode(format.VariantEntry, fat[entry_c_at..]);
    try testing.expectEqual(entry_a.payload_offset, entry_b.payload_offset);
    try testing.expect(entry_c.payload_offset != entry_a.payload_offset);

    // The size accounts TWO unique payloads, not three: no variant's
    // payload_size may grow the file past lay.size.
    const stat = try tmp.dir.statFile(io, "fat.bin", .{});
    try testing.expectEqual(lay.size, stat.size);
    // Unique payload slots: 4096 (stub 64 padded) + 64 + 4096 + 64,
    // table + footer + entries only.
    try testing.expect(lay.size < 4096 + 64 + 4096 + 64 + 3 * 32 + 32 + 4096);
}

test "writeOutput: two-variant round-trip through a real file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const e_type_off = @offsetOf(elf.Elf64_Ehdr, "e_type");
    const e_machine_off = @offsetOf(elf.Elf64_Ehdr, "e_machine");
    const e_entry_off = @offsetOf(elf.Elf64_Ehdr, "e_entry");

    const stub: [100]u8 = @splat(0xAA);
    var payload_0: [300]u8 = @splat(0xB0);
    payload_0[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, payload_0[e_type_off..][0..2], @backingInt(elf.ET.EXEC));
    format.writeInt(u16, payload_0[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, payload_0[e_entry_off..][0..8], 0x1000);
    var payload_1: [37]u8 = @splat(0xB1);
    payload_1[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, payload_1[e_type_off..][0..2], @backingInt(elf.ET.EXEC));
    format.writeInt(u16, payload_1[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, payload_1[e_entry_off..][0..8], 0x1000);

    const machine = @backingInt(elf.EM.AARCH64);
    // Payloads by reference — the writer streams from files, so write the
    // bytes out and reference them.
    try tmp.dir.writeFile(io, .{ .sub_path = "p0", .data = &payload_0 });
    try tmp.dir.writeFile(io, .{ .sub_path = "p1", .data = &payload_1 });
    const p0_ref: PayloadRef = .{
        .path = "p0",
        .size = payload_0.len,
        .digest = Wyhash.hash(0, &payload_0),
    };
    const p1_ref: PayloadRef = .{
        .path = "p1",
        .size = payload_1.len,
        .digest = Wyhash.hash(0, &payload_1),
    };
    const loaded = [_]LoadedVariant{
        .{
            .cfg = .{ .name = "v2", .binary = "p0", .match = &.{.{ .bit = .sve2 }} },
            .payload = p0_ref,
            .payload_index = 0,
            .conditions = try compileMatches(arena, .{
                .name = "v2",
                .binary = "p0",
                .match = &.{.{ .bit = .sve2 }},
            }),
        },
        .{
            .cfg = .{ .name = "generic", .binary = "p1", .match = &.{} },
            .payload = p1_ref,
            .payload_index = 1,
            .conditions = &.{},
        },
    };

    const lay = try writeOutput(
        io,
        arena,
        tmp.dir,
        tmp.dir,
        "fat.bin",
        &stub,
        machine,
        .embedded,
        &loaded,
        true,
    );
    const stat = try tmp.dir.statFile(io, "fat.bin", .{});
    try testing.expectEqual(lay.size, stat.size);
    try testing.expect(stat.permissions.toMode() & 0o111 != 0);

    const fat = try readFile(io, arena, tmp.dir, "fat.bin");

    // The stub's discovery path: footer from EOF alone.
    const footer = try format.findFooter(fat);
    try testing.expectEqual(@as(u32, 2), footer.variant_count);
    try testing.expectEqual(machine, footer.machine);
    try testing.expectEqual(lay.table_offset, footer.table_offset);

    // Both entries decode in table order and describe their payloads.
    const entries = try arena.alloc(format.VariantEntry, 2);
    for (entries, 0..) |*e, i| {
        const at: usize = @intCast(footer.table_offset + i * @sizeOf(format.VariantEntry));
        e.* = try format.decode(format.VariantEntry, fat[at..]);
    }
    try testing.expectEqual(@as(u64, payload_0.len), entries[0].payload_size);
    try testing.expectEqual(@as(u8, 0), entries[0].is_default);
    try testing.expectEqual(@as(u32, 1), entries[0].condition_count);
    try testing.expectEqual(@as(u8, 1), entries[1].is_default);
    try testing.expectEqual(@as(u32, 0), entries[1].condition_count);

    // Payload bytes verbatim at their page-aligned offsets.
    const p0_at: usize = @intCast(entries[0].payload_offset);
    try testing.expectEqualSlices(u8, &payload_0, fat[p0_at..][0..payload_0.len]);
    const p1_at: usize = @intCast(entries[1].payload_offset);
    try testing.expectEqualSlices(u8, &payload_1, fat[p1_at..][0..payload_1.len]);

    // Conditions decode at the entry's offset: SVE2 bit, hwcap2, expected set.
    const c0 = try format.decode(
        format.Condition,
        fat[@intCast(entries[0].condition_offset)..],
    );
    try testing.expectEqual(@as(u64, 1 << 1), c0.mask);
    try testing.expectEqual(@as(u64, 1 << 1), c0.expected);
    try testing.expectEqual(format.Source.hwcap2, c0.source);
}

test "writeOutput: file mode writes a shim and payload files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const e_type_off = @offsetOf(elf.Elf64_Ehdr, "e_type");
    const e_machine_off = @offsetOf(elf.Elf64_Ehdr, "e_machine");
    const e_entry_off = @offsetOf(elf.Elf64_Ehdr, "e_entry");

    const stub: [100]u8 = @splat(0xAA);
    var payload_0: [300]u8 = @splat(0xB0);
    payload_0[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, payload_0[e_type_off..][0..2], @backingInt(elf.ET.EXEC));
    format.writeInt(u16, payload_0[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, payload_0[e_entry_off..][0..8], 0x1000);
    var payload_1: [37]u8 = @splat(0xB1);
    payload_1[0..4].* = .{ 0x7f, 'E', 'L', 'F' };
    format.writeInt(u16, payload_1[e_type_off..][0..2], @backingInt(elf.ET.EXEC));
    format.writeInt(u16, payload_1[e_machine_off..][0..2], @backingInt(elf.EM.AARCH64));
    format.writeInt(u64, payload_1[e_entry_off..][0..8], 0x1000);

    try tmp.dir.writeFile(io, .{ .sub_path = "p0", .data = &payload_0 });
    try tmp.dir.writeFile(io, .{ .sub_path = "p1", .data = &payload_1 });
    const p0_ref: PayloadRef = .{
        .path = "p0",
        .size = payload_0.len,
        .digest = Wyhash.hash(0, &payload_0),
    };
    const p1_ref: PayloadRef = .{
        .path = "p1",
        .size = payload_1.len,
        .digest = Wyhash.hash(0, &payload_1),
    };
    const loaded = [_]LoadedVariant{
        .{
            .cfg = .{ .name = "v2", .binary = "p0", .match = &.{.{ .bit = .sve2 }} },
            .payload = p0_ref,
            .payload_index = 0,
            .conditions = try compileMatches(arena, .{
                .name = "v2",
                .binary = "p0",
                .match = &.{.{ .bit = .sve2 }},
            }),
        },
        .{
            .cfg = .{ .name = "generic", .binary = "p1", .match = &.{} },
            .payload = p1_ref,
            .payload_index = 1,
            .conditions = &.{},
        },
    };

    const machine = @backingInt(elf.EM.AARCH64);
    const lay = try writeOutput(
        io,
        arena,
        tmp.dir,
        tmp.dir,
        "shim",
        &stub,
        machine,
        .files,
        &loaded,
        true,
    );

    // The shim is stub + conditions + names + table + footer: no payload
    // bytes at all, so the file stays tiny.
    const stat = try tmp.dir.statFile(io, "shim", .{});
    try testing.expectEqual(lay.size, stat.size);
    try testing.expect(lay.size < 4096);
    try testing.expect(stat.permissions.toMode() & 0o111 != 0);

    const shim = try readFile(io, arena, tmp.dir, "shim");
    const footer = try format.findFooter(shim);
    try testing.expectEqual(Mode.files, footer.mode);

    const entry_0_at: usize = @intCast(footer.table_offset);
    const entry_1_at: usize = @intCast(footer.table_offset + @sizeOf(format.VariantEntry));
    const entry_0 = try format.decode(format.VariantEntry, shim[entry_0_at..]);
    const entry_1 = try format.decode(format.VariantEntry, shim[entry_1_at..]);
    try testing.expectEqual(@as(u64, 0), entry_0.payload_offset);
    try testing.expectEqual(@as(u64, payload_0.len), entry_0.payload_size);
    try testing.expectEqualStrings("v2", shim[entry_0.name_offset..][0..entry_0.name_len]);
    try testing.expectEqualStrings("generic", shim[entry_1.name_offset..][0..entry_1.name_len]);
    try testing.expectEqual(@as(u8, 1), entry_1.is_default);

    // The materialized half: <shim>.d/<name>, executable, byte-identical.
    const copied_0 = try readFile(io, arena, tmp.dir, "shim.d/v2");
    const copied_1 = try readFile(io, arena, tmp.dir, "shim.d/generic");
    try testing.expectEqualSlices(u8, &payload_0, copied_0);
    try testing.expectEqualSlices(u8, &payload_1, copied_1);
    const payload_stat = try tmp.dir.statFile(io, "shim.d/v2", .{});
    try testing.expect(payload_stat.permissions.toMode() & 0o111 != 0);
}

test "validateNames: file mode names are single safe path components" {
    const ok = [_]NamedVariant{
        .{ .name = "neoverse_v2", .binary = "a", .match = &.{} },
        .{ .name = "x86_64-v3", .binary = "b", .match = &.{} },
    };
    try validateNames(&ok, .files);
    try validateNames(&ok, .embedded);

    const slash = [_]NamedVariant{.{ .name = "a/b", .binary = "a", .match = &.{} }};
    try testing.expectError(error.Config, validateNames(&slash, .files));
    // Embedded mode carries names for display only.
    try validateNames(&slash, .embedded);

    const dotdot = [_]NamedVariant{.{ .name = "..", .binary = "a", .match = &.{} }};
    try testing.expectError(error.Config, validateNames(&dotdot, .files));

    const dup = [_]NamedVariant{
        .{ .name = "same", .binary = "a", .match = &.{} },
        .{ .name = "same", .binary = "b", .match = &.{} },
    };
    try testing.expectError(error.Config, validateNames(&dup, .files));

    var long_name: [max_name_len + 1]u8 = @splat('x');
    const long = [_]NamedVariant{.{ .name = &long_name, .binary = "a", .match = &.{} }};
    try testing.expectError(error.Config, validateNames(&long, .embedded));
}

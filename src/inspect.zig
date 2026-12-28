//! `chonk inspect <binary>` — the `unzip -l` of chonk files: decode the
//! trailer and print the variant table in human form. Variant names are on
//! the wire (file mode needs them as file names), conditions are
//! reverse-mapped through chonk's vocabulary; anything the vocabulary does
//! not know prints raw. The trailer is untrusted input, same as the stub —
//! every region is bounds-checked before it is decoded.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const cli = @import("cli");

const format = @import("format.zig");
const pack = @import("pack.zig");
const stdio = @import("stdio.zig");
const stderr = stdio.err;
const stdout = stdio.out;

const inspect_usage = "usage: chonk inspect <binary>\n";

const inspect_help = inspect_usage ++
    \\  binary      chonk fat binary to print
    \\
;

/// `chonk inspect <binary>`. args is the cursor positioned after the
/// subcommand word.
pub fn run(io: Io, arena: Allocator, args: *cli.Args) !u8 {
    var maybe_path: ?[]const u8 = null;
    while (args.next()) |tok| switch (tok) {
        .positional => |value| {
            if (maybe_path != null) {
                stderr.print("chonk: unexpected argument '{s}'\n", .{value});
                stderr.writeAll(inspect_usage);
                return error.Usage;
            }
            maybe_path = value;
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                stdout.writeAll(inspect_help);
                return 0;
            }
            stderr.print("chonk: unknown option '{f}'\n", .{opt});
            stderr.writeAll(inspect_usage);
            return error.Usage;
        },
    };

    const path = maybe_path orelse {
        stderr.writeAll(inspect_usage);
        return error.Usage;
    };

    const fat = try pack.readFile(io, arena, Io.Dir.cwd(), path);
    const footer = format.findFooter(fat) catch |err| {
        stderr.print("chonk: {s}: not a chonk binary ({s})\n", .{ path, @errorName(err) });
        return 1;
    };

    stdout.print("{s}: chonk {s}\n", .{
        path,
        if (footer.mode == .files) "file-mode shim" else "fat binary",
    });
    stdout.print(
        "  format version {d}, machine {s}, {d} variants, total {d} bytes\n",
        .{ footer.format_version, machineName(footer.machine), footer.variant_count, fat.len },
    );
    if (footer.mode == .files) {
        stdout.print("\n  payloads resolve beside the shim as <shim>.d/<name>\n", .{});
    }

    // Entry table: variant_count entries at table_offset, all before the
    // footer. Widen before arithmetic — the trailer is untrusted.
    const count = @as(u64, footer.variant_count) * @sizeOf(format.VariantEntry);
    if (footer.table_offset + count > fat.len - @as(u64, @sizeOf(format.Footer))) {
        stderr.print("chonk: {s}: entry table out of range\n", .{path});
        return 1;
    }

    for (0..footer.variant_count) |i| {
        const at: usize = @intCast(footer.table_offset + i * @sizeOf(format.VariantEntry));
        const entry = try format.decode(format.VariantEntry, fat[at..]);

        // Names live before the entry table, ending where it starts — the
        // same bound the stub enforces. The trailer is untrusted input.
        if (@as(u64, entry.name_offset) + entry.name_len > footer.table_offset) {
            stderr.print("chonk: {s}: variant name out of range\n", .{path});
            return 1;
        }
        const name = fat[entry.name_offset..][0..entry.name_len];

        // Dedup is visible right here: identical payload bytes share an
        // offset. Annotate repeats. File-mode entries all carry offset 0,
        // so the annotation is embedded-only.
        var shared = false;
        if (footer.mode == .embedded) {
            for (0..i) |j| {
                const prev_at: usize =
                    @intCast(footer.table_offset + j * @sizeOf(format.VariantEntry));
                const prev = try format.decode(format.VariantEntry, fat[prev_at..]);
                if (prev.payload_offset == entry.payload_offset and
                    prev.payload_size == entry.payload_size) shared = true;
            }
        }
        const fallback = if (entry.is_default != 0 or entry.condition_count == 0)
            ", fallback"
        else
            "";
        switch (footer.mode) {
            .embedded => stdout.print(
                "  {d}: {s}: payload @ {d} ({d} bytes, {d} condition(s){s}{s})\n",
                .{
                    i,
                    name,
                    entry.payload_offset,
                    entry.payload_size,
                    entry.condition_count,
                    fallback,
                    if (shared) ", shared" else "",
                },
            ),
            .files => stdout.print(
                "  {d}: {s} ({d} bytes, {d} condition(s){s})\n",
                .{
                    i,
                    name,
                    entry.payload_size,
                    entry.condition_count,
                    fallback,
                },
            ),
        }

        // Conditions: count records at condition_offset, ending before the
        // entry table — the same constraint the stub enforces.
        for (0..entry.condition_count) |j| {
            const cond_at = @as(u64, entry.condition_offset) +
                @as(u64, j) * @sizeOf(format.Condition);
            if (cond_at + @sizeOf(format.Condition) > footer.table_offset) {
                stderr.print("chonk: {s}: conditions out of range\n", .{path});
                return 1;
            }
            const condition = try format.decode(
                format.Condition,
                fat[@intCast(cond_at)..],
            );
            stdout.print("    {s}\n", .{describeCondition(arena, condition)});
        }
    }
    return 0;
}

fn machineName(machine: u16) []const u8 {
    return switch (machine) {
        @backingInt(std.elf.EM.AARCH64) => "aarch64",
        @backingInt(std.elf.EM.X86_64) => "x86_64",
        else => "unknown",
    };
}

/// One condition, human form: the vocabulary's name where it knows the
/// value, the raw comparison otherwise.
fn describeCondition(arena: Allocator, condition: format.Condition) []const u8 {
    switch (condition.source) {
        .hwcap, .hwcap2 => {
            // The same table inference reads — display is the reverse
            // direction of the same vocabulary.
            inline for (pack.aarch64_table) |e| {
                if (e.source == condition.source and e.mask == condition.mask and
                    condition.expected == e.mask)
                {
                    return @tagName(e.bit);
                }
            }
            return arena.print(
                "({s} & 0x{x}) == 0x{x}",
                .{ @tagName(condition.source), condition.mask, condition.expected },
            ) catch "oom";
        },
        .cpuid => {
            const leaf: u32 = @truncate(condition.mask >> 32);
            const subleaf: u32 = @truncate(condition.mask);
            const reg: u8 = @truncate(condition.expected >> 5);
            const bit: u5 = @truncate(condition.expected);
            // The same table inference reads — display names are the Zig
            // feature names the table is keyed by.
            inline for (pack.x86_table) |e| {
                if (e.cpuid.leaf == leaf and e.cpuid.subleaf == subleaf and
                    @backingInt(e.cpuid.register) == reg and e.cpuid.bit == bit)
                {
                    return @tagName(e.feature);
                }
            }
            const reg_name = switch (reg) {
                0 => "eax",
                1 => "ebx",
                2 => "ecx",
                3 => "edx",
                else => "?",
            };
            return arena.print(
                "cpuid({x}:{x}).{s}[{d}]",
                .{ leaf, subleaf, reg_name, bit },
            ) catch "oom";
        },
        .xcr0 => {
            return arena.print(
                "(xcr0 & 0x{x}) == 0x{x} (requires XSAVE/OSXSAVE)",
                .{ condition.mask, condition.expected },
            ) catch "oom";
        },
        .midr => {
            // Recognize the midrPart form (the common tiebreak): decode
            // implementer + part. Anything else prints raw.
            if (condition.mask == 0xFF0F_FFF0) {
                const implementer: u64 = (condition.expected >> 24) & 0xFF;
                const part: u64 = (condition.expected >> 4) & 0xFFF;
                return arena.print(
                    "midr part 0x{x} (implementer 0x{x})",
                    .{ part, implementer },
                ) catch "oom";
            }
            return arena.print(
                "(midr & 0x{x}) == 0x{x}",
                .{ condition.mask, condition.expected },
            ) catch "oom";
        },
    }
}

test "describeCondition names known values, raw otherwise" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A named aarch64 bit: sve2's own spec.
    const s = pack.spec(.sve2);
    try testing.expectEqualStrings(
        "sve2",
        describeCondition(arena, .{
            .mask = s.mask,
            .expected = s.mask,
            .source = s.source,
        }),
    );

    // A named CPUID bit: avx2.
    try testing.expectEqualStrings(
        "avx2",
        describeCondition(arena, .{
            .mask = (@as(u64, 7) << 32) | 0,
            .expected = (@as(u64, @backingInt(pack.Cpuid.Register.ebx)) << 5) | 5,
            .source = .cpuid,
        }),
    );

    try testing.expectEqualStrings(
        "(xcr0 & 0xe6) == 0xe6 (requires XSAVE/OSXSAVE)",
        describeCondition(arena, .{ .mask = 0xe6, .expected = 0xe6, .source = .xcr0 }),
    );

    // Unknown hwcap mask: raw comparison.
    try testing.expectEqualStrings(
        "(hwcap2 & 0x1) == 0x1",
        describeCondition(arena, .{ .mask = 1, .expected = 1, .source = .hwcap2 }),
    );
}

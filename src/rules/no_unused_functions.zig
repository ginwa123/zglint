//! `zginlint/no-unused-functions`: a function no root can reach is dead code.
//! Function-only; `no-unused-declarations` covers types and constants too.
//! Off by default; `--unused-functions` enables it for a project.

const std = @import("std");
const dead_code = @import("../dead_code.zig");
const io_util = @import("../io_util.zig");
const rule = @import("../rule.zig");

pub const id = "zginlint/no-unused-functions";

pub const declaration = rule.ProjectRule{
    .id = id,
    .fingerprint = fingerprint,
    .enabled = enabled,
    .check = check,
};

pub fn enabled(options: rule.Options) bool {
    return options.unused_functions;
}

pub fn fingerprint(allocator: std.mem.Allocator, options: rule.Options) ![]u8 {
    if (!options.unused_functions) return allocator.dupe(u8, "off");
    if (options.unused_functions_ignore_pub) return allocator.dupe(u8, "pub=ignore");
    return allocator.dupe(u8, "pub=check");
}

/// Append one diagnostic per function that no root reaches.
pub fn check(
    allocator: std.mem.Allocator,
    files: []const rule.SourceFile,
    options: rule.Options,
    out: *std.ArrayList(rule.ProjectFinding),
) anyerror!void {
    if (!options.unused_functions) return;
    const findings = try dead_code.analyze(allocator, files, .{
        .ignore_pub = options.unused_functions_ignore_pub,
        .include_functions = true,
        .include_declarations = false,
    });
    defer dead_code.deinitFindings(allocator, findings);
    for (findings) |finding| {
        const path = try allocator.dupe(u8, finding.path);
        errdefer allocator.free(path);
        const message = try dead_code.message(allocator, finding);
        errdefer allocator.free(message);
        try out.append(allocator, .{
            .path = path,
            .diagnostic = .{
                .rule_id = id,
                .line = finding.line,
                .column = finding.column,
                .message = message,
            },
        });
    }
}

const testing = std.testing;

fn testFile(path: []const u8, source: []const u8) !rule.SourceFile {
    return .{
        .path = try testing.allocator.dupe(u8, path),
        .source = try io_util.dupeZ(testing.allocator, source),
    };
}

fn deinitFiles(files: []rule.SourceFile) void {
    for (files) |*file| file.deinit(testing.allocator);
}

fn deinitFound(found: *std.ArrayList(rule.ProjectFinding)) void {
    for (found.items) |*item| item.deinit(testing.allocator);
    found.deinit(testing.allocator);
}

test "no-unused-functions: disabled by default" {
    var files = [_]rule.SourceFile{try testFile("src/a.zig", "fn dead() void {}\n")};
    defer deinitFiles(&files);
    var found: std.ArrayList(rule.ProjectFinding) = .empty;
    defer deinitFound(&found);
    try check(testing.allocator, &files, .{}, &found);
    try testing.expectEqual(@as(usize, 0), found.items.len);
}

test "no-unused-functions: reports the function name and position" {
    var files = [_]rule.SourceFile{try testFile("src/a.zig", "pub fn main() void {}\nfn dead() void {}\n")};
    defer deinitFiles(&files);
    var found: std.ArrayList(rule.ProjectFinding) = .empty;
    defer deinitFound(&found);
    try check(testing.allocator, &files, .{ .unused_functions = true }, &found);
    try testing.expectEqual(@as(usize, 1), found.items.len);
    try testing.expectEqualStrings("src/a.zig", found.items[0].path);
    try testing.expectEqual(@as(u32, 2), found.items[0].diagnostic.line);
    try testing.expectEqual(@as(u32, 4), found.items[0].diagnostic.column);
    try testing.expectEqualStrings("function 'dead' is never used", found.items[0].diagnostic.message);
    try testing.expectEqualStrings(id, found.items[0].diagnostic.rule_id);
}

test "no-unused-functions: fingerprint says off or which pub policy is active" {
    const off = try fingerprint(testing.allocator, .{});
    defer testing.allocator.free(off);
    try testing.expectEqualStrings("off", off);

    const check_pub = try fingerprint(testing.allocator, .{ .unused_functions = true });
    defer testing.allocator.free(check_pub);
    try testing.expectEqualStrings("pub=check", check_pub);

    const ignore_pub = try fingerprint(testing.allocator, .{
        .unused_functions = true,
        .unused_functions_ignore_pub = true,
    });
    defer testing.allocator.free(ignore_pub);
    try testing.expectEqualStrings("pub=ignore", ignore_pub);
}

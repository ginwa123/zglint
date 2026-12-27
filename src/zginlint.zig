//! zginlint — a linter for Zig source, in the shape of ESLint.
//! A per-file rule takes source text; a project rule takes every file. Both
//! append diagnostics, and everything else is shared here. See README.md.

const std = @import("std");
const comment_scan = @import("comment_scan.zig");
const diagnostic = @import("diagnostic.zig");
const io_util = @import("io_util.zig");
const options_mod = @import("options.zig");
const rule = @import("rule.zig");
const max_comment_lines = @import("rules/max_comment_lines.zig");
const no_catch_unreachable = @import("rules/no_catch_unreachable.zig");
const no_std_log_warn = @import("rules/no_std_log_warn.zig");
const no_unused_declarations = @import("rules/no_unused_declarations.zig");
const no_unused_functions = @import("rules/no_unused_functions.zig");

pub const Diagnostic = diagnostic.Diagnostic;
pub const Options = options_mod.Options;
pub const defaults = options_mod.defaults;
pub const SourceFile = rule.SourceFile;
pub const ProjectFinding = rule.ProjectFinding;

/// Every rule this linter runs, in report order.
pub const rules = [_]rule.Rule{
    max_comment_lines.declaration,
    no_catch_unreachable.declaration,
    no_std_log_warn.declaration,
};

/// Rules that need every file in the project. They run only when enabled.
pub const project_rules = [_]rule.ProjectRule{
    no_unused_functions.declaration,
    no_unused_declarations.declaration,
};

/// Every diagnostic a single file produced, with the path it came from.
pub const FileFindings = struct {
    /// The path as the caller spelled it: relative when the argument was.
    path: []const u8,
    diagnostics: []Diagnostic,

    pub fn deinit(self: *FileFindings, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        diagnostic.deinitAll(allocator, self.diagnostics);
        self.* = .{ .path = &.{}, .diagnostics = &.{} };
    }
};

/// Free a result set built by `lintPaths`.
pub fn deinitFindings(allocator: std.mem.Allocator, reports: []FileFindings) void {
    for (reports) |*report| report.deinit(allocator);
    allocator.free(reports);
}

/// Lint source text with every rule. Diagnostics come back in source order,
/// whatever order the rules ran in.
pub fn lintSource(allocator: std.mem.Allocator, source: []const u8, options: Options) ![]Diagnostic {
    var found: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (found.items) |*item| item.deinit(allocator);
        found.deinit(allocator);
    }
    for (rules) |declaration| try declaration.check(allocator, source, options, &found);
    std.mem.sort(Diagnostic, found.items, {}, byPosition);
    return found.toOwnedSlice(allocator);
}

/// A rule's options as a string, with the rule it belongs to.
pub const Fingerprint = struct {
    rule_id: []const u8,
    text: []const u8,
};

/// The options every rule was read with, for a pin to record and a check to
/// compare. Owned by `deinitFingerprints`.
pub fn fingerprints(allocator: std.mem.Allocator, options: Options) ![]Fingerprint {
    const prints = try allocator.alloc(Fingerprint, rules.len + project_rules.len);
    var done: usize = 0;
    errdefer {
        for (prints[0..done]) |item| allocator.free(item.text);
        allocator.free(prints);
    }
    for (rules, 0..) |declaration, index| {
        prints[index] = .{
            .rule_id = declaration.id,
            .text = try declaration.fingerprint(allocator, options),
        };
        done = index + 1;
    }
    for (project_rules, 0..) |declaration, offset| {
        const index = rules.len + offset;
        prints[index] = .{
            .rule_id = declaration.id,
            .text = try declaration.fingerprint(allocator, options),
        };
        done = index + 1;
    }
    return prints;
}

pub fn deinitFingerprints(allocator: std.mem.Allocator, prints: []Fingerprint) void {
    for (prints) |item| allocator.free(item.text);
    allocator.free(prints);
}

/// Lint every `.zig` file under `paths`, sorted by path so a run is
/// reproducible whatever order the filesystem hands its entries back in.
/// Per-file rules run first; enabled project rules then see every source.
pub fn lintPaths(
    allocator: std.mem.Allocator,
    io: std.Io,
    paths: []const []const u8,
    options: Options,
) ![]FileFindings {
    var sources: std.ArrayList(SourceFile) = .empty;
    defer {
        deinitSources(allocator, sources.items);
        sources.deinit(allocator);
    }
    for (paths) |path| try collectPath(allocator, io, path, &sources);
    std.mem.sort(SourceFile, sources.items, {}, bySourcePath);

    var builders: std.ArrayList(ReportBuilder) = .empty;
    defer {
        for (builders.items) |*builder| builder.deinit(allocator);
        builders.deinit(allocator);
    }
    for (sources.items) |file| {
        const found = try lintSource(allocator, file.source, options);
        defer allocator.free(found);
        const path = try allocator.dupe(u8, file.path);
        errdefer allocator.free(path);
        var diagnostics: std.ArrayList(Diagnostic) = .empty;
        errdefer {
            for (diagnostics.items) |*item| item.deinit(allocator);
            diagnostics.deinit(allocator);
        }
        for (found) |item| try diagnostics.append(allocator, item);
        try builders.append(allocator, .{ .path = path, .diagnostics = diagnostics });
    }

    var project_findings: std.ArrayList(ProjectFinding) = .empty;
    defer {
        for (project_findings.items) |*item| item.deinit(allocator);
        project_findings.deinit(allocator);
    }
    for (project_rules) |declaration| {
        if (!declaration.enabled(options)) continue;
        try declaration.check(allocator, sources.items, options, &project_findings);
    }
    for (project_findings.items) |*item| {
        const index = findBuilder(builders.items, item.path) orelse return error.UnknownProjectPath;
        try builders.items[index].diagnostics.append(allocator, item.diagnostic);
        item.diagnostic = .{ .rule_id = &.{}, .line = 0, .message = &.{} };
        allocator.free(item.path);
        item.path = &.{};
    }
    for (builders.items) |*builder| {
        std.mem.sort(Diagnostic, builder.diagnostics.items, {}, byPosition);
    }

    var reports = try allocator.alloc(FileFindings, builders.items.len);
    var done: usize = 0;
    errdefer {
        for (reports[0..done]) |*report| report.deinit(allocator);
        allocator.free(reports);
    }
    for (builders.items, 0..) |*builder, index| {
        reports[index] = .{
            .path = builder.path,
            .diagnostics = try builder.diagnostics.toOwnedSlice(allocator),
        };
        builder.path = &.{};
        done = index + 1;
    }
    return reports;
}

const ReportBuilder = struct {
    path: []u8,
    diagnostics: std.ArrayList(Diagnostic),

    fn deinit(self: *ReportBuilder, allocator: std.mem.Allocator) void {
        if (self.path.len != 0) allocator.free(self.path);
        for (self.diagnostics.items) |*item| item.deinit(allocator);
        self.diagnostics.deinit(allocator);
        self.* = .{ .path = &.{}, .diagnostics = .empty };
    }
};

fn findBuilder(builders: []const ReportBuilder, path: []const u8) ?usize {
    for (builders, 0..) |builder, index| {
        if (std.mem.eql(u8, builder.path, path)) return index;
    }
    return null;
}

fn deinitSources(allocator: std.mem.Allocator, sources: []SourceFile) void {
    for (sources) |*file| file.deinit(allocator);
}

fn bySourcePath(_: void, left: SourceFile, right: SourceFile) bool {
    return std.mem.lessThan(u8, left.path, right.path);
}

/// One path argument: a file lints as itself, a directory lints recursively.
/// Project-wide rules are not run by this single-path entry point.
pub fn lintPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    options: Options,
    out: *std.ArrayList(FileFindings),
) !void {
    var sources: std.ArrayList(SourceFile) = .empty;
    defer {
        deinitSources(allocator, sources.items);
        sources.deinit(allocator);
    }
    try collectPath(allocator, io, path, &sources);
    try lintSourcesInto(allocator, sources.items, options, out);
}

/// Lint a directory's tree, reporting children under `display_path`.
pub fn lintDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    display_path: []const u8,
    options: Options,
    out: *std.ArrayList(FileFindings),
) !void {
    var sources: std.ArrayList(SourceFile) = .empty;
    defer {
        deinitSources(allocator, sources.items);
        sources.deinit(allocator);
    }
    try collectDir(allocator, io, dir, display_path, &sources);
    try lintSourcesInto(allocator, sources.items, options, out);
}

fn lintSourcesInto(
    allocator: std.mem.Allocator,
    sources: []const SourceFile,
    options: Options,
    out: *std.ArrayList(FileFindings),
) !void {
    for (sources) |file| {
        const found = try lintSource(allocator, file.source, options);
        errdefer {
            for (found) |*item| item.deinit(allocator);
            allocator.free(found);
        }
        const path = try allocator.dupe(u8, file.path);
        errdefer allocator.free(path);
        try out.append(allocator, .{ .path = path, .diagnostics = found });
    }
}

fn collectPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    out: *std.ArrayList(SourceFile),
) !void {
    const dir = openRootDir(io, path) catch {
        return collectFile(allocator, io, path, path, out);
    };
    defer dir.close(io);
    try collectDir(allocator, io, dir, path, out);
}

fn collectDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    display_path: []const u8,
    out: *std.ArrayList(SourceFile),
) !void {
    try collectTree(allocator, io, dir, display_path, out, 0);
}

const zig_extension = ".zig";
/// Directory names never worth descending into. A tree that carries a
/// build directory has thousands of copies of the same file in it.
const skipped_dirs = [_][]const u8{ ".git", ".zig-cache", "zig-out" };
/// Depth guard, so a pathological tree fails loudly instead of hanging.
const max_depth = 64;

fn collectTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    display_path: []const u8,
    out: *std.ArrayList(SourceFile),
    depth: usize,
) !void {
    if (depth > max_depth) return error.TreeTooDeep;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (isSkippedDir(entry.name)) continue;
                const child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
                defer child.close(io);
                const child_path = try io_util.join(allocator, display_path, entry.name);
                defer allocator.free(child_path);
                try collectTree(allocator, io, child, child_path, out, depth + 1);
            },
            .file => try collectEntry(allocator, io, dir, entry, display_path, out),
            // A kind this filesystem could not classify is still worth a
            // look: skipping it would report a clean tree it never read.
            .unknown => {
                if (isSkippedDir(entry.name)) continue;
                const child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch {
                    try collectEntry(allocator, io, dir, entry, display_path, out);
                    continue;
                };
                defer child.close(io);
                const child_path = try io_util.join(allocator, display_path, entry.name);
                defer allocator.free(child_path);
                try collectTree(allocator, io, child, child_path, out, depth + 1);
            },
            else => continue,
        }
    }
}

fn collectEntry(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    entry: std.Io.Dir.Entry,
    display_path: []const u8,
    out: *std.ArrayList(SourceFile),
) !void {
    if (!std.mem.endsWith(u8, entry.name, zig_extension)) return;
    const path = try io_util.join(allocator, display_path, entry.name);
    errdefer allocator.free(path);
    const raw = try dir.readFileAlloc(io, entry.name, allocator, .unlimited);
    defer allocator.free(raw);
    const source = try io_util.dupeZ(allocator, raw);
    errdefer allocator.free(source);
    try out.append(allocator, .{ .path = path, .source = source });
}

fn collectFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    read_path: []const u8,
    display_path: []const u8,
    out: *std.ArrayList(SourceFile),
) !void {
    const path = try allocator.dupe(u8, display_path);
    errdefer allocator.free(path);
    const raw = try io_util.readFileAlloc(allocator, io, read_path);
    defer allocator.free(raw);
    const source = try io_util.dupeZ(allocator, raw);
    errdefer allocator.free(source);
    try out.append(allocator, .{ .path = path, .source = source });
}

fn openRootDir(io: std.Io, path: []const u8) !std.Io.Dir {
    if (std.fs.path.isAbsolute(path)) return std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    return std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
}

fn isSkippedDir(name: []const u8) bool {
    for (skipped_dirs) |skipped| if (std.mem.eql(u8, skipped, name)) return true;
    return false;
}

fn byPosition(_: void, left: Diagnostic, right: Diagnostic) bool {
    if (left.line != right.line) return left.line < right.line;
    if (left.column != right.column) return left.column < right.column;
    return std.mem.lessThan(u8, left.rule_id, right.rule_id);
}

const testing = std.testing;

fn writeFixtureTree(dir: std.Io.Dir) !void {
    try dir.createDirPath(testing.io, "nested");
    try dir.writeFile(testing.io, .{
        .sub_path = "clean.zig",
        .data = "// one\n// two\n// three\nconst x = 1;\n",
    });
    try dir.writeFile(testing.io, .{
        .sub_path = "nested/long.zig",
        .data = "// one\n// two\n// three\n// four\n",
    });
    try dir.writeFile(testing.io, .{
        .sub_path = "nested/notes.md",
        .data = "// one\n// two\n// three\n// four\n",
    });
}

fn rootOf(tmp: *testing.TmpDir, buffer: []u8) ![]const u8 {
    return buffer[0..try tmp.dir.realPath(testing.io, buffer)];
}

fn freeDiagnostics(diagnostics: []Diagnostic) void {
    for (diagnostics) |*item| item.deinit(testing.allocator);
    testing.allocator.free(diagnostics);
}

test "zginlint: lintSource reports the long block of a source string" {
    const found = try lintSource(testing.allocator, "// a\n// b\n// c\n// d\n", .{});
    defer freeDiagnostics(found);
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqual(@as(u32, 1), found[0].line);
}

test "zginlint: lintPaths walks nested directories and only .zig files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixtureTree(tmp.dir);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{});
    defer deinitFindings(testing.allocator, reports);

    try testing.expectEqual(@as(usize, 2), reports.len);
    // The clean file comes first by path, and it is REPORTED: a file with no finding is still a
    // file that was read, which is what the CLI's "N file(s)" counts.
    try testing.expect(std.mem.endsWith(u8, reports[0].path, "clean.zig"));
    try testing.expectEqual(@as(usize, 0), reports[0].diagnostics.len);
    try testing.expect(std.mem.endsWith(u8, reports[1].path, "nested/long.zig"));
    try testing.expectEqual(@as(usize, 1), reports[1].diagnostics.len);
}

test "zginlint: lintPaths sorts its report by path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixtureTree(tmp.dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "aaa.zig", .data = "// a\n// b\n// c\n// d\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{});
    defer deinitFindings(testing.allocator, reports);

    try testing.expectEqual(@as(usize, 3), reports.len);
    try testing.expect(std.mem.endsWith(u8, reports[0].path, "aaa.zig"));
    try testing.expect(std.mem.endsWith(u8, reports[1].path, "clean.zig"));
    try testing.expect(std.mem.endsWith(u8, reports[2].path, "nested/long.zig"));
}

test "zginlint: a clean tree reports the one file it read, with no findings" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "clean.zig", .data = "// one\n// two\n// three\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{});
    defer deinitFindings(testing.allocator, reports);
    try testing.expectEqual(@as(usize, 1), reports.len);
    try testing.expectEqual(@as(usize, 0), reports[0].diagnostics.len);
}

test "zginlint: a single file path lints that file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "long.zig", .data = "// a\n// b\n// c\n// d\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);
    const file = try std.fmt.allocPrint(testing.allocator, "{s}/long.zig", .{root});
    defer testing.allocator.free(file);

    const reports = try lintPaths(testing.allocator, testing.io, &.{file}, .{});
    defer deinitFindings(testing.allocator, reports);

    try testing.expectEqual(@as(usize, 1), reports.len);
    try testing.expectEqualStrings(file, reports[0].path);
}

test "zginlint: the ceiling reaches the rule through Options" {
    const found = try lintSource(testing.allocator, "// a\n// b\n", .{ .max_comment_lines = 1 });
    defer freeDiagnostics(found);
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expect(std.mem.indexOf(u8, found[0].message, "max is 1") != null);
}

test "zginlint: every rule runs on the same source" {
    const source = "// one\n// two\n// three\n// four\nconst x = g() catch" ++ " " ++ "unreachable;\n";
    const found = try lintSource(testing.allocator, source, .{});
    defer freeDiagnostics(found);

    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqualStrings("zginlint/max-comment-lines", found[0].rule_id);
    try testing.expectEqualStrings("zginlint/no-catch-unreachable", found[1].rule_id);
}

test "zginlint: diagnostics come back in source order, not rule order" {
    const source = "const x = g() catch" ++ " " ++ "unreachable;\n// a\n// b\n// c\n// d\n";
    const found = try lintSource(testing.allocator, source, .{});
    defer freeDiagnostics(found);

    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqualStrings("zginlint/no-catch-unreachable", found[0].rule_id);
    try testing.expectEqual(@as(u32, 1), found[0].line);
    try testing.expectEqual(@as(u32, 2), found[1].line);
}

test "zginlint: a missing path is an error, not an empty report" {
    const reports = lintPaths(testing.allocator, testing.io, &.{"no/such/path/here.zig"}, .{});
    try testing.expectError(error.FileNotFound, reports);
}

test "zginlint: a build directory is not descended into" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "zig-out");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "zig-out/copy.zig", .data = "// a\n// b\n// c\n// d\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{});
    defer deinitFindings(testing.allocator, reports);
    try testing.expectEqual(@as(usize, 0), reports.len);
}

test "zginlint: lintPath and lintDir remain single-path per-file entry points" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "long.zig", .data = "// a\n// b\n// c\n// d\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    var by_path: std.ArrayList(FileFindings) = .empty;
    defer {
        for (by_path.items) |*report| report.deinit(testing.allocator);
        by_path.deinit(testing.allocator);
    }
    try lintPath(testing.allocator, testing.io, root, .{}, &by_path);
    try testing.expectEqual(@as(usize, 1), by_path.items.len);
    try testing.expectEqual(@as(usize, 1), by_path.items[0].diagnostics.len);

    var by_dir: std.ArrayList(FileFindings) = .empty;
    defer {
        for (by_dir.items) |*report| report.deinit(testing.allocator);
        by_dir.deinit(testing.allocator);
    }
    const iterable = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
    defer iterable.close(testing.io);
    try lintDir(testing.allocator, testing.io, iterable, "fixture", .{}, &by_dir);
    try testing.expectEqual(@as(usize, 1), by_dir.items.len);
    try testing.expectEqual(@as(usize, 1), by_dir.items[0].diagnostics.len);
}

test "zginlint: unused functions stay off unless the option enables them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.zig", .data = "pub fn main() void {}\nfn dead() void {}\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const off = try lintPaths(testing.allocator, testing.io, &.{root}, .{});
    defer deinitFindings(testing.allocator, off);
    try testing.expectEqual(@as(usize, 0), off[0].diagnostics.len);

    const on = try lintPaths(testing.allocator, testing.io, &.{root}, .{ .unused_functions = true });
    defer deinitFindings(testing.allocator, on);
    try testing.expectEqual(@as(usize, 1), on[0].diagnostics.len);
    try testing.expectEqualStrings("zginlint/no-unused-functions", on[0].diagnostics[0].rule_id);
    try testing.expectEqualStrings("function 'dead' is never used", on[0].diagnostics[0].message);
}

test "zginlint: project findings merge with per-file findings in source order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = "// one\n// two\n// three\n// four\nfn dead() void {}\n",
    });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{ .unused_functions = true });
    defer deinitFindings(testing.allocator, reports);
    try testing.expectEqual(@as(usize, 1), reports.len);
    try testing.expectEqual(@as(usize, 2), reports[0].diagnostics.len);
    try testing.expectEqualStrings("zginlint/max-comment-lines", reports[0].diagnostics[0].rule_id);
    try testing.expectEqualStrings("zginlint/no-unused-functions", reports[0].diagnostics[1].rule_id);
}

test "zginlint: an imported but unused function is a project finding" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "main.zig",
        .data = "const util = @import(\"util.zig\");\npub fn main() void {}\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "util.zig",
        .data = "pub fn imported_but_unused() void {}\n",
    });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{ .unused_functions = true });
    defer deinitFindings(testing.allocator, reports);
    try testing.expectEqual(@as(usize, 2), reports.len);
    try testing.expectEqual(@as(usize, 0), reports[0].diagnostics.len);
    try testing.expectEqual(@as(usize, 1), reports[1].diagnostics.len);
    try testing.expectEqualStrings("function 'imported_but_unused' is never used", reports[1].diagnostics[0].message);
}

test "zginlint: a parse error fails the unused-function run closed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.zig", .data = "fn broken( {\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    try testing.expectError(
        error.ParseFailed,
        lintPaths(testing.allocator, testing.io, &.{root}, .{ .unused_functions = true }),
    );
}

test "zginlint: unused declarations include types and constants" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = "const Unused = struct {};\nconst n = 1;\npub fn main() void {}\nfn dead() void {}\n",
    });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{ .unused_declarations = true });
    defer deinitFindings(testing.allocator, reports);
    try testing.expectEqual(@as(usize, 3), reports[0].diagnostics.len);
    try testing.expectEqualStrings("type 'Unused' is never used", reports[0].diagnostics[0].message);
    try testing.expectEqualStrings("declaration 'n' is never used", reports[0].diagnostics[1].message);
    try testing.expectEqualStrings("function 'dead' is never used", reports[0].diagnostics[2].message);
    try testing.expectEqualStrings("zginlint/no-unused-declarations", reports[0].diagnostics[0].rule_id);
}

test "zginlint: both unused rules do not report a function twice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = "const Unused = struct {};\nfn dead() void {}\n",
    });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try rootOf(&tmp, &path_buffer);

    const reports = try lintPaths(testing.allocator, testing.io, &.{root}, .{
        .unused_functions = true,
        .unused_declarations = true,
    });
    defer deinitFindings(testing.allocator, reports);
    try testing.expectEqual(@as(usize, 2), reports[0].diagnostics.len);
    try testing.expectEqualStrings("zginlint/no-unused-declarations", reports[0].diagnostics[0].rule_id);
    try testing.expectEqualStrings("zginlint/no-unused-functions", reports[0].diagnostics[1].rule_id);
}

test "zginlint: fingerprints cover every rule and carry their options" {
    const prints = try fingerprints(testing.allocator, .{ .max_comment_lines = 2 });
    defer deinitFingerprints(testing.allocator, prints);

    try testing.expectEqual(rules.len + project_rules.len, prints.len);
    try testing.expectEqualStrings("zginlint/max-comment-lines", prints[0].rule_id);
    try testing.expectEqualStrings("max=2", prints[0].text);
    try testing.expectEqualStrings("zginlint/no-catch-unreachable", prints[1].rule_id);
    try testing.expectEqualStrings(rule.no_options, prints[1].text);
    try testing.expectEqualStrings("zginlint/no-unused-functions", prints[3].rule_id);
    try testing.expectEqualStrings("off", prints[3].text);
    try testing.expectEqualStrings("zginlint/no-unused-declarations", prints[4].rule_id);
    try testing.expectEqualStrings("off", prints[4].text);
}

test "zginlint: defaults are reachable from the library root" {
    try testing.expectEqual(@as(u32, 3), defaults.max_comment_lines);
}

test "zginlint: comment_scan is reachable from the library root" {
    const blocks = try comment_scan.commentBlocks(testing.allocator, "// one\nconst x = 1;\n");
    defer testing.allocator.free(blocks);
    try testing.expectEqual(@as(u32, 1), blocks[0].line_count);
}

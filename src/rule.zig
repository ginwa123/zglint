//! What a rule is: an id, an options fingerprint, and the check itself.
//! The engine owns the walk, the ordering and the report, and runs the rules
//! listed in `zginlint.rules` and `zginlint.project_rules`.

const std = @import("std");
const diagnostic = @import("diagnostic.zig");
const options_mod = @import("options.zig");

pub const Diagnostic = diagnostic.Diagnostic;
pub const Options = options_mod.Options;

/// One `.zig` file read for a project-wide rule. The engine owns both slices.
pub const SourceFile = struct {
    /// The path as the caller spelled it, relative when the argument was.
    path: []u8,
    /// NUL-terminated so `std.zig.Ast.parse` can borrow it without a copy.
    source: [:0]u8,

    pub fn deinit(self: *SourceFile, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.source);
        self.* = .{ .path = &.{}, .source = @constCast(&[0:0]u8{}) };
    }
};

/// A finding from a project-wide rule, with the file it belongs to.
pub const ProjectFinding = struct {
    /// Owned by this finding.
    path: []u8,
    diagnostic: Diagnostic,

    pub fn deinit(self: *ProjectFinding, allocator: std.mem.Allocator) void {
        if (self.path.len != 0) allocator.free(self.path);
        self.diagnostic.deinit(allocator);
        self.* = .{ .path = &.{}, .diagnostic = .{ .rule_id = &.{}, .line = 0, .message = &.{} } };
    }
};

pub const Rule = struct {
    /// ESLint-shaped id, e.g. `zginlint/max-comment-lines`.
    id: []const u8,
    /// The options this rule was read with, as a short string (`max=3`, or
    /// `-` for a rule with none).
    fingerprint: *const fn (allocator: std.mem.Allocator, options: Options) anyerror![]u8,
    /// Append one diagnostic per finding in `source`.
    check: *const fn (
        allocator: std.mem.Allocator,
        source: []const u8,
        options: Options,
        out: *std.ArrayList(Diagnostic),
    ) anyerror!void,
};

/// The fingerprint of a rule that has no options.
pub const no_options = "-";

/// A rule that needs every file in the project, not one source string.
pub const ProjectRule = struct {
    /// ESLint-shaped id, e.g. `zginlint/no-unused-functions`.
    id: []const u8,
    /// The options this rule was read with, as a short string (`off`, or
    /// `pub=check` / `pub=ignore`).
    fingerprint: *const fn (allocator: std.mem.Allocator, options: Options) anyerror![]u8,
    /// Whether this rule should run for these options.
    enabled: *const fn (options: Options) bool,
    /// Append one finding per site in the project.
    check: *const fn (
        allocator: std.mem.Allocator,
        files: []const SourceFile,
        options: Options,
        out: *std.ArrayList(ProjectFinding),
    ) anyerror!void,
};

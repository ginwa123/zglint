//! The options every rule is read with: one struct, not one per rule, so
//! adding a rule adds a field here while the CLI keeps a flat flag set.

const std = @import("std");

pub const Options = struct {
    /// Ceiling on the lines one comment block may span.
    max_comment_lines: u32 = 3,
    /// Run the project-wide unused-function analysis. Off by default.
    unused_functions: bool = false,
    /// Treat `pub` declarations as roots instead of candidates.
    unused_functions_ignore_pub: bool = false,
    /// Run the project-wide unused-declaration analysis. Off by default.
    unused_declarations: bool = false,
    /// Treat `pub` declarations as roots for the declaration rule.
    unused_declarations_ignore_pub: bool = false,
};

/// The defaults, for a caller that has no flags to apply.
pub const defaults: Options = .{};

test "options: the comment-block ceiling defaults to three" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 3), defaults.max_comment_lines);
}

test "options: unused-function analysis is off by default" {
    const testing = std.testing;
    try testing.expect(!defaults.unused_functions);
    try testing.expect(!defaults.unused_functions_ignore_pub);
    try testing.expect(!defaults.unused_declarations);
    try testing.expect(!defaults.unused_declarations_ignore_pub);
}

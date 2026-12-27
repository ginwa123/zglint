//! Project-wide unused-declaration analysis.
//! Imports are not uses: a declaration is live only when a root reaches it
//! through an actual reference. Anything ambiguous is treated as used.

const std = @import("std");
const io_util = @import("io_util.zig");
const rule = @import("rule.zig");
const Ast = std.zig.Ast;

pub const Options = struct {
    /// Treat `pub` declarations as roots instead of candidates.
    ignore_pub: bool = false,
    /// Report unused functions as well as other declarations.
    include_functions: bool = true,
    /// Report unused types, constants, variables, and import aliases.
    include_declarations: bool = false,
};

pub const DeclKind = enum { function, type_decl, declaration };

pub const Finding = struct {
    /// Owned by this finding.
    path: []u8,
    line: u32,
    column: u32,
    /// Owned by this finding.
    name: []u8,
    kind: DeclKind,

    pub fn deinit(self: *Finding, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.name);
        self.* = .{ .path = &.{}, .line = 0, .column = 0, .name = &.{}, .kind = .declaration };
    }
};

/// The one-line diagnostic message for a finding.
pub fn message(allocator: std.mem.Allocator, finding: Finding) ![]u8 {
    const noun = switch (finding.kind) {
        .function => "function",
        .type_decl => "type",
        .declaration => "declaration",
    };
    return std.fmt.allocPrint(allocator, "{s} '{s}' is never used", .{ noun, finding.name });
}

pub fn deinitFindings(allocator: std.mem.Allocator, findings: []Finding) void {
    for (findings) |*item| item.deinit(allocator);
    allocator.free(findings);
}

const Container = struct {
    node: Ast.Node.Index,
    file_index: usize,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    parent: ?usize = null,
    name: []const u8 = "",
    name_owned: ?[]u8 = null,
    path: []u8,

    fn deinit(self: *Container, allocator: std.mem.Allocator) void {
        if (self.name_owned) |owned| allocator.free(owned);
        allocator.free(self.path);
        self.* = undefined;
    }
};

const ItemKind = enum { function, variable, test_block, comptime_block };

const Item = struct {
    kind: ItemKind,
    decl_kind: DeclKind = .declaration,
    file_index: usize,
    name: []const u8,
    container_path: []u8,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
    name_tok: ?Ast.TokenIndex = null,
    decl_start_tok: ?Ast.TokenIndex = null,
    decl_end_tok: ?Ast.TokenIndex = null,
    is_pub: bool = false,
    is_export: bool = false,
    is_root: bool = false,
    is_candidate: bool = false,
    import_path: ?[]u8 = null,
    import_member: ?[]u8 = null,
    container_target: ?[]u8 = null,
    body_start_tok: ?Ast.TokenIndex = null,
    body_end_tok: ?Ast.TokenIndex = null,
    parent_function: ?usize = null,
    path_ready: bool = true,

    fn deinit(self: *Item, allocator: std.mem.Allocator) void {
        allocator.free(self.container_path);
        if (self.import_path) |owned| allocator.free(owned);
        if (self.import_member) |owned| allocator.free(owned);
        if (self.container_target) |owned| allocator.free(owned);
        self.* = undefined;
    }
};

const FnRec = struct {
    node: Ast.Node.Index,
    decl_start: Ast.TokenIndex,
    decl_end: Ast.TokenIndex,
    body_start: Ast.TokenIndex,
    body_end: Ast.TokenIndex,
    name: []const u8,
    name_tok: Ast.TokenIndex,
    is_pub: bool,
    is_export: bool,
};

const Target = struct {
    file_index: usize,
    container_path: []const u8,
};

const Range = struct {
    start: Ast.TokenIndex,
    end: Ast.TokenIndex,
};

/// Find every function that no root can reach. `files` must be sorted by path.
pub fn analyze(
    allocator: std.mem.Allocator,
    files: []const rule.SourceFile,
    options: Options,
) ![]Finding {
    if (files.len == 0) return allocator.alloc(Finding, 0);

    var resolved_paths = try allocator.alloc([]u8, files.len);
    var resolved_done: usize = 0;
    defer {
        for (resolved_paths[0..resolved_done]) |path| allocator.free(path);
        allocator.free(resolved_paths);
    }
    for (files, 0..) |file, index| {
        const resolved = try std.fs.path.resolve(allocator, &.{file.path});
        normalizeSeparators(resolved);
        resolved_paths[index] = resolved;
        resolved_done = index + 1;
    }

    var trees = try allocator.alloc(Ast, files.len);
    var trees_done: usize = 0;
    defer {
        for (trees[0..trees_done]) |*tree| tree.deinit(allocator);
        allocator.free(trees);
    }

    var items: std.ArrayList(Item) = .empty;
    defer {
        for (items.items) |*item| item.deinit(allocator);
        items.deinit(allocator);
    }
    var containers: std.ArrayList(Container) = .empty;
    defer {
        for (containers.items) |*container| container.deinit(allocator);
        containers.deinit(allocator);
    }

    for (files, 0..) |file, file_index| {
        var tree = if (comptime @hasDecl(Ast, "ParseOptions"))
            try Ast.parse(allocator, file.source, .{})
        else
            try Ast.parse(allocator, file.source, .zig);
        if (tree.errors.len != 0) {
            tree.deinit(allocator);
            return error.ParseFailed;
        }
        trees[file_index] = tree;
        trees_done = file_index + 1;
        try collectFile(
            allocator,
            &trees[file_index],
            file.path,
            file_index,
            options,
            &items,
            &containers,
        );
    }

    const edges = try allocator.alloc(std.ArrayList(usize), items.items.len);
    for (edges) |*list| list.* = .empty;
    defer {
        for (edges) |*list| list.deinit(allocator);
        allocator.free(edges);
    }

    var analyzer: Analyzer = .{
        .allocator = allocator,
        .files = files,
        .resolved_paths = resolved_paths,
        .trees = trees,
        .items = items.items,
        .containers = containers.items,
        .edges = edges,
    };
    for (items.items, 0..) |_, index| try analyzer.scanItem(index);

    var reachable = try allocator.alloc(bool, items.items.len);
    defer allocator.free(reachable);
    @memset(reachable, false);
    var queue: std.ArrayList(usize) = .empty;
    defer queue.deinit(allocator);
    for (items.items, 0..) |item, index| {
        if (!item.is_root) continue;
        reachable[index] = true;
        try queue.append(allocator, index);
    }
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const from = queue.items[head];
        for (edges[from].items) |to| {
            if (reachable[to]) continue;
            reachable[to] = true;
            try queue.append(allocator, to);
        }
    }

    var findings: std.ArrayList(Finding) = .empty;
    errdefer {
        for (findings.items) |*finding| finding.deinit(allocator);
        findings.deinit(allocator);
    }
    for (items.items, 0..) |item, index| {
        if (!item.is_candidate or reachable[index]) continue;
        const report = switch (item.kind) {
            .function => options.include_functions,
            .variable => options.include_declarations,
            else => false,
        };
        if (!report) continue;
        const tree = &trees[item.file_index];
        const name_tok = item.name_tok orelse item.start_tok;
        const location = tree.tokenLocation(0, name_tok);
        const path = try allocator.dupe(u8, files[item.file_index].path);
        errdefer allocator.free(path);
        const name = try allocator.dupe(u8, item.name);
        errdefer allocator.free(name);
        try findings.append(allocator, .{
            .path = path,
            .line = @intCast(location.line + 1),
            .column = @intCast(location.column + 1),
            .name = name,
            .kind = item.decl_kind,
        });
    }
    std.mem.sort(Finding, findings.items, {}, findingLess);
    return findings.toOwnedSlice(allocator);
}

fn findingLess(_: void, left: Finding, right: Finding) bool {
    if (!std.mem.eql(u8, left.path, right.path)) return std.mem.lessThan(u8, left.path, right.path);
    if (left.line != right.line) return left.line < right.line;
    if (left.column != right.column) return left.column < right.column;
    return std.mem.lessThan(u8, left.name, right.name);
}

fn normalizeSeparators(path: []u8) void {
    for (path) |*byte| {
        if (byte.* == '\\') byte.* = '/';
    }
}

fn collectFile(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    file_path: []const u8,
    file_index: usize,
    options: Options,
    items: *std.ArrayList(Item),
    containers: *std.ArrayList(Container),
) !void {
    const base_container = containers.items.len;
    const base_item = items.items.len;

    var fn_recs: std.ArrayList(FnRec) = .empty;
    defer fn_recs.deinit(allocator);
    for (1..tree.nodes.len) |node_index| {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        if (tree.nodeTag(node) != .fn_decl) continue;
        var proto_buf: [1]Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buf, node) orelse continue;
        const name_tok = proto.name_token orelse continue;
        const body = tree.nodeData(node).node_and_node[1];
        const export_token = proto.extern_export_inline_token;
        const is_export = if (export_token) |tok|
            std.mem.eql(u8, tree.tokenSlice(tok), "export")
        else
            false;
        try fn_recs.append(allocator, .{
            .node = node,
            .decl_start = tree.firstToken(node),
            .decl_end = tree.lastToken(node),
            .body_start = tree.firstToken(body),
            .body_end = tree.lastToken(body),
            .name = tree.tokenSlice(name_tok),
            .name_tok = name_tok,
            .is_pub = proto.visib_token != null,
            .is_export = is_export,
        });
    }

    try collectContainers(allocator, tree, file_index, fn_recs.items, containers, base_container);

    // Functions become items first, so local indices map to `base_item + i`.
    var fn_item_indices = try allocator.alloc(usize, fn_recs.items.len);
    defer allocator.free(fn_item_indices);
    for (fn_recs.items, 0..) |rec, local_index| {
        const container_idx = innermostContainer(containers.items, base_container, rec.decl_start, rec.decl_end);
        var parent_fn: ?usize = null;
        for (fn_recs.items, 0..) |other, other_index| {
            if (other_index == local_index) continue;
            if (!contains(other.body_start, other.body_end, rec.body_start, rec.body_end)) continue;
            if (parent_fn == null or rangeLen(other.body_start, other.body_end) <
                rangeLen(fn_recs.items[parent_fn.?].body_start, fn_recs.items[parent_fn.?].body_end))
            {
                parent_fn = other_index;
            }
        }
        const is_main = std.mem.eql(u8, rec.name, "main");
        const is_build = std.mem.eql(u8, rec.name, "build") and
            std.mem.eql(u8, std.fs.path.basename(file_path), "build.zig");
        const is_root = rec.is_export or is_main or is_build or
            (options.ignore_pub and rec.is_pub);
        const path = try allocator.dupe(u8, containers.items[container_idx].path);
        errdefer allocator.free(path);
        try items.append(allocator, .{
            .kind = .function,
            .decl_kind = .function,
            .file_index = file_index,
            .name = rec.name,
            .container_path = path,
            .start_tok = rec.decl_start,
            .end_tok = rec.decl_end,
            .name_tok = rec.name_tok,
            .is_pub = rec.is_pub,
            .is_export = rec.is_export,
            .is_root = is_root,
            .is_candidate = !is_root,
            .body_start_tok = rec.body_start,
            .body_end_tok = rec.body_end,
            .parent_function = if (parent_fn) |p| base_item + p else null,
            .path_ready = parent_fn == null,
        });
        fn_item_indices[local_index] = base_item + local_index;
    }
    for (fn_item_indices) |item_index| _ = try ensureFunctionPath(allocator, items.items, item_index);

    // Container-level variables, types, and aliases are graph nodes too: an
    // unused `const x = foo();` must not keep `foo` alive.
    for (containers.items[base_container..], base_container..) |container, container_idx| {
        var members: []const Ast.Node.Index = undefined;
        if (container.node == .root) {
            members = tree.rootDecls();
        } else {
            var container_buf: [2]Ast.Node.Index = undefined;
            const container_decl = tree.fullContainerDecl(&container_buf, container.node) orelse continue;
            members = container_decl.ast.members;
        }
        for (members) |node| {
            const var_decl = tree.fullVarDecl(node) orelse continue;
            const export_token = var_decl.extern_export_token;
            if (export_token) |tok| {
                if (std.mem.eql(u8, tree.tokenSlice(tok), "extern")) continue;
            }
            const name_tok = tree.nodeMainToken(node) + 1;
            if (tree.tokenTag(name_tok) != .identifier) continue;
            const name = tree.tokenSlice(name_tok);
            const init_node = var_decl.ast.init_node.unwrap();
            const decl_end = tree.lastToken(node);
            const scan_start = if (name_tok + 1 <= decl_end) name_tok + 1 else decl_end + 1;
            var import_path: ?[]u8 = null;
            var import_member: ?[]u8 = null;
            var container_target: ?[]u8 = null;
            var is_type = false;
            if (init_node) |init| {
                const init_start = tree.firstToken(init);
                const init_end = tree.lastToken(init);
                if (containerIndexByNode(containers.items, base_container, init)) |target_container| {
                    container_target = try allocator.dupe(u8, containers.items[target_container].path);
                    is_type = true;
                }
                if (try importInfo(allocator, tree, init_start, init_end)) |info| {
                    import_path = info.path;
                    import_member = info.member;
                    if (info.member != null) is_type = true;
                }
            }
            errdefer {
                if (import_path) |owned| allocator.free(owned);
                if (import_member) |owned| allocator.free(owned);
                if (container_target) |owned| allocator.free(owned);
            }
            const is_export = if (export_token) |tok|
                std.mem.eql(u8, tree.tokenSlice(tok), "export")
            else
                false;
            const is_discard = std.mem.eql(u8, name, "_");
            const is_root = is_export or is_discard or var_decl.comptime_token != null or
                (options.ignore_pub and var_decl.visib_token != null);
            const container_path = try allocator.dupe(u8, containers.items[container_idx].path);
            errdefer allocator.free(container_path);
            try items.append(allocator, .{
                .kind = .variable,
                .decl_kind = if (is_type) .type_decl else .declaration,
                .file_index = file_index,
                .name = name,
                .container_path = container_path,
                .start_tok = scan_start,
                .end_tok = decl_end,
                .name_tok = name_tok,
                .decl_start_tok = tree.firstToken(node),
                .decl_end_tok = decl_end,
                .is_pub = var_decl.visib_token != null,
                .is_export = is_export,
                .is_root = is_root,
                .is_candidate = !is_root,
                .import_path = import_path,
                .import_member = import_member,
                .container_target = container_target,
            });
        }
    }

    // Test blocks are roots.
    for (1..tree.nodes.len) |node_index| {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        if (tree.nodeTag(node) != .test_decl) continue;
        const body = tree.nodeData(node).opt_token_and_node[1];
        try items.append(allocator, .{
            .kind = .test_block,
            .file_index = file_index,
            .name = "",
            .container_path = try allocator.dupe(u8, ""),
            .start_tok = tree.firstToken(body),
            .end_tok = tree.lastToken(body),
            .is_root = true,
            .is_candidate = false,
        });
    }

    // Container-level `comptime { ... }` executes, so it is a root.
    for (1..tree.nodes.len) |node_index| {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        if (tree.nodeTag(node) != .@"comptime") continue;
        if (insideAnyFunction(fn_recs.items, tree.firstToken(node), tree.lastToken(node))) continue;
        try items.append(allocator, .{
            .kind = .comptime_block,
            .file_index = file_index,
            .name = "",
            .container_path = try allocator.dupe(u8, ""),
            .start_tok = tree.firstToken(node),
            .end_tok = tree.lastToken(node),
            .is_root = true,
            .is_candidate = false,
        });
    }
}

fn collectContainers(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    file_index: usize,
    fn_recs: []const FnRec,
    containers: *std.ArrayList(Container),
    base: usize,
) !void {
    // Root container.
    try containers.append(allocator, .{
        .node = .root,
        .file_index = file_index,
        .start_tok = 0,
        .end_tok = tree.lastToken(.root),
        .path = try allocator.dupe(u8, ""),
    });

    for (1..tree.nodes.len) |node_index| {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        var buf: [2]Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&buf, node) == null) continue;
        try containers.append(allocator, .{
            .node = node,
            .file_index = file_index,
            .start_tok = tree.firstToken(node),
            .end_tok = tree.lastToken(node),
            .path = try allocator.dupe(u8, ""),
        });
    }

    // Name a container after the variable whose initializer it is.
    for (1..tree.nodes.len) |node_index| {
        const node: Ast.Node.Index = @enumFromInt(node_index);
        const var_decl = tree.fullVarDecl(node) orelse continue;
        const init = var_decl.ast.init_node.unwrap() orelse continue;
        const container_idx = containerIndexByNode(containers.items, base, init) orelse continue;
        if (containers.items[container_idx].name.len != 0) continue;
        const name_tok = tree.nodeMainToken(node) + 1;
        if (tree.tokenTag(name_tok) != .identifier) continue;
        const raw_name = tree.tokenSlice(name_tok);
        if (insideAnyFunction(fn_recs, tree.firstToken(node), tree.lastToken(node))) {
            const location = tree.tokenLocation(0, name_tok);
            const generated = try std.fmt.allocPrint(allocator, "{s}@{d}", .{ raw_name, location.line + 1 });
            containers.items[container_idx].name = generated;
            containers.items[container_idx].name_owned = generated;
        } else {
            containers.items[container_idx].name = raw_name;
        }
    }

    // Anonymous containers get a stable, source-position name.
    for (containers.items[base..]) |*container| {
        if (container.name.len != 0) continue;
        const location = tree.tokenLocation(0, container.start_tok);
        const generated = try std.fmt.allocPrint(allocator, "<anon>@{d}", .{location.line + 1});
        container.name = generated;
        container.name_owned = generated;
    }

    // Parent is the smallest container that strictly contains this one.
    const local_count = containers.items.len - base;
    for (0..local_count) |local_i| {
        if (local_i == 0) continue;
        const global_i = base + local_i;
        var best: ?usize = null;
        for (0..local_count) |local_j| {
            if (local_i == local_j) continue;
            const global_j = base + local_j;
            const outer = containers.items[global_j];
            const inner = containers.items[global_i];
            if (!contains(outer.start_tok, outer.end_tok, inner.start_tok, inner.end_tok)) continue;
            if (best == null or rangeLen(outer.start_tok, outer.end_tok) <
                rangeLen(containers.items[best.?].start_tok, containers.items[best.?].end_tok))
            {
                best = global_j;
            }
        }
        containers.items[global_i].parent = best;
    }

    // Paths: parents always have a larger token range, so process largest first.
    var done = try allocator.alloc(bool, local_count);
    defer allocator.free(done);
    @memset(done, false);
    var remaining = local_count;
    while (remaining > 0) {
        var pick: ?usize = null;
        for (0..local_count) |local_i| {
            if (done[local_i]) continue;
            if (pick == null or rangeLen(containers.items[base + local_i].start_tok, containers.items[base + local_i].end_tok) >
                rangeLen(containers.items[base + pick.?].start_tok, containers.items[base + pick.?].end_tok))
            {
                pick = local_i;
            }
        }
        const local_i = pick.?;
        const global_i = base + local_i;
        const container = &containers.items[global_i];
        allocator.free(container.path);
        if (container.parent) |parent_idx| {
            const parent_path = containers.items[parent_idx].path;
            container.path = if (parent_path.len == 0)
                try allocator.dupe(u8, container.name)
            else
                try std.fmt.allocPrint(allocator, "{s}.{s}", .{ parent_path, container.name });
        } else {
            container.path = try allocator.dupe(u8, "");
        }
        done[local_i] = true;
        remaining -= 1;
    }
}

fn containerIndexByNode(containers: []const Container, base: usize, node: Ast.Node.Index) ?usize {
    for (containers[base..], base..) |container, index| {
        if (container.node == node) return index;
    }
    return null;
}

fn innermostContainer(containers: []const Container, base: usize, start_tok: Ast.TokenIndex, end_tok: Ast.TokenIndex) usize {
    var best: usize = base;
    var best_len: u32 = std.math.maxInt(u32);
    for (containers[base..], base..) |container, index| {
        if (!contains(container.start_tok, container.end_tok, start_tok, end_tok)) continue;
        const len = rangeLen(container.start_tok, container.end_tok);
        if (len < best_len) {
            best = index;
            best_len = len;
        }
    }
    return best;
}

fn insideAnyFunction(fn_recs: []const FnRec, start_tok: Ast.TokenIndex, end_tok: Ast.TokenIndex) bool {
    for (fn_recs) |rec| {
        if (contains(rec.body_start, rec.body_end, start_tok, end_tok)) return true;
    }
    return false;
}

fn contains(outer_start: Ast.TokenIndex, outer_end: Ast.TokenIndex, inner_start: Ast.TokenIndex, inner_end: Ast.TokenIndex) bool {
    return outer_start <= inner_start and outer_end >= inner_end and
        (outer_start < inner_start or outer_end > inner_end);
}

fn strictlyInside(outer_start: Ast.TokenIndex, outer_end: Ast.TokenIndex, inner_start: Ast.TokenIndex, inner_end: Ast.TokenIndex) bool {
    return outer_start <= inner_start and outer_end >= inner_end and
        (outer_start < inner_start or outer_end > inner_end);
}

fn rangeLen(start_tok: Ast.TokenIndex, end_tok: Ast.TokenIndex) u32 {
    if (end_tok < start_tok) return 0;
    return end_tok - start_tok + 1;
}

fn ensureFunctionPath(allocator: std.mem.Allocator, items: []Item, index: usize) ![]const u8 {
    if (items[index].path_ready) return items[index].container_path;
    if (items[index].parent_function) |parent| {
        const parent_path = try ensureFunctionPath(allocator, items, parent);
        const nested = try std.fmt.allocPrint(allocator, "{s}::{s}", .{ parent_path, items[index].name });
        allocator.free(items[index].container_path);
        items[index].container_path = nested;
    }
    items[index].path_ready = true;
    return items[index].container_path;
}

const ImportInfo = struct {
    path: []u8,
    member: ?[]u8,
};

fn importInfo(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    start_tok: Ast.TokenIndex,
    end_tok: Ast.TokenIndex,
) !?ImportInfo {
    if (start_tok + 3 > end_tok) return null;
    if (tree.tokenTag(start_tok) != .builtin) return null;
    if (!std.mem.eql(u8, tree.tokenSlice(start_tok), "@import")) return null;
    if (tree.tokenTag(start_tok + 1) != .l_paren) return null;
    if (tree.tokenTag(start_tok + 2) != .string_literal) return null;
    if (tree.tokenTag(start_tok + 3) != .r_paren) return null;
    const path = std.zig.string_literal.parseAlloc(allocator, tree.tokenSlice(start_tok + 2)) catch return null;
    errdefer allocator.free(path);

    var member: ?[]u8 = null;
    var cursor = start_tok + 4;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    while (cursor + 1 <= end_tok and tree.tokenTag(cursor) == .period and tree.tokenTag(cursor + 1) == .identifier) {
        if (buffer.items.len != 0) try buffer.append(allocator, '.');
        try buffer.appendSlice(allocator, tree.tokenSlice(cursor + 1));
        cursor += 2;
    }
    if (buffer.items.len != 0) member = try buffer.toOwnedSlice(allocator);
    return .{ .path = path, .member = member };
}

const Analyzer = struct {
    allocator: std.mem.Allocator,
    files: []const rule.SourceFile,
    resolved_paths: [][]u8,
    trees: []Ast,
    items: []Item,
    containers: []Container,
    edges: []std.ArrayList(usize),

    fn scanItem(self: *Analyzer, item_index: usize) !void {
        const item = self.items[item_index];
        if (item.start_tok > item.end_tok) return;
        const tree = &self.trees[item.file_index];

        var skip: std.ArrayList(Range) = .empty;
        defer skip.deinit(self.allocator);
        for (self.items, 0..) |other, other_index| {
            if (other_index == item_index) continue;
            if (other.file_index != item.file_index) continue;
            const start = other.decl_start_tok orelse other.start_tok;
            const end = other.decl_end_tok orelse other.end_tok;
            if (strictlyInside(item.start_tok, item.end_tok, start, end)) {
                try skip.append(self.allocator, .{ .start = start, .end = end });
            }
        }
        for (self.containers) |container| {
            if (container.file_index != item.file_index) continue;
            if (container.node == .root) continue;
            if (strictlyInside(item.start_tok, item.end_tok, container.start_tok, container.end_tok)) {
                try addContainerFieldSkips(self.allocator, tree, container.node, &skip);
            }
        }
        std.mem.sort(Range, skip.items, {}, rangeLess);
        var merged: std.ArrayList(Range) = .empty;
        defer merged.deinit(self.allocator);
        for (skip.items) |range| {
            if (merged.items.len != 0 and range.start <= merged.items[merged.items.len - 1].end + 1) {
                if (range.end > merged.items[merged.items.len - 1].end) {
                    merged.items[merged.items.len - 1].end = range.end;
                }
            } else {
                try merged.append(self.allocator, range);
            }
        }

        var skip_index: usize = 0;
        var tok = item.start_tok;
        while (tok <= item.end_tok) {
            while (skip_index < merged.items.len and merged.items[skip_index].end < tok) skip_index += 1;
            if (skip_index < merged.items.len and merged.items[skip_index].start <= tok) {
                tok = merged.items[skip_index].end + 1;
                continue;
            }
            if (item.name_tok) |name_tok| {
                if (tok == name_tok) {
                    tok += 1;
                    continue;
                }
            }
            const tag = tree.tokenTag(tok);
            if (tag == .builtin and (std.mem.eql(u8, tree.tokenSlice(tok), "@field") or
                std.mem.eql(u8, tree.tokenSlice(tok), "@hasDecl")))
            {
                try self.handleFieldBuiltin(item_index, tok);
            } else if (tag == .identifier) {
                if (tok >= 1 and tree.tokenTag(tok - 1) == .period) {
                    try self.handleField(item_index, tok);
                } else {
                    try self.addBare(item_index, item.file_index, item.container_path, tree.tokenSlice(tok));
                }
            }
            tok += 1;
        }
    }

    fn addEdge(self: *Analyzer, from: usize, to: usize) !void {
        try self.edges[from].append(self.allocator, to);
    }

    fn addAllNamed(self: *Analyzer, from: usize, name: []const u8) !void {
        for (self.items, 0..) |item, index| {
            if (item.name.len == 0) continue;
            if (std.mem.eql(u8, item.name, name)) try self.addEdge(from, index);
        }
    }

    fn addAllItems(self: *Analyzer, from: usize) !void {
        for (self.items, 0..) |_, index| try self.addEdge(from, index);
    }

    fn addBare(self: *Analyzer, from: usize, file_index: usize, container_path: []const u8, name: []const u8) !void {
        var path = container_path;
        while (true) {
            var found = false;
            for (self.items, 0..) |item, index| {
                if (item.file_index != file_index) continue;
                if (!std.mem.eql(u8, item.container_path, path)) continue;
                if (!std.mem.eql(u8, item.name, name)) continue;
                try self.addEdge(from, index);
                found = true;
            }
            if (found) return;
            if (path.len == 0) break;
            path = parentPath(path);
        }
        try self.addAllNamed(from, name);
    }

    fn findInScope(self: *Analyzer, file_index: usize, container_path: []const u8, name: []const u8) ?usize {
        var path = container_path;
        while (true) {
            for (self.items, 0..) |item, index| {
                if (item.file_index != file_index) continue;
                if (!std.mem.eql(u8, item.container_path, path)) continue;
                if (!std.mem.eql(u8, item.name, name)) continue;
                return index;
            }
            if (path.len == 0) break;
            path = parentPath(path);
        }
        return null;
    }

    fn addInContainer(self: *Analyzer, from: usize, file_index: usize, container_path: []const u8, name: []const u8) !bool {
        var found = false;
        for (self.items, 0..) |item, index| {
            if (item.file_index != file_index) continue;
            if (!std.mem.eql(u8, item.container_path, container_path)) continue;
            if (!std.mem.eql(u8, item.name, name)) continue;
            try self.addEdge(from, index);
            found = true;
        }
        return found;
    }

    fn variableTarget(self: *Analyzer, item_index: usize, depth: usize) !?Target {
        if (depth > 8) return null;
        const item = self.items[item_index];
        if (item.kind != .variable) return null;
        if (item.import_path) |import_path| {
            const target_file = try self.findImportTarget(item.file_index, import_path) orelse return null;
            return .{
                .file_index = target_file,
                .container_path = item.import_member orelse "",
            };
        }
        if (item.container_target) |target| {
            return .{ .file_index = item.file_index, .container_path = target };
        }
        return null;
    }

    fn findImportTarget(self: *Analyzer, from_file: usize, import_path: []const u8) !?usize {
        const dir = std.fs.path.dirname(self.resolved_paths[from_file]) orelse "";
        const resolved = try std.fs.path.resolve(self.allocator, &.{ dir, import_path });
        defer self.allocator.free(resolved);
        normalizeSeparators(resolved);
        for (self.resolved_paths, 0..) |path, index| {
            if (std.mem.eql(u8, path, resolved)) return index;
        }
        return null;
    }

    fn handleField(self: *Analyzer, item_index: usize, field_tok: Ast.TokenIndex) !void {
        const item = self.items[item_index];
        const tree = &self.trees[item.file_index];
        if (field_tok < 2) return;
        const dot_tok = field_tok - 1;
        if (tree.tokenTag(dot_tok) != .period) return;
        const qualifier_tok = dot_tok - 1;
        const qualifier_tag = tree.tokenTag(qualifier_tok);
        if (qualifier_tag == .l_brace or qualifier_tag == .comma or qualifier_tag == .l_paren or
            qualifier_tag == .equal or qualifier_tag == .colon or qualifier_tag == .semicolon)
        {
            // `.field = value` in a struct literal or `.enum_case`: not a reference.
            return;
        }

        const last_name = tree.tokenSlice(field_tok);
        var segments: [16][]const u8 = undefined;
        var count: usize = 0;
        segments[count] = last_name;
        count += 1;
        var cursor = field_tok;
        while (cursor >= 2 and tree.tokenTag(cursor - 1) == .period and tree.tokenTag(cursor - 2) == .identifier) {
            cursor -= 2;
            if (count >= segments.len) {
                try self.addAllNamed(item_index, last_name);
                return;
            }
            segments[count] = tree.tokenSlice(cursor);
            count += 1;
        }

        // `@import("x.zig").foo` / `@import("x.zig").S.foo`.
        if (isImportBefore(tree, cursor)) {
            const import_tok = cursor - 5;
            const import_path = std.zig.string_literal.parseAlloc(
                self.allocator,
                tree.tokenSlice(import_tok + 2),
            ) catch {
                try self.addAllNamed(item_index, last_name);
                return;
            };
            defer self.allocator.free(import_path);
            const target_file = try self.findImportTarget(item.file_index, import_path) orelse {
                try self.addAllNamed(item_index, last_name);
                return;
            };
            var target: Target = .{ .file_index = target_file, .container_path = "" };
            var seg = count;
            while (seg > 0) {
                seg -= 1;
                const name = segments[seg];
                if (seg == 0) {
                    if (!try self.addInContainer(item_index, target.file_index, target.container_path, name)) {
                        try self.addAllNamed(item_index, last_name);
                    }
                    return;
                }
                const next = self.findInContainer(target.file_index, target.container_path, name) orelse {
                    try self.addAllNamed(item_index, last_name);
                    return;
                };
                target = try self.variableTarget(next, 0) orelse {
                    try self.addAllNamed(item_index, last_name);
                    return;
                };
            }
            return;
        }

        if (tree.tokenTag(cursor) != .identifier) {
            try self.addAllNamed(item_index, last_name);
            return;
        }
        const base_name = tree.tokenSlice(cursor);
        const base_item = self.findInScope(item.file_index, item.container_path, base_name) orelse {
            try self.addAllNamed(item_index, last_name);
            return;
        };
        var target = try self.variableTarget(base_item, 0) orelse {
            try self.addAllNamed(item_index, last_name);
            return;
        };
        // segments[0] is the last field; segments[count - 1] is the base.
        // Everything between them is a container or alias to walk through.
        var seg = count - 1;
        while (seg > 1) {
            seg -= 1;
            const name = segments[seg];
            const next = self.findInContainer(target.file_index, target.container_path, name) orelse {
                try self.addAllNamed(item_index, last_name);
                return;
            };
            target = try self.variableTarget(next, 0) orelse {
                try self.addAllNamed(item_index, last_name);
                return;
            };
        }
        if (!try self.addInContainer(item_index, target.file_index, target.container_path, last_name)) {
            try self.addAllNamed(item_index, last_name);
        }
    }

    fn findInContainer(self: *Analyzer, file_index: usize, container_path: []const u8, name: []const u8) ?usize {
        for (self.items, 0..) |item, index| {
            if (item.file_index != file_index) continue;
            if (!std.mem.eql(u8, item.container_path, container_path)) continue;
            if (!std.mem.eql(u8, item.name, name)) continue;
            return index;
        }
        return null;
    }

    fn handleFieldBuiltin(self: *Analyzer, item_index: usize, field_tok: Ast.TokenIndex) !void {
        const item = self.items[item_index];
        const tree = &self.trees[item.file_index];
        var depth: usize = 0;
        var cursor = field_tok + 1;
        const limit = @min(tree.tokens.len, field_tok + 64);
        while (cursor < limit) : (cursor += 1) {
            switch (tree.tokenTag(cursor)) {
                .l_paren => depth += 1,
                .r_paren => {
                    if (depth == 0) break;
                    depth -= 1;
                },
                .string_literal => {
                    if (depth != 1) continue;
                    const name = std.zig.string_literal.parseAlloc(
                        self.allocator,
                        tree.tokenSlice(cursor),
                    ) catch {
                        try self.addAllItems(item_index);
                        return;
                    };
                    defer self.allocator.free(name);
                    try self.addAllNamed(item_index, name);
                    return;
                },
                else => {},
            }
        }
        // A dynamic field name can reach anything.
        try self.addAllItems(item_index);
    }
};

fn isImportBefore(tree: *const Ast, cursor: Ast.TokenIndex) bool {
    if (cursor < 5) return false;
    return tree.tokenTag(cursor - 1) == .period and
        tree.tokenTag(cursor - 2) == .r_paren and
        tree.tokenTag(cursor - 3) == .string_literal and
        tree.tokenTag(cursor - 4) == .l_paren and
        tree.tokenTag(cursor - 5) == .builtin and
        std.mem.eql(u8, tree.tokenSlice(cursor - 5), "@import");
}

fn parentPath(path: []const u8) []const u8 {
    if (std.mem.lastIndexOf(u8, path, "::")) |index| return path[0..index];
    if (std.mem.lastIndexOfScalar(u8, path, '.')) |index| return path[0..index];
    return "";
}

fn rangeLess(_: void, left: Range, right: Range) bool {
    if (left.start != right.start) return left.start < right.start;
    return left.end < right.end;
}

fn addContainerFieldSkips(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    container_node: Ast.Node.Index,
    skip: *std.ArrayList(Range),
) !void {
    var buf: [2]Ast.Node.Index = undefined;
    const decl = tree.fullContainerDecl(&buf, container_node) orelse return;
    const is_enum = std.mem.eql(u8, tree.tokenSlice(decl.ast.main_token), "enum");
    for (decl.ast.members) |member| {
        const field = tree.fullContainerField(member) orelse continue;
        const main = field.ast.main_token;
        if (tree.tokenTag(main) != .identifier) continue;
        const named = is_enum or
            (main + 1 < tree.tokens.len and tree.tokenTag(main + 1) == .colon);
        if (!named) continue;
        try skip.append(allocator, .{ .start = main, .end = main });
    }
}

const testing = std.testing;

fn testFile(path: []const u8, source: []const u8) !rule.SourceFile {
    return .{
        .path = try testing.allocator.dupe(u8, path),
        .source = try io_util.dupeZ(testing.allocator, source),
    };
}

fn analyzeSources(sources: []const []const u8, options: Options) ![]Finding {
    var files = try testing.allocator.alloc(rule.SourceFile, sources.len);
    var done: usize = 0;
    defer {
        for (files[0..done]) |*file| file.deinit(testing.allocator);
        testing.allocator.free(files);
    }
    for (sources, 0..) |source, index| {
        const path = try std.fmt.allocPrint(testing.allocator, "src/f{d}.zig", .{index});
        defer testing.allocator.free(path);
        files[index] = try testFile(path, source);
        done = index + 1;
    }
    return analyze(testing.allocator, files, options);
}

fn expectNames(expected: []const []const u8, findings: []const Finding) !void {
    try testing.expectEqual(expected.len, findings.len);
    for (expected, findings) |want, got| try testing.expectEqualStrings(want, got.name);
}

test "dead_code: a private function no one calls is reported" {
    const findings = try analyzeSources(&.{
        "fn unused() void {}\npub fn main() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"unused"}, findings);
}

test "dead_code: a pub function no one calls is reported too" {
    const findings = try analyzeSources(&.{
        "pub fn unused() void {}\npub fn main() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"unused"}, findings);
}

test "dead_code: a pub function called from main is used" {
    const findings = try analyzeSources(&.{
        "pub fn used() void {}\npub fn main() void { used(); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: ignore-pub makes pub functions roots" {
    const findings = try analyzeSources(&.{
        "pub fn api() void { helper(); }\nfn helper() void {}\nfn dead() void {}\n",
    }, .{ .ignore_pub = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"dead"}, findings);
}

test "dead_code: export, main and test blocks are roots" {
    const findings = try analyzeSources(&.{
        "export fn c() void { helper(); }\nfn helper() void {}\nfn main() void {}\ntest \"x\" { helper(); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: a function only called from a test is used" {
    const findings = try analyzeSources(&.{
        "fn helper() void {}\ntest \"x\" { helper(); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: self recursion without a root is dead" {
    const findings = try analyzeSources(&.{
        "fn loop() void { loop(); }\npub fn main() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"loop"}, findings);
}

test "dead_code: mutual recursion without a root is dead" {
    const findings = try analyzeSources(&.{
        "fn a() void { b(); }\nfn b() void { a(); }\npub fn main() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{ "a", "b" }, findings);
}

test "dead_code: importing a file does not use its functions" {
    const findings = try analyzeSources(&.{
        "const util = @import(\"f1.zig\");\npub fn main() void {}\n",
        "pub fn imported_but_unused() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"imported_but_unused"}, findings);
}

test "dead_code: calling an imported function uses it" {
    const findings = try analyzeSources(&.{
        "const util = @import(\"f1.zig\");\npub fn main() void { util.used(); }\n",
        "pub fn used() void {}\npub fn not_used() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"not_used"}, findings);
}

test "dead_code: an unused direct import alias does not use the function" {
    const findings = try analyzeSources(&.{
        "const used = @import(\"f1.zig\").used;\npub fn main() void {}\n",
        "pub fn used() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"used"}, findings);
}

test "dead_code: a used direct import alias uses the function" {
    const findings = try analyzeSources(&.{
        "const used = @import(\"f1.zig\").used;\npub fn main() void { used(); }\n",
        "pub fn used() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: an unused pub re-export does not keep the imported function alive" {
    const sources = [_][]const u8{
        "const util = @import(\"f1.zig\");\npub const alias = util.foo;\npub fn main() void {}\n",
        "pub fn foo() void {}\n",
    };
    const findings = try analyzeSources(&sources, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"foo"}, findings);

    const ignored = try analyzeSources(&sources, .{ .ignore_pub = true });
    defer deinitFindings(testing.allocator, ignored);
    try expectNames(&.{}, ignored);
}

test "dead_code: an unused top-level initializer does not keep a function alive" {
    const findings = try analyzeSources(&.{
        "const x = helper();\nfn helper() void {}\npub fn main() void {}\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"helper"}, findings);
}

test "dead_code: a used top-level initializer keeps a function alive" {
    const findings = try analyzeSources(&.{
        "const x = helper();\nfn helper() void {}\npub fn main() void { _ = x; }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: a method called through its type is used" {
    const findings = try analyzeSources(&.{
        "const S = struct { fn used() void {} fn dead() void {} };\npub fn main() void { S.used(); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"dead"}, findings);
}

test "dead_code: a qualified call resolves to the imported container, not every same name" {
    const findings = try analyzeSources(&.{
        "const a = @import(\"f1.zig\");\nconst b = @import(\"f2.zig\");\npub fn main() void { a.S.used(); _ = b; }\n",
        "pub const S = struct { pub fn used() void {} };\n",
        "pub const S = struct { pub fn used() void {} };\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"used"}, findings);
    try testing.expectEqualStrings("src/f2.zig", findings[0].path);
}

test "dead_code: a callback reference is a use" {
    const findings = try analyzeSources(&.{
        "fn cb() void {}\nfn take(f: *const fn () void) void { _ = f; }\npub fn main() void { take(&cb); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: a dynamic @field keeps everything alive" {
    const findings = try analyzeSources(&.{
        "fn a() void {}\nfn b() void {}\npub fn main() void { const name = \"a\"; _ = @field(@This(), name); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: a literal @field uses the named function" {
    const findings = try analyzeSources(&.{
        "fn a() void {}\nfn b() void {}\npub fn main() void { _ = @field(@This(), \"a\"); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"b"}, findings);
}

test "dead_code: unused structs, enums, unions, constants and variables are declarations" {
    const findings = try analyzeSources(&.{
        "const UnusedStruct = struct { fn helper() void {} };\nconst UnusedEnum = enum { a };\nconst UnusedUnion = union { a: u8 };\nconst unused_const = 1;\nvar unused_var: u8 = 2;\npub fn main() void {}\n",
    }, .{ .include_declarations = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{ "UnusedStruct", "helper", "UnusedEnum", "UnusedUnion", "unused_const", "unused_var" }, findings);
    try testing.expectEqual(DeclKind.type_decl, findings[0].kind);
    try testing.expectEqual(DeclKind.function, findings[1].kind);
    try testing.expectEqual(DeclKind.type_decl, findings[2].kind);
    try testing.expectEqual(DeclKind.type_decl, findings[3].kind);
    try testing.expectEqual(DeclKind.declaration, findings[4].kind);
    try testing.expectEqual(DeclKind.declaration, findings[5].kind);
}

test "dead_code: a used struct keeps its field types alive" {
    const findings = try analyzeSources(&.{
        "const Inner = struct { x: u8 };\nconst Outer = struct { inner: Inner };\npub fn main() void { var o: Outer = undefined; _ = o; }\n",
    }, .{ .include_declarations = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: ignore-pub makes pub types and methods roots" {
    const findings = try analyzeSources(&.{
        "pub const Api = struct { pub fn method() void {} };\nfn dead() void {}\n",
    }, .{ .include_declarations = true, .ignore_pub = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"dead"}, findings);
}

test "dead_code: declarations-only mode leaves functions to the function rule" {
    const findings = try analyzeSources(&.{
        "const Unused = struct {};\nfn dead() void {}\n",
    }, .{ .include_declarations = true, .include_functions = false });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"Unused"}, findings);
}

test "dead_code: an unused import alias is a declaration too" {
    const findings = try analyzeSources(&.{
        "const util = @import(\"f1.zig\");\npub fn main() void {}\n",
        "pub fn foo() void {}\n",
    }, .{ .include_declarations = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{ "util", "foo" }, findings);
}

test "dead_code: a local constant in a top-level block is not a declaration" {
    const findings = try analyzeSources(&.{
        "const x = blk: { const y = 1; break :blk y; };\npub fn main() void { _ = x; }\n",
    }, .{ .include_declarations = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: a literal @hasDecl uses the named function" {
    const findings = try analyzeSources(&.{
        "const S = struct { pub fn jsonStringify() void {} pub fn dead() void {} };\npub fn main() void { _ = @hasDecl(S, \"jsonStringify\"); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{"dead"}, findings);
}

test "dead_code: a dynamic @hasDecl keeps everything alive" {
    const findings = try analyzeSources(&.{
        "fn a() void {}\nfn b() void {}\npub fn main() void { const name = \"a\"; _ = @hasDecl(@This(), name); }\n",
    }, .{});
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: a container-level var type annotation uses the type" {
    const findings = try analyzeSources(&.{
        "const State = struct { count: usize };\nvar state: State = .{ .count = 0 };\npub fn main() void { _ = &state; }\n",
    }, .{ .include_declarations = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: an anonymous struct field type in a test block is a use" {
    const findings = try analyzeSources(&.{
        "const kserver = @import(\"f1.zig\").server;\ntest \"x\" { const cases = [_]struct { handler: kserver.HandlerFn, body: []const u8 }{}; _ = cases; }\n",
        "pub const server = struct { pub const HandlerFn = *const fn () void; };\n",
    }, .{ .include_declarations = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{}, findings);
}

test "dead_code: struct and enum field names are not uses" {
    const findings = try analyzeSources(&.{
        "fn handler() void {}\nfn dead() void {}\nconst S = struct { handler: u8 };\nconst E = enum { dead };\npub fn main() void { _ = S; _ = E; }\n",
    }, .{ .include_declarations = true });
    defer deinitFindings(testing.allocator, findings);
    try expectNames(&.{ "handler", "dead" }, findings);
}

test "dead_code: a parse error fails closed" {
    const files = [_]rule.SourceFile{try testFile("src/bad.zig", "fn broken( {\n")};
    defer {
        var copy = files;
        for (&copy) |*file| file.deinit(testing.allocator);
    }
    try testing.expectError(error.ParseFailed, analyze(testing.allocator, &files, .{}));
}

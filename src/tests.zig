const std = @import("std");

comptime {
    _ = @import("alias.zig");
    _ = @import("brace.zig");
    _ = @import("floatfmt.zig");
    _ = @import("pattern.zig");
    _ = @import("regex.zig");
    _ = @import("lexer.zig");
    _ = @import("parser.zig");
    _ = @import("comp_plugins.zig");
    _ = @import("readline.zig");
}

test "native getcwd and env" {
    const sys = @import("sys.zig");
    const alloc = std.testing.allocator;
    const cwd = sys.getcwdStr(alloc);
    defer alloc.free(cwd);
    try std.testing.expect(cwd.len > 0);
    try std.testing.expectEqual(@as(i32, 0), sys.setenv("BBSHELL_TEST_VAR", "hello_zig"));
    const v = sys.getenvOpt(alloc, "BBSHELL_TEST_VAR") orelse "";
    defer if (v.len > 0) alloc.free(v);
    try std.testing.expectEqualStrings("hello_zig", v);
    try std.testing.expectEqual(@as(i32, 0), sys.unsetenv("BBSHELL_TEST_VAR"));
    try std.testing.expect(sys.getenvOpt(alloc, "BBSHELL_TEST_VAR") == null);
}

test "locked append, atomic write, symlink preservation, and filtered delete" {
    const sys = @import("sys.zig");
    const alloc = std.testing.allocator;
    const pid = sys.bbshell_getpid();
    const p = try std.fmt.allocPrint(alloc, "/tmp/bbshell_lock_test_{d}.txt", .{pid});
    defer alloc.free(p);
    const p_lock = try std.fmt.allocPrint(alloc, "{s}.lock", .{p});
    defer alloc.free(p_lock);
    const p_z = try std.fmt.allocPrintSentinel(alloc, "{s}", .{p}, 0);
    defer alloc.free(p_z);
    const p_lock_z = try std.fmt.allocPrintSentinel(alloc, "{s}", .{p_lock}, 0);
    defer alloc.free(p_lock_z);
    defer {
        _ = std.c.unlink(p_z);
        _ = std.c.unlink(p_lock_z);
    }

    const w0 = sys.writeFileAtomic(p, "alpha\nbeta\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 11), w0.written);
    const r1 = sys.appendFileLocked(p, "gamma\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 11), r1.pre_size);
    try std.testing.expectEqual(@as(usize, 17), r1.post_size);
    try std.testing.expectEqual(@as(usize, 6), r1.written);

    const rd1 = sys.readFileFromOffsetLocked(alloc, p, r1.pre_size, r1.file_ino) orelse return error.TestUnexpectedResult;
    defer alloc.free(rd1.data);
    try std.testing.expectEqualStrings("gamma\n", rd1.data);
    try std.testing.expectEqual(@as(usize, 17), rd1.new_offset);
    try std.testing.expect(!rd1.reset);

    // Concurrent rewrite (new inode, smaller size) triggers reset=true and reads from 0
    const w1 = sys.writeFileAtomic(p, "new\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 4), w1.written);
    const rd2 = sys.readFileFromOffsetLocked(alloc, p, 999, r1.file_ino) orelse return error.TestUnexpectedResult;
    defer alloc.free(rd2.data);
    try std.testing.expectEqualStrings("new\n", rd2.data);
    try std.testing.expectEqual(@as(usize, 4), rd2.new_offset);
    try std.testing.expect(rd2.reset);

    // Symlinked HISTFILE must remain a symlink after writeFileAtomic and filterDeleteHistoryFileLocked
    const link_p = try std.fmt.allocPrint(alloc, "/tmp/bbshell_link_test_{d}.txt", .{pid});
    defer alloc.free(link_p);
    const link_z = try std.fmt.allocPrintSentinel(alloc, "{s}", .{link_p}, 0);
    defer alloc.free(link_z);
    _ = std.c.unlink(link_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(p_z, link_z));
    defer _ = std.c.unlink(link_z);

    try std.testing.expect(sys.writeFileAtomic(link_p, "one\ndrop\ntwo\n") != null);
    try std.testing.expect(sys.statTest(link_p, 7)); // still a symlink
    _ = sys.appendFileLocked(p, "from_other\n") orelse return error.TestUnexpectedResult;
    try std.testing.expect(sys.filterDeleteHistoryFileLocked(alloc, link_p, "drop") != null);
    try std.testing.expect(sys.statTest(link_p, 7)); // still a symlink
    const after = sys.readFileAlloc(alloc, link_p) orelse return error.TestUnexpectedResult;
    defer alloc.free(after);
    try std.testing.expectEqualStrings("one\ntwo\nfrom_other\n", after);

    // Self-referential symlink loop must fail closed and remain a symlink
    const loop_p = try std.fmt.allocPrint(alloc, "/tmp/bbshell_loop_test_{d}.txt", .{pid});
    defer alloc.free(loop_p);
    const loop_z = try std.fmt.allocPrintSentinel(alloc, "{s}", .{loop_p}, 0);
    defer alloc.free(loop_z);
    _ = std.c.unlink(loop_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(loop_z, loop_z));
    defer _ = std.c.unlink(loop_z);
    try std.testing.expect(sys.writeFileAtomic(loop_p, "boom\n") == null);
    try std.testing.expect(sys.statTest(loop_p, 7)); // symlink NOT overwritten
}

test "history append state machine handles disjoint skips, truncation, and inode changes" {
    const state_mod = @import("state.zig");
    var st = state_mod.ShellState.init(std.heap.c_allocator, "bbshell");
    defer st.deinitAll();

    st.history_file_ino = 100;
    st.history_file_offset = 10;

    // Disjoint concurrent appends record separate skip ranges
    st.recordHistoryAppend(.{ .written = 5, .pre_size = 20, .post_size = 25, .file_ino = 100 });
    st.recordHistoryAppend(.{ .written = 6, .pre_size = 30, .post_size = 36, .file_ino = 100 });
    try std.testing.expectEqual(@as(usize, 2), st.history_skip_ranges.items.len);
    try std.testing.expectEqual(@as(usize, 20), st.history_skip_ranges.items[0].start);
    try std.testing.expectEqual(@as(usize, 36), st.history_skip_ranges.items[1].end);
    try std.testing.expect(!st.history_needs_replace);

    // Same-inode truncation triggers history_needs_replace and clears offset/skips
    st.recordHistoryAppend(.{ .written = 4, .pre_size = 0, .post_size = 4, .file_ino = 100 });
    try std.testing.expect(st.history_needs_replace);
    try std.testing.expectEqual(@as(usize, 0), st.history_file_offset);
    try std.testing.expectEqual(@as(usize, 0), st.history_skip_ranges.items.len);

    // Inode change also triggers history_needs_replace
    st.clearHistorySkip();
    st.history_file_offset = 50;
    st.recordHistoryAppend(.{ .written = 3, .pre_size = 60, .post_size = 63, .file_ino = 200 });
    try std.testing.expect(st.history_needs_replace);
    try std.testing.expectEqual(@as(u64, 200), st.history_file_ino);
    try std.testing.expectEqual(@as(usize, 0), st.history_file_offset);
}

test "AST arenas freed for non-func evals and retained accurately for func_def" {
    const state_mod = @import("state.zig");
    const exec = @import("exec.zig");
    var st = state_mod.ShellState.init(std.heap.c_allocator, "bbshell");
    defer st.deinitAll();

    for (0..50) |_| {
        _ = exec.evalStr(&st, "x=1; y=$((x + 2)); true");
    }
    try std.testing.expectEqual(@as(usize, 0), st.retained_ast_arenas.items.len);

    _ = exec.evalStr(&st, "my_ast_fn() { x=42; }");
    try std.testing.expectEqual(@as(usize, 1), st.retained_ast_arenas.items.len);
    _ = exec.evalStr(&st, "my_ast_fn");
    const v = st.getVarAlloc(std.testing.allocator, "x") orelse "";
    defer if (v.len > 0) std.testing.allocator.free(v);
    try std.testing.expectEqualStrings("42", v);

    // Nested eval defining a function only retains the inner eval's arena, not the outer caller's
    _ = exec.evalStr(&st, "eval 'inner_eval_fn() { y=7; }'");
    try std.testing.expectEqual(@as(usize, 2), st.retained_ast_arenas.items.len);

    // Calling a function that defines another function must not leak the caller's AST arena
    _ = exec.evalStr(&st, "outer() { inner2() { z=9; }; }");
    try std.testing.expectEqual(@as(usize, 3), st.retained_ast_arenas.items.len);
    _ = exec.evalStr(&st, "outer");
    _ = exec.evalStr(&st, "outer");
    try std.testing.expectEqual(@as(usize, 3), st.retained_ast_arenas.items.len);

    st.freeRetainedAstArenas();
    try std.testing.expectEqual(@as(usize, 0), st.retained_ast_arenas.items.len);
}

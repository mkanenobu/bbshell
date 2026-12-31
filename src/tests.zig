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

test "IndexedArray dense fast path and sparse transitions" {
    const state_mod = @import("state.zig");
    const alloc = std.testing.allocator;

    var arr = state_mod.IndexedArray.init();
    defer arr.deinit(alloc);

    try arr.push(alloc, try alloc.dupe(u8, "zero"));
    try arr.push(alloc, try alloc.dupe(u8, "one"));
    try arr.push(alloc, try alloc.dupe(u8, "two"));
    try std.testing.expect(arr.sparse == null);
    try std.testing.expectEqual(@as(i64, 2), arr.max_key);
    try std.testing.expectEqual(@as(usize, 3), arr.count());
    try std.testing.expectEqualStrings("one", arr.get(1).?);

    // Overwrite and pop-last stay in dense mode
    try arr.put(alloc, 1, try alloc.dupe(u8, "ONE"));
    arr.remove(alloc, 2);
    try std.testing.expect(arr.sparse == null);
    try std.testing.expectEqual(@as(i64, 1), arr.max_key);
    try std.testing.expectEqualStrings("ONE", arr.get(1).?);

    // Clone in dense mode
    var c1 = arr.clone(alloc);
    defer c1.deinit(alloc);
    try std.testing.expect(c1.sparse == null);
    try std.testing.expectEqualStrings("ONE", c1.get(1).?);

    // Sparse write transitions cleanly to HashMap
    try arr.put(alloc, 10, try alloc.dupe(u8, "ten"));
    try std.testing.expect(arr.sparse != null);
    try std.testing.expectEqual(@as(usize, 0), arr.dense.items.len);
    try std.testing.expectEqual(@as(i64, 10), arr.max_key);
    try std.testing.expectEqual(@as(usize, 3), arr.count());
    try std.testing.expectEqualStrings("zero", arr.get(0).?);
    try std.testing.expectEqualStrings("ten", arr.get(10).?);

    // Removing max_key in sparse mode recomputes max_key
    arr.remove(alloc, 10);
    try std.testing.expectEqual(@as(i64, 1), arr.max_key);
    try std.testing.expectEqual(@as(usize, 2), arr.count());

    // Middle delete on a dense array transitions to sparse cleanly
    var arr2 = state_mod.IndexedArray.init();
    defer arr2.deinit(alloc);
    try arr2.push(alloc, try alloc.dupe(u8, "a"));
    try arr2.push(alloc, try alloc.dupe(u8, "b"));
    try arr2.push(alloc, try alloc.dupe(u8, "c"));
    arr2.remove(alloc, 1);
    try std.testing.expect(arr2.sparse != null);
    try std.testing.expectEqual(@as(usize, 2), arr2.count());
    try std.testing.expectEqualStrings("a", arr2.get(0).?);
    try std.testing.expect(arr2.get(1) == null);
    try std.testing.expectEqualStrings("c", arr2.get(2).?);
}

test "cmd_subst parse cache hits and respects live function overrides" {
    const state_mod = @import("state.zig");
    const exec = @import("exec.zig");
    var st = state_mod.ShellState.init(std.heap.c_allocator, "bbshell");
    defer st.deinitAll();

    _ = exec.evalStr(&st, "x=$(printf '%s' hi)");
    _ = exec.evalStr(&st, "y=$(printf '%s' hi)");
    try std.testing.expect(st.cmd_subst_cache.hits >= 1);
    const xv = st.getVarAlloc(std.testing.allocator, "x") orelse "";
    defer if (xv.len > 0) std.testing.allocator.free(xv);
    const yv = st.getVarAlloc(std.testing.allocator, "y") orelse "";
    defer if (yv.len > 0) std.testing.allocator.free(yv);
    try std.testing.expectEqualStrings("hi", xv);
    try std.testing.expectEqualStrings("hi", yv);

    // Populate cache for `echo ok`, then override `echo` with a shell function
    _ = exec.evalStr(&st, "a=$(echo ok)");
    _ = exec.evalStr(&st, "echo() { printf 'overridden:%s\\n' \"$1\"; }");
    _ = exec.evalStr(&st, "b=$(echo ok)");
    const av = st.getVarAlloc(std.testing.allocator, "a") orelse "";
    defer if (av.len > 0) std.testing.allocator.free(av);
    const bv = st.getVarAlloc(std.testing.allocator, "b") orelse "";
    defer if (bv.len > 0) std.testing.allocator.free(bv);
    try std.testing.expectEqualStrings("ok", av);
    try std.testing.expectEqualStrings("overridden:ok", bv);

    // Nested 35x $(...) inside $(( ... )) must not trigger UAF via CmdSubstCache eviction
    _ = exec.evalStr(&st, "unset -f echo");
    _ = exec.evalStr(&st, "sum=$(echo $(( $(echo 1) + $(echo 2) + $(echo 3) + $(echo 4) + $(echo 5) + $(echo 6) + $(echo 7) + $(echo 8) + $(echo 9) + $(echo 10) + $(echo 11) + $(echo 12) + $(echo 13) + $(echo 14) + $(echo 15) + $(echo 16) + $(echo 17) + $(echo 18) + $(echo 19) + $(echo 20) + $(echo 21) + $(echo 22) + $(echo 23) + $(echo 24) + $(echo 25) + $(echo 26) + $(echo 27) + $(echo 28) + $(echo 29) + $(echo 30) + $(echo 31) + $(echo 32) + $(echo 33) + $(echo 34) + $(echo 35) )))");
    const sv = st.getVarAlloc(std.testing.allocator, "sum") orelse "";
    defer if (sv.len > 0) std.testing.allocator.free(sv);
    try std.testing.expectEqualStrings("630", sv);

    // Sparse max_key == maxInt(i64) push must fail with SubscriptOverflow instead of wrapping negative
    var ov = state_mod.IndexedArray.init();
    defer ov.deinit(std.testing.allocator);
    try ov.put(std.testing.allocator, std.math.maxInt(i64), try std.testing.allocator.dupe(u8, "x"));
    const y = try std.testing.allocator.dupe(u8, "y");
    try std.testing.expectError(error.SubscriptOverflow, ov.push(std.testing.allocator, y));
    std.testing.allocator.free(y);
}

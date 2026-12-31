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

const std = @import("std");
const ast = @import("ast.zig");
const sys = @import("sys.zig");

pub fn StackArena(comptime N: usize) type {
    return struct {
        buf: [N]u8 = undefined,
        arena: std.heap.ArenaAllocator = undefined,
        bfa: std.heap.BufferFirstAllocator = undefined,

        pub fn init(self: *@This(), backing: std.mem.Allocator) void {
            self.arena = std.heap.ArenaAllocator.init(backing);
            self.bfa = std.heap.BufferFirstAllocator.init(&self.buf, self.arena.allocator());
        }

        pub fn allocator(self: *@This()) std.mem.Allocator {
            return self.bfa.allocator();
        }

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
        }
    };
}

pub const JobStatus = union(enum) {
    running,
    stopped,
    done: i32,
};

pub const Job = struct {
    id: u64,
    pgid: i32,
    cmd_text: []u8,
    status: JobStatus,
};

pub const IndexedArray = struct {
    dense: std.ArrayList([]u8) = .empty,
    sparse: ?std.AutoHashMap(i64, []u8) = null,
    max_key: i64 = -1,

    pub fn init() IndexedArray {
        return .{};
    }

    pub fn deinit(self: *IndexedArray, alloc: std.mem.Allocator) void {
        if (self.sparse) |*m| {
            var it = m.valueIterator();
            while (it.next()) |v| {
                if (v.*.len > 0) alloc.free(v.*);
            }
            m.deinit();
            self.sparse = null;
        } else {
            for (self.dense.items) |v| {
                if (v.len > 0) alloc.free(v);
            }
            self.dense.deinit(alloc);
            self.dense = .empty;
        }
        self.max_key = -1;
    }

    pub fn clone(self: *const IndexedArray, alloc: std.mem.Allocator) IndexedArray {
        var out = IndexedArray.init();
        out.max_key = self.max_key;
        if (self.sparse) |*m| {
            var nm = std.AutoHashMap(i64, []u8).init(alloc);
            var had_oom = false;
            var it = m.iterator();
            while (it.next()) |e| {
                const v: []u8 = if (e.value_ptr.*.len > 0) (alloc.dupe(u8, e.value_ptr.*) catch {
                    had_oom = true;
                    continue;
                }) else &.{};
                nm.put(e.key_ptr.*, v) catch {
                    if (v.len > 0) alloc.free(v);
                    had_oom = true;
                };
            }
            out.sparse = nm;
            if (had_oom) out.recomputeMax();
        } else {
            out.dense.ensureTotalCapacity(alloc, self.dense.items.len) catch {};
            for (self.dense.items) |elem| {
                const v: []u8 = if (elem.len > 0) (alloc.dupe(u8, elem) catch &.{}) else &.{};
                out.dense.append(alloc, v) catch {
                    if (v.len > 0) alloc.free(v);
                    break;
                };
            }
            out.max_key = @as(i64, @intCast(out.dense.items.len)) - 1;
        }
        return out;
    }

    pub fn count(self: *const IndexedArray) usize {
        return if (self.sparse) |m| m.count() else self.dense.items.len;
    }

    pub fn get(self: *const IndexedArray, k: i64) ?[]const u8 {
        if (self.sparse) |m| return m.get(k);
        if (k < 0) return null;
        const uk: usize = @intCast(k);
        if (uk >= self.dense.items.len) return null;
        return self.dense.items[uk];
    }

    pub fn ensureDenseCapacity(self: *IndexedArray, alloc: std.mem.Allocator, cap: usize) void {
        if (self.sparse == null) {
            self.dense.ensureTotalCapacity(alloc, cap) catch {};
        }
    }

    fn toSparse(self: *IndexedArray, alloc: std.mem.Allocator) !void {
        if (self.sparse != null) return;
        var m = std.AutoHashMap(i64, []u8).init(alloc);
        errdefer m.deinit();
        if (self.dense.items.len > 0) {
            try m.ensureTotalCapacity(@intCast(self.dense.items.len));
            for (self.dense.items, 0..) |v, i| {
                m.putAssumeCapacity(@intCast(i), v);
            }
        }
        self.dense.deinit(alloc);
        self.dense = .empty;
        self.sparse = m;
    }

    pub fn push(self: *IndexedArray, alloc: std.mem.Allocator, val: []u8) !void {
        if (self.sparse == null) {
            try self.dense.append(alloc, val);
            self.max_key = @as(i64, @intCast(self.dense.items.len)) - 1;
        } else {
            const next_idx = std.math.add(i64, self.max_key, 1) catch return error.SubscriptOverflow;
            try self.sparse.?.put(next_idx, val);
            self.max_key = next_idx;
        }
    }

    pub fn put(self: *IndexedArray, alloc: std.mem.Allocator, k: i64, val: []u8) !void {
        if (self.sparse == null) {
            if (k >= 0) {
                const uk: usize = @intCast(k);
                if (uk < self.dense.items.len) {
                    const old = self.dense.items[uk];
                    if (old.len > 0) alloc.free(old);
                    self.dense.items[uk] = val;
                    return;
                }
                if (uk == self.dense.items.len) {
                    try self.dense.append(alloc, val);
                    self.max_key = k;
                    return;
                }
            }
            try self.toSparse(alloc);
        }
        const egop = try self.sparse.?.getOrPut(k);
        if (egop.found_existing and egop.value_ptr.*.len > 0) alloc.free(egop.value_ptr.*);
        egop.value_ptr.* = val;
        if (k > self.max_key) self.max_key = k;
    }

    pub fn setWithAppend(
        self: *IndexedArray,
        alloc: std.mem.Allocator,
        k: i64,
        val: []const u8,
        append: bool,
        lower: bool,
        upper: bool,
    ) bool {
        if (self.sparse == null) {
            if (k >= 0) {
                const uk: usize = @intCast(k);
                if (uk < self.dense.items.len) {
                    const old = self.dense.items[uk];
                    if (append) {
                        const combined = std.fmt.allocPrint(alloc, "{s}{s}", .{ old, val }) catch return false;
                        const tr = transformCase(alloc, combined, lower, upper);
                        alloc.free(combined);
                        if (old.len > 0) alloc.free(old);
                        self.dense.items[uk] = tr;
                    } else {
                        if (old.len > 0) alloc.free(old);
                        self.dense.items[uk] = transformCase(alloc, val, lower, upper);
                    }
                    return true;
                }
                if (uk == self.dense.items.len) {
                    const tr = transformCase(alloc, val, lower, upper);
                    self.dense.append(alloc, tr) catch {
                        if (tr.len > 0) alloc.free(tr);
                        return false;
                    };
                    self.max_key = k;
                    return true;
                }
            }
            self.toSparse(alloc) catch return false;
        }
        const egop = self.sparse.?.getOrPut(k) catch return false;
        if (append and egop.found_existing) {
            const old = egop.value_ptr.*;
            const combined = std.fmt.allocPrint(alloc, "{s}{s}", .{ old, val }) catch return false;
            const tr = transformCase(alloc, combined, lower, upper);
            alloc.free(combined);
            if (old.len > 0) alloc.free(old);
            egop.value_ptr.* = tr;
        } else {
            if (egop.found_existing and egop.value_ptr.*.len > 0) alloc.free(egop.value_ptr.*);
            egop.value_ptr.* = transformCase(alloc, val, lower, upper);
        }
        if (k > self.max_key) self.max_key = k;
        return true;
    }

    pub fn remove(self: *IndexedArray, alloc: std.mem.Allocator, k: i64) void {
        if (self.sparse == null) {
            if (k < 0) return;
            const uk: usize = @intCast(k);
            if (uk >= self.dense.items.len) return;
            if (uk + 1 == self.dense.items.len) {
                const old = self.dense.pop().?;
                if (old.len > 0) alloc.free(old);
                self.max_key = @as(i64, @intCast(self.dense.items.len)) - 1;
                return;
            }
            self.toSparse(alloc) catch return;
        }
        if (self.sparse.?.fetchRemove(k)) |kv| {
            if (kv.value.len > 0) alloc.free(kv.value);
            if (k == self.max_key) self.recomputeMax();
        }
    }

    pub fn recomputeMax(self: *IndexedArray) void {
        if (self.sparse) |*m| {
            var mk: i64 = -1;
            var it = m.keyIterator();
            while (it.next()) |k| {
                if (k.* > mk) mk = k.*;
            }
            self.max_key = mk;
        } else {
            self.max_key = @as(i64, @intCast(self.dense.items.len)) - 1;
        }
    }
};

pub const VarValue = union(enum) {
    scalar: []u8,
    indexed: IndexedArray,
    assoc: std.StringHashMap([]u8),
    nameref: []u8,

    pub fn deinit(self: *VarValue, alloc: std.mem.Allocator) void {
        switch (self.*) {
            .scalar => |s| if (s.len > 0) alloc.free(s),
            .indexed => |*arr| arr.deinit(alloc),
            .assoc => |*m| {
                var it = m.iterator();
                while (it.next()) |e| {
                    alloc.free(e.key_ptr.*);
                    if (e.value_ptr.*.len > 0) alloc.free(e.value_ptr.*);
                }
                m.deinit();
            },
            .nameref => |t| if (t.len > 0) alloc.free(t),
        }
    }

    pub fn clone(self: *const VarValue, alloc: std.mem.Allocator) VarValue {
        return switch (self.*) {
            .scalar => |s| .{ .scalar = if (s.len > 0) (alloc.dupe(u8, s) catch &.{}) else &.{} },
            .indexed => |*arr| .{ .indexed = arr.clone(alloc) },
            .assoc => |*m| blk: {
                var nm = std.StringHashMap([]u8).init(alloc);
                var it = m.iterator();
                while (it.next()) |e| {
                    const k = alloc.dupe(u8, e.key_ptr.*) catch continue;
                    const v: []u8 = if (e.value_ptr.*.len > 0) (alloc.dupe(u8, e.value_ptr.*) catch &.{}) else &.{};
                    nm.put(k, v) catch {};
                }
                break :blk .{ .assoc = nm };
            },
            .nameref => |t| .{ .nameref = if (t.len > 0) (alloc.dupe(u8, t) catch &.{}) else &.{} },
        };
    }
};

pub const VarCell = struct {
    val: VarValue,
    scalar_cap: usize = 0,
    readonly: bool = false,
    exported: bool = false,
    integer: bool = false,
    lower: bool = false,
    upper: bool = false,

    pub fn deinit(self: *VarCell, alloc: std.mem.Allocator) void {
        if (self.val == .scalar and self.scalar_cap > 0) {
            alloc.free(self.val.scalar.ptr[0..self.scalar_cap]);
            self.scalar_cap = 0;
            return;
        }
        self.val.deinit(alloc);
    }

    pub fn clone(self: *const VarCell, alloc: std.mem.Allocator) VarCell {
        return .{
            .val = self.val.clone(alloc),
            .scalar_cap = 0,
            .readonly = self.readonly,
            .exported = self.exported,
            .integer = self.integer,
            .lower = self.lower,
            .upper = self.upper,
        };
    }
};

pub const CompSpec = struct {
    wordlist: ?[]u8 = null,
    func_name: ?[]u8 = null,
    command: ?[]u8 = null,
    globpat: ?[]u8 = null,
    filterpat: ?[]u8 = null,
    prefix: ?[]u8 = null,
    suffix: ?[]u8 = null,
    actions: std.ArrayList([]u8) = .empty,
    short_flags: std.ArrayList(u8) = .empty,
    options: std.ArrayList([]u8) = .empty,
    files: bool = false,
    dirs: bool = false,
    nospace: bool = false,
    default_fallback: bool = false,
};

pub const SavedOpts = struct {
    errexit: bool,
    nounset: bool,
    xtrace: bool,
    pipefail: bool,
    errtrace: bool,
    functrace: bool,
    noexec: bool,
    noclobber: bool,
    noglob: bool,
    allexport: bool,
};

pub const HashEntry = struct {
    path: []u8,
    hits: u64,
};

pub const VarAttrFlags = struct {
    integer: bool = false,
    lower: bool = false,
    upper: bool = false,
};

pub const SkipRange = struct {
    start: usize,
    end: usize,
};

pub const CmdSubstCachedKind = enum {
    unsupported,
    read_file,
    pure_builtin,
};

pub const CMD_SUBST_CACHE_SIZE = 32;
pub const CMD_SUBST_MAX_KEY_LEN = 2048;

pub const CmdSubstCache = struct {
    pub const Slot = struct {
        used: bool = false,
        pin_count: u32 = 0,
        hash: u64 = 0,
        stamp: u64 = 0,
        key: []u8 = &.{},
        kind: CmdSubstCachedKind = .unsupported,
        pcmd: ?*const ast.Cmd = null,
        cmd_name: []const u8 = &.{},
        arena: ?std.heap.ArenaAllocator = null,
    };

    slots: [CMD_SUBST_CACHE_SIZE]Slot = @splat(.{}),
    clock: u64 = 0,
    hits: u64 = 0,
    misses: u64 = 0,

    pub fn lookup(self: *CmdSubstCache, key: []const u8, hash: u64) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.used and slot.hash == hash and std.mem.eql(u8, key, slot.key)) {
                self.clock += 1;
                slot.stamp = self.clock;
                self.hits += 1;
                return slot;
            }
        }
        self.misses += 1;
        return null;
    }

    pub fn allocSlot(self: *CmdSubstCache, backing: std.mem.Allocator) ?*Slot {
        var found = false;
        var victim_idx: usize = 0;
        var victim_stamp: u64 = std.math.maxInt(u64);
        for (&self.slots, 0..) |*slot, i| {
            if (!slot.used) {
                victim_idx = i;
                found = true;
                break;
            }
            if (slot.pin_count == 0 and slot.stamp < victim_stamp) {
                victim_idx = i;
                victim_stamp = slot.stamp;
                found = true;
            }
        }
        if (!found) return null;
        const slot = &self.slots[victim_idx];
        if (slot.arena) |*a| {
            a.deinit();
            slot.arena = null;
        }
        self.clock += 1;
        slot.* = .{
            .stamp = self.clock,
            .arena = std.heap.ArenaAllocator.init(backing),
        };
        return slot;
    }

    pub fn deinit(self: *CmdSubstCache) void {
        for (&self.slots) |*slot| {
            if (slot.arena) |*a| a.deinit();
            slot.* = .{};
        }
        self.clock = 0;
        self.hits = 0;
        self.misses = 0;
    }
};

pub const ShellState = struct {
    alloc: std.mem.Allocator,
    vars: std.StringHashMap(VarCell),
    exported: std.StringHashMap(void),
    scope_stack: std.ArrayList(std.StringHashMap(?VarCell)),
    saved_opts_stack: std.ArrayList(?SavedOpts),
    saved_opt_pos_stack: std.ArrayList(u64),
    funcs: std.StringHashMap(*const ast.Cmd),
    func_stack: std.ArrayList([]u8),
    retained_ast_arenas: std.ArrayList(*std.heap.ArenaAllocator),
    current_ast_defined_func: bool = false,
    call_lines: std.ArrayList(u64),
    call_files: std.ArrayList([]u8),
    source_stack: std.ArrayList([]u8),
    traps: std.StringHashMap([]u8),
    aliases: std.StringHashMap([]u8),
    completions: std.StringHashMap(CompSpec),
    loaded_comp_plugins: std.StringHashMap(void),
    key_bindings: std.StringHashMap([]u8),
    shell_bindings: std.StringHashMap([]u8),
    rl_completion_ignore_case: bool = false,
    rl_completion_map_case: bool = false,
    history: std.ArrayList([]u8),
    history_appended_count: usize = 0,
    history_file_offset: usize = 0,
    history_file_ino: u64 = 0,
    history_skip_ranges: std.ArrayList(SkipRange) = .empty,
    history_needs_replace: bool = false,
    history_dirty: bool = false,
    dir_stack: std.ArrayList([]u8),
    jobs: std.ArrayList(Job),
    next_job_id: u64 = 1,
    last_bg_pid: i32 = 0,
    proc_subst_fds: std.ArrayList(i32),
    proc_subst_pids: std.ArrayList(i32),
    interactive: bool = false,
    shell_pgid: i32 = 0,
    root_pid: i32 = 0,
    subshell_level: u64 = 0,
    positional: std.ArrayList([]u8),
    arg0: []u8,
    last_status: i32 = 0,
    errexit: bool = false,
    nounset: bool = false,
    xtrace: bool = false,
    pipefail: bool = false,
    errtrace: bool = false,
    functrace: bool = false,
    noexec: bool = false,
    noclobber: bool = false,
    noglob: bool = false,
    allexport: bool = false,
    opt_nullglob: bool = false,
    opt_dotglob: bool = false,
    opt_nocaseglob: bool = false,
    opt_nocasematch: bool = false,
    opt_lastpipe: bool = false,
    opt_expand_aliases: bool = false,
    opt_extglob: bool = false,
    opt_failglob: bool = false,
    glob_failed: bool = false,
    arith_failed: bool = false,
    exec_direct: bool = false,
    comp_nospace: bool = false,
    shopt_extra: std.StringHashMap(bool),
    seto_extra: std.StringHashMap(bool),
    cmd_hash: std.StringHashMap(HashEntry),
    lineno: u64 = 1,
    opt_char_pos: u64 = 0,
    rng_state: u64 = 0x5DEECE66D,
    start_sec: i64 = 0,
    in_cond_depth: u64 = 0,
    in_dquote_depth: u64 = 0,
    cmd_subst_count: u64 = 0,
    cmd_subst_cache: CmdSubstCache = .{},
    in_exit_trap: bool = false,
    in_err_trap: bool = false,
    in_debug_trap: bool = false,
    in_return_trap: bool = false,
    should_exit: bool = false,
    exit_code: i32 = 0,
    should_return: bool = false,
    loop_depth: u64 = 0,
    break_count: u64 = 0,
    continue_count: u64 = 0,
    scratch_buf: [128]u8 = undefined,

    pub fn init(alloc: std.mem.Allocator, arg0: []const u8) ShellState {
        var st = ShellState{
            .alloc = alloc,
            .vars = std.StringHashMap(VarCell).init(alloc),
            .exported = std.StringHashMap(void).init(alloc),
            .scope_stack = .empty,
            .saved_opts_stack = .empty,
            .saved_opt_pos_stack = .empty,
            .funcs = std.StringHashMap(*const ast.Cmd).init(alloc),
            .func_stack = .empty,
            .retained_ast_arenas = .empty,
            .call_lines = .empty,
            .call_files = .empty,
            .source_stack = .empty,
            .traps = std.StringHashMap([]u8).init(alloc),
            .aliases = std.StringHashMap([]u8).init(alloc),
            .completions = std.StringHashMap(CompSpec).init(alloc),
            .loaded_comp_plugins = std.StringHashMap(void).init(alloc),
            .key_bindings = std.StringHashMap([]u8).init(alloc),
            .shell_bindings = std.StringHashMap([]u8).init(alloc),
            .history = .empty,
            .dir_stack = .empty,
            .jobs = .empty,
            .proc_subst_fds = .empty,
            .proc_subst_pids = .empty,
            .positional = .empty,
            .arg0 = alloc.dupe(u8, arg0) catch &.{},
            .shopt_extra = defaultShoptExtra(alloc),
            .seto_extra = defaultSetoExtra(alloc),
            .cmd_hash = std.StringHashMap(HashEntry).init(alloc),
        };
        st.initRuntime();
        return st;
    }

    fn defaultShoptExtra(alloc: std.mem.Allocator) std.StringHashMap(bool) {
        var m = std.StringHashMap(bool).init(alloc);
        const entries = .{
            .{ "array_expand_once", false },
            .{ "assoc_expand_once", false },
            .{ "autocd", false },
            .{ "bash_source_fullpath", false },
            .{ "cdable_vars", false },
            .{ "cdspell", false },
            .{ "checkhash", false },
            .{ "checkjobs", false },
            .{ "checkwinsize", true },
            .{ "cmdhist", true },
            .{ "compat31", false },
            .{ "compat32", false },
            .{ "compat40", false },
            .{ "compat41", false },
            .{ "compat42", false },
            .{ "compat43", false },
            .{ "compat44", false },
            .{ "complete_fullquote", true },
            .{ "direxpand", false },
            .{ "dirspell", false },
            .{ "execfail", false },
            .{ "extdebug", false },
            .{ "extquote", true },
            .{ "force_fignore", true },
            .{ "globasciiranges", true },
            .{ "globskipdots", true },
            .{ "globstar", false },
            .{ "gnu_errfmt", false },
            .{ "histappend", false },
            .{ "histreedit", false },
            .{ "histverify", false },
            .{ "hostcomplete", true },
            .{ "huponexit", false },
            .{ "inherit_errexit", false },
            .{ "interactive_comments", true },
            .{ "lithist", false },
            .{ "localvar_inherit", false },
            .{ "localvar_unset", false },
            .{ "login_shell", false },
            .{ "mailwarn", false },
            .{ "no_empty_cmd_completion", false },
            .{ "noexpand_translation", false },
            .{ "patsub_replacement", true },
            .{ "progcomp", true },
            .{ "progcomp_alias", false },
            .{ "promptvars", true },
            .{ "restricted_shell", false },
            .{ "shift_verbose", false },
            .{ "sourcepath", true },
            .{ "varredir_close", false },
            .{ "xpg_echo", false },
        };
        inline for (entries) |e| {
            m.put(e[0], e[1]) catch {};
        }
        return m;
    }

    fn defaultSetoExtra(alloc: std.mem.Allocator) std.StringHashMap(bool) {
        var m = std.StringHashMap(bool).init(alloc);
        const entries = .{
            .{ "braceexpand", true },
            .{ "emacs", false },
            .{ "hashall", true },
            .{ "histexpand", false },
            .{ "history", false },
            .{ "ignoreeof", false },
            .{ "interactive-comments", true },
            .{ "keyword", false },
            .{ "monitor", false },
            .{ "nolog", false },
            .{ "notify", false },
            .{ "onecmd", false },
            .{ "physical", false },
            .{ "posix", false },
            .{ "privileged", false },
            .{ "verbose", false },
            .{ "vi", false },
        };
        inline for (entries) |e| {
            m.put(e[0], e[1]) catch {};
        }
        return m;
    }

    pub fn retainAstArena(self: *ShellState, arena: std.heap.ArenaAllocator) void {
        // Avoid destroying the arena on OOM because `self.funcs` already points into it.
        const ptr = self.alloc.create(std.heap.ArenaAllocator) catch return;
        ptr.* = arena;
        self.retained_ast_arenas.append(self.alloc, ptr) catch return;
    }

    pub fn freeRetainedAstArenas(self: *ShellState) void {
        var fit = self.funcs.iterator();
        while (fit.next()) |e| {
            if (e.key_ptr.*.len > 0) self.alloc.free(e.key_ptr.*);
        }
        self.funcs.clearRetainingCapacity();
        for (self.retained_ast_arenas.items) |ptr| {
            ptr.deinit();
            self.alloc.destroy(ptr);
        }
        self.retained_ast_arenas.deinit(self.alloc);
        self.retained_ast_arenas = .empty;
    }

    pub fn clearHistorySkip(self: *ShellState) void {
        self.history_skip_ranges.clearRetainingCapacity();
        self.history_needs_replace = false;
    }

    /// Updates default HISTFILE tracking after a locked append.
    /// Records disjoint concurrent skip ranges, and marks `history_needs_replace` on inode change or truncation.
    pub fn recordHistoryAppend(self: *ShellState, res: sys.AppendLockedResult) void {
        if (res.written == 0) return;
        const ino_changed = (self.history_file_ino != 0 and res.file_ino != self.history_file_ino);
        const truncated = (res.pre_size < self.history_file_offset);
        if (ino_changed or truncated) {
            self.history_file_ino = res.file_ino;
            self.history_file_offset = 0;
            self.history_skip_ranges.clearRetainingCapacity();
            self.history_needs_replace = true;
        } else if (res.pre_size == self.history_file_offset) {
            self.history_file_ino = res.file_ino;
            self.history_file_offset = res.post_size;
        } else {
            self.history_file_ino = res.file_ino;
            if (self.history_skip_ranges.items.len > 0 and
                self.history_skip_ranges.items[self.history_skip_ranges.items.len - 1].end == res.pre_size)
            {
                self.history_skip_ranges.items[self.history_skip_ranges.items.len - 1].end = res.post_size;
            } else {
                self.history_skip_ranges.append(self.alloc, .{ .start = res.pre_size, .end = res.post_size }) catch {};
            }
        }
    }

    pub fn deinitAll(self: *ShellState) void {
        self.cmd_subst_cache.deinit();
        self.freeRetainedAstArenas();
        self.history_skip_ranges.deinit(self.alloc);
        self.history_skip_ranges = .empty;
    }

    pub fn initRuntime(self: *ShellState) void {
        self.start_sec = sys.bbshell_time_sec();
        self.root_pid = sys.bbshell_getpid();
        const cwd = sys.getcwdStr(self.alloc);
        defer self.alloc.free(cwd);
        if (cwd.len > 0) self.exportVar("PWD", cwd);

        const cur_shlvl_opt = self.getVarAlloc(self.alloc, "SHLVL");
        defer if (cur_shlvl_opt) |s| self.alloc.free(s);
        const cur_shlvl = if (cur_shlvl_opt) |s| (std.fmt.parseInt(i64, std.mem.trim(u8, s, " \t\n\r"), 10) catch 0) else 0;
        var buf: [32]u8 = undefined;
        const shlvl_s = std.fmt.bufPrint(&buf, "{d}", .{cur_shlvl + 1}) catch "1";
        self.exportVar("SHLVL", shlvl_s);

        if (!self.varIsSet("BASH")) self.setVar("BASH", "bbshell");
        if (!self.varIsSet("IFS")) self.setVar("IFS", " \t\n");

        var bvi = IndexedArray.init();
        const vers = [_][]const u8{ "5", "2", "0", "1", "release", "bbshell" };
        bvi.ensureDenseCapacity(self.alloc, vers.len);
        for (vers) |v| {
            const d: []u8 = self.alloc.dupe(u8, v) catch &.{};
            bvi.push(self.alloc, d) catch if (d.len > 0) self.alloc.free(d);
        }
        self.putVarCell("BASH_VERSINFO", .{ .val = .{ .indexed = bvi } });
    }

    fn putVarCell(self: *ShellState, name: []const u8, cell: VarCell) void {
        const gop = self.vars.getOrPut(name) catch return;
        if (gop.found_existing) {
            gop.value_ptr.deinit(self.alloc);
        } else {
            gop.key_ptr.* = self.alloc.dupe(u8, name) catch return;
        }
        gop.value_ptr.* = cell;
    }

    fn putExportedKey(self: *ShellState, name: []const u8) void {
        const gop = self.exported.getOrPut(name) catch return;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.alloc.dupe(u8, name) catch return;
        }
    }

    fn removeExportedKey(self: *ShellState, name: []const u8) void {
        if (self.exported.fetchRemove(name)) |kv| {
            self.alloc.free(kv.key);
        }
    }

    pub fn resolveNameref(self: *const ShellState, name: []const u8) []const u8 {
        var cur = name;
        var hops: usize = 0;
        while (hops < 16) : (hops += 1) {
            if (self.vars.get(cur)) |c| {
                switch (c.val) {
                    .nameref => |target| {
                        cur = target;
                        continue;
                    },
                    else => {},
                }
            }
            break;
        }
        return cur;
    }

    pub fn setNameref(self: *ShellState, name: []const u8, target: []const u8) bool {
        if (self.isReadonly(name)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(name);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        const t: []u8 = if (target.len > 0) (self.alloc.dupe(u8, target) catch &.{}) else &.{};
        self.putVarCell(name, .{ .val = .{ .nameref = t } });
        return true;
    }

    pub fn syncFuncname(self: *ShellState) void {
        const n = self.func_stack.items.len;
        if (n == 0) {
            if (self.vars.fetchRemove("FUNCNAME")) |kv| {
                var c = kv.value;
                c.deinit(self.alloc);
                self.alloc.free(kv.key);
            }
            return;
        }
        var arr = IndexedArray.init();
        arr.ensureDenseCapacity(self.alloc, n);
        var i = n;
        while (i > 0) {
            i -= 1;
            const d: []u8 = if (self.func_stack.items[i].len > 0) (self.alloc.dupe(u8, self.func_stack.items[i]) catch &.{}) else &.{};
            arr.push(self.alloc, d) catch if (d.len > 0) self.alloc.free(d);
        }
        self.putVarCell("FUNCNAME", .{ .val = .{ .indexed = arr } });
    }

    pub fn syncBashLineno(self: *ShellState) void {
        const n = self.call_lines.items.len;
        if (n == 0) {
            if (self.vars.fetchRemove("BASH_LINENO")) |kv| {
                var c = kv.value;
                c.deinit(self.alloc);
                self.alloc.free(kv.key);
            }
            return;
        }
        var arr = IndexedArray.init();
        arr.ensureDenseCapacity(self.alloc, n);
        var i = n;
        while (i > 0) {
            i -= 1;
            const s: []u8 = std.fmt.allocPrint(self.alloc, "{d}", .{self.call_lines.items[i]}) catch &.{};
            arr.push(self.alloc, s) catch if (s.len > 0) self.alloc.free(s);
        }
        self.putVarCell("BASH_LINENO", .{ .val = .{ .indexed = arr } });
    }

    pub fn syncBashSource(self: *ShellState) void {
        const n = self.source_stack.items.len;
        if (n == 0) {
            if (self.vars.fetchRemove("BASH_SOURCE")) |kv| {
                var c = kv.value;
                c.deinit(self.alloc);
                self.alloc.free(kv.key);
            }
            return;
        }
        var arr = IndexedArray.init();
        arr.ensureDenseCapacity(self.alloc, n);
        var i = n;
        while (i > 0) {
            i -= 1;
            const d: []u8 = if (self.source_stack.items[i].len > 0) (self.alloc.dupe(u8, self.source_stack.items[i]) catch &.{}) else &.{};
            arr.push(self.alloc, d) catch if (d.len > 0) self.alloc.free(d);
        }
        self.putVarCell("BASH_SOURCE", .{ .val = .{ .indexed = arr } });
    }

    pub fn setPipestatus(self: *ShellState, codes: []const i32) void {
        var arr = IndexedArray.init();
        arr.ensureDenseCapacity(self.alloc, codes.len);
        for (codes) |c| {
            const s: []u8 = std.fmt.allocPrint(self.alloc, "{d}", .{c}) catch &.{};
            arr.push(self.alloc, s) catch if (s.len > 0) self.alloc.free(s);
        }
        self.putVarCell("PIPESTATUS", .{ .val = .{ .indexed = arr } });
    }

    pub fn varAttrsString(self: *const ShellState, out_alloc: std.mem.Allocator, name: []const u8) []u8 {
        const c = self.vars.get(name) orelse return out_alloc.dupe(u8, "") catch &.{};
        var out: std.ArrayList(u8) = .empty;
        switch (c.val) {
            .indexed => out.append(out_alloc, 'a') catch {},
            .assoc => out.append(out_alloc, 'A') catch {},
            .nameref => out.append(out_alloc, 'n') catch {},
            .scalar => {},
        }
        if (c.integer) out.append(out_alloc, 'i') catch {};
        if (c.lower) out.append(out_alloc, 'l') catch {};
        if (c.upper) out.append(out_alloc, 'u') catch {};
        if (c.readonly) out.append(out_alloc, 'r') catch {};
        if (c.exported) out.append(out_alloc, 'x') catch {};
        return out.toOwnedSlice(out_alloc) catch &.{};
    }

    pub fn nextRandom(self: *ShellState) u64 {
        self.rng_state = self.rng_state *% 6364136223846793005 +% 1442695040888963407;
        return (self.rng_state >> 33) & 32767;
    }

    pub fn addJob(self: *ShellState, pgid: i32, cmd_text: []const u8, status: JobStatus) u64 {
        const id = self.next_job_id;
        self.next_job_id += 1;
        const txt: []u8 = self.alloc.dupe(u8, cmd_text) catch &.{};
        self.jobs.append(self.alloc, .{ .id = id, .pgid = pgid, .cmd_text = txt, .status = status }) catch {};
        return id;
    }

    pub fn pushScope(self: *ShellState) void {
        self.scope_stack.append(self.alloc, std.StringHashMap(?VarCell).init(self.alloc)) catch {};
        self.saved_opts_stack.append(self.alloc, null) catch {};
        self.saved_opt_pos_stack.append(self.alloc, self.opt_char_pos) catch {};
    }

    pub fn saveLocalOpts(self: *ShellState) void {
        if (self.saved_opts_stack.items.len == 0) return;
        const top = self.saved_opts_stack.items.len - 1;
        if (self.saved_opts_stack.items[top] == null) {
            self.saved_opts_stack.items[top] = .{
                .errexit = self.errexit,
                .nounset = self.nounset,
                .xtrace = self.xtrace,
                .pipefail = self.pipefail,
                .errtrace = self.errtrace,
                .functrace = self.functrace,
                .noexec = self.noexec,
                .noclobber = self.noclobber,
                .noglob = self.noglob,
                .allexport = self.allexport,
            };
        }
    }

    pub fn popScope(self: *ShellState) void {
        if (self.saved_opts_stack.items.len > 0) {
            if (self.saved_opts_stack.pop().?) |o| {
                self.errexit = o.errexit;
                self.nounset = o.nounset;
                self.xtrace = o.xtrace;
                self.pipefail = o.pipefail;
                self.errtrace = o.errtrace;
                self.functrace = o.functrace;
                self.noexec = o.noexec;
                self.noclobber = o.noclobber;
                self.noglob = o.noglob;
                self.allexport = o.allexport;
            }
        }
        const saved_opt_pos = if (self.saved_opt_pos_stack.items.len > 0) self.saved_opt_pos_stack.pop() else null;
        if (self.scope_stack.items.len == 0) return;
        var frame = self.scope_stack.pop().?;
        if (frame.contains("OPTIND")) {
            if (saved_opt_pos) |pp| self.opt_char_pos = pp;
        }
        var it = frame.iterator();
        while (it.next()) |e| {
            const k = e.key_ptr.*;
            if (e.value_ptr.*) |cell| {
                const was_exp = cell.exported;
                const scalar_v: ?[]const u8 = switch (cell.val) {
                    .scalar => |s| s,
                    else => null,
                };
                self.putVarCell(k, cell);
                if (was_exp) {
                    self.putExportedKey(k);
                    if (scalar_v) |sv| _ = sys.setenv(k, sv);
                } else {
                    self.removeExportedKey(k);
                    _ = sys.unsetenv(k);
                }
            } else {
                if (self.vars.fetchRemove(k)) |kv| {
                    var c = kv.value;
                    c.deinit(self.alloc);
                    self.alloc.free(kv.key);
                }
                self.removeExportedKey(k);
                _ = sys.unsetenv(k);
            }
            self.alloc.free(k);
        }
        frame.deinit();
    }

    pub fn markLocal(self: *ShellState, name: []const u8) void {
        if (self.scope_stack.items.len == 0) return;
        const top = &self.scope_stack.items[self.scope_stack.items.len - 1];
        if (top.contains(name)) return;
        const k = self.alloc.dupe(u8, name) catch return;
        const prev: ?VarCell = if (self.vars.getPtr(name)) |c|
            c.clone(self.alloc)
        else if (sys.getenvOpt(self.alloc, name)) |ev|
            .{ .val = .{ .scalar = ev }, .exported = true }
        else
            null;
        top.put(k, prev) catch {};
    }

    pub fn varNamesWithPrefix(self: *const ShellState, out_alloc: std.mem.Allocator, prefix: []const u8) [][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        var it = self.vars.keyIterator();
        while (it.next()) |k| {
            if (std.mem.startsWith(u8, k.*, prefix)) {
                out.append(out_alloc, out_alloc.dupe(u8, k.*) catch continue) catch {};
            }
        }
        const slice = out.toOwnedSlice(out_alloc) catch return &.{};
        std.mem.sort([]u8, slice, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        return slice;
    }

    pub fn varIsSet(self: *const ShellState, name: []const u8) bool {
        const resolved = self.resolveNameref(name);
        if (std.mem.eql(u8, resolved, "BASH_VERSION") or std.mem.eql(u8, resolved, "LINENO") or
            std.mem.eql(u8, resolved, "SECONDS") or std.mem.eql(u8, resolved, "RANDOM") or
            std.mem.eql(u8, resolved, "UID") or std.mem.eql(u8, resolved, "EUID") or
            std.mem.eql(u8, resolved, "BASHPID") or std.mem.eql(u8, resolved, "BASH_SUBSHELL") or
            std.mem.eql(u8, resolved, "OSTYPE") or std.mem.eql(u8, resolved, "HOSTNAME") or
            std.mem.eql(u8, resolved, "EPOCHSECONDS") or std.mem.eql(u8, resolved, "EPOCHREALTIME"))
        {
            return true;
        }
        if (self.vars.get(resolved)) |cell| {
            return switch (cell.val) {
                .scalar => true,
                .indexed => |arr| arr.count() > 0,
                .assoc => |m| m.count() > 0,
                .nameref => false,
            };
        }
        if (sys.getenvOpt(self.alloc, resolved)) |v| {
            self.alloc.free(v);
            return true;
        }
        return false;
    }

    pub fn isIntegerVar(self: *const ShellState, name: []const u8) bool {
        const resolved = self.resolveNameref(name);
        if (self.vars.get(resolved)) |c| return c.integer;
        return false;
    }

    pub fn setVarAttrs(self: *ShellState, name: []const u8, flags: VarAttrFlags) void {
        const resolved = self.resolveNameref(name);
        if (self.vars.getPtr(resolved)) |c| {
            if (flags.integer) c.integer = true;
            if (flags.lower) {
                c.lower = true;
                c.upper = false;
            }
            if (flags.upper) {
                c.upper = true;
                c.lower = false;
            }
            switch (c.val) {
                .scalar => |s| {
                    const tr = transformCase(self.alloc, s, c.lower, c.upper);
                    if (c.scalar_cap > 0) {
                        self.alloc.free(s.ptr[0..c.scalar_cap]);
                        c.scalar_cap = 0;
                    } else if (s.len > 0) {
                        self.alloc.free(s);
                    }
                    c.val = .{ .scalar = tr };
                },
                else => {},
            }
        } else {
            self.putVarCell(resolved, .{
                .val = .{ .scalar = &.{} },
                .integer = flags.integer,
                .lower = flags.lower,
                .upper = flags.upper,
            });
        }
    }

    pub fn clearVarAttrs(self: *ShellState, name: []const u8, flags: VarAttrFlags) void {
        const resolved = self.resolveNameref(name);
        if (self.vars.getPtr(resolved)) |c| {
            if (flags.integer) c.integer = false;
            if (flags.lower) c.lower = false;
            if (flags.upper) c.upper = false;
        }
    }

    pub fn unexportVar(self: *ShellState, name: []const u8) void {
        const resolved = self.resolveNameref(name);
        if (self.vars.getPtr(resolved)) |c| {
            c.exported = false;
        } else if (sys.getenvOpt(self.alloc, resolved)) |ev| {
            self.putVarCell(resolved, .{ .val = .{ .scalar = ev }, .exported = false });
        }
        self.removeExportedKey(resolved);
        _ = sys.unsetenv(resolved);
    }

    pub fn isReadonly(self: *const ShellState, name: []const u8) bool {
        if (self.vars.get(name)) |c| return c.readonly;
        return false;
    }

    pub fn setReadonly(self: *ShellState, name: []const u8) void {
        if (self.vars.getPtr(name)) |c| {
            c.readonly = true;
        } else if (sys.getenvOpt(self.alloc, name)) |ev| {
            self.putVarCell(name, .{ .val = .{ .scalar = ev }, .readonly = true, .exported = true });
        } else {
            self.putVarCell(name, .{ .val = .{ .scalar = &.{} }, .readonly = true });
        }
    }

    pub fn isAssoc(self: *const ShellState, name: []const u8) bool {
        const resolved = self.resolveNameref(name);
        if (self.vars.get(resolved)) |c| return c.val == .assoc;
        return false;
    }

    pub fn isArray(self: *const ShellState, name: []const u8) bool {
        const resolved = self.resolveNameref(name);
        if (self.vars.get(resolved)) |c| return c.val == .indexed or c.val == .assoc;
        return false;
    }

    inline fn isSpecialVarName(name: []const u8) bool {
        if (name.len < 3 or name[0] < 'B' or name[0] > 'U') return false;
        return std.mem.eql(u8, name, "BASH_VERSION") or
            std.mem.eql(u8, name, "BASHPID") or
            std.mem.eql(u8, name, "BASH_SUBSHELL") or
            std.mem.eql(u8, name, "OSTYPE") or
            std.mem.eql(u8, name, "HOSTNAME") or
            std.mem.eql(u8, name, "EPOCHSECONDS") or
            std.mem.eql(u8, name, "EPOCHREALTIME") or
            std.mem.eql(u8, name, "LINENO") or
            std.mem.eql(u8, name, "UID") or
            std.mem.eql(u8, name, "EUID") or
            std.mem.eql(u8, name, "RANDOM") or
            std.mem.eql(u8, name, "SECONDS");
    }

    /// Zero-copy lookup for regular in-memory variables (returns null for dynamic special vars or env-only vars).
    pub fn getVarFastSlice(self: *const ShellState, name: []const u8) ?[]const u8 {
        const resolved = self.resolveNameref(name);
        if (isSpecialVarName(resolved)) return null;
        if (self.vars.get(resolved)) |cell| {
            return switch (cell.val) {
                .scalar => |s| s,
                .indexed => |arr| arr.get(0),
                .assoc => |m| m.get("0"),
                .nameref => null,
            };
        }
        return null;
    }

    pub fn getVarAlloc(self: *ShellState, out_alloc: std.mem.Allocator, name: []const u8) ?[]u8 {
        const resolved = self.resolveNameref(name);
        if (resolved.len >= 3 and resolved[0] >= 'B' and resolved[0] <= 'U') {
            if (std.mem.eql(u8, resolved, "BASH_VERSION")) return out_alloc.dupe(u8, "5.2.0(1)-bbshell") catch null;
            if (std.mem.eql(u8, resolved, "BASHPID")) return std.fmt.allocPrint(out_alloc, "{d}", .{sys.bbshell_getpid()}) catch null;
            if (std.mem.eql(u8, resolved, "BASH_SUBSHELL")) return std.fmt.allocPrint(out_alloc, "{d}", .{self.subshell_level}) catch null;
            if (std.mem.eql(u8, resolved, "OSTYPE")) return sys.ostypeStr(out_alloc);
            if (std.mem.eql(u8, resolved, "HOSTNAME")) return sys.gethostnameStr(out_alloc);
            if (std.mem.eql(u8, resolved, "EPOCHSECONDS")) return std.fmt.allocPrint(out_alloc, "{d}", .{sys.bbshell_time_sec()}) catch null;
            if (std.mem.eql(u8, resolved, "EPOCHREALTIME")) {
                const ms = sys.bbshell_time_ms();
                const sec = @divTrunc(ms, 1000);
                const rem = @rem(ms, 1000);
                return std.fmt.allocPrint(out_alloc, "{d}.{d:0>3}000", .{ sec, @as(u64, @intCast(@max(rem, 0))) }) catch null;
            }
            if (std.mem.eql(u8, resolved, "LINENO")) return std.fmt.allocPrint(out_alloc, "{d}", .{self.lineno}) catch null;
            if (std.mem.eql(u8, resolved, "UID")) return std.fmt.allocPrint(out_alloc, "{d}", .{sys.bbshell_getuid()}) catch null;
            if (std.mem.eql(u8, resolved, "EUID")) return std.fmt.allocPrint(out_alloc, "{d}", .{sys.bbshell_geteuid()}) catch null;
            if (std.mem.eql(u8, resolved, "RANDOM")) return std.fmt.allocPrint(out_alloc, "{d}", .{self.nextRandom()}) catch null;
            if (std.mem.eql(u8, resolved, "SECONDS")) {
                const now = sys.bbshell_time_sec();
                const base = if (self.start_sec == 0) now else self.start_sec;
                const elapsed = if (now >= base) now - base else 0;
                return std.fmt.allocPrint(out_alloc, "{d}", .{elapsed}) catch null;
            }
        }
        if (self.vars.get(resolved)) |cell| {
            return switch (cell.val) {
                .scalar => |s| out_alloc.dupe(u8, s) catch null,
                .indexed => |arr| if (arr.get(0)) |v| (out_alloc.dupe(u8, v) catch null) else null,
                .assoc => |m| if (m.get("0")) |v| (out_alloc.dupe(u8, v) catch null) else null,
                .nameref => null,
            };
        }
        return sys.getenvOpt(out_alloc, resolved);
    }

    pub fn setVar(self: *ShellState, name: []const u8, val: []const u8) void {
        _ = self.setVarChecked(name, val);
    }

    pub fn setVarChecked(self: *ShellState, name: []const u8, val: []const u8) bool {
        const resolved_ref = self.resolveNameref(name);
        // Copy name in case val aliases or vars rehashes
        var name_buf: [256]u8 = undefined;
        const resolved: []const u8 = if (resolved_ref.len <= name_buf.len) blk: {
            @memcpy(name_buf[0..resolved_ref.len], resolved_ref);
            break :blk name_buf[0..resolved_ref.len];
        } else resolved_ref;

        if (resolved.len >= 4 and resolved[0] >= 'O' and resolved[0] <= 'S') {
            if (std.mem.eql(u8, resolved, "RANDOM")) {
                self.rng_state = std.fmt.parseInt(u64, std.mem.trim(u8, val, " \t\n\r"), 10) catch 1;
                return true;
            }
            if (std.mem.eql(u8, resolved, "SECONDS")) {
                const offset = std.fmt.parseInt(i64, std.mem.trim(u8, val, " \t\n\r"), 10) catch 0;
                self.start_sec = sys.bbshell_time_sec() - offset;
                return true;
            }
            if (std.mem.eql(u8, resolved, "OPTIND")) {
                self.opt_char_pos = 0;
            }
            if (std.mem.eql(u8, resolved, "PATH")) {
                self.clearCmdHash();
            }
        }

        // Fast in-place update for existing mutable scalar cell (avoids malloc/free & re-hashing)
        if (self.vars.getPtr(resolved)) |existing| {
            if (existing.readonly) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(resolved);
                sys.writeStderr(": readonly variable\n");
                return false;
            }
            if (self.allexport) existing.exported = true;
            if (existing.val == .scalar and !existing.lower and !existing.upper) {
                const cur = existing.val.scalar;
                const cap = if (existing.scalar_cap > 0) existing.scalar_cap else cur.len;
                if (val.len <= cap and cap > 0) {
                    if (val.len > 0 and val.ptr != cur.ptr) {
                        @memcpy(cur.ptr[0..val.len], val);
                    }
                    existing.val.scalar = cur.ptr[0..val.len];
                    existing.scalar_cap = cap;
                } else if (val.len == 0) {
                    if (cap > 0) self.alloc.free(cur.ptr[0..cap]);
                    existing.val.scalar = &.{};
                    existing.scalar_cap = 0;
                } else {
                    const new_cap = @max(val.len, 32);
                    const buf = self.alloc.alloc(u8, new_cap) catch return false;
                    @memcpy(buf[0..val.len], val);
                    if (cap > 0) self.alloc.free(cur.ptr[0..cap]);
                    existing.val.scalar = buf[0..val.len];
                    existing.scalar_cap = new_cap;
                }
                if (existing.exported) {
                    self.putExportedKey(resolved);
                    _ = sys.setenv(resolved, existing.val.scalar);
                }
                return true;
            }
            const exp = existing.exported;
            const is_int = existing.integer;
            const is_low = existing.lower;
            const is_upp = existing.upper;
            const stored = transformCase(self.alloc, val, is_low, is_upp);
            self.putVarCell(resolved, .{
                .val = .{ .scalar = stored },
                .readonly = false,
                .exported = exp,
                .integer = is_int,
                .lower = is_low,
                .upper = is_upp,
            });
            if (exp) {
                self.putExportedKey(resolved);
                _ = sys.setenv(resolved, stored);
            }
            return true;
        }

        var exp = self.allexport;
        if (!exp) {
            if (self.exported.contains(resolved)) {
                exp = true;
            } else if (sys.getenvOpt(self.alloc, resolved)) |ev| {
                self.alloc.free(ev);
                exp = true;
            }
        }
        const new_cap: usize = if (val.len > 0) @max(val.len, 32) else 0;
        const stored: []u8 = if (new_cap > 0) blk: {
            const buf = self.alloc.alloc(u8, new_cap) catch return false;
            @memcpy(buf[0..val.len], val);
            break :blk buf[0..val.len];
        } else &.{};
        self.putVarCell(resolved, .{
            .val = .{ .scalar = stored },
            .scalar_cap = new_cap,
            .readonly = false,
            .exported = exp,
            .integer = false,
            .lower = false,
            .upper = false,
        });
        if (exp) {
            self.putExportedKey(resolved);
            _ = sys.setenv(resolved, stored);
        }
        return true;
    }

    /// Amortized O(1) in-place scalar append (`var+=extra`).
    pub fn appendVarChecked(self: *ShellState, name: []const u8, extra: []const u8) bool {
        const resolved_ref = self.resolveNameref(name);
        var name_buf: [256]u8 = undefined;
        const resolved: []const u8 = if (resolved_ref.len <= name_buf.len) blk: {
            @memcpy(name_buf[0..resolved_ref.len], resolved_ref);
            break :blk name_buf[0..resolved_ref.len];
        } else resolved_ref;

        if (resolved.len >= 4 and resolved[0] >= 'O' and resolved[0] <= 'S') {
            if (std.mem.eql(u8, resolved, "RANDOM") or std.mem.eql(u8, resolved, "SECONDS") or
                std.mem.eql(u8, resolved, "OPTIND") or std.mem.eql(u8, resolved, "PATH"))
            {
                const cur = self.getVarAlloc(self.alloc, resolved) orelse (self.alloc.dupe(u8, "") catch return false);
                defer self.alloc.free(cur);
                const combined = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ cur, extra }) catch return false;
                defer self.alloc.free(combined);
                return self.setVarChecked(resolved, combined);
            }
        }

        if (self.vars.getPtr(resolved)) |existing| {
            if (existing.readonly) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(resolved);
                sys.writeStderr(": readonly variable\n");
                return false;
            }
            if (existing.val == .scalar) {
                if (self.allexport) existing.exported = true;
                if (extra.len > 0) {
                    const add_owned: ?[]u8 = if (existing.lower or existing.upper)
                        transformCase(self.alloc, extra, existing.lower, existing.upper)
                    else
                        null;
                    defer if (add_owned) |ao| self.alloc.free(ao);
                    const add: []const u8 = add_owned orelse extra;

                    const cur = existing.val.scalar;
                    const old_cap = if (existing.scalar_cap > 0) existing.scalar_cap else cur.len;
                    const need = cur.len + add.len;
                    if (need <= old_cap and old_cap > 0) {
                        @memcpy(cur.ptr[cur.len..need], add);
                        existing.val.scalar = cur.ptr[0..need];
                        existing.scalar_cap = old_cap;
                    } else {
                        const new_cap = @max(need, @max(old_cap * 2, 64));
                        const buf = self.alloc.alloc(u8, new_cap) catch return false;
                        if (cur.len > 0) @memcpy(buf[0..cur.len], cur);
                        @memcpy(buf[cur.len..need], add);
                        if (old_cap > 0) self.alloc.free(cur.ptr[0..old_cap]);
                        existing.val.scalar = buf[0..need];
                        existing.scalar_cap = new_cap;
                    }
                }
                if (existing.exported) {
                    self.putExportedKey(resolved);
                    _ = sys.setenv(resolved, existing.val.scalar);
                }
                return true;
            }
        }

        const cur = self.getVarAlloc(self.alloc, resolved);
        defer if (cur) |cv| self.alloc.free(cv);
        if (cur) |cv| {
            const combined = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ cv, extra }) catch return false;
            defer self.alloc.free(combined);
            return self.setVarChecked(resolved, combined);
        }
        return self.setVarChecked(resolved, extra);
    }

    pub fn declareIndexed(self: *ShellState, name: []const u8) bool {
        if (self.isReadonly(name)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(name);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        var exp = false;
        var is_int = false;
        var is_low = false;
        var is_upp = false;
        if (self.vars.get(name)) |c| {
            if (c.val == .indexed) return true;
            exp = c.exported;
            is_int = c.integer;
            is_low = c.lower;
            is_upp = c.upper;
        }
        var arr = IndexedArray.init();
        if (self.getVarAlloc(self.alloc, name)) |old| {
            arr.push(self.alloc, old) catch if (old.len > 0) self.alloc.free(old);
        }
        self.putVarCell(name, .{
            .val = .{ .indexed = arr },
            .exported = exp,
            .integer = is_int,
            .lower = is_low,
            .upper = is_upp,
        });
        return true;
    }

    pub fn declareAssoc(self: *ShellState, name: []const u8) bool {
        if (self.isReadonly(name)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(name);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        var exp = false;
        var is_int = false;
        var is_low = false;
        var is_upp = false;
        if (self.vars.get(name)) |c| {
            if (c.val == .assoc) return true;
            exp = c.exported;
            is_int = c.integer;
            is_low = c.lower;
            is_upp = c.upper;
        }
        self.putVarCell(name, .{
            .val = .{ .assoc = std.StringHashMap([]u8).init(self.alloc) },
            .exported = exp,
            .integer = is_int,
            .lower = is_low,
            .upper = is_upp,
        });
        return true;
    }

    pub fn clearAssocArray(self: *ShellState, name: []const u8) bool {
        const rname = self.resolveNameref(name);
        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        var exp = false;
        var is_int = false;
        var is_low = false;
        var is_upp = false;
        if (self.vars.get(rname)) |c| {
            exp = c.exported;
            is_int = c.integer;
            is_low = c.lower;
            is_upp = c.upper;
        }
        self.putVarCell(rname, .{
            .val = .{ .assoc = std.StringHashMap([]u8).init(self.alloc) },
            .exported = exp,
            .integer = is_int,
            .lower = is_low,
            .upper = is_upp,
        });
        return true;
    }

    pub fn indexedNextKey(self: *const ShellState, name: []const u8) i64 {
        const rname = self.resolveNameref(name);
        const c = self.vars.get(rname) orelse return 0;
        return switch (c.val) {
            .indexed => |arr| std.math.add(i64, arr.max_key, 1) catch std.math.maxInt(i64),
            .scalar => 1,
            .assoc, .nameref => 0,
        };
    }

    pub fn clearIndexedArray(self: *ShellState, name: []const u8) bool {
        const rname = self.resolveNameref(name);
        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        var exp = false;
        var is_int = false;
        var is_low = false;
        var is_upp = false;
        if (self.vars.get(rname)) |c| {
            exp = c.exported;
            is_int = c.integer;
            is_low = c.lower;
            is_upp = c.upper;
        }
        self.putVarCell(rname, .{
            .val = .{ .indexed = IndexedArray.init() },
            .exported = exp,
            .integer = is_int,
            .lower = is_low,
            .upper = is_upp,
        });
        return true;
    }

    pub fn setIndexedArray(self: *ShellState, name: []const u8, items: []const []const u8) bool {
        const rname = self.resolveNameref(name);
        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        var exp = false;
        var is_int = false;
        var is_low = false;
        var is_upp = false;
        if (self.vars.get(rname)) |c| {
            exp = c.exported;
            is_int = c.integer;
            is_low = c.lower;
            is_upp = c.upper;
        }
        var arr = IndexedArray.init();
        arr.ensureDenseCapacity(self.alloc, items.len);
        for (items) |it| {
            const tr = transformCase(self.alloc, it, is_low, is_upp);
            arr.push(self.alloc, tr) catch if (tr.len > 0) self.alloc.free(tr);
        }
        self.putVarCell(rname, .{
            .val = .{ .indexed = arr },
            .exported = exp,
            .integer = is_int,
            .lower = is_low,
            .upper = is_upp,
        });
        return true;
    }

    pub fn appendIndexedArray(self: *ShellState, name: []const u8, items: []const []const u8) bool {
        const rname = self.resolveNameref(name);
        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        const c: *VarCell = if (self.vars.getPtr(rname)) |existing| blk: {
            switch (existing.val) {
                .indexed => {},
                .scalar => |s| {
                    var na = IndexedArray.init();
                    na.push(self.alloc, s) catch if (s.len > 0) self.alloc.free(s);
                    existing.val = .{ .indexed = na };
                },
                else => {
                    existing.val.deinit(self.alloc);
                    existing.val = .{ .indexed = IndexedArray.init() };
                },
            }
            break :blk existing;
        } else blk: {
            const k = self.alloc.dupe(u8, rname) catch return false;
            self.vars.put(k, .{ .val = .{ .indexed = IndexedArray.init() } }) catch {
                self.alloc.free(k);
                return false;
            };
            break :blk self.vars.getPtr(rname) orelse return false;
        };
        var arr = &c.val.indexed;
        arr.ensureDenseCapacity(self.alloc, arr.count() + items.len);
        for (items) |item| {
            const tr = transformCase(self.alloc, item, c.lower, c.upper);
            arr.push(self.alloc, tr) catch |err| {
                if (tr.len > 0) self.alloc.free(tr);
                if (err == error.SubscriptOverflow) {
                    sys.writeStderr("bbshell: ");
                    sys.writeStderr(rname);
                    sys.writeStderr(": bad array subscript\n");
                }
                return false;
            };
        }
        return true;
    }

    pub fn setIndexedElem(self: *ShellState, name: []const u8, idx: i64, val: []const u8, append: bool) bool {
        const rname = self.resolveNameref(name);
        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        const c: *VarCell = if (self.vars.getPtr(rname)) |existing| blk: {
            switch (existing.val) {
                .indexed => {},
                .scalar => |s| {
                    var na = IndexedArray.init();
                    na.push(self.alloc, s) catch if (s.len > 0) self.alloc.free(s);
                    existing.val = .{ .indexed = na };
                },
                else => {
                    existing.val.deinit(self.alloc);
                    existing.val = .{ .indexed = IndexedArray.init() };
                },
            }
            break :blk existing;
        } else blk: {
            const k = self.alloc.dupe(u8, rname) catch return false;
            self.vars.put(k, .{ .val = .{ .indexed = IndexedArray.init() } }) catch {
                self.alloc.free(k);
                return false;
            };
            break :blk self.vars.getPtr(rname) orelse return false;
        };
        var arr = &c.val.indexed;
        const target = resolveIndexedKey(arr, idx);
        if (target < 0) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": bad array subscript\n");
            return false;
        }
        return arr.setWithAppend(self.alloc, target, val, append, c.lower, c.upper);
    }

    pub fn setAssocElem(self: *ShellState, name: []const u8, key: []const u8, val: []const u8, append: bool) bool {
        const rname = self.resolveNameref(name);
        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        const gop = self.vars.getOrPut(rname) catch return false;
        if (!gop.found_existing) {
            gop.key_ptr.* = self.alloc.dupe(u8, rname) catch return false;
            gop.value_ptr.* = .{ .val = .{ .assoc = std.StringHashMap([]u8).init(self.alloc) } };
        } else if (gop.value_ptr.val != .assoc) {
            gop.value_ptr.val.deinit(self.alloc);
            gop.value_ptr.val = .{ .assoc = std.StringHashMap([]u8).init(self.alloc) };
        }
        const c = gop.value_ptr;
        var m = &c.val.assoc;
        const egop = m.getOrPut(key) catch return false;
        if (!egop.found_existing) {
            egop.key_ptr.* = self.alloc.dupe(u8, key) catch return false;
            egop.value_ptr.* = transformCase(self.alloc, val, c.lower, c.upper);
        } else if (append) {
            const old = egop.value_ptr.*;
            const combined = std.fmt.allocPrint(self.alloc, "{s}{s}", .{ old, val }) catch return false;
            const tr = transformCase(self.alloc, combined, c.lower, c.upper);
            self.alloc.free(combined);
            if (old.len > 0) self.alloc.free(old);
            egop.value_ptr.* = tr;
        } else {
            if (egop.value_ptr.*.len > 0) self.alloc.free(egop.value_ptr.*);
            egop.value_ptr.* = transformCase(self.alloc, val, c.lower, c.upper);
        }
        return true;
    }

    pub fn getIndexedElemAlloc(self: *const ShellState, out_alloc: std.mem.Allocator, name: []const u8, idx: i64) ?[]u8 {
        const rname = self.resolveNameref(name);
        if (self.vars.get(rname)) |c| {
            return switch (c.val) {
                .indexed => |arr| blk: {
                    const target = resolveIndexedKey(&arr, idx);
                    if (target < 0) break :blk null;
                    break :blk if (arr.get(target)) |v| (out_alloc.dupe(u8, v) catch null) else null;
                },
                .scalar => |s| if (idx == 0 or idx == -1) (out_alloc.dupe(u8, s) catch null) else null,
                .assoc => |m| blk: {
                    var buf: [32]u8 = undefined;
                    const ks = std.fmt.bufPrint(&buf, "{d}", .{idx}) catch break :blk null;
                    break :blk if (m.get(ks)) |v| (out_alloc.dupe(u8, v) catch null) else null;
                },
                .nameref => null,
            };
        }
        if (idx == 0 or idx == -1) return sys.getenvOpt(out_alloc, rname);
        return null;
    }

    pub fn getAssocElemAlloc(self: *const ShellState, out_alloc: std.mem.Allocator, name: []const u8, key: []const u8) ?[]u8 {
        const rname = self.resolveNameref(name);
        if (self.vars.get(rname)) |c| {
            if (c.val == .assoc) {
                if (c.val.assoc.get(key)) |v| return out_alloc.dupe(u8, v) catch null;
            }
        }
        return null;
    }

    pub fn arrayValues(self: *const ShellState, out_alloc: std.mem.Allocator, name: []const u8) [][]u8 {
        const rname = self.resolveNameref(name);
        if (self.vars.get(rname)) |c| {
            switch (c.val) {
                .indexed => |arr| {
                    if (arr.sparse) |m| {
                        const n = m.count();
                        if (n == 0) return &.{};
                        const keys = out_alloc.alloc(i64, n) catch return &.{};
                        var idx: usize = 0;
                        var it = m.keyIterator();
                        while (it.next()) |k| {
                            keys[idx] = k.*;
                            idx += 1;
                        }
                        std.mem.sort(i64, keys, {}, std.sort.asc(i64));
                        const res = out_alloc.alloc([]u8, n) catch return &.{};
                        for (keys, 0..) |k, i| {
                            res[i] = out_alloc.dupe(u8, m.get(k) orelse "") catch &.{};
                        }
                        return res;
                    }
                    const n = arr.dense.items.len;
                    if (n == 0) return &.{};
                    const res = out_alloc.alloc([]u8, n) catch return &.{};
                    for (arr.dense.items, 0..) |elem, i| {
                        res[i] = out_alloc.dupe(u8, elem) catch &.{};
                    }
                    return res;
                },
                .assoc => |m| {
                    const n = m.count();
                    if (n == 0) return &.{};
                    const keys = out_alloc.alloc([]const u8, n) catch return &.{};
                    var idx: usize = 0;
                    var it = m.keyIterator();
                    while (it.next()) |k| {
                        keys[idx] = k.*;
                        idx += 1;
                    }
                    std.mem.sort([]const u8, keys, {}, struct {
                        fn lt(_: void, a: []const u8, b: []const u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    }.lt);
                    const res = out_alloc.alloc([]u8, n) catch return &.{};
                    for (keys, 0..) |k, i| {
                        res[i] = out_alloc.dupe(u8, m.get(k) orelse "") catch &.{};
                    }
                    return res;
                },
                .scalar => |s| {
                    const res = out_alloc.alloc([]u8, 1) catch return &.{};
                    res[0] = out_alloc.dupe(u8, s) catch &.{};
                    return res;
                },
                .nameref => return &.{},
            }
        }
        if (sys.getenvOpt(out_alloc, rname)) |ev| {
            const res = out_alloc.alloc([]u8, 1) catch return &.{};
            res[0] = ev;
            return res;
        }
        return &.{};
    }

    pub fn arrayKeys(self: *const ShellState, out_alloc: std.mem.Allocator, name: []const u8) [][]u8 {
        const rname = self.resolveNameref(name);
        if (self.vars.get(rname)) |c| {
            switch (c.val) {
                .indexed => |arr| {
                    if (arr.sparse) |m| {
                        const n = m.count();
                        if (n == 0) return &.{};
                        const keys = out_alloc.alloc(i64, n) catch return &.{};
                        var idx: usize = 0;
                        var it = m.keyIterator();
                        while (it.next()) |k| {
                            keys[idx] = k.*;
                            idx += 1;
                        }
                        std.mem.sort(i64, keys, {}, std.sort.asc(i64));
                        const res = out_alloc.alloc([]u8, n) catch return &.{};
                        for (keys, 0..) |k, i| {
                            res[i] = std.fmt.allocPrint(out_alloc, "{d}", .{k}) catch &.{};
                        }
                        return res;
                    }
                    const n = arr.dense.items.len;
                    if (n == 0) return &.{};
                    const res = out_alloc.alloc([]u8, n) catch return &.{};
                    for (0..n) |i| {
                        res[i] = std.fmt.allocPrint(out_alloc, "{d}", .{i}) catch &.{};
                    }
                    return res;
                },
                .assoc => |m| {
                    const n = m.count();
                    if (n == 0) return &.{};
                    const res = out_alloc.alloc([]u8, n) catch return &.{};
                    var idx: usize = 0;
                    var it = m.keyIterator();
                    while (it.next()) |k| {
                        res[idx] = out_alloc.dupe(u8, k.*) catch &.{};
                        idx += 1;
                    }
                    std.mem.sort([]u8, res, {}, struct {
                        fn lt(_: void, a: []u8, b: []u8) bool {
                            return std.mem.order(u8, a, b) == .lt;
                        }
                    }.lt);
                    return res;
                },
                .scalar => {
                    const res = out_alloc.alloc([]u8, 1) catch return &.{};
                    res[0] = out_alloc.dupe(u8, "0") catch &.{};
                    return res;
                },
                .nameref => return &.{},
            }
        }
        if (sys.getenvOpt(out_alloc, rname)) |ev| {
            out_alloc.free(ev);
            const res = out_alloc.alloc([]u8, 1) catch return &.{};
            res[0] = out_alloc.dupe(u8, "0") catch &.{};
            return res;
        }
        return &.{};
    }

    pub fn arrayLen(self: *const ShellState, name: []const u8) usize {
        const rname = self.resolveNameref(name);
        if (self.vars.get(rname)) |c| {
            return switch (c.val) {
                .indexed => |arr| arr.count(),
                .assoc => |m| m.count(),
                .scalar => 1,
                .nameref => 0,
            };
        }
        if (sys.getenvOpt(self.alloc, rname)) |ev| {
            self.alloc.free(ev);
            return 1;
        }
        return 0;
    }

    pub fn unsetElem(self: *ShellState, name: []const u8, key: []const u8, idx_opt: ?i64) bool {
        const rname = self.resolveNameref(name);
        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: ");
            sys.writeStderr(rname);
            sys.writeStderr(": readonly variable\n");
            return false;
        }
        const c = self.vars.getPtr(rname) orelse return true;
        switch (c.val) {
            .indexed => |*arr| {
                const idx = idx_opt orelse 0;
                const target = resolveIndexedKey(arr, idx);
                if (target >= 0) {
                    arr.remove(self.alloc, target);
                }
            },
            .assoc => |*m| {
                if (m.fetchRemove(key)) |kv| {
                    self.alloc.free(kv.key);
                    if (kv.value.len > 0) self.alloc.free(kv.value);
                }
            },
            .scalar => {
                if ((idx_opt orelse -1) == 0) {
                    if (self.vars.fetchRemove(rname)) |kv| {
                        var old = kv.value;
                        old.deinit(self.alloc);
                        self.alloc.free(kv.key);
                    }
                }
            },
            .nameref => {},
        }
        return true;
    }

    pub fn exportVar(self: *ShellState, name: []const u8, val: ?[]const u8) void {
        self.putExportedKey(name);
        if (val) |v| {
            if (self.isReadonly(name)) {
                sys.writeStderr("bbshell: ");
                sys.writeStderr(name);
                sys.writeStderr(": readonly variable\n");
                return;
            }
            const dup: []u8 = if (v.len > 0) (self.alloc.dupe(u8, v) catch &.{}) else &.{};
            self.putVarCell(name, .{ .val = .{ .scalar = dup }, .exported = true });
            _ = sys.setenv(name, v);
        } else {
            if (self.getVarAlloc(self.alloc, name)) |existing| {
                defer self.alloc.free(existing);
                _ = sys.setenv(name, existing);
                if (self.vars.getPtr(name)) |c| c.exported = true;
            }
        }
    }

    pub fn unsetVar(self: *ShellState, name: []const u8) void {
        _ = self.unsetVarChecked(name);
    }

    pub fn unsetVarChecked(self: *ShellState, name: []const u8) bool {
        const rname_ref = self.resolveNameref(name);
        var nbuf: [256]u8 = undefined;
        const rname: []const u8 = if (rname_ref.len <= nbuf.len) blk: {
            @memcpy(nbuf[0..rname_ref.len], rname_ref);
            break :blk nbuf[0..rname_ref.len];
        } else rname_ref;

        if (self.isReadonly(rname)) {
            sys.writeStderr("bbshell: unset: ");
            sys.writeStderr(rname);
            sys.writeStderr(": cannot unset: readonly variable\n");
            return false;
        }
        if (self.vars.fetchRemove(rname)) |kv| {
            var c = kv.value;
            c.deinit(self.alloc);
            self.alloc.free(kv.key);
        }
        self.removeExportedKey(rname);
        _ = sys.unsetenv(rname);
        if (std.mem.eql(u8, rname, "PATH")) {
            self.clearCmdHash();
        }
        return true;
    }

    pub fn clearCmdHash(self: *ShellState) void {
        var it = self.cmd_hash.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            self.alloc.free(e.value_ptr.path);
        }
        self.cmd_hash.clearRetainingCapacity();
    }

    pub fn putCmdHash(self: *ShellState, name: []const u8, path: []const u8) void {
        if (self.cmd_hash.getPtr(name)) |he| {
            self.alloc.free(he.path);
            he.path = self.alloc.dupe(u8, path) catch &.{};
            he.hits += 1;
            return;
        }
        const k = self.alloc.dupe(u8, name) catch return;
        const p = self.alloc.dupe(u8, path) catch {
            self.alloc.free(k);
            return;
        };
        self.cmd_hash.put(k, .{ .path = p, .hits = 1 }) catch {
            self.alloc.free(k);
            self.alloc.free(p);
        };
    }

    pub fn unsetNamerefItself(self: *ShellState, name: []const u8) bool {
        if (self.isReadonly(name)) {
            sys.writeStderr("bbshell: unset: ");
            sys.writeStderr(name);
            sys.writeStderr(": cannot unset: readonly variable\n");
            return false;
        }
        if (self.vars.fetchRemove(name)) |kv| {
            var c = kv.value;
            c.deinit(self.alloc);
            self.alloc.free(kv.key);
        }
        return true;
    }

    pub fn ifsAlloc(self: *ShellState, out_alloc: std.mem.Allocator) []u8 {
        return self.getVarAlloc(out_alloc, "IFS") orelse (out_alloc.dupe(u8, " \t\n") catch &.{});
    }

    pub fn ifsSlice(self: *ShellState, scratch_alloc: std.mem.Allocator) []const u8 {
        if (self.getVarFastSlice("IFS")) |s| return s;
        return self.getVarAlloc(scratch_alloc, "IFS") orelse " \t\n";
    }

    pub fn getParamAlloc(self: *ShellState, out_alloc: std.mem.Allocator, name: []const u8) ?[]u8 {
        if (std.mem.eql(u8, name, "?")) return std.fmt.allocPrint(out_alloc, "{d}", .{self.last_status}) catch null;
        if (std.mem.eql(u8, name, "$$") or std.mem.eql(u8, name, "$")) {
            const pid = if (self.root_pid > 0) self.root_pid else sys.bbshell_getpid();
            return std.fmt.allocPrint(out_alloc, "{d}", .{pid}) catch null;
        }
        if (std.mem.eql(u8, name, "!")) {
            if (self.last_bg_pid <= 0) return null;
            return std.fmt.allocPrint(out_alloc, "{d}", .{self.last_bg_pid}) catch null;
        }
        if (std.mem.eql(u8, name, "#")) return std.fmt.allocPrint(out_alloc, "{d}", .{self.positional.items.len}) catch null;
        if (std.mem.eql(u8, name, "0")) return out_alloc.dupe(u8, self.arg0) catch null;
        if (std.mem.eql(u8, name, "-")) {
            var fl: std.ArrayList(u8) = .empty;
            if (self.allexport) fl.append(out_alloc, 'a') catch {};
            if (self.errexit) fl.append(out_alloc, 'e') catch {};
            if (self.noglob) fl.append(out_alloc, 'f') catch {};
            if (self.seto_extra.get("hashall") orelse true) fl.append(out_alloc, 'h') catch {};
            if (self.interactive) fl.append(out_alloc, 'i') catch {};
            if (self.noexec) fl.append(out_alloc, 'n') catch {};
            if (self.nounset) fl.append(out_alloc, 'u') catch {};
            if (self.xtrace) fl.append(out_alloc, 'x') catch {};
            if (self.seto_extra.get("braceexpand") orelse true) fl.append(out_alloc, 'B') catch {};
            if (self.noclobber) fl.append(out_alloc, 'C') catch {};
            if (self.errtrace) fl.append(out_alloc, 'E') catch {};
            if (self.functrace) fl.append(out_alloc, 'T') catch {};
            return fl.toOwnedSlice(out_alloc) catch null;
        }
        if (std.mem.eql(u8, name, "*") or std.mem.eql(u8, name, "@")) {
            if (self.positional.items.len == 0) return null;
            const ifs = self.ifsAlloc(out_alloc);
            const sep: []const u8 = if (std.mem.eql(u8, name, "@")) " " else blk: {
                if (ifs.len == 0) break :blk "";
                const b0 = ifs[0];
                const w: usize = if ((b0 & 0x80) == 0) 1 else if ((b0 & 0xE0) == 0xC0) 2 else if ((b0 & 0xF0) == 0xE0) 3 else if ((b0 & 0xF8) == 0xF0) 4 else 1;
                break :blk ifs[0..@min(w, ifs.len)];
            };
            var out: std.ArrayList(u8) = .empty;
            for (self.positional.items, 0..) |p, idx| {
                if (idx > 0) out.appendSlice(out_alloc, sep) catch {};
                out.appendSlice(out_alloc, p) catch {};
            }
            return out.toOwnedSlice(out_alloc) catch null;
        }
        if (name.len > 0 and name[0] >= '1' and name[0] <= '9') {
            const idx = std.fmt.parseInt(usize, name, 10) catch return null;
            if (idx >= 1 and idx <= self.positional.items.len) {
                return out_alloc.dupe(u8, self.positional.items[idx - 1]) catch null;
            }
            return null;
        }
        return self.getVarAlloc(out_alloc, name);
    }

    pub fn setPositional(self: *ShellState, args: []const []const u8) void {
        for (self.positional.items) |p| if (p.len > 0) self.alloc.free(p);
        self.positional.clearRetainingCapacity();
        for (args) |a| {
            const d: []u8 = if (a.len > 0) (self.alloc.dupe(u8, a) catch &.{}) else &.{};
            self.positional.append(self.alloc, d) catch {};
        }
    }

    pub fn savePositional(self: *ShellState) [][]u8 {
        const out = self.alloc.alloc([]u8, self.positional.items.len) catch return &.{};
        for (self.positional.items, 0..) |p, i| {
            out[i] = if (p.len > 0) (self.alloc.dupe(u8, p) catch &.{}) else &.{};
        }
        return out;
    }

    pub fn restorePositional(self: *ShellState, saved: [][]u8) void {
        for (self.positional.items) |p| if (p.len > 0) self.alloc.free(p);
        self.positional.clearRetainingCapacity();
        for (saved) |p| self.positional.append(self.alloc, p) catch {};
        if (saved.len > 0) self.alloc.free(saved);
    }

    pub fn stopping(self: *const ShellState) bool {
        return self.should_exit or self.should_return or self.break_count > 0 or self.continue_count > 0;
    }
};

fn resolveIndexedKey(arr: *const IndexedArray, idx: i64) i64 {
    if (idx >= 0) return idx;
    if (arr.max_key < 0) return -1;
    const wide = @as(i128, arr.max_key) + 1 + @as(i128, idx);
    if (wide < 0 or wide > std.math.maxInt(i64)) return -1;
    return @intCast(wide);
}

fn transformCase(alloc: std.mem.Allocator, s: []const u8, lower: bool, upper: bool) []u8 {
    if (s.len == 0) return &.{};
    const out = alloc.alloc(u8, s.len) catch return &.{};
    if (!lower and !upper) {
        @memcpy(out, s);
        return out;
    }
    for (s, 0..) |b, i| {
        if (lower and b >= 'A' and b <= 'Z') out[i] = b + 32 else if (upper and b >= 'a' and b <= 'z') out[i] = b - 32 else out[i] = b;
    }
    return out;
}

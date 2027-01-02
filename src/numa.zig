// pawnocchio, UCI chess engine
// Copyright (C) 2027 Jonathan Hallström
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program. If not, see <https://www.gnu.org/licenses/>.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const root = @import("root.zig");

pub const enabled = build_options.use_numa and builtin.target.os.tag == .linux and builtin.link_libc;

const c = if (enabled) struct {
    const bitmask = extern struct {
        size: c_ulong,
        maskp: ?[*]c_ulong,
    };

    extern fn numa_available() c_int;
    extern fn numa_max_node() c_int;
    extern fn numa_alloc_onnode(size: usize, node: c_int) ?*anyopaque;
    extern fn numa_free(mem: ?*anyopaque, size: usize) void;
    extern fn numa_allocate_cpumask() ?*bitmask;
    extern fn numa_bitmask_free(bmp: *bitmask) void;
    extern fn numa_node_to_cpus(node: c_int, mask: *bitmask) c_int;
    extern fn numa_bitmask_isbitset(bmp: *const bitmask, n: c_uint) c_int;
} else struct {};

const metadata_allocator = std.heap.smp_allocator;

var cpu_masks: std.ArrayList(std.os.linux.cpu_set_t) = .empty;
var node_ids: std.ArrayList(usize) = .empty;
var domains: std.ArrayList(Domain) = .empty;
var thread_domains: std.ArrayList(usize) = .empty;
var use_domains = false;
var force_domains = false;
var active = false;

const HISTORY_GROUP_SIZE: usize = 32;

const Domain = struct {
    node_idx: usize,
    idx_in_node: usize,
    mask: std.os.linux.cpu_set_t = @splat(0),
    cpu_count: usize = 0,
    assigned_threads: usize = 0,

    fn lessThan(_: void, lhs: Domain, rhs: Domain) bool {
        return lhs.idx_in_node < rhs.idx_in_node;
    }
};

fn allocOnNode(comptime T: type, node: usize) !*T {
    if (!enabled) {
        unreachable;
    }

    const raw = c.numa_alloc_onnode(@sizeOf(T), @intCast(node)) orelse return error.OutOfMemory;
    return @ptrCast(@alignCast(raw));
}

fn freeOnNode(comptime T: type, ptr: *T) void {
    if (!enabled) {
        unreachable;
    }

    c.numa_free(ptr, @sizeOf(T));
}

pub fn PerNode(comptime T: type) type {
    return struct {
        items: std.ArrayList(?*T) = .empty,

        const Self = @This();

        pub fn deinit(self: *Self) void {
            for (self.items.items) |ptr| {
                if (ptr) |p| {
                    freeOnNode(T, p);
                }
            }
            self.items.deinit(metadata_allocator);
            self.* = .{};
        }

        pub fn get(self: *Self, node: usize) ?*T {
            if (self.items.items.len == 0) {
                return null;
            }

            return self.items.items[node % self.items.items.len];
        }

        pub fn getConst(self: *const Self, node: usize) ?*const T {
            if (self.items.items.len == 0) {
                return null;
            }

            return self.items.items[node % self.items.items.len];
        }

        pub fn allocForThreads(self: *Self, thread_count: usize) !void {
            std.debug.assert(isActive());
            self.deinit();
            for (0..thread_count) |thread_idx| {
                const group_idx = historyGroupForThread(thread_idx);
                if (group_idx >= self.items.items.len) {
                    try self.items.appendNTimes(metadata_allocator, null, group_idx + 1 - self.items.items.len);
                }
                if (self.items.items[group_idx] != null) {
                    continue;
                }

                const ptr = try allocOnNode(T, osNodeId(nodeForThread(thread_idx)));
                firstTouch(maskForThread(thread_idx), root.asBytes(ptr), null);
                self.items.items[group_idx] = ptr;
            }
        }

        pub fn allocCopyToAll(self: *Self, source: *const T) !void {
            std.debug.assert(self.items.items.len == 0);
            if (!isActive()) {
                return;
            }

            errdefer self.deinit();

            try self.items.ensureTotalCapacity(metadata_allocator, nodeCount());
            for (0..nodeCount()) |node_idx| {
                const ptr = try allocOnNode(T, osNodeId(node_idx));
                firstTouch(&cpu_masks.items[node_idx], root.asBytes(ptr), root.asBytes(source));
                self.items.appendAssumeCapacity(ptr);
            }
        }
    };
}

const MADV_COLLAPSE: u32 = 25;

fn firstTouch(mask: *const std.os.linux.cpu_set_t, dst: []u8, src: ?[]const u8) void {
    const worker = struct {
        fn impl(mask_: ?*const std.os.linux.cpu_set_t, dst_: []u8, src_: ?[]const u8) void {
            if (mask_) |m| {
                std.os.linux.sched_setaffinity(0, m) catch {};
            }
            if (src_) |bytes| {
                root.memcpy(dst_, bytes);
            } else {
                root.memzero(dst_);
            }
            std.posix.madvise(@alignCast(dst_.ptr), dst_.len, MADV_COLLAPSE) catch {};
        }
    }.impl;

    const t = std.Thread.spawn(.{}, worker, .{ mask, dst, src }) catch {
        return worker(null, dst, src);
    };
    t.join();
}

fn l3Id(cpu: usize) ?u32 {
    var buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "/sys/devices/system/cpu/cpu{d}/cache/index3/id", .{cpu}) catch return null;
    const contents = std.Io.Dir.cwd().readFile(root.io, path, buf[path.len..]) catch return null;
    return std.fmt.parseInt(u32, std.mem.trim(u8, contents, &std.ascii.whitespace), 10) catch null;
}

pub fn init() !void {
    if (!enabled) {
        return;
    }
    if (c.numa_available() < 0) {
        return error.NumaUnavailable;
    }

    const max_node = c.numa_max_node();
    if (max_node < 0) {
        return error.NoNumaNodesReported;
    }

    errdefer deinit();

    var process_mask: std.os.linux.cpu_set_t = undefined;
    if (std.os.linux.sched_getaffinity(0, @sizeOf(std.os.linux.cpu_set_t), &process_mask) != 0) {
        process_mask = @splat(std.math.maxInt(usize));
    }

    var cpu_count: usize = 0;
    for (0..@intCast(max_node + 1)) |node| {
        const cpu_mask = c.numa_allocate_cpumask() orelse return error.OutOfMemory;
        defer c.numa_bitmask_free(cpu_mask);

        if (c.numa_node_to_cpus(@intCast(node), cpu_mask) != 0) {
            return error.NumaCpuQueryFailed;
        }

        var set: std.os.linux.cpu_set_t = @splat(0);
        var l3_masks: std.array_hash_map.Auto(?u32, std.os.linux.cpu_set_t) = .empty;
        defer l3_masks.deinit(metadata_allocator);
        for (0..cpu_mask.*.size) |cpu| {
            if (c.numa_bitmask_isbitset(cpu_mask, @intCast(cpu)) == 0) {
                continue;
            }

            const word_bits = @bitSizeOf(usize);
            const idx = cpu / word_bits;
            if (idx >= set.len) {
                continue;
            }
            const bit = @as(usize, 1) << @intCast(cpu % word_bits);
            if (process_mask[idx] & bit == 0) {
                continue;
            }
            cpu_count += 1;
            set[idx] |= bit;

            const entry = try l3_masks.getOrPutValue(metadata_allocator, l3Id(cpu), @splat(0));
            entry.value_ptr[idx] |= bit;
        }

        if (l3_masks.count() == 0) {
            continue;
        }
        const first_domain_idx = domains.items.len;
        for (l3_masks.values()) |mask| {
            const l3_cpu_count = std.os.linux.CPU_COUNT(mask);
            if (domains.items.len == first_domain_idx or domains.last().?.cpu_count + l3_cpu_count > HISTORY_GROUP_SIZE) {
                try domains.append(metadata_allocator, .{
                    .node_idx = node_ids.items.len,
                    .idx_in_node = domains.items.len - first_domain_idx,
                });
            }
            const domain = domains.lastPtr().?;
            for (&domain.mask, mask) |*dst, src| dst.* |= src;
            domain.cpu_count += l3_cpu_count;
        }
        try node_ids.append(metadata_allocator, node);
        try cpu_masks.append(metadata_allocator, set);
    }

    if (cpu_masks.items.len == 0) {
        return error.NoActiveNumaNodes;
    }

    std.mem.sort(Domain, domains.items, {}, Domain.lessThan);
    try thread_domains.resize(metadata_allocator, cpu_count);
    for (thread_domains.items) |*slot| {
        var best_idx: usize = 0;
        for (domains.items, 0..) |*candidate, i| {
            const best = &domains.items[best_idx];
            if (candidate.assigned_threads * best.cpu_count < best.assigned_threads * candidate.cpu_count) {
                best_idx = i;
            }
        }
        domains.items[best_idx].assigned_threads += 1;
        slot.* = best_idx;
    }

    active = true;
}

pub fn deinit() void {
    if (!enabled) {
        return;
    }

    node_ids.deinit(metadata_allocator);
    node_ids = .empty;
    cpu_masks.deinit(metadata_allocator);
    cpu_masks = .empty;
    domains.deinit(metadata_allocator);
    domains = .empty;
    thread_domains.deinit(metadata_allocator);
    thread_domains = .empty;
    active = false;
}

pub fn isActive() bool {
    if (!enabled) {
        return false;
    }

    return active;
}

pub fn nodeCount() usize {
    if (!isActive()) {
        return 1;
    }

    return cpu_masks.items.len;
}

pub fn setPinThreads(pin: bool) void {
    force_domains = pin;
}

pub fn updatePinning(thread_count: usize) bool {
    if (!isActive()) {
        return false;
    }

    const prev = use_domains;
    use_domains = force_domains or thread_count * 2 >= thread_domains.items.len;
    return use_domains != prev;
}

fn domainForThread(thread_idx: usize) usize {
    return thread_domains.items[thread_idx % thread_domains.items.len];
}

fn cpuGroupForThread(thread_idx: usize) usize {
    return if (use_domains) domainForThread(thread_idx) else nodeForThread(thread_idx);
}

pub fn historyGroupForThread(thread_idx: usize) usize {
    const cpu_group = cpuGroupForThread(thread_idx);
    var local_thread_idx: usize = 0;
    for (0..thread_idx) |i| local_thread_idx += @intFromBool(cpuGroupForThread(i) == cpu_group);
    const cpu_group_count = if (use_domains) domains.items.len else nodeCount();
    return cpu_group + cpu_group_count * (local_thread_idx / HISTORY_GROUP_SIZE);
}

fn maskForThread(thread_idx: usize) *const std.os.linux.cpu_set_t {
    if (use_domains) return &domains.items[domainForThread(thread_idx)].mask;
    return &cpu_masks.items[nodeForThread(thread_idx)];
}

pub fn nodeForThread(thread_idx: usize) usize {
    if (!isActive()) {
        return 0;
    }

    return domains.items[domainForThread(thread_idx)].node_idx;
}

fn osNodeId(node_idx: usize) usize {
    if (!isActive()) {
        return 0;
    }

    return node_ids.items[node_idx % node_ids.items.len];
}

pub fn bindCurrentThread(thread_idx: usize) !void {
    if (comptime !enabled) return;
    if (!isActive()) return;
    try std.os.linux.sched_setaffinity(0, maskForThread(thread_idx));
}

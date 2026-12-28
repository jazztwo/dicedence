backing_allocator: std.mem.Allocator,
current_memories: usize,
max_memory: usize,
alloc_count: usize,
resize_count: usize,
remap_count: usize,
free_count: usize,

pub fn init(p_backing_gpa: std.mem.Allocator) CountAllocator {
    return .{
        .backing_allocator = p_backing_gpa,
        .current_memories = 0,
        .max_memory = 0,
        .alloc_count = 0,
        .resize_count = 0,
        .remap_count = 0,
        .free_count = 0,
    };
}

pub fn format(self: CountAllocator, w: *std.Io.Writer) !void {
    return w.print(
        ".{{ .max_memory = {d}, .alloc_count = {d}, .free_count = {d} }}",
        .{
            self.max_memory,
            self.alloc_count,
            self.free_count,
        },
    );
}

pub fn allocator(self: *CountAllocator) std.mem.Allocator {
    return .{
        .ptr = self,
        .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        },
    };
}

fn alloc(p_ctx: *anyopaque, p_len: usize, p_alignment: std.mem.Alignment, p_ret_addr: usize) ?[*]u8 {
    const self: *CountAllocator = @ptrCast(@alignCast(p_ctx));
    self.current_memories +%= p_len;
    self.max_memory = @max(self.current_memories, self.max_memory);
    self.alloc_count +%= 1;

    return self.backing_allocator.rawAlloc(p_len, p_alignment, p_ret_addr);
}

fn resize(
    p_ctx: *anyopaque,
    p_memory: []u8,
    p_alignment: std.mem.Alignment,
    p_new_len: usize,
    p_ret_addr: usize,
) bool {
    const self: *CountAllocator = @ptrCast(@alignCast(p_ctx));
    const memory_len = p_memory.len;

    if (memory_len > p_new_len) {
        self.current_memories = std.math.sub(usize, self.current_memories, memory_len - p_new_len) catch 0;
    } else if (memory_len < p_new_len) {
        self.current_memories +%= (p_new_len - memory_len);
        self.max_memory = @max(self.current_memories, self.max_memory);
    }

    self.resize_count +%= 1;
    return self.backing_allocator.rawResize(p_memory, p_alignment, p_new_len, p_ret_addr);
}

fn remap(
    p_ctx: *anyopaque,
    p_memory: []u8,
    p_alignment: std.mem.Alignment,
    p_new_len: usize,
    p_ret_addr: usize,
) ?[*]u8 {
    const self: *CountAllocator = @ptrCast(@alignCast(p_ctx));
    const memory_len = p_memory.len;

    if (memory_len > p_new_len) {
        self.current_memories = std.math.sub(usize, self.current_memories, memory_len - p_new_len) catch 0;
    } else if (memory_len < p_new_len) {
        self.current_memories +%= (p_new_len - memory_len);
        self.max_memory = @max(self.current_memories, self.max_memory);
    }

    self.remap_count +%= 1;
    return self.backing_allocator.rawRemap(p_memory, p_alignment, p_new_len, p_ret_addr);
}

fn free(
    p_ctx: *anyopaque,
    p_memory: []u8,
    p_alignment: std.mem.Alignment,
    p_ret_addr: usize,
) void {
    const self: *CountAllocator = @ptrCast(@alignCast(p_ctx));
    self.current_memories = std.math.sub(usize, self.current_memories, p_memory.len) catch 0;
    self.free_count +%= 1;
    self.backing_allocator.rawFree(p_memory, p_alignment, p_ret_addr);
}

const CountAllocator = @This();
const std = @import("std");

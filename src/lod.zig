const std = @import("std");
const resources = @import("lenore-resources");
const importer = @import("importer.zig");

const Allocator = std.mem.Allocator;
const Mesh = importer.Mesh;
const Model = importer.Model;
const Lod = importer.Lod;
const Vertex3D = resources.Vertex3D;

pub const Options = struct {
    // Most levels below the full mesh.
    max_levels: u8 = 8,
    // Each level aims at this share of the previous level's triangles. A
    // quarter made the first level's error 6 to 18 cm on a scanned terrain,
    // which a pixel's error first allows past 90 m: halving keeps the first
    // step small enough to be taken across a field.
    ratio: f32 = 0.5,
};

pub const Error = error{
    InvalidRatio,
    VertexIndexOutOfRange,
} || Allocator.Error;

// meshoptimizer.h, `meshopt_SimplifyLockBorder`, `meshopt_SimplifyErrorAbsolute`
// and `meshopt_SimplifyPrune`.
const simplify_lock_border: c_uint = 1 << 0;
const simplify_error_absolute: c_uint = 1 << 2;
const simplify_prune: c_uint = 1 << 3;

extern fn meshopt_simplify(destination: [*]c_uint, indices: [*]const c_uint, index_count: usize, vertex_positions: [*]const f32, vertex_count: usize, vertex_positions_stride: usize, target_index_count: usize, target_error: f32, options: c_uint, result_error: ?*f32) usize;
extern fn meshopt_optimizeVertexFetch(destination: *anyopaque, indices: [*]c_uint, index_count: usize, vertices: *const anyopaque, vertex_count: usize, vertex_size: usize) usize;

// meshoptimizer.h requires float3 positions at the supplied address, even
// when the vector's alignment leaves padding after its third component.
comptime {
    const probe: @FieldType(Vertex3D, "position") = .{ 1, 2, 3 };
    const offset = @offsetOf(Vertex3D, "position");
    const floats: [3]f32 = @bitCast(probe);
    if (floats[0] != 1 or floats[1] != 2 or floats[2] != 3)
        @compileError("Vertex3D.position must begin with three contiguous f32 values");
    if (offset % @alignOf(f32) != 0 or offset + 12 > @sizeOf(Vertex3D))
        @compileError("Vertex3D.position must fit at an aligned offset");
    if (@bitSizeOf(c_uint) != 32 or @alignOf(c_uint) != @alignOf(u32))
        @compileError("meshoptimizer indices must have the u32 representation");
}

// Gives every static mesh a chain of coarser levels for drawing at a
// distance, each simplified from the one before so the chain costs a fraction
// of simplifying from the full mesh every time. The error is not limited: the
// draw chooses a level by its error on screen, so a level's count is what is
// aimed at and its error is what it reports. Pruning lets small separate
// pieces, a far bush, go entirely, which ends a chain in an empty level.
//
// Levels belong here until every mesh succeeds, so an allocation failure or
// a bad index in a later mesh leaves the entire model as it was.
pub fn buildLods(allocator: Allocator, model: *Model, options: Options) Error!void {
    if (!(options.ratio > 0 and options.ratio < 1)) return error.InvalidRatio;
    if (options.max_levels == 0) return;

    const pending = try allocator.alloc([]Lod, model.meshes.len);
    defer allocator.free(pending);
    @memset(pending, &.{});
    errdefer for (pending) |levels| {
        for (levels) |*level| level.deinit(allocator);
        allocator.free(levels);
    };
    for (model.meshes, pending) |mesh, *levels| {
        if (eligible(mesh)) levels.* = try chain(allocator, mesh, options);
    }
    // Ownership transfers only after the last operation that can fail.
    for (model.meshes, pending) |*mesh, levels| {
        if (levels.len != 0) mesh.lods = levels;
    }
}

fn eligible(mesh: Mesh) bool {
    return mesh.anchor == null and mesh.skin == null and mesh.morph == null and !mesh.fixture and
        mesh.lods.len == 0 and mesh.indices.len != 0 and mesh.indices.len % 3 == 0;
}

fn chain(allocator: Allocator, mesh: Mesh, options: Options) Error![]Lod {
    for (mesh.indices) |index| {
        if (index >= mesh.vertices.len) return error.VertexIndexOutOfRange;
    }

    var levels: std.ArrayList(Lod) = .empty;
    defer levels.deinit(allocator);
    errdefer for (levels.items) |*level| level.deinit(allocator);
    var vertices: []const Vertex3D = mesh.vertices;
    var indices: []const u32 = mesh.indices;
    var previous_error: f32 = 0;
    while (levels.items.len < options.max_levels) {
        // meshoptimizer.h requires room for the full input index count, even
        // when topology prevents reaching the requested count.
        const scratch = try allocator.alloc(u32, indices.len);
        defer allocator.free(scratch);
        const target: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(indices.len)) * options.ratio / 3));
        const positions: [*]const f32 = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(vertices.ptr)) + @offsetOf(Vertex3D, "position")));
        var result_error: f32 = 0;
        // meshoptimizer.h: ErrorAbsolute makes both errors model units;
        // Prune permits disconnected components to disappear. LockBorder keeps
        // the vertices on an open edge where they are: a mesh cut into cells
        // has its cut there, and moving it opens a gap against the cell beside
        // it, drawn at another level. An open edge of the asset's own, a leaf
        // card's, is held as well, so such geometry thins by pruning only.
        const count = meshopt_simplify(@ptrCast(scratch.ptr), @ptrCast(indices.ptr), indices.len, positions, vertices.len, @sizeOf(Vertex3D), target * 3, std.math.floatMax(f32), simplify_lock_border | simplify_error_absolute | simplify_prune, &result_error);
        if (@as(f64, @floatFromInt(count)) > @as(f64, @floatFromInt(indices.len)) * 0.85) break;

        var level: Lod = .{ .vertices = &.{}, .indices = &.{}, .error_metres = previous_error + result_error };
        errdefer level.deinit(allocator);
        if (count != 0) {
            level.indices = try allocator.dupe(u32, scratch[0..count]);
            const compact = try allocator.alloc(Vertex3D, vertices.len);
            defer allocator.free(compact);
            const used = meshopt_optimizeVertexFetch(compact.ptr, @ptrCast(level.indices.ptr), count, vertices.ptr, vertices.len, @sizeOf(Vertex3D));
            level.vertices = try allocator.dupe(Vertex3D, compact[0..used]);
        }
        try levels.append(allocator, level);
        if (count == 0) break;
        vertices = level.vertices;
        indices = level.indices;
        previous_error = level.error_metres;
    }
    // A copy rather than `toOwnedSlice`, whose shrink may or may not resize in
    // place: the same input then always makes the same allocations.
    return try allocator.dupe(Lod, levels.items);
}

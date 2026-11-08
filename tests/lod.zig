const std = @import("std");
const gltf = @import("lenore-gltf");
const resources = @import("lenore-resources");

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Mesh = gltf.importer.Mesh;
const Model = gltf.importer.Model;

fn vertex(x: f32, z: f32) resources.Vertex3D {
    return .{
        .position = .{ x, 0, z },
        .normal = .{ 0, 1, 0 },
        .uv = .{ 0, 0 },
        .tangent = .{ 1, 0, 0, 1 },
    };
}

fn mesh(vertices: []resources.Vertex3D, indices: []u32) Mesh {
    return .{
        .vertices = vertices,
        .indices = indices,
        .streams = .{},
        .morph = null,
        .material = 0,
        .anchor = null,
        .skin = null,
        .morph_template = null,
    };
}

fn grid(allocator: Allocator, side: usize) !Mesh {
    const vertices = try allocator.alloc(resources.Vertex3D, (side + 1) * (side + 1));
    errdefer allocator.free(vertices);
    for (vertices, 0..) |*v, i| v.* = vertex(@floatFromInt(i % (side + 1)), @floatFromInt(i / (side + 1)));
    const indices = try allocator.alloc(u32, side * side * 6);
    for (0..side * side) |i| {
        const a: u32 = @intCast(i / side * (side + 1) + i % side);
        const b = a + @as(u32, @intCast(side + 1));
        @memcpy(indices[i * 6 ..][0..6], &[_]u32{ a, b, a + 1, a + 1, b, b + 1 });
    }
    return mesh(vertices, indices);
}

// Takes ownership even if allocating the model's mesh list fails.
fn model(allocator: Allocator, owned_mesh: Mesh) !Model {
    var owned = owned_mesh;
    errdefer owned.deinit(allocator);
    return .{
        .meshes = try allocator.dupe(Mesh, &.{owned}),
        .materials = &.{},
        .images = &.{},
        .lights = &.{},
        .skins = &.{},
        .node_animation = null,
        .morph_templates = &.{},
    };
}

fn checkChain(subject: Mesh) !void {
    var previous_count = subject.indices.len;
    var previous_error: f32 = 0;
    for (subject.lods, 0..) |level, i| {
        try testing.expect(level.indices.len < previous_count);
        try testing.expectEqual(@as(usize, 0), level.indices.len % 3);
        try testing.expect(level.error_metres >= previous_error);
        const seen = try testing.allocator.alloc(bool, level.vertices.len);
        defer testing.allocator.free(seen);
        @memset(seen, false);
        for (level.indices) |index| {
            try testing.expect(index < level.vertices.len);
            seen[index] = true;
        }
        for (seen) |used| try testing.expect(used);
        if (level.indices.len == 0) {
            try testing.expectEqual(@as(usize, 0), level.vertices.len);
            try testing.expectEqual(subject.lods.len - 1, i);
        }
        previous_count = level.indices.len;
        previous_error = level.error_metres;
    }
}

test "a flat grid has decreasing compact levels and increasing error" {
    var subject = try model(testing.allocator, try grid(testing.allocator, 64));
    defer subject.deinit(testing.allocator);
    try gltf.lod.buildLods(testing.allocator, &subject, .{});
    try testing.expect(subject.meshes[0].lods.len >= 2);
    try checkChain(subject.meshes[0]);
    const before = subject.meshes[0].lods.ptr;
    try gltf.lod.buildLods(testing.allocator, &subject, .{});
    try testing.expectEqual(before, subject.meshes[0].lods.ptr);
}

test "small distant disconnected triangles end in an empty level" {
    const allocator = testing.allocator;
    const count = 128;
    const vertices = try allocator.alloc(resources.Vertex3D, count * 3);
    const indices = allocator.alloc(u32, count * 3) catch |err| {
        allocator.free(vertices);
        return err;
    };
    for (0..count) |i| {
        const x: f32 = @as(f32, @floatFromInt(i % 16)) * 100;
        const z: f32 = @as(f32, @floatFromInt(i / 16)) * 100;
        vertices[i * 3] = vertex(x, z);
        vertices[i * 3 + 1] = vertex(x + 0.01, z);
        vertices[i * 3 + 2] = vertex(x, z + 0.01);
    }
    for (indices, 0..) |*index, i| index.* = @intCast(i);
    var subject = try model(allocator, mesh(vertices, indices));
    defer subject.deinit(allocator);
    try gltf.lod.buildLods(allocator, &subject, .{});
    try testing.expect(subject.meshes[0].lods.len != 0);
    const levels = subject.meshes[0].lods;
    try testing.expectEqual(@as(usize, 0), levels[levels.len - 1].indices.len);
    try checkChain(subject.meshes[0]);
}

test "anchored meshes and incomplete triangles are left alone" {
    var subject = try model(testing.allocator, try grid(testing.allocator, 4));
    defer subject.deinit(testing.allocator);
    subject.meshes[0].anchor = 3;
    try gltf.lod.buildLods(testing.allocator, &subject, .{});
    try testing.expectEqual(@as(usize, 0), subject.meshes[0].lods.len);
    subject.meshes[0].anchor = null;
    const indices = try testing.allocator.dupe(u32, &.{ 0, 1, 2, 3 });
    testing.allocator.free(subject.meshes[0].indices);
    subject.meshes[0].indices = indices;
    try gltf.lod.buildLods(testing.allocator, &subject, .{});
    try testing.expectEqual(@as(usize, 0), subject.meshes[0].lods.len);
}

fn twoMeshes(allocator: Allocator) !Model {
    var subject = try model(allocator, try grid(allocator, 4));
    errdefer subject.deinit(allocator);
    var second = try grid(allocator, 4);
    errdefer second.deinit(allocator);
    const meshes = try allocator.dupe(Mesh, &.{ subject.meshes[0], second });
    allocator.free(subject.meshes);
    subject.meshes = meshes;
    return subject;
}

test "a bad index in a later mesh leaves every mesh unchanged" {
    var subject = try twoMeshes(testing.allocator);
    defer subject.deinit(testing.allocator);
    subject.meshes[1].indices[0] = @intCast(subject.meshes[1].vertices.len);
    const before = subject.meshes[0].vertices.ptr;
    try testing.expectError(error.VertexIndexOutOfRange, gltf.lod.buildLods(testing.allocator, &subject, .{}));
    for (subject.meshes) |m| try testing.expectEqual(@as(usize, 0), m.lods.len);
    try testing.expectEqual(before, subject.meshes[0].vertices.ptr);
}

test "invalid ratios are refused and zero levels leave meshes alone" {
    var subject = try model(testing.allocator, try grid(testing.allocator, 4));
    defer subject.deinit(testing.allocator);
    for ([_]f32{ 0, -1, 1, std.math.inf(f32), std.math.nan(f32) }) |ratio| {
        try testing.expectError(error.InvalidRatio, gltf.lod.buildLods(testing.allocator, &subject, .{ .ratio = ratio }));
    }
    try gltf.lod.buildLods(testing.allocator, &subject, .{ .max_levels = 0 });
    try testing.expectEqual(@as(usize, 0), subject.meshes[0].lods.len);
}

test "allocation failure leaves all levels unassigned without leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(allocator: Allocator) !void {
            var subject = try twoMeshes(allocator);
            defer subject.deinit(allocator);
            gltf.lod.buildLods(allocator, &subject, .{}) catch |err| {
                for (subject.meshes) |m| {
                    try testing.expectEqual(@as(usize, 0), m.lods.len);
                    try testing.expectEqual(@as(usize, 96), m.indices.len);
                    try testing.expectEqual(@as(usize, 25), m.vertices.len);
                }
                return err;
            };
        }
    }.run, .{});
}

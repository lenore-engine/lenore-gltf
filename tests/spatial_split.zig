const std = @import("std");

const gltf = @import("lenore-gltf");
const resources = @import("lenore-resources");
const spatial_split = gltf.spatial_split;

const testing = std.testing;
const Mesh = gltf.importer.Mesh;
const Model = gltf.importer.Model;

fn vertex(x: f32, z: f32) resources.Vertex3D {
    return .{
        .position = .{ x, 0.0, z },
        .normal = .{ 0.0, 1.0, 0.0 },
        .uv = .{ 0.0, 0.0 },
        .tangent = .{ 1.0, 0.0, 0.0, 1.0 },
    };
}

// Two triangles sharing an edge, one each side of x = 10, and a third far
// off on the left: the shared corners are copied into both pieces.
fn field(allocator: std.mem.Allocator, anchor: ?resources.Slot) !Mesh {
    const vertices = try allocator.dupe(resources.Vertex3D, &.{
        vertex(9, 1), vertex(11, 1), vertex(9, 2), // 0..2: centroid x 9.67
        vertex(12, 2), // 3: with 1 and 2, centroid x 10.67
        vertex(1, 1), vertex(2, 1), vertex(1, 2), // 4..6: centroid x 1.33
    });
    errdefer allocator.free(vertices);
    const indices = try allocator.dupe(u32, &.{ 0, 1, 2, 1, 3, 2, 4, 5, 6 });
    return .{
        .vertices = vertices,
        .indices = indices,
        .streams = .{},
        .morph = null,
        .material = 7,
        .anchor = anchor,
        .skin = null,
        .morph_template = null,
    };
}

// Takes the mesh, and frees it if the model cannot be made.
fn model(allocator: std.mem.Allocator, mesh: Mesh) !Model {
    var owned = mesh;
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

fn xs(mesh: Mesh, buffer: []f32) []f32 {
    for (mesh.indices, buffer[0..mesh.indices.len]) |index, *x| x.* = mesh.vertices[index].position[0];
    return buffer[0..mesh.indices.len];
}

test "static triangles go whole to the cell of their centroid, in mesh order" {
    var subject = try model(testing.allocator, try field(testing.allocator, null));
    defer subject.deinit(testing.allocator);
    try spatial_split.splitStatic(testing.allocator, &subject, 10);

    try testing.expectEqual(@as(usize, 2), subject.meshes.len);
    var buffer: [9]f32 = undefined;
    // The first and third triangles share the cell met first; the second's
    // centroid is past x 10.
    try testing.expectEqualSlices(f32, &.{ 9, 11, 9, 1, 2, 1 }, xs(subject.meshes[0], &buffer));
    try testing.expectEqualSlices(f32, &.{ 11, 12, 9 }, xs(subject.meshes[1], &buffer));
    try testing.expectEqual(@as(usize, 6), subject.meshes[0].vertices.len);
    try testing.expectEqual(@as(usize, 3), subject.meshes[1].vertices.len);
    for (subject.meshes) |piece| try testing.expectEqual(@as(u32, 7), piece.material);
}

test "a mesh under an anchor, or all in one cell, is left whole" {
    var subject = try model(testing.allocator, try field(testing.allocator, 3));
    defer subject.deinit(testing.allocator);
    const before = subject.meshes[0].vertices.ptr;
    try spatial_split.splitStatic(testing.allocator, &subject, 10);
    try testing.expectEqual(@as(usize, 1), subject.meshes.len);
    try testing.expectEqual(before, subject.meshes[0].vertices.ptr);

    subject.meshes[0].anchor = null;
    try spatial_split.splitStatic(testing.allocator, &subject, 100);
    try testing.expectEqual(@as(usize, 1), subject.meshes.len);
    try testing.expectEqual(before, subject.meshes[0].vertices.ptr);
}

test "a cell size that makes no grid is refused" {
    var subject = try model(testing.allocator, try field(testing.allocator, null));
    defer subject.deinit(testing.allocator);
    try testing.expectError(error.InvalidCellSize, spatial_split.splitStatic(testing.allocator, &subject, 0));
    try testing.expectError(error.InvalidCellSize, spatial_split.splitStatic(testing.allocator, &subject, std.math.nan(f32)));
    try testing.expectEqual(@as(usize, 1), subject.meshes.len);
}

test "running out of memory part way leaves the model as it was" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var subject = try model(allocator, try field(allocator, null));
            defer subject.deinit(allocator);
            spatial_split.splitStatic(allocator, &subject, 10) catch |err| {
                try testing.expectEqual(@as(usize, 1), subject.meshes.len);
                try testing.expectEqual(@as(usize, 9), subject.meshes[0].indices.len);
                return err;
            };
        }
    }.run, .{});
}

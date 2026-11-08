const std = @import("std");
const resources = @import("lenore-resources");
const importer = @import("importer.zig");

const Allocator = std.mem.Allocator;
const Mesh = importer.Mesh;
const Model = importer.Model;
const Vertex3D = resources.Vertex3D;

pub const Error = error{
    // Zero, negative or not finite: no grid follows from it.
    InvalidCellSize,
    // A vertex position too far out for its cell coordinate to fit an i32.
    PositionOutOfRange,
    VertexIndexOutOfRange,
} || Allocator.Error;

// Cuts every static mesh of `model` into one mesh per cube of side
// `cell_size` its triangles fall in, in place. A merged group is one draw per
// material over the whole model, and a draw is culled on its box: geometry
// scattered across a field, a forest or a town is in view from anywhere, so
// nothing is culled and every triangle is drawn in every view. Cut by space,
// each piece's box is about a cell and the pieces out of view drop out.
//
// A triangle goes whole to the cell its centroid is in, so a piece's box can
// reach past its cell by up to a triangle and pieces' boxes overlap. The box
// is still exact for what the piece holds, which is all culling needs. A
// vertex shared by triangles in two cells is copied into both.
//
// Only geometry fixed in world space is cut: a mesh under an animator anchor
// moves as one, a skinned or morphed one has no fixed box, and a fixture
// beneath a light is placed by that light. A mesh whose triangles all fall in
// one cell, or whose index list is not whole triangles, is left as it is. The
// pieces of a mesh replace it where it stood, so meshes keep their order by
// material. On an error the model is as it was.
pub fn splitStatic(allocator: Allocator, model: *Model, cell_size: f32) Error!void {
    if (!(cell_size > 0) or !std.math.isFinite(cell_size)) return error.InvalidCellSize;

    // The new list holds the meshes left whole by value, still owned by the
    // model, and the pieces, owned here until the end.
    var meshes: std.ArrayList(Mesh) = .empty;
    defer meshes.deinit(allocator);
    var made: std.ArrayList(bool) = .empty;
    defer made.deinit(allocator);
    // Which of the model's meshes were cut, and go at the end.
    const replaced = try allocator.alloc(bool, model.meshes.len);
    defer allocator.free(replaced);
    errdefer for (meshes.items, made.items) |*mesh, piece| {
        if (piece) mesh.deinit(allocator);
    };

    for (model.meshes, replaced) |mesh, *gone| {
        gone.* = false;
        var pieces = if (splittable(mesh)) try cut(allocator, mesh, cell_size) else std.ArrayList(Mesh).empty;
        defer pieces.deinit(allocator);
        errdefer for (pieces.items) |*piece| piece.deinit(allocator);
        if (pieces.items.len <= 1) {
            for (pieces.items) |*piece| piece.deinit(allocator);
            pieces.clearRetainingCapacity();
            try meshes.append(allocator, mesh);
            try made.append(allocator, false);
            continue;
        }
        try meshes.ensureUnusedCapacity(allocator, pieces.items.len);
        try made.ensureUnusedCapacity(allocator, pieces.items.len);
        meshes.appendSliceAssumeCapacity(pieces.items);
        made.appendNTimesAssumeCapacity(true, pieces.items.len);
        pieces.clearRetainingCapacity();
        gone.* = true;
    }

    const owned = try meshes.toOwnedSlice(allocator);
    // Nothing can fail past here: the split originals go, the rest moved.
    for (model.meshes, replaced) |*mesh, gone| {
        if (gone) mesh.deinit(allocator);
    }
    allocator.free(model.meshes);
    model.meshes = owned;
}

fn splittable(mesh: Mesh) bool {
    return mesh.anchor == null and mesh.skin == null and mesh.morph == null and !mesh.fixture and
        mesh.lods.len == 0 and mesh.indices.len % 3 == 0;
}

const Cell = [3]i32;

fn cellOf(point: [3]f32, cell_size: f32) Error!Cell {
    var cell: Cell = undefined;
    for (&cell, point) |*coordinate, value| {
        const scaled = @floor(value / cell_size);
        // Inside the range an i32 holds, and false for a NaN.
        if (!(scaled >= -2147483648.0 and scaled < 2147483648.0)) return error.PositionOutOfRange;
        coordinate.* = @intFromFloat(scaled);
    }
    return cell;
}

// The pieces of one mesh, in the order their cells are first met. On error
// nothing is left allocated.
fn cut(allocator: Allocator, mesh: Mesh, cell_size: f32) Error!std.ArrayList(Mesh) {
    const triangle_count = mesh.indices.len / 3;

    // Which cell each triangle is in, as an index into `cells`.
    var cells: std.AutoArrayHashMapUnmanaged(Cell, void) = .empty;
    defer cells.deinit(allocator);
    const owner = try allocator.alloc(u32, triangle_count);
    defer allocator.free(owner);
    for (owner, 0..) |*slot, triangle| {
        var centroid: [3]f32 = @splat(0);
        for (mesh.indices[triangle * 3 ..][0..3]) |index| {
            if (index >= mesh.vertices.len) return error.VertexIndexOutOfRange;
            const position: [3]f32 = mesh.vertices[index].position;
            for (&centroid, position) |*sum, value| sum.* += value / 3;
        }
        const entry = try cells.getOrPut(allocator, try cellOf(centroid, cell_size));
        slot.* = @intCast(entry.index);
    }

    var pieces: std.ArrayList(Mesh) = .empty;
    errdefer {
        for (pieces.items) |*piece| piece.deinit(allocator);
        pieces.deinit(allocator);
    }
    if (cells.count() <= 1) return pieces;
    try pieces.ensureTotalCapacity(allocator, cells.count());

    // Triangles per cell, then each cell's run of them in mesh order, so
    // every piece keeps the order its triangles were drawn in.
    const starts = try allocator.alloc(u32, cells.count() + 1);
    defer allocator.free(starts);
    @memset(starts, 0);
    for (owner) |cell| starts[cell + 1] += 1;
    for (1..starts.len) |index| starts[index] += starts[index - 1];
    const order = try allocator.alloc(u32, triangle_count);
    defer allocator.free(order);
    const next = try allocator.dupe(u32, starts[0 .. starts.len - 1]);
    defer allocator.free(next);
    for (owner, 0..) |cell, triangle| {
        order[next[cell]] = @intCast(triangle);
        next[cell] += 1;
    }

    // A vertex's index in the piece being built, valid where `seen` holds
    // that piece's number; stamping instead of clearing keeps each piece's
    // cost to its own triangles.
    const local = try allocator.alloc(u32, mesh.vertices.len);
    defer allocator.free(local);
    const seen = try allocator.alloc(u32, mesh.vertices.len);
    defer allocator.free(seen);
    @memset(seen, std.math.maxInt(u32));

    var vertices: std.ArrayList(Vertex3D) = .empty;
    defer vertices.deinit(allocator);
    for (0..cells.count()) |cell| {
        const triangles = order[starts[cell]..starts[cell + 1]];
        vertices.clearRetainingCapacity();
        const indices = try allocator.alloc(u32, triangles.len * 3);
        errdefer allocator.free(indices);
        for (triangles, 0..) |triangle, at| {
            for (mesh.indices[triangle * 3 ..][0..3], indices[at * 3 ..][0..3]) |index, *written| {
                if (seen[index] != cell) {
                    seen[index] = @intCast(cell);
                    local[index] = @intCast(vertices.items.len);
                    try vertices.append(allocator, mesh.vertices[index]);
                }
                written.* = local[index];
            }
        }
        const owned = try allocator.dupe(Vertex3D, vertices.items);
        pieces.appendAssumeCapacity(.{
            .fixture = mesh.fixture,
            .vertices = owned,
            .indices = indices,
            .streams = mesh.streams,
            .morph = null,
            .material = mesh.material,
            .anchor = null,
            .skin = null,
            .morph_template = null,
        });
    }
    return pieces;
}

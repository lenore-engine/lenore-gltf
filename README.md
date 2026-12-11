# lenore-gltf

A glTF file is a description of a scene, not a set of draw calls. A document with three hundred primitives would become three hundred draws if drawn as written, and a forest merged into one draw would be drawn whole from every angle. `lenore-gltf` reads glTF 2.0 and reshapes it for drawing: static nodes folded into vertices, primitives that render identically merged, meshes cut by space so culling has something to cull, and levels of detail built for the distance. It produces `lenore-resources` values and never uploads. It has no device and no handles.

It is part of [Lenore](https://github.com/lenore-engine/lenore). Its sibling dependency is `lenore-resources`. Mesh simplification uses meshoptimizer, built from its release tarball.

---

## Open, build, read images

```zig
const gltf = @import("lenore-gltf");

var root = try std.Io.Dir.cwd().openDir(io, "assets", .{});
defer root.close(io);

var loaded = try gltf.loader.open(gpa, io, root, "scene.glb");
defer loaded.deinit(gpa);
var model = try gltf.importer.build(gpa, &loaded.document, loaded.directory);
defer model.deinit(gpa);
try gltf.importer.readExternalImages(gpa, io, root, &model);
```

The loader takes a directory and a name inside it rather than a path, and every reference in the document resolves inside that directory. Containment is checked in two places. The lexical check runs on the *decoded* reference, because `%2e%2e%2f` passes every URI form check and only becomes `../` once decoded. The second check, in `readBeneath`, covers symlinks, which a string check cannot see.

`loader.open` is the only function in the module that opens a file. Everything after it takes a parsed document, so the rest of the module is tested without a filesystem.

Images come out as the asset names them, never as pixels. Decoding, compression and caching have their own dependencies, and a loader that decoded here would bring them into every build that only wants geometry.

---

## What moves and what does not

A node whose pose changes over time needs a slot in an animator. Every other node can be folded into the vertices once, at load. `dynamic_nodes` makes that split, and makes it once for both consumers. A node folded into vertices by one subsystem and given an animator slot by another would be transformed twice, and nothing would report it.

A node is slotted when a channel animates it, or when it sits between two animated nodes. The second case is a correctness requirement, not an optimization detail: a constant link in an animated chain cannot be folded, because its child's sampled transform composes against it every frame.

Primitives that agree on three things render identically, so concatenating them loses nothing. The three are the animator slot that moves them, the material, and whether they are skinned. `mesh_merger` turns a draw per primitive into a draw per group.

---

## Shaping for the camera

Two passes run on demand, after `build`:

| Pass | Does |
| --- | --- |
| `spatial_split.splitStatic(gpa, &model, cell_size)` | cuts every static mesh into one mesh per cube it falls in, so pieces out of view drop out of the frame |
| `lod.buildLods(gpa, &model, .{})` | gives every static mesh a chain of coarser levels, each simplified from the one before |

A merged group is one box, and the box of geometry spread across a field contains the camera from anywhere. Cut by space, each piece's box is about one cell. A triangle goes whole to the cell its centroid falls in, so a piece's box may reach past its cell by up to one triangle. The box is still exact for what the piece holds, which is all culling needs.

The LOD chain fixes the triangle count per level, not the error. The draw picks a level by its error on screen, so each level reports its error instead of being capped at one. Pruning lets small separate pieces, like a distant bush, vanish entirely, so a chain may end in an empty level.

---

## What it accepts

glTF 2.0, as `.gltf` with external or data-URI buffers and as `.glb`. Supported extensions:

`KHR_lights_punctual`, `KHR_materials_emissive_strength`, `KHR_materials_unlit`, `KHR_texture_transform`, `KHR_node_visibility`.

An extension listed in `extensionsUsed` is never a reason to refuse a document. One listed in `extensionsRequired` that is not on that list is, because the asset declares that it cannot load without behaviour this parser does not have. Animation channels that target `pointer` under `KHR_animation_pointer` are accepted and not played.

Node nesting depth is bounded, and the bound is measured against the Khronos glTF-Sample-Assets collection. Depth is the one property of a file that turns into stack use. Bounding it once is what lets every tree walk in the module recurse without trusting that assets are shallow.

---

## Building

Zig 0.17.1. meshoptimizer is C++ and links libc++.

```sh
zig build test
```

As a dependency:

```sh
zig fetch --save git+https://github.com/lenore-engine/lenore-gltf
```

```zig
const gltf = b.dependency("lenore_gltf", .{ .target = target, .optimize = optimize });
module.addImport("lenore-gltf", gltf.module("lenore-gltf"));
```

## Licence

BSD-3-Clause; see [`LICENSE`](LICENSE). meshoptimizer is MIT, © 2016–2026 Arseny Kapoulkine, and is fetched as released.

# Garnet Raster

`garnet-raster` is headless raster editing for Garnet's editor modes (Paint,
Texture Lab, Surface Paint, Terrain, Sprites & Tiles). It has no GPU or UI
dependency; [`garnet-ui-raster`](../ui-raster) is the canvas widget on top.

```crystal
require "garnet-raster"
alias R = Garnet::Raster

document = R::Document.new(256, 256)
document.apply([
  R::AddLayer.new("ink"),
  R::Stroke.new("ink", R::BrushRef.new("round_soft"), R::PaintColor.new(R::RGBA.hex("#3a2a1a")),
    [R::StrokePoint.new(20, 20, pressure: 0.3), R::StrokePoint.new(200, 120, pressure: 1.0)]),
] of R::Operation)
document.undo
document.redo
document.save("art/hero.paint.json") # manifest + art/hero.paint/*.png
```

## Tiled images

`TiledImage` splits an image into 64 × 64 tiles and stores only tiles that
hold non-zero pixels. Formats: `RGBA8` (straight alpha, sRGB-encoded),
`RGBA16F` (half floats, for HDR), `Gray8` (masks), `Gray16` (heightmaps)
and `Indexed8` (with a `Palette`). Tile bytes are atomic `Bytes`, so the
garbage collector never scans pixels.

Edits run inside `TiledImage#edit`, which returns a `TileDiff`: the tiles
before and after, both frozen and shared with the image. Writing to a frozen
tile copies it first (copy-on-write), so undo swaps tile pointers and a stroke
across a 4k image costs the tiles it touched, not the image. Each tile carries
a revision from the document's `Clock`; viewers re-upload only tiles whose
revision moved.

## Layers and blending

A `Document` holds a tree of `PixelLayer`s and `GroupLayer`s with name,
opacity, blend mode, visibility, lock, alpha lock, clipping to the layer
below, and an optional `Gray8` mask. Groups composite in isolation.
`Document#composite(rect)` flattens a region; `#tile_revision(tx, ty)` tells a
viewer when a composited tile is stale.

Blend modes (`BlendMode`) are the W3C set that `Garnet::Graphics::BlendMode`
uses (normal, multiply, screen, overlay, darken, lighten, color dodge and burn,
hard and soft light, difference, exclusion, hue, saturation, color,
luminosity), plus add (Porter-Duff plus) and subtract.

## Brushes

`Brush` is dab based: size, hardness, spacing, opacity, flow, round, square or
image tips, angle and roundness, pressure and tilt curves for size, opacity
and flow, jitter (size, opacity, position, angle) from a seed, smoothing,
erasing, a blend mode, and a pixel-perfect 1 px mode that removes L-shaped
corners. Flow builds up within a stroke but never past its opacity.

A stroke is `{brush, color, points[{x, y, pressure, tilt_x, tilt_y, time}], seed}`.
`StrokeRenderer` paints it incrementally, so `Document#begin_stroke` (live, one
pen sample at a time) and replaying the recorded `Stroke` operation produce
identical pixels. The engine draws jitter from its own SplitMix64 generator,
so replays match across platforms; the specs pin golden checksums.

Built-in brushes: `pixel`, `pixel_eraser`, `round_hard`, `round_soft`,
`airbrush`, `eraser`. Register more per document in `Document#brushes`.

## Selections and fills

`Selection` is a `Gray8` mask: rectangles, antialiased ellipses and polygons
(lasso), the magic wand (tolerance, contiguous or global), combined with
replace, add, subtract or intersect; grow, shrink, feather and invert.
`Selection#outline` returns the edge segments for marching ants. With nothing
selected, operations apply everywhere. `Fill.rect` and `Fill.bucket` fill
rectangles and flood regions, weighted by the selection.

## Filters

`Filters.apply(image, name, params, region, selection)`: `blur`, `sharpen`,
`levels`, `curves`, `hue_sat`, `invert`, `posterize`, `reduce_palette`
(none, ordered or Floyd-Steinberg dithering), `offset` (wrapping, for
tiling) and `normal_from_height`. Results blend through the selection.

## Operations

Every edit is a typed, JSON-serializable `Operation`. `Document#apply` (or
`#apply_json`) runs a batch atomically, records one undo step and returns the
inverse operations. Errors are `Raster::Error` with a `code`, `path`,
`expected` and `actual`, like `SceneData::Error`.

`add_layer`, `remove_layer`, `set_layer`, `move_layer`, `add_mask`,
`remove_mask`, `stroke`, `fill_rect`, `fill`, `flood_fill`, `clear`,
`apply_filter`, `import_layer`, `select`, `modify_selection`, `set_palette`,
and `restore`.

```json
[
  {"op": "add_layer", "id": "l1", "name": "body", "blend": "multiply"},
  {"op": "stroke", "layer": "l1", "brush": "pixel", "color": {"index": 14}, "points": [[10, 12], [11, 12]]},
  {"op": "fill_rect", "layer": "l1", "rect": [0, 0, 16, 16], "color": "#2b1d0eff"},
  {"op": "flood_fill", "layer": "l1", "at": [30, 30], "tolerance": 0, "color": "#ffffff"},
  {"op": "apply_filter", "layer": "l1", "filter": "blur", "params": {"radius": 2}, "region": [0, 0, 32, 32]},
  {"op": "select", "shape": "ellipse", "rect": [4, 4, 20, 20], "mode": "add"},
  {"op": "import_layer", "id": "ref", "file": "incoming/run_04.png", "offset": [0, 0]}
]
```

Pixel operations take `target: "mask"` to paint a layer's mask. Their
inverse is `restore {snapshot}`, which points at the tile diff the document
keeps in memory. Replaying the operation log rebuilds the pixels; the diff
only makes undo fast. `Document#history_budget` caps the bytes of tiles the
history keeps (`#history_bytes`), dropping the oldest steps.

`Document` has the shape of `Garnet::SceneData::AssetDocument` (`revision`,
`tree`, `apply_json(operations, expected_revision)`, `validate`, `undo`,
`redo`), so a mode wraps it without this shard depending on the editor.
`Schema.operations` is the JSON Schema for its `operations_schema`.

## Saving

`Document#save(path)` writes a `garnet-raster-v1` JSON manifest and one side
file per layer and mask in a sibling folder (`hero.paint.json` →
`hero.paint/`): PNG for `rgba8`, `gray8`, `gray16` and `indexed8` (with its
palette), OpenEXR for `rgba16f`, each cropped to its content. Side files are
named by content hash and written under temporary names, then renamed; the
manifest is renamed last, so readers see the old document or the new one.
Unreferenced side files are removed afterwards. `Document.load(path)` reads it
back exactly.

`PNG` is a self-contained codec (all color types, bit depths, `tRNS` and Adam7
interlacing when decoding). `EXR` writes ZIP-compressed half-float images that
`Garnet::Graphics::OpenEXR` reads.

## State

There is no global state: brush libraries, clocks, snapshot stores and
histories belong to a `Document`, so any number of documents can run in one
process.

module Garnet::Raster
  # A brush given by name (a built-in or one registered with
  # `Document#brushes`) or inline. In JSON, a string or a brush object.
  struct BrushRef
    getter name : String?
    getter brush : Brush?

    def initialize(@name : String)
    end

    def initialize(@brush : Brush)
    end

    def resolve(document : Document) : Brush
      if inline = brush
        return inline
      end
      key = name || ""
      document.brushes[key]? || Brush.builtin(key) ||
        raise Error.new("invalid_value", "Unknown brush #{key.inspect}", path: "brush", actual: key)
    end

    def to_json(json : JSON::Builder) : Nil
      if inline = brush
        inline.to_json(json)
      else
        json.string(name || "")
      end
    end

    def self.new(pull : JSON::PullParser)
      pull.kind.string? ? new(pull.read_string) : new(Brush.new(pull))
    end
  end

  # Typed, deterministic, JSON-serializable edits to a `Document`. Each
  # applies through `Document#apply`, which returns the inverse operations,
  # so a document can back an editor `AssetDocument`: replaying the same
  # operation log on the same starting document gives identical pixels.
  #
  # Pixel operations name a `layer` and a `target`: `"pixels"` (default) or
  # `"mask"` (the layer's mask, created white on first use). Their inverse is
  # a `restore` operation that points at the tile diff the document keeps
  # in memory; the diff is only a cache that makes undo fast.
  abstract class Operation
    include JSON::Serializable

    use_json_discriminator "op", {
      add_layer:        AddLayer,
      remove_layer:     RemoveLayer,
      set_layer:        SetLayer,
      move_layer:       MoveLayer,
      add_mask:         AddMask,
      remove_mask:      RemoveMask,
      stroke:           Stroke,
      fill_rect:        FillRect,
      fill:             FillSelection,
      flood_fill:       FloodFill,
      clear:            Clear,
      apply_filter:     ApplyFilter,
      import_layer:     ImportLayer,
      select:           Select,
      modify_selection: ModifySelection,
      set_palette:      SetPalette,
      restore:          Restore,
    }

    # Applies the operation and returns its inverse operations.
    abstract def apply(document : Document) : Array(Operation)

    def self.from_any(any : JSON::Any) : Operation
      from_json(any.to_json)
    rescue error : JSON::SerializableError | JSON::ParseException
      raise Error.new("invalid_value", "Invalid operation: #{error.message}", actual: any.to_json)
    end

    def to_any : JSON::Any
      JSON.parse(to_json)
    end
  end

  # Adds a pixel layer (or a group, with `kind: "group"`) inside `parent`
  # (the root by default) at `index` (the top by default).
  class AddLayer < Operation
    getter op = "add_layer"
    property id : String
    property name : String? = nil
    property kind : String = "pixel"
    property format : PixelFormat? = nil
    property parent : String? = nil
    property index : Int32? = nil
    property blend : BlendMode = BlendMode::Normal
    property opacity : Float32 = 1_f32
    property? visible : Bool = true

    def initialize(@id : String, @name : String? = nil, @kind : String = "pixel", @format : PixelFormat? = nil,
                   @parent : String? = nil, @index : Int32? = nil, @blend : BlendMode = BlendMode::Normal, @opacity : Float32 = 1_f32)
    end

    def apply(document : Document) : Array(Operation)
      layer = case kind
              when "pixel" then PixelLayer.new(id, name || id, document.new_image(format || document.format))
              when "group" then GroupLayer.new(id, name || id)
              else
                raise Error.new("invalid_value", "Unknown layer kind #{kind.inspect}", path: "kind", expected: "pixel or group", actual: kind)
              end
      Document.check_opacity(opacity)
      layer.blend = blend
      layer.opacity = opacity
      layer.visible = visible?
      document.insert_layer(layer, parent, index)
      [RemoveLayer.new(id)] of Operation
    end
  end

  # Removes a layer (and a group's children).
  class RemoveLayer < Operation
    getter op = "remove_layer"
    property id : String

    def initialize(@id : String)
    end

    def apply(document : Document) : Array(Operation)
      layer = document.layer(id)
      parent = document.parent_of(layer)
      index = document.detach_layer(layer)
      [Restore.new(document.keep(LayerSnapshot.new(layer, parent.id, index)))] of Operation
    end
  end

  # Changes layer properties; omitted ones keep their value.
  class SetLayer < Operation
    getter op = "set_layer"
    property id : String
    property name : String? = nil
    property opacity : Float32? = nil
    property blend : BlendMode? = nil
    property visible : Bool? = nil
    property locked : Bool? = nil
    property alpha_locked : Bool? = nil
    property clip : Bool? = nil

    def initialize(@id : String, @name : String? = nil, @opacity : Float32? = nil, @blend : BlendMode? = nil,
                   @visible : Bool? = nil, @locked : Bool? = nil, @alpha_locked : Bool? = nil, @clip : Bool? = nil)
    end

    def apply(document : Document) : Array(Operation)
      layer = document.layer(id)
      pixel = layer.as?(PixelLayer)
      if (alpha_locked.nil? == false || clip.nil? == false) && pixel.nil?
        raise Error.new("invalid_value", "alpha_locked and clip apply to pixel layers", path: "id", actual: id)
      end
      opacity.try { |value| Document.check_opacity(value) }
      inverse = SetLayer.new(id)
      name.try { |value| inverse.name = layer.name; layer.name = value }
      opacity.try { |value| inverse.opacity = layer.opacity; layer.opacity = value }
      blend.try { |value| inverse.blend = layer.blend; layer.blend = value }
      visible.try { |value| inverse.visible = layer.visible?; layer.visible = value }
      locked.try { |value| inverse.locked = layer.locked?; layer.locked = value }
      if pixel
        alpha_locked.try { |value| inverse.alpha_locked = pixel.alpha_locked?; pixel.alpha_locked = value }
        clip.try { |value| inverse.clip = pixel.clip?; pixel.clip = value }
      end
      document.layers_changed
      [inverse] of Operation
    end
  end

  # Moves a layer into `parent` (the root by default) at `index`.
  class MoveLayer < Operation
    getter op = "move_layer"
    property id : String
    property parent : String? = nil
    property index : Int32

    def initialize(@id : String, @index : Int32, @parent : String? = nil)
    end

    def apply(document : Document) : Array(Operation)
      layer = document.layer(id)
      old_parent = document.parent_of(layer)
      target = (parent_id = parent) ? document.layer(parent_id).as?(GroupLayer) : document.root
      raise Error.new("invalid_value", "Layer #{parent} is not a group", path: "parent", actual: parent) unless target
      ancestor = target
      while ancestor
        raise Error.new("invalid_value", "A group cannot move inside itself", path: "parent", actual: parent) if ancestor.same?(layer)
        ancestor = ancestor.parent
      end
      old_index = document.detach_layer(layer)
      begin
        document.insert_layer(layer, target.id == document.root.id ? nil : target.id, index)
      rescue error
        document.insert_layer(layer, old_parent.same?(document.root) ? nil : old_parent.id, old_index)
        raise error
      end
      [MoveLayer.new(id, old_index, old_parent.same?(document.root) ? nil : old_parent.id)] of Operation
    end
  end

  # Gives a pixel layer an all-white mask.
  class AddMask < Operation
    getter op = "add_mask"
    property layer : String

    def initialize(@layer : String)
    end

    def apply(document : Document) : Array(Operation)
      pixel = document.pixel_layer(layer)
      raise Error.new("invalid_value", "Layer #{layer} already has a mask", path: "layer", actual: layer) if pixel.mask
      pixel.ensure_mask
      document.layers_changed
      [RemoveMask.new(layer)] of Operation
    end
  end

  # Removes a pixel layer's mask.
  class RemoveMask < Operation
    getter op = "remove_mask"
    property layer : String

    def initialize(@layer : String)
    end

    def apply(document : Document) : Array(Operation)
      pixel = document.pixel_layer(layer)
      mask = pixel.mask || raise Error.new("invalid_value", "Layer #{layer} has no mask", path: "layer", actual: layer)
      pixel.mask = nil
      document.layers_changed
      [Restore.new(document.keep(MaskSnapshot.new(pixel, mask)))] of Operation
    end
  end

  # Paints a stroke through `points` with `brush`. `seed` drives the
  # brush's jitter; `wrap` continues dabs across the image edges, for
  # tiling art. The stroke is clipped to the selection unless
  # `use_selection` is false.
  class Stroke < Operation
    getter op = "stroke"
    property layer : String
    property target : String = "pixels"
    property brush : BrushRef
    property color : PaintColor = PaintColor.new(RGBA::BLACK)
    property points : Array(StrokePoint) = [] of StrokePoint
    property seed : UInt64 = 0_u64
    property? wrap : Bool = false
    property? use_selection : Bool = true

    def initialize(@layer : String, @brush : BrushRef, @color : PaintColor, @points = [] of StrokePoint, *,
                   @seed : UInt64 = 0_u64, @target : String = "pixels", @wrap : Bool = false, @use_selection : Bool = true)
    end

    def apply(document : Document) : Array(Operation)
      raise Error.new("invalid_value", "A stroke needs at least one point", path: "points") if points.empty?
      document.paint(self) do |image|
        renderer = document.stroke_renderer(self, image)
        points.each { |point| renderer.add(point) }
        renderer.finish
      end
    end
  end

  # Fills `rect` with `color` (weighted by the selection).
  class FillRect < Operation
    getter op = "fill_rect"
    property layer : String
    property target : String = "pixels"
    property rect : Rect
    property color : PaintColor
    property blend : BlendMode = BlendMode::Normal
    property opacity : Float32 = 1_f32
    property? use_selection : Bool = true

    def initialize(@layer : String, @rect : Rect, @color : PaintColor, *, @target : String = "pixels",
                   @blend : BlendMode = BlendMode::Normal, @opacity : Float32 = 1_f32, @use_selection : Bool = true)
    end

    def apply(document : Document) : Array(Operation)
      Document.check_opacity(opacity)
      document.paint(self) do |image, pixel|
        Fill.rect(image, rect, color, selection: document.selection_for(use_selection?), blend: blend, opacity: opacity,
          alpha_locked: target == "pixels" && pixel.alpha_locked?)
      end
    end
  end

  # Fills the selection (or the whole layer when nothing is selected).
  class FillSelection < Operation
    getter op = "fill"
    property layer : String
    property target : String = "pixels"
    property color : PaintColor
    property blend : BlendMode = BlendMode::Normal
    property opacity : Float32 = 1_f32

    def initialize(@layer : String, @color : PaintColor, *, @target : String = "pixels",
                   @blend : BlendMode = BlendMode::Normal, @opacity : Float32 = 1_f32)
    end

    def apply(document : Document) : Array(Operation)
      Document.check_opacity(opacity)
      document.paint(self) do |image, pixel|
        Fill.rect(image, image.bounds, color, selection: document.selection_for(true), blend: blend, opacity: opacity,
          alpha_locked: target == "pixels" && pixel.alpha_locked?)
      end
    end
  end

  # A bucket fill from `at`. `tolerance` is 0 to 255 per channel;
  # `sample: "composite"` finds the area on the flattened image instead of
  # the layer.
  class FloodFill < Operation
    getter op = "flood_fill"
    property layer : String
    property target : String = "pixels"
    property at : Tuple(Int32, Int32)
    property color : PaintColor
    property tolerance : Int32 = 0
    property? contiguous : Bool = true
    property sample : String = "layer"
    property blend : BlendMode = BlendMode::Normal
    property opacity : Float32 = 1_f32
    property? use_selection : Bool = true

    def initialize(@layer : String, @at : Tuple(Int32, Int32), @color : PaintColor, *, @tolerance : Int32 = 0,
                   @contiguous : Bool = true, @sample : String = "layer", @target : String = "pixels")
    end

    def apply(document : Document) : Array(Operation)
      Document.check_tolerance(tolerance)
      unless sample.in?("layer", "composite")
        raise Error.new("invalid_value", "sample must be layer or composite", path: "sample", expected: "layer or composite", actual: sample)
      end
      source = sample == "composite" ? document.flatten : nil
      document.paint(self) do |image, pixel|
        Fill.bucket(image, at[0], at[1], color, tolerance: tolerance / 255_f32, contiguous: contiguous?, sample: source,
          selection: document.selection_for(use_selection?), blend: blend, opacity: opacity,
          alpha_locked: target == "pixels" && pixel.alpha_locked?)
      end
    end
  end

  # Empties `rect` (the whole layer by default), weighted by the selection.
  class Clear < Operation
    getter op = "clear"
    property layer : String
    property target : String = "pixels"
    property rect : Rect? = nil
    property? use_selection : Bool = true

    def initialize(@layer : String, @rect : Rect? = nil, *, @target : String = "pixels", @use_selection : Bool = true)
    end

    def apply(document : Document) : Array(Operation)
      document.paint(self) do |image|
        area = (rect || image.bounds).intersect(image.bounds)
        selection = document.selection_for(use_selection?)
        if selection.nil?
          image.clear(area)
        else
          area = area.intersect(selection.bounds)
          area.y.upto(area.bottom - 1) do |y|
            area.x.upto(area.right - 1) do |x|
              weight = selection.weight(x, y)
              next if weight <= 0
              before = image[x, y]
              image[x, y] = image.format.gray? ? RGBA.new(before.r * (1 - weight), before.r * (1 - weight), before.r * (1 - weight)) : before.with_alpha(before.a * (1 - weight))
            end
          end
        end
      end
    end
  end

  # Runs filter `filter` with `params` over `region` (the whole layer by
  # default). See `Filters` for the names and parameters.
  class ApplyFilter < Operation
    getter op = "apply_filter"
    property layer : String
    property target : String = "pixels"
    property filter : String
    property params : Hash(String, JSON::Any) = {} of String => JSON::Any
    property region : Rect? = nil
    property? use_selection : Bool = true

    def initialize(@layer : String, @filter : String, @params = {} of String => JSON::Any, *, @region : Rect? = nil,
                   @target : String = "pixels", @use_selection : Bool = true)
    end

    def apply(document : Document) : Array(Operation)
      document.paint(self) do |image|
        Filters.apply(image, filter, params, region, document.selection_for(use_selection?))
      end
    end
  end

  # Adds a pixel layer holding an image file (PNG, or EXR for `rgba16f`
  # layers) placed at `offset`. `file` is relative to `Document#base_dir`;
  # `data` holds the file base64-encoded instead.
  class ImportLayer < Operation
    getter op = "import_layer"
    property id : String
    property name : String? = nil
    property file : String? = nil
    property data : String? = nil
    property offset : Tuple(Int32, Int32) = {0, 0}
    property format : PixelFormat? = nil
    property parent : String? = nil
    property index : Int32? = nil

    def initialize(@id : String, *, @file : String? = nil, @data : String? = nil, @name : String? = nil,
                   @offset : Tuple(Int32, Int32) = {0, 0}, @format : PixelFormat? = nil)
    end

    def apply(document : Document) : Array(Operation)
      bytes = if encoded = data
                Base64.decode(encoded)
              elsif path = file
                document.read_file(path)
              else
                raise Error.new("invalid_value", "import_layer needs file or data", path: "file")
              end
      image = document.new_image(format || document.format)
      Storage.blit(image, bytes, offset[0], offset[1])
      document.insert_layer(PixelLayer.new(id, name || id, image), parent, index)
      [RemoveLayer.new(id)] of Operation
    end
  end

  # Changes the selection. `shape` is `rect` (`rect`), `ellipse` (`rect`),
  # `polygon` (`points`), `wand` (`at`, `tolerance` 0 to 255, `contiguous`,
  # sampling `layer` or the composite), `all` or `none`; `mode` combines it
  # with the current selection.
  class Select < Operation
    getter op = "select"
    property shape : String
    property mode : String = "replace"
    property rect : Rect? = nil
    property points : Array(Tuple(Float64, Float64))? = nil
    property at : Tuple(Int32, Int32)? = nil
    property tolerance : Int32 = 0
    property? contiguous : Bool = true
    property layer : String? = nil
    property? antialias : Bool = true

    def initialize(@shape : String, @mode : String = "replace", *, @rect : Rect? = nil,
                   @points : Array(Tuple(Float64, Float64))? = nil, @at : Tuple(Int32, Int32)? = nil,
                   @tolerance : Int32 = 0, @contiguous : Bool = true, @layer : String? = nil, @antialias : Bool = true)
    end

    def apply(document : Document) : Array(Operation)
      combine = SelectionMode.from_name(mode)
      selection = document.selection
      document.select do
        case shape
        when "rect"    then selection.rect(required(rect, "rect"), combine)
        when "ellipse" then selection.ellipse(required(rect, "rect"), combine, antialias?)
        when "polygon" then selection.polygon(required(points, "points"), combine, antialias?)
        when "wand"
          Document.check_tolerance(tolerance)
          point = required(at, "at")
          source = (layer_id = layer) ? document.pixel_layer(layer_id).image : document.flatten
          selection.magic_wand(source, point[0], point[1], tolerance / 255_f32, contiguous?, combine)
        when "all"  then selection.select_all
        when "none" then selection.clear
        else
          raise Error.new("invalid_value", "Unknown selection shape #{shape.inspect}", path: "shape",
            expected: "rect, ellipse, polygon, wand, all or none", actual: shape)
        end
      end
    end

    private def required(value : T?, name : String) : T forall T
      value || raise Error.new("invalid_value", "#{shape} selection needs #{name}", path: name)
    end
  end

  # `grow`, `shrink` (`amount` pixels), `feather` (`amount` radius) or
  # `invert` the selection.
  class ModifySelection < Operation
    getter op = "modify_selection"
    property action : String
    property amount : Float64 = 1.0

    def initialize(@action : String, @amount : Float64 = 1.0)
    end

    def apply(document : Document) : Array(Operation)
      unless amount.finite? && 0 <= amount <= 1024
        raise Error.new("out_of_range", "amount must be in 0..1024", path: "amount", expected: "0..1024", actual: amount.to_s)
      end
      selection = document.selection
      document.select do
        case action
        when "grow"    then selection.grow(amount.round.to_i)
        when "shrink"  then selection.shrink(amount.round.to_i)
        when "feather" then selection.feather(amount)
        when "invert"  then selection.invert
        else
          raise Error.new("invalid_value", "Unknown selection action #{action.inspect}", path: "action",
            expected: "grow, shrink, feather or invert", actual: action)
        end
      end
    end
  end

  # Replaces the document's palette (indexed layers keep their indices).
  class SetPalette < Operation
    getter op = "set_palette"
    property colors : Array(RGBA)

    def initialize(@colors : Array(RGBA))
    end

    def apply(document : Document) : Array(Operation)
      old = document.palette
      raise Error.new("invalid_value", "This document has no palette", path: "colors") unless old
      document.palette = Palette.new(colors)
      [SetPalette.new(old.colors)] of Operation
    end
  end

  # Puts back what an earlier operation changed, from a snapshot the
  # document keeps (`Document#keep`). Documents emit these as inverses; a
  # snapshot dropped by the history budget raises `snapshot_evicted`.
  class Restore < Operation
    getter op = "restore"
    property snapshot : Int64

    def initialize(@snapshot : Int64)
    end

    def apply(document : Document) : Array(Operation)
      document.restore(snapshot)
    end
  end

  # Something a `Restore` operation can put back.
  abstract class Snapshot
    # Puts the state back and returns the inverse operations.
    abstract def restore(document : Document) : Array(Operation)

    # The tiles this snapshot keeps alive.
    abstract def tiles : Array(Tile)

    # Bytes of the distinct tiles it keeps alive.
    def byte_size : Int64
      Snapshot.byte_size(tiles)
    end

    # Bytes of the distinct *tiles*.
    def self.byte_size(tiles : Enumerable(Tile)) : Int64
      seen = Set(UInt64).new
      # Identity is only used within this call, never kept.
      tiles.sum(0_i64) { |tile| seen.add?(tile.object_id) ? tile.byte_size.to_i64 : 0_i64 }
    end
  end

  # Tile changes to put back.
  class DiffSnapshot < Snapshot
    getter diff : TileDiff

    def initialize(@diff : TileDiff)
    end

    def restore(document : Document) : Array(Operation)
      raise Error.new("invalid_state", "Cannot restore tiles while a stroke is open") if diff.image.editing?
      diff.undo
      [Restore.new(document.keep(DiffSnapshot.new(diff.reversed)))] of Operation
    end

    def tiles : Array(Tile)
      diff.changes.flat_map { |change| [change.before, change.after].compact }
    end
  end

  # A removed layer to put back.
  class LayerSnapshot < Snapshot
    getter layer : Layer
    getter parent : String
    getter index : Int32

    def initialize(@layer : Layer, @parent : String, @index : Int32)
    end

    def restore(document : Document) : Array(Operation)
      document.insert_layer(layer, parent == document.root.id ? nil : parent, index)
      [RemoveLayer.new(layer.id)] of Operation
    end

    def tiles : Array(Tile)
      result = [] of Tile
      layer.each_pixel_layer do |pixel|
        pixel.image.each_tile { |_, _, tile| result << tile }
        pixel.mask.try &.each_tile { |_, _, tile| result << tile }
      end
      result
    end
  end

  # A removed layer mask to put back.
  class MaskSnapshot < Snapshot
    getter layer : PixelLayer
    getter mask : TiledImage

    def initialize(@layer : PixelLayer, @mask : TiledImage)
    end

    def restore(document : Document) : Array(Operation)
      layer.mask = mask
      document.layers_changed
      [RemoveMask.new(layer.id)] of Operation
    end

    def tiles : Array(Tile)
      result = [] of Tile
      mask.each_tile { |_, _, tile| result << tile }
      result
    end
  end
end

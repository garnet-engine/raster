module Garnet::Raster
  # A layered raster document: a canvas size, a default pixel format, an
  # optional palette, a layer tree, a selection and an undo history.
  #
  # Every edit is an `Operation`. `#apply` runs a batch atomically (all or
  # nothing), records it as one undo step and returns the inverse
  # operations; `#apply_json` does the same with JSON. This is the shape of
  # `Garnet::SceneData::AssetDocument` (`#revision`, `#tree`, `#validate`,
  # `#undo`/`#redo`), so an editor mode wraps a document in a few lines.
  #
  # ```
  # document = Raster::Document.new(128, 128)
  # document.apply([
  #   Raster::AddLayer.new("ink"),
  #   Raster::Stroke.new("ink", Raster::BrushRef.new("round_hard"), Raster::PaintColor.new(Raster::RGBA.hex("#203040")),
  #     [Raster::StrokePoint.new(10, 10), Raster::StrokePoint.new(100, 40, pressure: 0.5)]),
  # ] of Raster::Operation)
  # document.undo
  # ```
  #
  # Undo keeps the tiles each edit replaced, not copies of whole layers.
  # `#history_budget` caps the bytes those tiles hold; the oldest steps are
  # dropped past it.
  class Document
    FORMAT = "garnet-raster-v1"

    getter width : Int32
    getter height : Int32
    getter format : PixelFormat
    getter palette : Palette?
    getter root : GroupLayer
    getter selection : Selection
    getter clock : Clock
    # Brushes operations can name, beside the built-ins.
    getter brushes = {} of String => Brush
    # Advances on every successful apply, undo and redo.
    getter revision = 0_u64
    # The clock value when layers last changed in a way that alters the
    # composite everywhere (properties, order, masks, palette).
    getter layers_revision = 0_u64
    # Directory that `import_layer` files are relative to.
    property base_dir : String = "."
    # Most bytes of replaced tiles the undo history keeps.
    property history_budget : Int64 = 512_i64 * 1024 * 1024

    record Step, forward : Array(Operation), inverse : Array(Operation)

    @undo = [] of Step
    @redo = [] of Step
    @snapshots = {} of Int64 => Snapshot
    @next_snapshot = 0_i64
    @session : StrokeSession? = nil
    @pixel_layers : Array(PixelLayer)? = nil

    def initialize(@width : Int32, @height : Int32, @format : PixelFormat = PixelFormat::RGBA8, palette : Palette? = nil)
      @clock = Clock.new
      @palette = palette
      if format.indexed8? && palette.nil?
        raise Error.new("invalid_value", "An indexed document needs a palette", path: "palette")
      end
      TiledImage.new(width, height, PixelFormat::Gray8) # validates the size
      @root = GroupLayer.new("root", "root")
      @selection = Selection.new(width, height, @clock)
    end

    def bounds : Rect
      Rect.new(0, 0, width, height)
    end

    # A blank image the size of the document, on its clock.
    def new_image(image_format : PixelFormat = format) : TiledImage
      if image_format.indexed8? && palette.nil?
        raise Error.new("invalid_value", "Indexed layers need a document palette", path: "format")
      end
      TiledImage.new(width, height, image_format, palette: image_format.indexed8? ? palette : nil, clock: @clock)
    end

    def palette=(palette : Palette?) : Nil
      @palette = palette
      root.each_pixel_layer { |layer| layer.image.palette = palette if layer.image.format.indexed8? }
      layers_changed
    end

    # Each layer, depth first, groups before their children.
    def each_layer(& : Layer ->) : Nil
      root.each_layer { |layer| yield layer }
    end

    def layer?(id : String) : Layer?
      return root if id == root.id
      each_layer { |layer| return layer if layer.id == id }
      nil
    end

    def layer(id : String) : Layer
      layer?(id) || raise Error.new("unknown_layer", "No layer #{id.inspect}", path: "layer", actual: id)
    end

    def pixel_layer(id : String) : PixelLayer
      layer(id).as?(PixelLayer) || raise Error.new("invalid_value", "Layer #{id} is not a pixel layer", path: "layer", actual: id)
    end

    # The group holding *layer*; raises for the root.
    def parent_of(layer : Layer) : GroupLayer
      layer.parent || raise Error.new("invalid_value", "The root layer has no parent", path: "id", actual: layer.id)
    end

    # :nodoc:
    def insert_layer(layer : Layer, parent : String?, index : Int32?) : Nil
      raise Error.new("invalid_value", "Layer id must not be empty", path: "id") if layer.id.empty?
      if layer?(layer.id)
        raise Error.new("invalid_value", "Layer #{layer.id} already exists", path: "id", actual: layer.id)
      end
      if layer.is_a?(GroupLayer)
        layer.each_layer do |child|
          raise Error.new("invalid_value", "Layer #{child.id} already exists", path: "id", actual: child.id) if layer?(child.id)
        end
      end
      group = parent ? layer(parent).as?(GroupLayer) : root
      raise Error.new("invalid_value", "Layer #{parent} is not a group", path: "parent", actual: parent) unless group
      group.insert(index || group.children.size, layer)
      layers_changed
    end

    # :nodoc:
    def detach_layer(layer : Layer) : Int32
      parent = layer.parent || raise Error.new("invalid_value", "The root layer cannot be removed", path: "id")
      index = parent.remove(layer)
      layers_changed
      index
    end

    # :nodoc:
    def layers_changed : Nil
      @layers_revision = @clock.tick
      @pixel_layers = nil
    end

    # The composite revision of tile (*tx*, *ty*): it moves whenever the
    # flattened pixels of that tile may have changed, so a viewer
    # re-composites only tiles whose revision moved.
    def tile_revision(tx : Int32, ty : Int32) : UInt64
      result = layers_revision
      layers = @pixel_layers ||= root.pixel_layers
      layers.each do |layer|
        result = {result, layer.image.tile_revision(tx, ty)}.max
        layer.mask.try { |mask| result = {result, mask.tile_revision(tx, ty)}.max }
      end
      result
    end

    # The flattened document over *rect*: straight-alpha floats, 4 per pixel.
    def composite(rect : Rect = bounds) : Slice(Float32)
      Compositor.composite(root, rect)
    end

    # The flattened document over *rect* as straight-alpha RGBA8 bytes.
    def composite_rgba8(rect : Rect = bounds) : Bytes
      floats = composite(rect)
      Bytes.new(floats.size) { |index| Raster.to_byte(floats[index]) }
    end

    # The flattened document as an RGBA8 image.
    def flatten(rect : Rect = bounds) : TiledImage
      image = TiledImage.new(width, height)
      area = rect.intersect(bounds)
      image.each_tile_in(area) do |_, _, tile_rect|
        image.blit_rgba8(composite_rgba8(tile_rect), tile_rect.width, tile_rect.height, tile_rect.x, tile_rect.y)
      end
      image
    end

    # Applies *operations* as one atomic, undoable step and returns the
    # inverse operations. Raises `Error` (and changes nothing) if any fails,
    # or with `revision_conflict` unless `#revision == expected_revision`.
    def apply(operations : Array(Operation), expected_revision : UInt64? = nil) : Array(Operation)
      check_revision(expected_revision)
      # Copy into an `Array(Operation)`: callers may pass an array of one
      # operation type, which the history must not alias.
      batch = operations.map(&.as(Operation))
      inverse = run(batch)
      record(batch, inverse)
      inverse
    end

    # `#apply` with JSON operations, returning JSON inverses.
    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      apply(operations.map { |operation| Operation.from_any(operation) }, expected_revision).map(&.to_any)
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    def undo : Bool
      step = @undo.pop? || return false
      redo_operations = run(step.inverse)
      @redo << Step.new(step.inverse, redo_operations)
      @revision += 1
      true
    end

    def redo : Bool
      step = @redo.pop? || return false
      undo_operations = run(step.inverse)
      @undo << Step.new(step.inverse, undo_operations)
      @revision += 1
      true
    end

    # Bytes of replaced tiles the undo and redo history keeps alive.
    def history_bytes : Int64
      Snapshot.byte_size(@snapshots.values.flat_map(&.tiles))
    end

    # Bytes of tiles the layers hold now.
    def byte_size : Int64
      total = selection.mask.byte_size
      root.each_pixel_layer { |layer| total += layer.image.byte_size + (layer.mask.try(&.byte_size) || 0_i64) }
      total
    end

    # Drops the whole undo and redo history.
    def clear_history : Nil
      @undo.clear
      @redo.clear
      @snapshots.clear
    end

    # Raises unless the document's structure is consistent.
    def validate : Nil
      ids = Set(String).new
      each_layer do |layer|
        raise Error.new("invalid_value", "Duplicate layer id #{layer.id}", path: "layers", actual: layer.id) unless ids.add?(layer.id)
        Document.check_opacity(layer.opacity)
        if layer.is_a?(PixelLayer)
          image = layer.image
          unless image.width == width && image.height == height
            raise Error.new("invalid_value", "Layer #{layer.id} is not the document size", path: "layers.#{layer.id}")
          end
        end
      end
    end

    # The document as a JSON tree: size, format, palette and the layer
    # tree with each pixel layer's content bounds. Pixels live in side
    # files (`Storage`), not in the tree.
    def tree : JSON::Any
      JSON.parse(Storage.manifest(self, nil))
    end

    # Starts painting a stroke live: feed points with `StrokeSession#add` as
    # the pen moves, then `#commit` records exactly the `Stroke` operation
    # that replays to the same pixels.
    def begin_stroke(operation : Stroke) : StrokeSession
      raise Error.new("invalid_state", "A stroke is already open") if @session
      session = StrokeSession.new(self, operation)
      @session = session
      session
    end

    # :nodoc:
    def end_stroke(session : StrokeSession, operation : Operation?, diff : TileDiff?) : Nil
      @session = nil
      return unless operation && diff
      inverse = diff.empty? ? [] of Operation : [Restore.new(keep(DiffSnapshot.new(diff))).as(Operation)]
      record([operation] of Operation, inverse)
    end

    # :nodoc:
    # Stores *snapshot* for a later `Restore` and returns its id.
    def keep(snapshot : Snapshot) : Int64
      id = @next_snapshot += 1
      @snapshots[id] = snapshot
      id
    end

    # :nodoc:
    def restore(id : Int64) : Array(Operation)
      snapshot = @snapshots.delete(id) || raise Error.new("snapshot_evicted", "Snapshot #{id} is no longer in memory", path: "snapshot", actual: id.to_s)
      snapshot.restore(self)
    end

    # :nodoc:
    # The selection when *use* is true and something is selected.
    def selection_for(use : Bool) : Selection?
      use && selection.active? ? selection : nil
    end

    # :nodoc:
    # Runs a pixel edit on the operation's layer and target and returns the
    # inverse.
    def paint(operation, & : TiledImage, PixelLayer ->) : Array(Operation)
      raise Error.new("invalid_state", "Finish the open stroke first") if @session
      pixel = pixel_layer(operation.layer)
      raise Error.new("layer_locked", "Layer #{pixel.id} is locked", path: "layer", actual: pixel.id) if pixel.effectively_locked?
      image = case operation.target
              when "pixels" then pixel.image
              when "mask"
                had = !pixel.mask.nil?
                mask = pixel.ensure_mask
                layers_changed unless had
                mask
              else
                raise Error.new("invalid_value", "Unknown target #{operation.target.inspect}", path: "target", expected: "pixels or mask", actual: operation.target)
              end
      diff = image.edit { yield image, pixel }
      diff.empty? ? [] of Operation : [Restore.new(keep(DiffSnapshot.new(diff)))] of Operation
    end

    # :nodoc:
    def stroke_renderer(operation : Stroke, image : TiledImage) : StrokeRenderer
      pixel = pixel_layer(operation.layer)
      StrokeRenderer.new(image, operation.brush.resolve(self), operation.color, operation.seed,
        selection: selection_for(operation.use_selection?), alpha_locked: operation.target == "pixels" && pixel.alpha_locked?,
        wrap: operation.wrap?)
    end

    # :nodoc:
    def select(& : ->) : Array(Operation)
      raise Error.new("invalid_state", "Finish the open stroke first") if @session
      diff = selection.mask.edit { yield }
      diff.empty? ? [] of Operation : [Restore.new(keep(DiffSnapshot.new(diff)))] of Operation
    end

    # :nodoc:
    def read_file(path : String) : Bytes
      full = Path[path].absolute? ? path : File.join(base_dir, path)
      File.open(full, "rb", &.getb_to_end)
    rescue error : File::Error
      raise Error.new("invalid_file", "Cannot read #{path}: #{error.message}", path: "file", actual: path)
    end

    def self.check_opacity(value : Float32) : Nil
      unless value.finite? && 0 <= value <= 1
        raise Error.new("out_of_range", "opacity must be in 0..1", path: "opacity", expected: "0..1", actual: value.to_s)
      end
    end

    def self.check_tolerance(value : Int32) : Nil
      unless 0 <= value <= 255
        raise Error.new("out_of_range", "tolerance must be in 0..255", path: "tolerance", expected: "0..255", actual: value.to_s)
      end
    end

    private def check_revision(expected : UInt64?) : Nil
      return if expected.nil? || expected == revision
      raise Error.new("revision_conflict", "Document is at revision #{revision}, not #{expected}", path: "revision",
        expected: expected.to_s, actual: revision.to_s)
    end

    # Runs operations, rolling back the ones that ran if one fails.
    private def run(operations : Array(Operation)) : Array(Operation)
      inverses = [] of Array(Operation)
      operations.each_with_index do |operation, index|
        inverses << operation.apply(self)
      rescue error : Error
        inverses.reverse_each { |inverse| inverse.each(&.apply(self)) }
        raise Error.new(error.code, error.message || "", path: "operations[#{index}]#{error.path.try { |p| "." + p }}",
          expected: error.expected, actual: error.actual)
      end
      inverses.reverse.flatten
    end

    private def record(forward : Array(Operation), inverse : Array(Operation)) : Nil
      @revision += 1
      @undo << Step.new(forward, inverse)
      @redo.each { |step| forget(step) }
      @redo.clear
      trim_history
    end

    private def trim_history : Nil
      while history_bytes > history_budget && (oldest = @undo.shift?)
        forget(oldest)
      end
    end

    private def forget(step : Step) : Nil
      step.inverse.each { |operation| @snapshots.delete(operation.snapshot) if operation.is_a?(Restore) }
    end
  end

  # A stroke being painted live. See `Document#begin_stroke`.
  class StrokeSession
    getter operation : Stroke
    getter image : TiledImage
    @renderer : StrokeRenderer
    @open = true

    def initialize(@document : Document, @operation : Stroke)
      pixel = document.pixel_layer(operation.layer)
      raise Error.new("layer_locked", "Layer #{pixel.id} is locked", path: "layer", actual: pixel.id) if pixel.effectively_locked?
      @image = operation.target == "mask" ? pixel.ensure_mask : pixel.image
      @image.begin_edit
      @renderer = begin
        document.stroke_renderer(operation, @image)
      rescue error
        @image.abort_edit
        raise error
      end
      operation.points.each { |point| @renderer.add(point) }
    end

    def open? : Bool
      @open
    end

    # Adds the next pen sample and paints the dabs it reaches.
    def add(point : StrokePoint) : Nil
      raise Error.new("invalid_state", "The stroke is closed") unless @open
      @operation.points << point
      @renderer.add(point)
    end

    # Finishes the stroke and records it as one undo step. Returns the
    # operation (nil if no point was added).
    def commit : Stroke?
      raise Error.new("invalid_state", "The stroke is closed") unless @open
      @open = false
      if @operation.points.empty?
        @image.abort_edit
        @document.end_stroke(self, nil, nil)
        return
      end
      @renderer.finish
      diff = @image.commit_edit
      @document.end_stroke(self, @operation, diff)
      @operation
    end

    # Abandons the stroke, restoring the pixels.
    def cancel : Nil
      return unless @open
      @open = false
      @image.abort_edit
      @document.end_stroke(self, nil, nil)
    end
  end
end

module Garnet::Raster
  # A monotonic counter shared by the images of one document, so the
  # revision of any tile, layer or composite can be compared with any other.
  class Clock
    getter value : UInt64 = 0_u64

    def tick : UInt64
      @value += 1
    end
  end

  # One `TILE` × `TILE` block of pixels. Its bytes are allocated atomic
  # (`Bytes` holds no pointers), so the garbage collector never scans them.
  #
  # A tile is frozen once an edit commits it. Frozen tiles are shared by the
  # image and by undo snapshots and never change; writing to one copies it
  # first (copy-on-write).
  class Tile
    getter data : Bytes
    getter? frozen : Bool = false

    def initialize(format : PixelFormat)
      @data = Bytes.new(TILE * TILE * format.bytes_per_pixel)
    end

    def initialize(@data : Bytes)
    end

    def byte_size : Int32
      @data.size
    end

    def freeze : self
      @frozen = true
      self
    end

    # A writable copy.
    def thaw : Tile
      Tile.new(@data.dup)
    end

    # Whether every byte is zero (a tile the image need not store).
    def zero? : Bool
      words = @data.size // 8
      pointer = @data.to_unsafe.as(UInt64*)
      words.times { |index| return false unless pointer[index] == 0 }
      (words * 8...@data.size).all? { |index| @data[index] == 0 }
    end
  end

  # The tiles one committed edit replaced: for each tile index the tile
  # before and after (`nil` is an empty tile). Undo puts the before tiles
  # back and redo the after tiles, so undo costs a few pointer swaps however
  # large the image is. Both sides are frozen and shared with the image.
  class TileDiff
    record Change, index : Int32, before : Tile?, after : Tile?

    getter image : TiledImage
    getter changes : Array(Change)

    def initialize(@image : TiledImage, @changes : Array(Change))
    end

    def empty? : Bool
      @changes.empty?
    end

    def undo : Nil
      @changes.each { |change| image.put_tile(change.index, change.before) }
    end

    def redo : Nil
      @changes.each { |change| image.put_tile(change.index, change.after) }
    end

    # The same changes in the opposite direction.
    def reversed : TileDiff
      TileDiff.new(image, @changes.map { |change| Change.new(change.index, change.after, change.before) })
    end

    # Bytes held by the distinct tiles this diff references.
    def byte_size : Int64
      seen = Set(UInt64).new
      total = 0_i64
      @changes.each do |change|
        {change.before, change.after}.each do |tile|
          next unless tile
          # Identity is only used within this call, never kept.
          total += tile.byte_size if seen.add?(tile.object_id)
        end
      end
      total
    end

    # The tile coordinates this diff touches.
    def tiles : Array(Tuple(Int32, Int32))
      @changes.map { |change| {change.index % image.columns, change.index // image.columns} }
    end
  end

  # A sparse image split into `TILE` × `TILE` tiles. Tiles that hold only
  # zeros (transparent black, or a gray or index value of 0) are not stored.
  #
  # Edits go through `#edit`, which records the tiles touched and returns a
  # `TileDiff` for undo:
  #
  # ```
  # image = Raster::TiledImage.new(256, 256)
  # diff = image.edit { image.fill_rect(Raster::Rect.new(0, 0, 32, 32), Raster::RGBA.hex("#ff0000")) }
  # diff.undo
  # ```
  #
  # Every tile carries a revision from the image's `Clock`, which advances
  # whenever that tile's pixels change, so a viewer re-uploads only tiles
  # whose revision moved since it last looked.
  class TiledImage
    getter width : Int32
    getter height : Int32
    getter format : PixelFormat
    getter columns : Int32
    getter rows : Int32
    getter clock : Clock
    property palette : Palette?
    @tiles : Array(Tile?)
    @tile_revisions : Array(UInt64)
    @edit : Hash(Int32, Tile?)? = nil
    @touched : Array(UInt32)
    @generation = 0_u32
    @revision = 0_u64

    def initialize(@width : Int32, @height : Int32, @format : PixelFormat = PixelFormat::RGBA8, *,
                   @palette : Palette? = nil, @clock : Clock = Clock.new)
      unless 0 < width <= 65536 && 0 < height <= 65536
        raise Error.new("out_of_range", "Image size must be 1 to 65536 pixels a side", expected: "1..65536", actual: "#{width}x#{height}")
      end
      if format.indexed8? && palette.nil?
        raise Error.new("invalid_value", "An indexed image needs a palette", path: "palette")
      end
      @columns = (width + TILE - 1) // TILE
      @rows = (height + TILE - 1) // TILE
      @tiles = Array(Tile?).new(@columns * @rows, nil)
      @tile_revisions = Array(UInt64).new(@columns * @rows, 0_u64)
      @touched = Array(UInt32).new(@columns * @rows, 0_u32)
    end

    def bounds : Rect
      Rect.new(0, 0, width, height)
    end

    # The palette, raising unless the image has one.
    def palette! : Palette
      palette || raise Error.new("invalid_value", "This image has no palette", path: "palette")
    end

    # The latest revision of any tile of this image.
    def revision : UInt64
      @revision
    end

    def tile(tx : Int32, ty : Int32) : Tile?
      @tiles[ty * columns + tx]
    end

    def tile_revision(tx : Int32, ty : Int32) : UInt64
      @tile_revisions[ty * columns + tx]
    end

    # The number of stored (non-empty) tiles.
    def tile_count : Int32
      @tiles.count(&.itself)
    end

    # Bytes held by stored tiles.
    def byte_size : Int64
      @tiles.sum(0_i64) { |tile| tile.try(&.byte_size.to_i64) || 0_i64 }
    end

    def each_tile(& : Int32, Int32, Tile ->) : Nil
      @tiles.each_with_index do |tile, index|
        yield index % columns, index // columns, tile if tile
      end
    end

    # Replaces a tile outright (undo, redo and loading use this).
    def put_tile(index : Int32, tile : Tile?) : Nil
      @tiles[index] = tile
      touch(index)
    end

    # :nodoc:
    def touch(index : Int32) : Nil
      @revision = @tile_revisions[index] = @clock.tick
    end

    # Whether an edit is open.
    def editing? : Bool
      !@edit.nil?
    end

    # Runs the block as one edit and returns the tiles it changed. Nested
    # calls join the outer edit and return an empty diff.
    def edit(& : ->) : TileDiff
      if editing?
        yield
        return TileDiff.new(self, [] of TileDiff::Change)
      end
      begin_edit
      begin
        yield
      rescue error
        abort_edit
        raise error
      end
      commit_edit
    end

    def begin_edit : Nil
      raise Error.new("invalid_state", "An edit is already open on this image") if editing?
      @edit = {} of Int32 => Tile?
      @generation &+= 1
    end

    # Ends the open edit, freezing the changed tiles and dropping tiles that
    # became empty.
    def commit_edit : TileDiff
      before = @edit || raise Error.new("invalid_state", "No edit is open on this image")
      @edit = nil
      changes = [] of TileDiff::Change
      before.keys.sort!.each do |index|
        after = @tiles[index]
        if after && after.zero?
          after = nil
          @tiles[index] = nil
        end
        after.try(&.freeze)
        old = before[index]
        next if old.same?(after)
        changes << TileDiff::Change.new(index, old, after)
      end
      TileDiff.new(self, changes)
    end

    # Ends the open edit and restores every tile it touched.
    def abort_edit : Nil
      before = @edit || return
      @edit = nil
      before.each { |index, tile| put_tile(index, tile) }
    end

    # The tile at *index* as it was when the open edit began (the current
    # tile when no edit is open or the edit has not touched it).
    def original_tile(index : Int32) : Tile?
      if (before = @edit) && @touched[index] == @generation && before.has_key?(index)
        return before[index]
      end
      @tiles[index]
    end

    # A tile safe to write, copied first if it is frozen and allocated if
    # empty. Records the before tile when an edit is open.
    def writable_tile(tx : Int32, ty : Int32) : Tile
      index = ty * columns + tx
      current = @tiles[index]
      if (before = @edit) && @touched[index] != @generation
        @touched[index] = @generation
        # Freeze it so the snapshot never changes: the write below copies it.
        before[index] = current.try(&.freeze)
      end
      touch(index)
      if current.nil?
        current = @tiles[index] = Tile.new(format)
      elsif current.frozen?
        current = @tiles[index] = current.thaw
      end
      current
    end

    # The pixel at (*x*, *y*); transparent outside the image.
    def [](x : Int32, y : Int32) : RGBA
      return RGBA::TRANSPARENT unless bounds.contains?(x, y)
      tile = @tiles[(y // TILE) * columns + x // TILE]
      return Codec.zero(format, palette) unless tile
      Codec.read(format, tile.data, Codec.offset(format, x, y), palette)
    end

    # The pixel at (*x*, *y*) as it was when the open edit began.
    def original(x : Int32, y : Int32) : RGBA
      return RGBA::TRANSPARENT unless bounds.contains?(x, y)
      tile = original_tile((y // TILE) * columns + x // TILE)
      return Codec.zero(format, palette) unless tile
      Codec.read(format, tile.data, Codec.offset(format, x, y), palette)
    end

    # Writes one pixel, converting *color* to the image's format. Ignored
    # outside the image.
    def []=(x : Int32, y : Int32, color : RGBA) : RGBA
      return color unless bounds.contains?(x, y)
      tile = writable_tile(x // TILE, y // TILE)
      Codec.write(format, tile.data, Codec.offset(format, x, y), color, palette)
      color
    end

    # A gray or alpha value in `0..1`: the value of gray images, the alpha
    # of color images, the index / 255 of indexed images.
    def value(x : Int32, y : Int32) : Float32
      return 0_f32 unless bounds.contains?(x, y)
      tile = @tiles[(y // TILE) * columns + x // TILE] || return 0_f32
      Codec.value(format, tile.data, Codec.offset(format, x, y))
    end

    # Sets a gray value (or the alpha of color pixels).
    def set_value(x : Int32, y : Int32, value : Float32) : Nil
      return unless bounds.contains?(x, y)
      tile = writable_tile(x // TILE, y // TILE)
      Codec.set_value(format, tile.data, Codec.offset(format, x, y), value)
    end

    # The palette index at (*x*, *y*) of an indexed image.
    def index(x : Int32, y : Int32) : Int32
      return 0 unless bounds.contains?(x, y)
      tile = @tiles[(y // TILE) * columns + x // TILE] || return 0
      tile.data[Codec.offset(format, x, y)].to_i
    end

    def set_index(x : Int32, y : Int32, index : Int32) : Nil
      raise Error.new("invalid_value", "Only indexed images store palette indices") unless format.indexed8?
      return unless bounds.contains?(x, y)
      tile = writable_tile(x // TILE, y // TILE)
      tile.data[Codec.offset(format, x, y)] = index.clamp(0, 255).to_u8
    end

    # Fills *rect* (clipped to the image) with *color*.
    def fill_rect(rect : Rect, color : RGBA) : Nil
      area = rect.intersect(bounds)
      return if area.empty?
      area.y.upto(area.bottom - 1) do |y|
        area.x.upto(area.right - 1) { |x| self[x, y] = color }
      end
    end

    # Empties *rect* (the whole image by default), dropping whole tiles.
    def clear(rect : Rect = bounds) : Nil
      area = rect.intersect(bounds)
      return if area.empty?
      each_tile_in(area) do |tx, ty, tile_rect|
        if tile_rect == area.intersect(tile_rect) && tile_rect.width == {TILE, width - tx * TILE}.min && tile_rect.height == {TILE, height - ty * TILE}.min
          index = ty * columns + tx
          next unless @tiles[index]
          writable_tile(tx, ty)
          @tiles[index] = nil
        else
          next unless tile(tx, ty)
          bpp = format.bytes_per_pixel
          data = writable_tile(tx, ty).data
          tile_rect.y.upto(tile_rect.bottom - 1) do |y|
            start = Codec.offset(format, tile_rect.x, y)
            data[start, tile_rect.width * bpp].fill(0_u8)
          end
        end
      end
    end

    # Yields the tile coordinates and the part of *rect* inside each tile.
    def each_tile_in(rect : Rect, & : Int32, Int32, Rect ->) : Nil
      area = rect.intersect(bounds)
      return if area.empty?
      (area.y // TILE).upto((area.bottom - 1) // TILE) do |ty|
        (area.x // TILE).upto((area.right - 1) // TILE) do |tx|
          yield tx, ty, area.intersect(Rect.new(tx * TILE, ty * TILE, TILE, TILE))
        end
      end
    end

    # The bounds of stored pixels that are not zero, or an empty rect.
    def content_bounds : Rect
      result = Rect.new(0, 0, 0, 0)
      bpp = format.bytes_per_pixel
      each_tile do |tx, ty, tile|
        tile_rect = Rect.new(tx * TILE, ty * TILE, TILE, TILE).intersect(bounds)
        x0, y0, x1, y1 = Int32::MAX, Int32::MAX, -1, -1
        tile_rect.y.upto(tile_rect.bottom - 1) do |y|
          tile_rect.x.upto(tile_rect.right - 1) do |x|
            offset = Codec.offset(format, x, y)
            next if (0...bpp).all? { |byte| tile.data[offset + byte] == 0 }
            x0, y0 = {x0, x}.min, {y0, y}.min
            x1, y1 = {x1, x}.max, {y1, y}.max
          end
        end
        result = result.union(Rect.from_bounds(x0, y0, x1 + 1, y1 + 1)) if x1 >= 0
      end
      result
    end

    # Pixels of *rect* as straight-alpha floats, 4 per pixel, row by row.
    # Pixels outside the image read as transparent.
    def read_rgba(rect : Rect) : Slice(Float32)
      buffer = Slice(Float32).new(rect.width * rect.height * 4)
      rect.height.times do |row|
        rect.width.times do |column|
          color = self[rect.x + column, rect.y + row]
          base = (row * rect.width + column) * 4
          buffer[base] = color.r
          buffer[base + 1] = color.g
          buffer[base + 2] = color.b
          buffer[base + 3] = color.a
        end
      end
      buffer
    end

    # Writes float pixels read by `#read_rgba` back into *rect*. With *mask*
    # (one weight per pixel), each pixel moves toward the new value by its
    # weight.
    def write_rgba(rect : Rect, buffer : Slice(Float32), mask : Slice(Float32)? = nil) : Nil
      rect.height.times do |row|
        y = rect.y + row
        next unless 0 <= y < height
        rect.width.times do |column|
          x = rect.x + column
          next unless 0 <= x < width
          index = row * rect.width + column
          base = index * 4
          color = RGBA.new(buffer[base], buffer[base + 1], buffer[base + 2], buffer[base + 3])
          if mask
            weight = mask[index]
            next if weight <= 0_f32
            if weight < 1_f32
              old = self[x, y]
              color = RGBA.new(old.r + (color.r - old.r) * weight, old.g + (color.g - old.g) * weight,
                old.b + (color.b - old.b) * weight, old.a + (color.a - old.a) * weight)
            end
          end
          next if color == self[x, y]
          self[x, y] = color
        end
      end
    end

    # Top-down straight-alpha RGBA8 bytes of *rect*.
    def to_rgba8(rect : Rect = bounds) : Bytes
      output = Bytes.new(rect.width * rect.height * 4)
      rect.height.times do |row|
        rect.width.times do |column|
          color = self[rect.x + column, rect.y + row]
          base = (row * rect.width + column) * 4
          output[base] = Raster.to_byte(color.r)
          output[base + 1] = Raster.to_byte(color.g)
          output[base + 2] = Raster.to_byte(color.b)
          output[base + 3] = Raster.to_byte(color.a)
        end
      end
      output
    end

    # The whole image as a `Graphics::Image` (straight-alpha RGBA8, sRGB).
    def to_graphics_image : Graphics::Image
      Graphics::Image.new(width, height, to_rgba8)
    end

    # Writes RGBA8 *pixels* (top-down, *width* × *height*) at (*x*, *y*).
    def blit_rgba8(pixels : Bytes, pixel_width : Int32, pixel_height : Int32, x : Int32 = 0, y : Int32 = 0) : Nil
      pixel_height.times do |row|
        pixel_width.times do |column|
          base = (row * pixel_width + column) * 4
          color = RGBA.bytes(pixels[base], pixels[base + 1], pixels[base + 2], pixels[base + 3])
          px, py = x + column, y + row
          next unless bounds.contains?(px, py)
          next if color == RGBA::TRANSPARENT && tile(px // TILE, py // TILE).nil?
          self[px, py] = color
        end
      end
    end

    # A copy sharing every tile (tiles are frozen first, so later writes to
    # either image copy them).
    def snapshot(clock : Clock = @clock) : TiledImage
      copy = TiledImage.new(width, height, format, palette: palette, clock: clock)
      @tiles.each_with_index do |tile, index|
        next unless tile
        copy.put_tile(index, tile.freeze)
      end
      copy
    end

    # A 64-bit FNV-1a checksum of the pixels, for golden tests.
    def checksum : UInt64
      hash = 0xcbf29ce484222325_u64
      empty = Bytes.new(TILE * TILE * format.bytes_per_pixel)
      @tiles.each do |tile|
        (tile.try(&.data) || empty).each do |byte|
          hash = (hash ^ byte) &* 0x100000001b3_u64
        end
      end
      hash
    end
  end

  # :nodoc:
  # Reads and writes single pixels of tile data.
  module Codec
    def self.offset(format : PixelFormat, x : Int32, y : Int32) : Int32
      ((y % TILE) * TILE + x % TILE) * format.bytes_per_pixel
    end

    def self.zero(format : PixelFormat, palette : Palette?) : RGBA
      case format
      when .gray8?, .gray16? then RGBA::BLACK
      when .indexed8?        then palette.try(&.[0]) || RGBA::TRANSPARENT
      else                        RGBA::TRANSPARENT
      end
    end

    def self.read(format : PixelFormat, data : Bytes, offset : Int32, palette : Palette?) : RGBA
      case format
      in .rgba8?
        RGBA.new(data[offset] / 255_f32, data[offset + 1] / 255_f32, data[offset + 2] / 255_f32, data[offset + 3] / 255_f32)
      in .rgba16_f?
        RGBA.new(half(data, offset), half(data, offset + 2), half(data, offset + 4), half(data, offset + 6))
      in .gray8?
        v = data[offset] / 255_f32
        RGBA.new(v, v, v, 1_f32)
      in .gray16?
        v = (data[offset].to_u16 | (data[offset + 1].to_u16 << 8)) / 65535_f32
        RGBA.new(v, v, v, 1_f32)
      in .indexed8?
        (palette || raise Error.new("invalid_value", "Indexed image without a palette"))[data[offset]]
      end
    end

    def self.write(format : PixelFormat, data : Bytes, offset : Int32, color : RGBA, palette : Palette?) : Nil
      case format
      in .rgba8?
        data[offset] = Raster.to_byte(color.r)
        data[offset + 1] = Raster.to_byte(color.g)
        data[offset + 2] = Raster.to_byte(color.b)
        data[offset + 3] = Raster.to_byte(color.a)
      in .rgba16_f?
        set_half(data, offset, color.r)
        set_half(data, offset + 2, color.g)
        set_half(data, offset + 4, color.b)
        set_half(data, offset + 6, color.a)
      in .gray8?
        data[offset] = Raster.to_byte(color.luminance)
      in .gray16?
        v = Raster.to_u16(color.luminance)
        data[offset] = (v & 0xff).to_u8
        data[offset + 1] = (v >> 8).to_u8
      in .indexed8?
        data[offset] = (palette || raise Error.new("invalid_value", "Indexed image without a palette")).nearest(color).to_u8
      end
    end

    def self.value(format : PixelFormat, data : Bytes, offset : Int32) : Float32
      case format
      in .rgba8?    then data[offset + 3] / 255_f32
      in .rgba16_f? then half(data, offset + 6)
      in .gray8?    then data[offset] / 255_f32
      in .gray16?   then (data[offset].to_u16 | (data[offset + 1].to_u16 << 8)) / 65535_f32
      in .indexed8? then data[offset] / 255_f32
      end
    end

    def self.set_value(format : PixelFormat, data : Bytes, offset : Int32, value : Float32) : Nil
      case format
      in .rgba8?    then data[offset + 3] = Raster.to_byte(value)
      in .rgba16_f? then set_half(data, offset + 6, value)
      in .gray8?    then data[offset] = Raster.to_byte(value)
      in .gray16?
        v = Raster.to_u16(value)
        data[offset] = (v & 0xff).to_u8
        data[offset + 1] = (v >> 8).to_u8
      in .indexed8? then data[offset] = Raster.to_byte(value)
      end
    end

    private def self.half(data : Bytes, offset : Int32) : Float32
      Graphics::HalfFloat.decode(data[offset].to_u16 | (data[offset + 1].to_u16 << 8))
    end

    private def self.set_half(data : Bytes, offset : Int32, value : Float32) : Nil
      bits = Graphics::HalfFloat.encode(value)
      data[offset] = (bits & 0xff).to_u8
      data[offset + 1] = (bits >> 8).to_u8
    end
  end
end

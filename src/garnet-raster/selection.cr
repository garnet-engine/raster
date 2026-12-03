require "bit_array"

module Garnet::Raster
  # How a new selection shape combines with the current selection.
  enum SelectionMode
    Replace
    Add
    Subtract
    Intersect

    def self.from_name(name : String) : self
      parse?(name) || raise Error.new("invalid_value", "Unknown selection mode #{name.inspect}", expected: "replace, add, subtract or intersect", actual: name)
    end
  end

  # A selection: a `Gray8` mask the size of the document, where 255 is fully
  # selected. When nothing is selected (`#active?` is false), operations
  # apply to the whole image.
  class Selection
    getter mask : TiledImage
    @active = false
    @checked = UInt64::MAX

    def initialize(width : Int32, height : Int32, clock : Clock = Clock.new)
      @mask = TiledImage.new(width, height, PixelFormat::Gray8, clock: clock)
    end

    def width : Int32
      mask.width
    end

    def height : Int32
      mask.height
    end

    def active? : Bool
      # Cached per mask revision: strokes ask once per pixel.
      unless @checked == mask.revision
        @active = mask.tile_count > 0
        @checked = mask.revision
      end
      @active
    end

    # How selected (*x*, *y*) is, 0 to 1; 1 everywhere when inactive.
    def weight(x : Int32, y : Int32) : Float32
      active? ? mask.value(x, y) : 1_f32
    end

    # The bounds of selected pixels, or the whole image when inactive.
    def bounds : Rect
      active? ? mask.content_bounds : mask.bounds
    end

    def clear : Nil
      mask.clear
    end

    def select_all : Nil
      mask.fill_rect(mask.bounds, RGBA::WHITE)
    end

    def rect(rect : Rect, mode : SelectionMode = SelectionMode::Replace) : Nil
      apply(mode, rect) { |x, y| rect.contains?(x, y) ? 1_f32 : 0_f32 }
    end

    # An ellipse inscribed in *rect*, antialiased by 4×4 supersampling.
    def ellipse(rect : Rect, mode : SelectionMode = SelectionMode::Replace, antialias : Bool = true) : Nil
      cx, cy = rect.x + rect.width / 2.0, rect.y + rect.height / 2.0
      rx, ry = rect.width / 2.0, rect.height / 2.0
      return apply(mode, rect) { 0_f32 } if rx <= 0 || ry <= 0
      samples = antialias ? 4 : 1
      apply(mode, rect) do |x, y|
        inside = 0
        samples.times do |sy|
          samples.times do |sx|
            px = (x + (sx + 0.5) / samples - cx) / rx
            py = (y + (sy + 0.5) / samples - cy) / ry
            inside += 1 if px * px + py * py <= 1.0
          end
        end
        inside / (samples * samples).to_f32
      end
    end

    # A polygon (lasso) with the even-odd rule, antialiased by 4×4 supersampling.
    def polygon(points : Array(Tuple(Float64, Float64)), mode : SelectionMode = SelectionMode::Replace, antialias : Bool = true) : Nil
      return apply(mode, Rect.new(0, 0, 0, 0)) { 0_f32 } if points.size < 3
      x0 = points.min_of(&.[0]).floor.to_i
      y0 = points.min_of(&.[1]).floor.to_i
      x1 = points.max_of(&.[0]).ceil.to_i
      y1 = points.max_of(&.[1]).ceil.to_i
      area = Rect.from_bounds(x0, y0, x1, y1).intersect(mask.bounds)
      samples = antialias ? 4 : 1
      coverage = Slice(Float32).new({area.width * area.height, 0}.max)
      unless area.empty?
        (area.height * samples).times do |sub_row|
          sample_y = area.y + (sub_row + 0.5) / samples
          crossings = [] of Float64
          points.each_with_index do |(ax, ay), index|
            bx, by = points[(index + 1) % points.size]
            next if (ay <= sample_y) == (by <= sample_y)
            crossings << ax + (sample_y - ay) / (by - ay) * (bx - ax)
          end
          crossings.sort!
          row = sub_row // samples
          crossings.each_slice(2) do |pair|
            next unless pair.size == 2
            first = ((pair[0] - area.x) * samples - 0.5).ceil.to_i.clamp(0, area.width * samples)
            last = ((pair[1] - area.x) * samples - 0.5).ceil.to_i.clamp(0, area.width * samples)
            (first...last).each { |sub_column| coverage[row * area.width + sub_column // samples] += 1_f32 / (samples * samples) }
          end
        end
      end
      apply(mode, area) do |x, y|
        area.contains?(x, y) ? {coverage[(y - area.y) * area.width + (x - area.x)], 1_f32}.min : 0_f32
      end
    end

    # Selects pixels of *source* similar to the one at (*x*, *y*): every
    # channel within *tolerance* (0 to 1). With *contiguous*, only pixels
    # connected to it (4-way).
    def magic_wand(source : TiledImage, x : Int32, y : Int32, tolerance : Float32, contiguous : Bool = true,
                   mode : SelectionMode = SelectionMode::Replace) : Nil
      region = Region.similar(source, x, y, tolerance, contiguous)
      apply(mode, region.bounds) { |px, py| region.includes?(px, py) ? 1_f32 : 0_f32 }
    end

    def invert : Nil
      buffer = dense(mask.bounds)
      buffer.map! { |value| 1_f32 - value }
      store(mask.bounds, buffer)
    end

    # Widens (positive *radius*) or narrows (negative) the selection by
    # whole pixels, with a square structuring element.
    def grow(radius : Int32) : Nil
      return if radius == 0 || !active?
      area = radius > 0 ? bounds.expand(radius).intersect(mask.bounds) : bounds.expand(1)
      buffer = dense(area)
      Kernels.morph(buffer, area.width, area.height, radius.abs, radius > 0)
      store(area, buffer)
    end

    def shrink(radius : Int32) : Nil
      grow(-radius)
    end

    # Softens the edge with a Gaussian blur of *radius* pixels.
    def feather(radius : Float64) : Nil
      return if radius <= 0 || !active?
      margin = radius.ceil.to_i + 1
      area = bounds.expand(margin).intersect(mask.bounds)
      buffer = dense(area)
      Kernels.convolve(buffer, area.width, area.height, 1, Kernels.gaussian_weights(radius))
      store(area, buffer)
    end

    # Boundary edges between selected (weight ≥ 0.5) and unselected pixels,
    # as `{x0, y0, x1, y1}` segments on pixel corners, with collinear edges
    # merged. Viewers draw marching ants along them.
    def outline : Array(Tuple(Int32, Int32, Int32, Int32))
      segments = [] of Tuple(Int32, Int32, Int32, Int32)
      return segments unless active?
      area = bounds
      inside = ->(x : Int32, y : Int32) { mask.value(x, y) >= 0.5_f32 }
      # Horizontal edges on the row line y, between rows y - 1 and y.
      (area.y..area.bottom).each do |y|
        start = nil.as(Int32?)
        (area.x..area.right).each do |x|
          edge = x < area.right && inside.call(x, y - 1) != inside.call(x, y)
          if edge && start.nil?
            start = x
          elsif !edge && (s = start)
            segments << {s, y, x, y}
            start = nil
          end
        end
      end
      (area.x..area.right).each do |x|
        start = nil.as(Int32?)
        (area.y..area.bottom).each do |y|
          edge = y < area.bottom && inside.call(x - 1, y) != inside.call(x, y)
          if edge && start.nil?
            start = y
          elsif !edge && (s = start)
            segments << {x, s, x, y}
            start = nil
          end
        end
      end
      segments
    end

    # Combines a shape's coverage with the selection. The block gives the
    # coverage of pixels in *shape_bounds*; everything outside is 0.
    def apply(mode : SelectionMode, shape_bounds : Rect, & : Int32, Int32 -> Float32) : Nil
      shape = shape_bounds.intersect(mask.bounds)
      case mode
      in .replace?
        mask.clear
        each_pixel(shape) { |x, y| yield x, y }
      in .add?
        each_pixel(shape) { |x, y| {mask.value(x, y), yield x, y}.max }
      in .subtract?
        each_pixel(shape) { |x, y| mask.value(x, y) * (1_f32 - yield x, y) }
      in .intersect?
        keep = mask.content_bounds.intersect(shape)
        old = dense(keep)
        mask.clear
        each_pixel(keep) { |x, y| old[(y - keep.y) * keep.width + (x - keep.x)] * (yield x, y) }
      end
    end

    private def each_pixel(area : Rect, & : Int32, Int32 -> Float32) : Nil
      return if area.empty?
      area.y.upto(area.bottom - 1) do |y|
        area.x.upto(area.right - 1) do |x|
          value = yield x, y
          next if value <= 0_f32 && mask.tile(x // TILE, y // TILE).nil?
          mask.set_value(x, y, value)
        end
      end
    end

    private def dense(area : Rect) : Slice(Float32)
      buffer = Slice(Float32).new({area.width * area.height, 0}.max)
      return buffer if area.empty?
      area.height.times do |row|
        area.width.times { |column| buffer[row * area.width + column] = mask.value(area.x + column, area.y + row) }
      end
      buffer
    end

    private def store(area : Rect, buffer : Slice(Float32)) : Nil
      clipped = area.intersect(mask.bounds)
      clipped.y.upto(clipped.bottom - 1) do |y|
        clipped.x.upto(clipped.right - 1) do |x|
          value = buffer[(y - area.y) * area.width + (x - area.x)].clamp(0_f32, 1_f32)
          next if value <= 0_f32 && mask.tile(x // TILE, y // TILE).nil?
          mask.set_value(x, y, value)
        end
      end
    end
  end

  # A set of pixels found by a flood or color search, for magic wand
  # selections and bucket fills.
  class Region
    getter width : Int32
    getter bounds : Rect
    @bits : BitArray

    def initialize(@width : Int32, height : Int32)
      @bits = BitArray.new(width * height)
      @bounds = Rect.new(0, 0, 0, 0)
    end

    def includes?(x : Int32, y : Int32) : Bool
      x >= 0 && y >= 0 && x < width && y * width + x < @bits.size && @bits[y * width + x]
    end

    def add(x : Int32, y : Int32) : Nil
      @bits[y * width + x] = true
      @bounds = @bounds.union(Rect.new(x, y, 1, 1))
    end

    def size : Int32
      @bits.count(true)
    end

    # Pixels of *image* whose every channel is within *tolerance* (0 to 1)
    # of the pixel at (*x*, *y*); with *contiguous*, only those connected
    # to it (4-way).
    def self.similar(image : TiledImage, x : Int32, y : Int32, tolerance : Float32, contiguous : Bool) : Region
      region = Region.new(image.width, image.height)
      return region unless image.bounds.contains?(x, y)
      seed = image[x, y]
      matches = ->(px : Int32, py : Int32) do
        color = image[px, py]
        (color.r - seed.r).abs <= tolerance + 1e-6 && (color.g - seed.g).abs <= tolerance + 1e-6 &&
        (color.b - seed.b).abs <= tolerance + 1e-6 && (color.a - seed.a).abs <= tolerance + 1e-6
      end
      x0, y0, x1, y1 = Int32::MAX, Int32::MAX, -1, -1
      if contiguous
        stack = [{x, y}]
        while point = stack.pop?
          px, py = point
          next if region.@bits[py * image.width + px]
          # Scan left and right along the row, then queue the rows above and below.
          left = px
          while left > 0 && !region.@bits[py * image.width + left - 1] && matches.call(left - 1, py)
            left -= 1
          end
          right = px
          while right < image.width - 1 && !region.@bits[py * image.width + right + 1] && matches.call(right + 1, py)
            right += 1
          end
          (left..right).each do |sx|
            region.@bits[py * image.width + sx] = true
            {py - 1, py + 1}.each do |ny|
              next unless 0 <= ny < image.height
              stack << {sx, ny} if !region.@bits[ny * image.width + sx] && matches.call(sx, ny)
            end
          end
          x0, y0, x1, y1 = {x0, left}.min, {y0, py}.min, {x1, right}.max, {y1, py}.max
        end
      else
        image.height.times do |py|
          image.width.times do |px|
            next unless matches.call(px, py)
            region.@bits[py * image.width + px] = true
            x0, y0, x1, y1 = {x0, px}.min, {y0, py}.min, {x1, px}.max, {y1, py}.max
          end
        end
      end
      region.bounds = Rect.from_bounds(x0, y0, x1 + 1, y1 + 1) if x1 >= 0
      region
    end

    protected setter bounds : Rect
  end
end

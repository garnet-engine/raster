require "base64"

module Garnet::Raster
  # A piecewise-linear response curve on `0..1`, from `[[x, y], ...]`
  # points with increasing x. Inputs outside the points take the end values.
  struct Curve
    getter points : Array(Tuple(Float64, Float64))

    def initialize(points : Array(Tuple(Float64, Float64)))
      raise Error.new("invalid_value", "A curve needs at least one point", path: "curve") if points.empty?
      @points = points.sort_by(&.[0])
    end

    # The identity curve, `[[0, 0], [1, 1]]`.
    def self.linear : self
      new([{0.0, 0.0}, {1.0, 1.0}])
    end

    def evaluate(x : Float64) : Float64
      return points.first[1] if x <= points.first[0]
      return points.last[1] if x >= points.last[0]
      points.each_cons_pair do |a, b|
        next unless x <= b[0]
        span = b[0] - a[0]
        return span <= 0 ? b[1] : a[1] + (b[1] - a[1]) * (x - a[0]) / span
      end
      points.last[1]
    end

    def to_json(json : JSON::Builder) : Nil
      json.array { points.each { |x, y| json.array { json.number x; json.number y } } }
    end

    def self.new(pull : JSON::PullParser)
      points = [] of Tuple(Float64, Float64)
      pull.read_array do
        pair = Array(Float64).new(pull)
        raise Error.new("invalid_value", "A curve point is [x, y]", path: "curve") unless pair.size == 2
        points << {pair[0], pair[1]}
      end
      new(points)
    end
  end

  # A grayscale brush tip image (255 paints fully). In JSON the pixels are
  # base64-encoded `Gray8` rows.
  struct TipImage
    getter width : Int32, height : Int32, pixels : Bytes

    def initialize(@width : Int32, @height : Int32, @pixels : Bytes)
      unless width > 0 && height > 0 && pixels.size == width * height
        raise Error.new("invalid_value", "A tip image needs width × height gray bytes", path: "tip_image")
      end
    end

    # Bilinear sample at normalized (*u*, *v*) in `0..1`; 0 outside.
    def sample(u : Float64, v : Float64) : Float32
      return 0_f32 unless 0.0 <= u <= 1.0 && 0.0 <= v <= 1.0
      fx = u * width - 0.5
      fy = v * height - 0.5
      x0, y0 = fx.floor.to_i, fy.floor.to_i
      tx, ty = (fx - x0).to_f32, (fy - y0).to_f32
      a = texel(x0, y0) + (texel(x0 + 1, y0) - texel(x0, y0)) * tx
      b = texel(x0, y0 + 1) + (texel(x0 + 1, y0 + 1) - texel(x0, y0 + 1)) * tx
      a + (b - a) * ty
    end

    private def texel(x : Int32, y : Int32) : Float32
      pixels[y.clamp(0, height - 1) * width + x.clamp(0, width - 1)] / 255_f32
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "width", width
        json.field "height", height
        json.field "pixels", Base64.strict_encode(pixels)
      end
    end

    def self.new(pull : JSON::PullParser)
      width = height = 0
      pixels = Bytes.empty
      pull.read_object do |key|
        case key
        when "width"  then width = pull.read_int.to_i
        when "height" then height = pull.read_int.to_i
        when "pixels" then pixels = Base64.decode(pull.read_string)
        else               pull.skip
        end
      end
      new(width, height, pixels)
    end
  end

  # A dab-based brush. Sizes are in pixels; opacity, flow and hardness run
  # 0 to 1. Every field has a default, so `{}` is a valid brush.
  #
  # - `size` is the dab diameter and `spacing` the distance between dabs as
  #   a fraction of the current diameter.
  # - `opacity` caps how much one stroke can cover; `flow` is how much each
  #   dab adds toward that cap, so overlapping dabs build up within a stroke
  #   but never past its opacity.
  # - `*_pressure` and `*_tilt` curves scale size, opacity and flow by the
  #   pen's pressure or tilt (`sqrt(tilt_x² + tilt_y²)`, clamped to 1).
  # - `*_jitter` randomizes each dab from the stroke's seed, so replaying a
  #   stroke reproduces it exactly.
  # - `smoothing` (0 to 1) averages input positions to steady a shaky hand.
  # - `pixel_perfect` paints one hard pixel per step along Bresenham lines
  #   and removes the L-shaped corners that make pixel-art lines look
  #   doubled.
  # - `erase` removes coverage instead of painting.
  class Brush
    include JSON::Serializable

    property size : Float64 = 8.0
    property hardness : Float64 = 0.8
    property spacing : Float64 = 0.1
    property opacity : Float64 = 1.0
    property flow : Float64 = 1.0
    # `"round"`, `"square"` or `"image"` (with `tip_image`).
    property tip : String = "round"
    property tip_image : TipImage? = nil
    # Tip rotation in degrees, and its height over its width.
    property angle : Float64 = 0.0
    property roundness : Float64 = 1.0
    property size_pressure : Curve? = nil
    property opacity_pressure : Curve? = nil
    property flow_pressure : Curve? = nil
    property size_tilt : Curve? = nil
    property opacity_tilt : Curve? = nil
    property flow_tilt : Curve? = nil
    # Turns the tip to face the pen's tilt direction.
    property? angle_follows_tilt : Bool = false
    property size_jitter : Float64 = 0.0
    property opacity_jitter : Float64 = 0.0
    # Offset as a fraction of the diameter.
    property position_jitter : Float64 = 0.0
    # Degrees.
    property angle_jitter : Float64 = 0.0
    property smoothing : Float64 = 0.0
    property? erase : Bool = false
    property blend : BlendMode = BlendMode::Normal
    property? pixel_perfect : Bool = false

    def initialize(@size = 8.0, @hardness = 0.8, @spacing = 0.1, @opacity = 1.0, @flow = 1.0, @erase = false,
                   @pixel_perfect = false)
    end

    # The built-in brushes, by name: `pixel` (1 px, pixel perfect),
    # `pixel_eraser`, `round_hard`, `round_soft`, `airbrush` and `eraser`.
    def self.builtin(name : String) : Brush?
      case name
      when "pixel", "pixel_1" then new(size: 1.0, hardness: 1.0, pixel_perfect: true)
      when "pixel_eraser"     then new(size: 1.0, hardness: 1.0, pixel_perfect: true, erase: true)
      when "round_hard"       then new(size: 12.0, hardness: 1.0)
      when "round_soft"
        brush = new(size: 24.0, hardness: 0.0, flow: 0.5)
        brush.opacity_pressure = Curve.linear
        brush
      when "airbrush"
        brush = new(size: 48.0, hardness: 0.0, flow: 0.08, spacing: 0.05)
        brush.flow_pressure = Curve.linear
        brush
      when "eraser" then new(size: 16.0, hardness: 0.9, erase: true)
      end
    end

    def validate : Nil
      check("size", size, 0.5, 4096.0)
      check("hardness", hardness, 0.0, 1.0)
      check("spacing", spacing, 0.01, 10.0)
      check("opacity", opacity, 0.0, 1.0)
      check("flow", flow, 0.0, 1.0)
      check("roundness", roundness, 0.01, 1.0)
      check("smoothing", smoothing, 0.0, 0.99)
      unless {"round", "square", "image"}.includes?(tip)
        raise Error.new("invalid_value", "Unknown brush tip #{tip.inspect}", path: "brush.tip", expected: "round, square or image", actual: tip)
      end
      raise Error.new("invalid_value", "An image tip needs tip_image", path: "brush.tip_image") if tip == "image" && tip_image.nil?
    end

    private def check(field : String, value : Float64, min : Float64, max : Float64) : Nil
      unless value.finite? && min <= value <= max
        raise Error.new("out_of_range", "Brush #{field} must be in #{min}..#{max}", path: "brush.#{field}", expected: "#{min}..#{max}", actual: value.to_s)
      end
    end
  end

  # One sampled input point: position in image pixels, pen pressure (0 to
  # 1), tilt (-1 to 1 on each axis) and time in milliseconds.
  #
  # In JSON a point is an object (`{"x": 3, "y": 4, "pressure": 0.5}`) or a
  # short array: `[x, y]`, `[x, y, pressure]`.
  struct StrokePoint
    getter x : Float64, y : Float64, pressure : Float64, tilt_x : Float64, tilt_y : Float64, time : Float64

    def initialize(@x : Float64, @y : Float64, @pressure : Float64 = 1.0, @tilt_x : Float64 = 0.0,
                   @tilt_y : Float64 = 0.0, @time : Float64 = 0.0)
    end

    def tilt : Float64
      {::Math.sqrt(tilt_x * tilt_x + tilt_y * tilt_y), 1.0}.min
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "x", x
        json.field "y", y
        json.field "pressure", pressure unless pressure == 1.0
        json.field "tilt_x", tilt_x unless tilt_x == 0.0
        json.field "tilt_y", tilt_y unless tilt_y == 0.0
        json.field "time", time unless time == 0.0
      end
    end

    def self.new(pull : JSON::PullParser)
      if pull.kind.begin_array?
        values = Array(Float64).new(pull)
        raise Error.new("invalid_value", "A point array is [x, y] or [x, y, pressure]", path: "points") unless 2 <= values.size <= 3
        return new(values[0], values[1], values[2]? || 1.0)
      end
      x = y = 0.0
      pressure = 1.0
      tilt_x = tilt_y = time = 0.0
      pull.read_object do |key|
        case key
        when "x"        then x = pull.read_float
        when "y"        then y = pull.read_float
        when "pressure" then pressure = pull.read_float
        when "tilt_x"   then tilt_x = pull.read_float
        when "tilt_y"   then tilt_y = pull.read_float
        when "time"     then time = pull.read_float
        else                 pull.skip
        end
      end
      new(x, y, pressure.clamp(0.0, 1.0), tilt_x.clamp(-1.0, 1.0), tilt_y.clamp(-1.0, 1.0), time)
    end
  end

  # A color to paint with: an `RGBA` or a palette index. In JSON, a color
  # (`"#rrggbbaa"`, `[r, g, b, a]`) or `{"index": n}`.
  struct PaintColor
    # The color; transparent for index colors.
    getter rgba : RGBA = RGBA::TRANSPARENT
    getter index : Int32?

    def initialize(@rgba : RGBA)
    end

    def initialize(*, index : Int32)
      @index = index
    end

    # The color in *palette*'s terms (index colors look their entry up).
    def resolve(palette : Palette?) : RGBA
      if i = index
        (palette || raise Error.new("invalid_value", "An index color needs a palette", path: "color"))[i]
      else
        rgba
      end
    end

    def to_json(json : JSON::Builder) : Nil
      if i = index
        json.object { json.field "index", i }
      else
        rgba.to_json(json)
      end
    end

    def self.new(pull : JSON::PullParser)
      if pull.kind.begin_object?
        index = nil.as(Int32?)
        pull.read_object do |key|
          if key == "index"
            index = pull.read_int.to_i
          else
            pull.skip
          end
        end
        raise Error.new("invalid_value", "An index color is {\"index\": n}", path: "color") unless index
        raise Error.new("out_of_range", "Palette index must be 0..255", path: "color.index") unless 0 <= index <= 255
        new(index: index)
      else
        new(RGBA.new(pull))
      end
    end
  end

  # Renders a stroke into an image incrementally, so live painting and
  # replaying a recorded stroke give identical pixels. The image must be
  # inside an edit (`TiledImage#begin_edit`): pixels are recomputed from
  # the edit's original tiles and a per-stroke coverage buffer, which is
  # how flow builds up to, but never past, the stroke's opacity.
  class StrokeRenderer
    getter image : TiledImage
    getter brush : Brush
    getter color : PaintColor
    getter dabs = 0
    @coverage = {} of Int32 => Slice(Float32)
    @random : SplitMix64
    @smoothed : StrokePoint? = nil
    @last_raw : StrokePoint? = nil
    @to_next = 0.0
    @pixels = [] of Tuple(Int32, Int32)
    @paint : RGBA

    def initialize(@image : TiledImage, @brush : Brush, @color : PaintColor, seed : UInt64 = 0_u64, *,
                   @selection : Selection? = nil, @alpha_locked : Bool = false, @wrap : Bool = false)
      raise Error.new("invalid_state", "Open an edit on the image before stroking it") unless image.editing?
      brush.validate
      @random = SplitMix64.new(seed)
      @paint = color.resolve(image.palette)
    end

    # Feeds the next input point, painting the dabs it reaches.
    def add(point : StrokePoint) : Nil
      @last_raw = point
      if brush.pixel_perfect?
        previous = @smoothed
        @smoothed = point
        if previous
          line(previous, point)
        else
          plot(point.x.floor.to_i, point.y.floor.to_i)
        end
        return
      end
      previous = @smoothed
      unless previous
        @smoothed = point
        dab(point)
        @to_next = step(point)
        return
      end
      target = point
      if brush.smoothing > 0
        k = 1.0 - brush.smoothing
        target = StrokePoint.new(previous.x + (point.x - previous.x) * k, previous.y + (point.y - previous.y) * k,
          previous.pressure + (point.pressure - previous.pressure) * k, point.tilt_x, point.tilt_y, point.time)
      end
      advance(previous, target)
      @smoothed = target
    end

    # Ends the stroke, drawing on to the last input point when smoothing
    # left the brush behind it.
    def finish : Nil
      if (last = @last_raw) && (current = @smoothed) && brush.smoothing > 0 && !brush.pixel_perfect?
        advance(current, last)
        @smoothed = last
      end
    end

    private def advance(from : StrokePoint, to : StrokePoint) : Nil
      dx, dy = to.x - from.x, to.y - from.y
      length = ::Math.sqrt(dx * dx + dy * dy)
      travelled = 0.0
      while length > 0 && @to_next <= length - travelled
        travelled += @to_next
        t = travelled / length
        point = StrokePoint.new(from.x + dx * t, from.y + dy * t,
          from.pressure + (to.pressure - from.pressure) * t,
          from.tilt_x + (to.tilt_x - from.tilt_x) * t, from.tilt_y + (to.tilt_y - from.tilt_y) * t,
          from.time + (to.time - from.time) * t)
        dab(point)
        @to_next = step(point)
      end
      @to_next -= length - travelled
    end

    private def step(point : StrokePoint) : Float64
      {brush.spacing * diameter(point), 0.5}.max
    end

    private def diameter(point : StrokePoint) : Float64
      d = brush.size
      d *= brush.size_pressure.try(&.evaluate(point.pressure)) || 1.0
      d *= brush.size_tilt.try(&.evaluate(point.tilt)) || 1.0
      d
    end

    private def dab(point : StrokePoint) : Nil
      @dabs += 1
      # Always draw five numbers so jitter settings never shift the sequence.
      j_size, j_opacity, j_x, j_y = @random.signed, @random.signed, @random.signed, @random.signed
      j_angle = @random.signed
      d = diameter(point) * (1.0 + brush.size_jitter * j_size)
      return if d < 0.05
      opacity = brush.opacity
      opacity *= brush.opacity_pressure.try(&.evaluate(point.pressure)) || 1.0
      opacity *= brush.opacity_tilt.try(&.evaluate(point.tilt)) || 1.0
      opacity *= (1.0 - brush.opacity_jitter * (j_opacity + 1.0) / 2.0)
      flow = brush.flow
      flow *= brush.flow_pressure.try(&.evaluate(point.pressure)) || 1.0
      flow *= brush.flow_tilt.try(&.evaluate(point.tilt)) || 1.0
      cx = point.x + brush.position_jitter * d * j_x
      cy = point.y + brush.position_jitter * d * j_y
      angle = brush.angle + brush.angle_jitter * j_angle
      if brush.angle_follows_tilt? && (point.tilt_x != 0 || point.tilt_y != 0)
        angle += ::Math.atan2(point.tilt_y, point.tilt_x) * 180.0 / ::Math::PI
      end
      radius = d / 2.0
      reach = radius / {brush.roundness, 1.0}.min
      reach *= ::Math.sqrt(2.0) if brush.tip != "round"
      x0, x1 = (cx - reach - 1).floor.to_i, (cx + reach + 1).ceil.to_i
      y0, y1 = (cy - reach - 1).floor.to_i, (cy + reach + 1).ceil.to_i
      cos, sin = 1.0, 0.0
      unless angle == 0.0
        radians = angle * ::Math::PI / 180.0
        cos, sin = ::Math.cos(radians), ::Math.sin(radians)
      end
      (y0..y1).each do |py|
        (x0..x1).each do |px|
          ox, oy = px + 0.5 - cx, py + 0.5 - cy
          # Into tip space: undo the rotation, then the roundness.
          lx = ox * cos + oy * sin
          ly = (oy * cos - ox * sin) / brush.roundness
          shape = tip_shape(lx, ly, radius)
          next if shape <= 0
          deposit(px, py, opacity.to_f32, (flow * shape).to_f32)
        end
      end
    end

    private def tip_shape(lx : Float64, ly : Float64, radius : Float64) : Float64
      case brush.tip
      when "image"
        tip = brush.tip_image || return 0.0
        tip.sample((lx / radius + 1.0) / 2.0, (ly / radius + 1.0) / 2.0).to_f64
      when "square"
        distance = {lx.abs, ly.abs}.max
        falloff(distance, radius)
      else
        falloff(::Math.sqrt(lx * lx + ly * ly), radius)
      end
    end

    # Hard core out to `hardness`, smoothstep to the rim, with one pixel of
    # antialiasing at the edge.
    private def falloff(distance : Float64, radius : Float64) : Float64
      edge = (radius + 0.5 - distance).clamp(0.0, 1.0)
      return 0.0 if edge <= 0
      d = distance / radius
      hardness = brush.hardness
      core = if d <= hardness
               1.0
             elsif d >= 1.0
               0.0
             else
               t = (d - hardness) / (1.0 - hardness)
               1.0 - t * t * (3.0 - 2.0 * t)
             end
      core = {core, edge}.max if hardness >= 1.0 || radius < 1.5
      core * edge
    end

    # Raises the stroke's coverage at a pixel toward *opacity* by *amount*
    # and recomputes the pixel from its original value.
    private def deposit(px : Int32, py : Int32, opacity : Float32, amount : Float32) : Nil
      x, y = wrap_point(px, py) || return
      amount *= selection_weight(x, y)
      return if amount <= 0
      index = (y // TILE) * image.columns + x // TILE
      cells = @coverage[index] ||= Slice(Float32).new(TILE * TILE)
      cell = (y % TILE) * TILE + x % TILE
      current = cells[cell]
      return if current >= opacity
      current += (opacity - current) * {amount, 1_f32}.min
      cells[cell] = current
      paint(x, y, current)
    end

    private def paint(x : Int32, y : Int32, coverage : Float32) : Nil
      before = image.original(x, y)
      if image.format.indexed8?
        if brush.erase?
          image.set_index(x, y, 0) if coverage >= 0.5_f32
        elsif coverage >= 0.5_f32
          image.set_index(x, y, color.index || image.palette!.nearest(@paint))
        end
        return
      end
      result = if brush.erase?
                 if image.format.gray?
                   v = before.r * (1_f32 - coverage)
                   RGBA.new(v, v, v, 1_f32)
                 else
                   before.with_alpha(before.a * (1_f32 - coverage))
                 end
               else
                 Blend.composite(before, @paint, brush.blend, coverage)
               end
      result = result.with_alpha(before.a) if @alpha_locked && !image.format.gray?
      image[x, y] = result
    end

    # Pixel-perfect line from the previous point to *to*.
    private def line(from : StrokePoint, to : StrokePoint) : Nil
      x0, y0 = from.x.floor.to_i, from.y.floor.to_i
      x1, y1 = to.x.floor.to_i, to.y.floor.to_i
      dx, dy = (x1 - x0).abs, -(y1 - y0).abs
      sx, sy = x0 < x1 ? 1 : -1, y0 < y1 ? 1 : -1
      error = dx + dy
      x, y = x0, y0
      loop do
        plot(x, y) unless x == x0 && y == y0
        break if x == x1 && y == y1
        e2 = 2 * error
        if e2 >= dy
          error += dy
          x += sx
        end
        if e2 <= dx
          error += dx
          y += sy
        end
      end
    end

    private def plot(x : Int32, y : Int32) : Nil
      return if @pixels.last? == {x, y}
      if @pixels.size >= 2
        ax, ay = @pixels[-2]
        bx, by = @pixels[-1]
        # b is an L-shaped corner between a and the new pixel: drop it.
        if (ax - x).abs == 1 && (ay - y).abs == 1 && (bx == ax || by == ay) && (bx == x || by == y)
          restore(bx, by)
          @pixels.pop
        end
      end
      @pixels << {x, y}
      @pixels.shift if @pixels.size > 2
      @dabs += 1
      point = wrap_point(x, y) || return
      return if selection_weight(*point) < 0.5_f32
      index = (point[1] // TILE) * image.columns + point[0] // TILE
      cells = @coverage[index] ||= Slice(Float32).new(TILE * TILE)
      cells[(point[1] % TILE) * TILE + point[0] % TILE] = brush.opacity.to_f32
      if image.format.indexed8? && !brush.erase?
        image.set_index(point[0], point[1], color.index || image.palette!.nearest(@paint))
      else
        paint(point[0], point[1], brush.opacity.to_f32)
      end
    end

    private def restore(x : Int32, y : Int32) : Nil
      point = wrap_point(x, y) || return
      if cells = @coverage[(point[1] // TILE) * image.columns + point[0] // TILE]?
        cells[(point[1] % TILE) * TILE + point[0] % TILE] = 0_f32
      end
      if image.format.indexed8?
        tile = image.original_tile((point[1] // TILE) * image.columns + point[0] // TILE)
        image.set_index(point[0], point[1], tile ? tile.data[Codec.offset(image.format, point[0], point[1])].to_i : 0)
      else
        image[point[0], point[1]] = image.original(point[0], point[1])
      end
    end

    private def wrap_point(x : Int32, y : Int32) : Tuple(Int32, Int32)?
      if @wrap
        {x % image.width, y % image.height}
      elsif image.bounds.contains?(x, y)
        {x, y}
      end
    end

    private def selection_weight(x : Int32, y : Int32) : Float32
      @selection.try(&.weight(x, y)) || 1_f32
    end
  end
end

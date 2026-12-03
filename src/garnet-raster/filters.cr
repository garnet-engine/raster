module Garnet::Raster
  # Image filters run over a region of an image, blended by the selection.
  # Each takes a name and JSON parameters, so operations and plugins can
  # name them:
  #
  # | Name | Parameters (defaults) |
  # | --- | --- |
  # | `blur` | `radius` (2), `wrap` (false) |
  # | `sharpen` | `amount` (1), `radius` (1) |
  # | `levels` | `in_black` (0), `in_white` (1), `gamma` (1), `out_black` (0), `out_white` (1), `channel` (`"rgb"`, or `"r"`, `"g"`, `"b"`, `"a"`) |
  # | `curves` | `rgb`, `r`, `g`, `b`, `a`: `[[x, y], ...]` points, smooth monotone |
  # | `hue_sat` | `hue` degrees (0), `saturation` (0, -1 to 1), `lightness` (0, -1 to 1) |
  # | `invert` | `alpha` (false) |
  # | `posterize` | `levels` (4) |
  # | `reduce_palette` | `palette` (colors; the image's palette by default), `dither` (`"none"`, `"ordered"`, `"floyd_steinberg"`) |
  # | `offset` | `dx`, `dy` (half the region), `wrap` (true) |
  # | `normal_from_height` | `strength` (1), `wrap` (false), `flip_y` (false), `source` (`"luminance"` or `"alpha"`) |
  module Filters
    alias Params = Hash(String, JSON::Any)

    NAMES = %w[blur sharpen levels curves hue_sat invert posterize reduce_palette offset normal_from_height]

    # Applies filter *name* to *region* of *image* (the whole image by
    # default; wrapping filters always read the whole region).
    def self.apply(image : TiledImage, name : String, params : Params = Params.new, region : Rect? = nil,
                   selection : Selection? = nil) : Nil
      area = (region || image.bounds).intersect(image.bounds)
      area = area.intersect(selection.bounds) if selection && selection.active? && !name.in?("offset")
      return if area.empty?
      unless NAMES.includes?(name)
        raise Error.new("invalid_value", "Unknown filter #{name.inspect}", path: "filter", expected: NAMES.join(", "), actual: name)
      end
      wrap = bool(params, "wrap", name == "offset")
      margin = wrap ? 0 : margin_for(name, params)
      source = wrap ? area : area.expand(margin).intersect(image.bounds)
      buffer = image.read_rgba(source)
      case name
      when "blur"
        Kernels.convolve(buffer, source.width, source.height, 4, Kernels.gaussian_weights(number(params, "radius", 2.0, 0.1, 512.0)), wrap)
      when "sharpen"            then sharpen(buffer, source, params)
      when "levels"             then levels(buffer, params)
      when "curves"             then curves(buffer, params)
      when "hue_sat"            then hue_sat(buffer, params)
      when "invert"             then invert(buffer, bool(params, "alpha", false))
      when "posterize"          then posterize(buffer, number(params, "levels", 4.0, 2.0, 256.0).to_i)
      when "reduce_palette"     then reduce_palette(buffer, source, params, image.palette)
      when "offset"             then buffer = offset(buffer, source, params)
      when "normal_from_height" then normal_from_height(buffer, source, params, wrap)
      end
      write_back(image, area, source, buffer, selection)
    end

    private def self.margin_for(name : String, params : Params) : Int32
      case name
      when "blur"               then number(params, "radius", 2.0, 0.1, 512.0).ceil.to_i + 1
      when "sharpen"            then number(params, "radius", 1.0, 0.1, 512.0).ceil.to_i + 1
      when "normal_from_height" then 1
      else                           0
      end
    end

    private def self.write_back(image : TiledImage, area : Rect, source : Rect, buffer : Slice(Float32), selection : Selection?) : Nil
      inner = Slice(Float32).new(area.width * area.height * 4)
      active = selection if selection && selection.active?
      mask = active ? Slice(Float32).new(area.width * area.height) : nil
      area.height.times do |row|
        area.width.times do |column|
          from = ((area.y - source.y + row) * source.width + (area.x - source.x + column)) * 4
          to = (row * area.width + column) * 4
          4.times { |channel| inner[to + channel] = buffer[from + channel] }
          if active && mask
            mask[row * area.width + column] = active.weight(area.x + column, area.y + row)
          end
        end
      end
      image.write_rgba(area, inner, mask)
    end

    private def self.sharpen(buffer : Slice(Float32), source : Rect, params : Params) : Nil
      amount = number(params, "amount", 1.0, 0.0, 10.0).to_f32
      blurred = buffer.dup
      Kernels.convolve(blurred, source.width, source.height, 4, Kernels.gaussian_weights(number(params, "radius", 1.0, 0.1, 512.0)))
      (buffer.size // 4).times do |index|
        3.times do |channel|
          at = index * 4 + channel
          buffer[at] = (buffer[at] + amount * (buffer[at] - blurred[at])).clamp(0_f32, 1_f32)
        end
      end
    end

    private def self.levels(buffer : Slice(Float32), params : Params) : Nil
      in_black = number(params, "in_black", 0.0, 0.0, 1.0)
      in_white = number(params, "in_white", 1.0, 0.0, 1.0)
      gamma = number(params, "gamma", 1.0, 0.01, 10.0)
      out_black = number(params, "out_black", 0.0, 0.0, 1.0)
      out_white = number(params, "out_white", 1.0, 0.0, 1.0)
      span = {in_white - in_black, 1e-6}.max
      channels = channel_list(string(params, "channel", "rgb"))
      table = (0..1023).map do |step|
        t = ((step / 1023.0 - in_black) / span).clamp(0.0, 1.0)
        (out_black + (out_white - out_black) * t ** (1.0 / gamma)).to_f32
      end
      map_channels(buffer, channels) { |value| lookup(table, value) }
    end

    private def self.curves(buffer : Slice(Float32), params : Params) : Nil
      {"rgb" => [0, 1, 2], "r" => [0], "g" => [1], "b" => [2], "a" => [3]}.each do |key, channels|
        next unless points = params[key]?
        curve = Curve.from_json(points.to_json)
        table = smooth_table(curve)
        map_channels(buffer, channels) { |value| lookup(table, value) }
      end
    end

    # A 1024-step table of the monotone cubic (Fritsch-Carlson) through the
    # curve's points.
    private def self.smooth_table(curve : Curve) : Array(Float32)
      xs = curve.points.map(&.[0])
      ys = curve.points.map(&.[1])
      n = xs.size
      return Array.new(1024, ys[0].to_f32) if n == 1
      slopes = (0...n - 1).map { |i| (ys[i + 1] - ys[i]) / {xs[i + 1] - xs[i], 1e-9}.max }
      tangents = Array.new(n, 0.0)
      tangents[0] = slopes[0]
      tangents[n - 1] = slopes[n - 2]
      (1...n - 1).each do |i|
        tangents[i] = slopes[i - 1] * slopes[i] <= 0 ? 0.0 : (slopes[i - 1] + slopes[i]) / 2.0
      end
      (0...n - 1).each do |i|
        next if slopes[i] == 0
        a, b = tangents[i] / slopes[i], tangents[i + 1] / slopes[i]
        s = a * a + b * b
        if s > 9
          t = 3.0 / ::Math.sqrt(s)
          tangents[i], tangents[i + 1] = t * a * slopes[i], t * b * slopes[i]
        end
      end
      (0..1023).map do |step|
        x = step / 1023.0
        value = if x <= xs[0]
                  ys[0]
                elsif x >= xs[n - 1]
                  ys[n - 1]
                else
                  i = (0...n - 1).find! { |k| x <= xs[k + 1] }
                  h = xs[i + 1] - xs[i]
                  t = (x - xs[i]) / h
                  t2, t3 = t * t, t * t * t
                  (2 * t3 - 3 * t2 + 1) * ys[i] + (t3 - 2 * t2 + t) * h * tangents[i] +
                    (-2 * t3 + 3 * t2) * ys[i + 1] + (t3 - t2) * h * tangents[i + 1]
                end
        value.clamp(0.0, 1.0).to_f32
      end
    end

    private def self.hue_sat(buffer : Slice(Float32), params : Params) : Nil
      hue = number(params, "hue", 0.0, -360.0, 360.0) / 360.0
      saturation = number(params, "saturation", 0.0, -1.0, 1.0)
      lightness = number(params, "lightness", 0.0, -1.0, 1.0)
      (buffer.size // 4).times do |index|
        base = index * 4
        h, s, l = rgb_to_hsl(buffer[base].to_f64, buffer[base + 1].to_f64, buffer[base + 2].to_f64)
        h = (h + hue) % 1.0
        s = saturation >= 0 ? s + (1.0 - s) * saturation * (s > 0 ? 1.0 : 0.0) : s * (1.0 + saturation)
        l = lightness >= 0 ? l + (1.0 - l) * lightness : l * (1.0 + lightness)
        r, g, b = hsl_to_rgb(h, s.clamp(0.0, 1.0), l.clamp(0.0, 1.0))
        buffer[base], buffer[base + 1], buffer[base + 2] = r.to_f32, g.to_f32, b.to_f32
      end
    end

    private def self.invert(buffer : Slice(Float32), alpha : Bool) : Nil
      map_channels(buffer, alpha ? [0, 1, 2, 3] : [0, 1, 2]) { |value| 1_f32 - value }
    end

    private def self.posterize(buffer : Slice(Float32), levels : Int32) : Nil
      steps = (levels - 1).to_f32
      map_channels(buffer, [0, 1, 2]) { |value| (value.clamp(0_f32, 1_f32) * steps).round / steps }
    end

    private BAYER = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5]

    private def self.reduce_palette(buffer : Slice(Float32), source : Rect, params : Params, image_palette : Palette?) : Nil
      palette = if colors = params["palette"]?
                  Palette.from_json(colors.to_json)
                else
                  image_palette || raise Error.new("invalid_value", "reduce_palette needs a palette", path: "params.palette")
                end
      dither = string(params, "dither", "none")
      unless dither.in?("none", "ordered", "floyd_steinberg")
        raise Error.new("invalid_value", "Unknown dither #{dither.inspect}", path: "params.dither", expected: "none, ordered or floyd_steinberg", actual: dither)
      end
      width = source.width
      (buffer.size // 4).times do |index|
        base = index * 4
        color = RGBA.new(buffer[base], buffer[base + 1], buffer[base + 2], buffer[base + 3])
        if dither == "ordered"
          x, y = (source.x + index % width) % 4, (source.y + index // width) % 4
          bias = (BAYER[y * 4 + x] + 0.5_f32) / 16_f32 - 0.5_f32
          spread = 1_f32 / {palette.size - 1, 1}.max
          color = RGBA.new(color.r + bias * spread, color.g + bias * spread, color.b + bias * spread, color.a)
        end
        chosen = palette[palette.nearest(color)]
        if dither == "floyd_steinberg"
          errors = {color.r - chosen.r, color.g - chosen.g, color.b - chosen.b}
          x = index % width
          {({1, 0}), ({-1, 1}), ({0, 1}), ({1, 1})}.zip({7_f32, 3_f32, 5_f32, 1_f32}) do |(ox, oy), weight|
            nx = x + ox
            target = index + oy * width + ox
            next unless 0 <= nx < width && target < buffer.size // 4
            3.times { |channel| buffer[target * 4 + channel] += errors[channel] * weight / 16_f32 }
          end
        end
        buffer[base], buffer[base + 1], buffer[base + 2], buffer[base + 3] = chosen.r, chosen.g, chosen.b, chosen.a
      end
    end

    private def self.offset(buffer : Slice(Float32), source : Rect, params : Params) : Slice(Float32)
      dx = number(params, "dx", (source.width // 2).to_f64, -65536.0, 65536.0).to_i
      dy = number(params, "dy", (source.height // 2).to_f64, -65536.0, 65536.0).to_i
      output = Slice(Float32).new(buffer.size)
      source.height.times do |y|
        source.width.times do |x|
          from = (((y - dy) % source.height) * source.width + (x - dx) % source.width) * 4
          4.times { |channel| output[(y * source.width + x) * 4 + channel] = buffer[from + channel] }
        end
      end
      output
    end

    private def self.normal_from_height(buffer : Slice(Float32), source : Rect, params : Params, wrap : Bool) : Nil
      strength = number(params, "strength", 1.0, 0.0, 100.0)
      flip = bool(params, "flip_y", false)
      alpha = string(params, "source", "luminance") == "alpha"
      width, height = source.width, source.height
      heights = Slice(Float64).new(width * height) do |index|
        base = index * 4
        alpha ? buffer[base + 3].to_f64 : RGBA.new(buffer[base], buffer[base + 1], buffer[base + 2]).luminance.to_f64
      end
      at = ->(x : Int32, y : Int32) { heights[Kernels.sample(y, height, wrap) * width + Kernels.sample(x, width, wrap)] }
      height.times do |y|
        width.times do |x|
          # Sobel gradients.
          gx = (at.call(x + 1, y - 1) + 2 * at.call(x + 1, y) + at.call(x + 1, y + 1)) -
               (at.call(x - 1, y - 1) + 2 * at.call(x - 1, y) + at.call(x - 1, y + 1))
          gy = (at.call(x - 1, y + 1) + 2 * at.call(x, y + 1) + at.call(x + 1, y + 1)) -
               (at.call(x - 1, y - 1) + 2 * at.call(x, y - 1) + at.call(x + 1, y - 1))
          # Rows run downward, so +Y up (OpenGL) is the downward gradient;
          # flip_y gives the DirectX convention.
          nx, ny, nz = -gx * strength, (flip ? -gy : gy) * strength, 1.0
          length = ::Math.sqrt(nx * nx + ny * ny + nz * nz)
          base = (y * width + x) * 4
          buffer[base] = (nx / length * 0.5 + 0.5).to_f32
          buffer[base + 1] = (ny / length * 0.5 + 0.5).to_f32
          buffer[base + 2] = (nz / length * 0.5 + 0.5).to_f32
          buffer[base + 3] = 1_f32
        end
      end
    end

    private def self.map_channels(buffer : Slice(Float32), channels : Array(Int32), & : Float32 -> Float32) : Nil
      (buffer.size // 4).times do |index|
        channels.each { |channel| buffer[index * 4 + channel] = yield buffer[index * 4 + channel] }
      end
    end

    private def self.lookup(table : Array(Float32), value : Float32) : Float32
      position = value.clamp(0_f32, 1_f32) * (table.size - 1)
      low = position.floor.to_i
      high = {low + 1, table.size - 1}.min
      table[low] + (table[high] - table[low]) * (position - low)
    end

    private def self.channel_list(name : String) : Array(Int32)
      case name
      when "rgb" then [0, 1, 2]
      when "r"   then [0]
      when "g"   then [1]
      when "b"   then [2]
      when "a"   then [3]
      else
        raise Error.new("invalid_value", "Unknown channel #{name.inspect}", path: "params.channel", expected: "rgb, r, g, b or a", actual: name)
      end
    end

    private def self.rgb_to_hsl(r : Float64, g : Float64, b : Float64) : Tuple(Float64, Float64, Float64)
      max, min = {r, g, b}.max, {r, g, b}.min
      l = (max + min) / 2.0
      return {0.0, 0.0, l} if max == min
      d = max - min
      s = l > 0.5 ? d / (2.0 - max - min) : d / (max + min)
      h = if max == r
            (g - b) / d + (g < b ? 6.0 : 0.0)
          elsif max == g
            (b - r) / d + 2.0
          else
            (r - g) / d + 4.0
          end
      {h / 6.0, s, l}
    end

    private def self.hsl_to_rgb(h : Float64, s : Float64, l : Float64) : Tuple(Float64, Float64, Float64)
      return {l, l, l} if s == 0
      q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
      p = 2.0 * l - q
      {hue_channel(p, q, h + 1.0 / 3.0), hue_channel(p, q, h), hue_channel(p, q, h - 1.0 / 3.0)}
    end

    private def self.hue_channel(p : Float64, q : Float64, t : Float64) : Float64
      t += 1.0 if t < 0
      t -= 1.0 if t > 1
      return p + (q - p) * 6.0 * t if t < 1.0 / 6.0
      return q if t < 0.5
      return p + (q - p) * (2.0 / 3.0 - t) * 6.0 if t < 2.0 / 3.0
      p
    end

    private def self.number(params : Params, key : String, default : Float64, min : Float64, max : Float64) : Float64
      value = params[key]?.try { |any| any.as_f? || any.as_i64?.try(&.to_f64) || raise Error.new("invalid_value", "Filter parameter #{key} must be a number", path: "params.#{key}") } || default
      unless value.finite? && min <= value <= max
        raise Error.new("out_of_range", "Filter parameter #{key} must be in #{min}..#{max}", path: "params.#{key}", expected: "#{min}..#{max}", actual: value.to_s)
      end
      value
    end

    private def self.bool(params : Params, key : String, default : Bool) : Bool
      return default unless value = params[key]?
      flag = value.as_bool?
      raise Error.new("invalid_value", "Filter parameter #{key} must be true or false", path: "params.#{key}") if flag.nil?
      flag
    end

    private def self.string(params : Params, key : String, default : String) : String
      params[key]?.try { |any| any.as_s? || raise Error.new("invalid_value", "Filter parameter #{key} must be a string", path: "params.#{key}") } || default
    end
  end
end

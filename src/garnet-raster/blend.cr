module Garnet::Raster
  # How a layer, dab or fill combines with what is beneath it. The formulas
  # are the W3C Compositing and Blending ones, the same set as
  # `Garnet::Graphics::BlendMode`, so a flattened document matches what a
  # runtime `Drawing` with the same blend modes shows. `Add` is Porter-Duff
  # plus, like `Graphics::BlendMode::Additive`. `Subtract` is
  # `max(0, backdrop - source)`.
  #
  # In JSON a mode is its snake_case name (`"color_dodge"`).
  enum BlendMode
    Normal
    Multiply
    Screen
    Overlay
    Darken
    Lighten
    ColorDodge
    ColorBurn
    HardLight
    SoftLight
    Difference
    Exclusion
    Hue
    Saturation
    Color
    Luminosity
    Add
    Subtract

    def json_name : String
      to_s.underscore
    end

    def self.from_name(name : String) : self
      values.find { |mode| mode.json_name == name } ||
        raise Error.new("invalid_value", "Unknown blend mode #{name.inspect}", expected: values.map(&.json_name).join(", "), actual: name)
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(json_name)
    end

    def self.new(pull : JSON::PullParser)
      from_name(pull.read_string)
    end

    def separable? : Bool
      !(hue? || saturation? || color? || luminosity?)
    end
  end

  # Blend math on straight-alpha `RGBA` values.
  module Blend
    # *source* over *backdrop* with *mode*, the source's alpha scaled by
    # *opacity*. Straight alpha in and out.
    def self.composite(backdrop : RGBA, source : RGBA, mode : BlendMode, opacity : Float32 = 1_f32) : RGBA
      as_ = source.a * opacity
      return backdrop if as_ <= 0_f32
      ab = backdrop.a
      if mode.add?
        ao = {as_ + ab, 1_f32}.min
        return RGBA.new((as_ * source.r + ab * backdrop.r) / ao, (as_ * source.g + ab * backdrop.g) / ao,
          (as_ * source.b + ab * backdrop.b) / ao, ao)
      end
      br, bg, bb = mix(backdrop, source, mode)
      # Cs' = (1 - ab) Cs + ab B(Cb, Cs)
      sr = (1_f32 - ab) * source.r + ab * br
      sg = (1_f32 - ab) * source.g + ab * bg
      sb = (1_f32 - ab) * source.b + ab * bb
      ao = as_ + ab * (1_f32 - as_)
      return RGBA::TRANSPARENT if ao <= 0_f32
      keep = ab * (1_f32 - as_)
      RGBA.new((as_ * sr + keep * backdrop.r) / ao, (as_ * sg + keep * backdrop.g) / ao,
        (as_ * sb + keep * backdrop.b) / ao, ao)
    end

    # The mode's B(Cb, Cs) for each color channel.
    def self.mix(backdrop : RGBA, source : RGBA, mode : BlendMode) : Tuple(Float32, Float32, Float32)
      case mode
      when .hue?
        set_lum(set_sat(source, sat(backdrop)), lum(backdrop))
      when .saturation?
        set_lum(set_sat(backdrop, sat(source)), lum(backdrop))
      when .color?
        set_lum({source.r, source.g, source.b}, lum(backdrop))
      when .luminosity?
        set_lum({backdrop.r, backdrop.g, backdrop.b}, lum(source))
      else
        {separable(backdrop.r, source.r, mode), separable(backdrop.g, source.g, mode), separable(backdrop.b, source.b, mode)}
      end
    end

    # A separable mode's B(Cb, Cs) for one channel.
    def self.separable(cb : Float32, cs : Float32, mode : BlendMode) : Float32
      case mode
      when .multiply? then cb * cs
      when .screen?   then cb + cs - cb * cs
      when .overlay?  then hard_light(cs, cb)
      when .darken?   then {cb, cs}.min
      when .lighten?  then {cb, cs}.max
      when .color_dodge?
        if cb <= 0_f32
          0_f32
        elsif cs >= 1_f32
          1_f32
        else
          {1_f32, cb / (1_f32 - cs)}.min
        end
      when .color_burn?
        if cb >= 1_f32
          1_f32
        elsif cs <= 0_f32
          0_f32
        else
          1_f32 - {1_f32, (1_f32 - cb) / cs}.min
        end
      when .hard_light? then hard_light(cb, cs)
      when .soft_light?
        if cs <= 0.5_f32
          cb - (1_f32 - 2_f32 * cs) * cb * (1_f32 - cb)
        else
          d = cb <= 0.25_f32 ? ((16_f32 * cb - 12_f32) * cb + 4_f32) * cb : ::Math.sqrt(cb).to_f32
          cb + (2_f32 * cs - 1_f32) * (d - cb)
        end
      when .difference? then cb > cs ? cb - cs : cs - cb
      when .exclusion?  then cb + cs - 2_f32 * cb * cs
      when .subtract?   then {cb - cs, 0_f32}.max
      when .add?        then cb + cs
      else                   cs
      end
    end

    private def self.hard_light(cb : Float32, cs : Float32) : Float32
      if cs <= 0.5_f32
        cb * 2_f32 * cs
      else
        s = 2_f32 * cs - 1_f32
        cb + s - cb * s
      end
    end

    private def self.lum(color : RGBA) : Float32
      0.3_f32 * color.r + 0.59_f32 * color.g + 0.11_f32 * color.b
    end

    private def self.lum(c : Tuple(Float32, Float32, Float32)) : Float32
      0.3_f32 * c[0] + 0.59_f32 * c[1] + 0.11_f32 * c[2]
    end

    private def self.sat(color : RGBA) : Float32
      {color.r, color.g, color.b}.max - {color.r, color.g, color.b}.min
    end

    private def self.set_lum(c : Tuple(Float32, Float32, Float32), l : Float32) : Tuple(Float32, Float32, Float32)
      d = l - lum(c)
      clip_color({c[0] + d, c[1] + d, c[2] + d})
    end

    private def self.clip_color(c : Tuple(Float32, Float32, Float32)) : Tuple(Float32, Float32, Float32)
      l = lum(c)
      n = c.min
      x = c.max
      r, g, b = c
      if n < 0_f32
        r, g, b = l + (r - l) * l / (l - n), l + (g - l) * l / (l - n), l + (b - l) * l / (l - n)
      end
      if x > 1_f32
        r, g, b = l + (r - l) * (1_f32 - l) / (x - l), l + (g - l) * (1_f32 - l) / (x - l), l + (b - l) * (1_f32 - l) / (x - l)
      end
      {r, g, b}
    end

    private def self.set_sat(color : RGBA, s : Float32) : Tuple(Float32, Float32, Float32)
      values = StaticArray[color.r, color.g, color.b]
      order = StaticArray[0, 1, 2]
      order.to_slice.sort! { |a, b| values[a] <=> values[b] }
      min, mid, max = order[0], order[1], order[2]
      result = StaticArray(Float32, 3).new(0_f32)
      if values[max] > values[min]
        result[mid] = (values[mid] - values[min]) * s / (values[max] - values[min])
        result[max] = s
      end
      {result[0], result[1], result[2]}
    end
  end
end

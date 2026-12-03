require "json"
require "garnet-color"
require "garnet-graphics"

module Garnet::Raster
  # The side length, in pixels, of every tile.
  TILE = 64

  # How a `TiledImage` stores each pixel.
  #
  # - `RGBA8`: straight-alpha, sRGB-encoded 8-bit channels (4 bytes).
  # - `RGBA16F`: straight-alpha half floats (8 bytes), for HDR art. Channel
  #   values are whatever the art means (usually linear) and may exceed 1.
  # - `Gray8`: one 8-bit value, for selections and masks.
  # - `Gray16`: one 16-bit value, for heightmaps.
  # - `Indexed8`: an 8-bit index into the image's `Palette`.
  enum PixelFormat
    RGBA8
    RGBA16F
    Gray8
    Gray16
    Indexed8

    # Bytes per pixel.
    def bytes_per_pixel : Int32
      case self
      in .rgba8?    then 4
      in .rgba16_f? then 8
      in .gray8?    then 1
      in .gray16?   then 2
      in .indexed8? then 1
      end
    end

    def gray? : Bool
      gray8? || gray16?
    end

    # The name used in JSON (`"rgba8"`, `"rgba16f"`, `"gray8"`, `"gray16"`, `"indexed8"`).
    def to_s(io : IO) : Nil
      io << json_name
    end

    def json_name : String
      case self
      in .rgba8?    then "rgba8"
      in .rgba16_f? then "rgba16f"
      in .gray8?    then "gray8"
      in .gray16?   then "gray16"
      in .indexed8? then "indexed8"
      end
    end

    def self.from_name(name : String) : self
      values.find { |format| format.json_name == name } ||
        raise Error.new("invalid_value", "Unknown pixel format #{name.inspect}", expected: "rgba8, rgba16f, gray8, gray16 or indexed8", actual: name)
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(json_name)
    end

    def self.new(pull : JSON::PullParser)
      from_name(pull.read_string)
    end
  end

  # A straight-alpha color whose channels hold the image's stored values
  # scaled to `0..1` (sRGB-encoded for 8-bit art, as in any paint program).
  # Gray pixels read as `{v, v, v, 1}`.
  #
  # In JSON a color is `"#rrggbb"`, `"#rrggbbaa"` or `[r, g, b, a]` floats.
  struct RGBA
    getter r : Float32, g : Float32, b : Float32, a : Float32

    def initialize(@r : Float32, @g : Float32, @b : Float32, @a : Float32 = 1_f32)
    end

    def self.new(r : Number, g : Number, b : Number, a : Number = 1)
      new(r.to_f32, g.to_f32, b.to_f32, a.to_f32)
    end

    TRANSPARENT = new(0_f32, 0_f32, 0_f32, 0_f32)
    BLACK       = new(0_f32, 0_f32, 0_f32, 1_f32)
    WHITE       = new(1_f32, 1_f32, 1_f32, 1_f32)

    # From 0–255 channels.
    def self.bytes(r : Int, g : Int, b : Int, a : Int = 255) : self
      new(r / 255_f32, g / 255_f32, b / 255_f32, a / 255_f32)
    end

    # Parses `#rgb`, `#rrggbb` or `#rrggbbaa`.
    def self.hex(text : String) : self
      digits = text.lchop('#')
      digits = digits.chars.map { |char| "#{char}#{char}" }.join if digits.size == 3
      unless (digits.size == 6 || digits.size == 8) && digits.each_char.all?(&.hex?)
        raise Error.new("invalid_value", "Invalid hex color #{text.inspect}", expected: "#rrggbb or #rrggbbaa", actual: text)
      end
      digits += "ff" if digits.size == 6
      bytes(digits[0, 2].to_i(16), digits[2, 2].to_i(16), digits[4, 2].to_i(16), digits[6, 2].to_i(16))
    end

    # From a linear `Garnet::Color`, encoding RGB to sRGB.
    def self.from_color(color : Garnet::Color) : self
      new(Garnet::Color.linear_to_srgb(color.red), Garnet::Color.linear_to_srgb(color.green),
        Garnet::Color.linear_to_srgb(color.blue), color.alpha)
    end

    # As a linear `Garnet::Color`, decoding sRGB channels.
    def to_color : Garnet::Color
      Garnet::Color.new(Garnet::Color.srgb_to_linear(r.clamp(0_f32, 1_f32)), Garnet::Color.srgb_to_linear(g.clamp(0_f32, 1_f32)),
        Garnet::Color.srgb_to_linear(b.clamp(0_f32, 1_f32)), a)
    end

    def to_hex : String
      String.build do |io|
        io << '#'
        {r, g, b, a}.each { |channel| io << Raster.to_byte(channel).to_s(16).rjust(2, '0') }
      end
    end

    # Rec. 709 luma of the stored channels.
    def luminance : Float32
      0.2126_f32 * r + 0.7152_f32 * g + 0.0722_f32 * b
    end

    def with_alpha(alpha : Number) : self
      RGBA.new(r, g, b, alpha.to_f32)
    end

    def ==(other : RGBA) : Bool
      r == other.r && g == other.g && b == other.b && a == other.a
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(to_hex)
    end

    def self.new(pull : JSON::PullParser)
      case pull.kind
      when .string?
        hex(pull.read_string)
      when .begin_array?
        values = [] of Float32
        pull.read_array { values << pull.read_float.to_f32 }
        unless 3 <= values.size <= 4
          raise Error.new("invalid_value", "A color array holds 3 or 4 numbers", expected: "[r, g, b, a]", actual: values.to_s)
        end
        new(values[0], values[1], values[2], values[3]? || 1_f32)
      else
        raise Error.new("invalid_value", "Invalid color", expected: "\"#rrggbbaa\" or [r, g, b, a]", actual: pull.kind.to_s)
      end
    end
  end

  # :nodoc:
  def self.to_byte(value : Float32) : UInt8
    (value.clamp(0_f32, 1_f32) * 255_f32 + 0.5_f32).to_i.to_u8
  end

  # :nodoc:
  def self.to_u16(value : Float32) : UInt16
    (value.clamp(0_f32, 1_f32) * 65535_f32 + 0.5_f32).to_i.to_u16
  end

  # Up to 256 colors for `PixelFormat::Indexed8` images.
  class Palette
    getter colors : Array(RGBA)

    def initialize(colors : Enumerable(RGBA))
      @colors = colors.to_a
      unless 1 <= @colors.size <= 256
        raise Error.new("out_of_range", "A palette holds 1 to 256 colors", expected: "1..256", actual: @colors.size.to_s)
      end
    end

    def size : Int32
      @colors.size
    end

    def [](index : Int) : RGBA
      @colors[index]? || RGBA::TRANSPARENT
    end

    # The index of the color nearest *color* (squared distance over RGBA,
    # ties to the lowest index), for converting art to the palette.
    def nearest(color : RGBA) : Int32
      best = 0
      best_distance = Float32::MAX
      @colors.each_with_index do |entry, index|
        dr, dg, db, da = entry.r - color.r, entry.g - color.g, entry.b - color.b, entry.a - color.a
        distance = dr * dr + dg * dg + db * db + da * da
        if distance < best_distance
          best_distance = distance
          best = index
        end
      end
      best
    end

    def ==(other : Palette) : Bool
      colors == other.colors
    end

    def to_json(json : JSON::Builder) : Nil
      @colors.to_json(json)
    end

    def self.new(pull : JSON::PullParser)
      new(Array(RGBA).new(pull))
    end
  end
end

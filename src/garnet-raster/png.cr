require "compress/zlib"
require "digest/crc32"

module Garnet::Raster
  # A small PNG codec, so documents save and load without native libraries.
  #
  # `encode` writes 8-bit gray, 16-bit gray, 8-bit RGBA and 8-bit palette
  # images. `decode` reads every standard PNG: all color types and bit
  # depths, `tRNS` transparency and Adam7 interlacing. Decoded pixels come
  # back as `Gray8`, `Gray16`, `Indexed8` (with the palette) or `RGBA8`,
  # whichever keeps the file's information (16-bit color is reduced to 8).
  module PNG
    SIGNATURE = Bytes[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    # Pixels of a decoded PNG. 16-bit gray samples are little-endian.
    record Decoded, width : Int32, height : Int32, format : PixelFormat, pixels : Bytes, palette : Palette?

    private ADAM7 = [{0, 0, 8, 8}, {4, 0, 8, 8}, {0, 4, 4, 8}, {2, 0, 4, 4}, {0, 2, 2, 4}, {1, 0, 2, 2}, {0, 1, 1, 2}]

    def self.match?(bytes : Bytes) : Bool
      bytes.size >= 8 && bytes[0, 8] == SIGNATURE
    end

    # Encodes top-down *pixels* in *format* (16-bit gray little-endian).
    # Indexed images need *palette*. RGBA16F is not representable in PNG.
    def self.encode(width : Int32, height : Int32, format : PixelFormat, pixels : Bytes, palette : Palette? = nil) : Bytes
      color_type, depth, channels = case format
                                    in .gray8?    then {0, 8, 1}
                                    in .gray16?   then {0, 16, 2}
                                    in .rgba8?    then {6, 8, 4}
                                    in .indexed8? then {3, 8, 1}
                                    in .rgba16_f?
                                      raise Error.new("invalid_value", "PNG cannot hold half-float pixels")
                                    end
      row = width * channels
      raise ArgumentError.new("PNG pixel buffer has the wrong size") unless pixels.size == row * height
      io = IO::Memory.new
      io.write(SIGNATURE)
      header = IO::Memory.new
      header.write_bytes(width.to_u32, IO::ByteFormat::BigEndian)
      header.write_bytes(height.to_u32, IO::ByteFormat::BigEndian)
      header.write_byte(depth.to_u8)
      header.write_byte(color_type.to_u8)
      header.write(Bytes[0, 0, 0])
      chunk(io, "IHDR", header.to_slice)
      if format.indexed8?
        colors = (palette || raise Error.new("invalid_value", "An indexed PNG needs a palette")).colors
        plte = Bytes.new(colors.size * 3)
        trns = Bytes.new(colors.size)
        colors.each_with_index do |color, index|
          plte[index * 3] = Raster.to_byte(color.r)
          plte[index * 3 + 1] = Raster.to_byte(color.g)
          plte[index * 3 + 2] = Raster.to_byte(color.b)
          trns[index] = Raster.to_byte(color.a)
        end
        chunk(io, "PLTE", plte)
        last = (colors.size - 1).downto(0).find { |index| trns[index] != 255 }
        chunk(io, "tRNS", trns[0, last + 1]) if last
      end
      raw = IO::Memory.new
      bpp = {channels, 1}.max
      previous = Bytes.new(row)
      line = Bytes.new(row)
      height.times do |y|
        line.copy_from(pixels[y * row, row])
        if format.gray16?
          # PNG samples are big-endian.
          (0...row).step(2) { |index| line[index], line[index + 1] = line[index + 1], line[index] }
        end
        filter, filtered = best_filter(line, previous, bpp)
        raw.write_byte(filter.to_u8)
        raw.write(filtered)
        previous, line = line, previous
      end
      compressed = IO::Memory.new
      Compress::Zlib::Writer.open(compressed, &.write(raw.to_slice))
      chunk(io, "IDAT", compressed.to_slice)
      chunk(io, "IEND", Bytes.empty)
      io.to_slice
    end

    def self.decode(bytes : Bytes) : Decoded
      raise Error.new("invalid_file", "Not a PNG file") unless match?(bytes)
      position = 8
      width = height = depth = color_type = interlace = 0
      plte = nil.as(Bytes?)
      trns = nil.as(Bytes?)
      data = IO::Memory.new
      seen_header = false
      while position + 8 <= bytes.size
        length = IO::ByteFormat::BigEndian.decode(UInt32, bytes[position, 4]).to_i64
        type = String.new(bytes[position + 4, 4])
        raise Error.new("invalid_file", "Truncated PNG chunk #{type}") if position + 12 + length > bytes.size
        body = bytes[position + 8, length]
        crc = IO::ByteFormat::BigEndian.decode(UInt32, bytes[position + 8 + length, 4])
        unless crc32(bytes[position + 4, 4], body) == crc
          raise Error.new("invalid_file", "Corrupt PNG chunk #{type}")
        end
        position += 12 + length
        case type
        when "IHDR"
          width = IO::ByteFormat::BigEndian.decode(UInt32, body[0, 4]).to_i
          height = IO::ByteFormat::BigEndian.decode(UInt32, body[4, 4]).to_i
          depth, color_type, interlace = body[8].to_i, body[9].to_i, body[12].to_i
          seen_header = true
        when "PLTE" then plte = body
        when "tRNS" then trns = body
        when "IDAT" then data.write(body)
        when "IEND" then break
        end
      end
      unless seen_header && width > 0 && height > 0 && width <= 65536 && height <= 65536
        raise Error.new("invalid_file", "PNG has no valid header")
      end
      channels = {0 => 1, 2 => 3, 3 => 1, 4 => 2, 6 => 4}[color_type]? || raise Error.new("invalid_file", "Unknown PNG color type #{color_type}")
      unless [1, 2, 4, 8, 16].includes?(depth) && (color_type == 0 || (color_type == 3 && depth <= 8) || depth >= 8)
        raise Error.new("invalid_file", "Invalid PNG bit depth #{depth} for color type #{color_type}")
      end
      raw = begin
        Compress::Zlib::Reader.open(IO::Memory.new(data.to_slice), &.getb_to_end)
      rescue error : Compress::Zlib::Error | Compress::Deflate::Error
        raise Error.new("invalid_file", "Corrupt PNG image data: #{error.message}")
      end
      samples = Array(UInt16).new(width * height * channels, 0_u16)
      offset = 0
      passes = interlace == 1 ? ADAM7 : [{0, 0, 1, 1}]
      passes.each do |x0, y0, dx, dy|
        pass_width = (width - x0 + dx - 1) // dx
        pass_height = (height - y0 + dy - 1) // dy
        next if pass_width <= 0 || pass_height <= 0
        row_bytes = (pass_width * channels * depth + 7) // 8
        bpp = {(channels * depth) // 8, 1}.max
        previous = Bytes.new(row_bytes)
        pass_height.times do |py|
          raise Error.new("invalid_file", "Truncated PNG image data") if offset + 1 + row_bytes > raw.size
          filter = raw[offset]
          line = raw[offset + 1, row_bytes].dup
          offset += 1 + row_bytes
          unfilter(filter, line, previous, bpp)
          y = y0 + py * dy
          (pass_width * channels).times do |index|
            sample = case depth
                     when 16 then (line[index * 2].to_u16 << 8) | line[index * 2 + 1]
                     when  8 then line[index].to_u16
                     else
                       bit = index * depth
                       ((line[bit // 8] >> (8 - depth - bit % 8)) & ((1 << depth) - 1)).to_u16
                     end
            x = x0 + (index // channels) * dx
            samples[(y * width + x) * channels + index % channels] = sample
          end
          previous = line
        end
      end
      build(width, height, color_type, depth, channels, samples, plte, trns)
    end

    private def self.build(width, height, color_type, depth, channels, samples, plte, trns) : Decoded
      count = width * height
      max = ((1 << depth) - 1).to_f32
      if color_type == 3
        table = plte || raise Error.new("invalid_file", "Palette PNG without PLTE")
        colors = (0...table.size // 3).map do |index|
          RGBA.bytes(table[index * 3], table[index * 3 + 1], table[index * 3 + 2], trns.try { |alpha| alpha[index]? } || 255_u8)
        end
        pixels = Bytes.new(count) { |index| samples[index].to_u8 }
        return Decoded.new(width, height, PixelFormat::Indexed8, pixels, Palette.new(colors))
      end
      if color_type == 0 && trns.nil?
        if depth == 16
          pixels = Bytes.new(count * 2)
          count.times do |index|
            pixels[index * 2] = (samples[index] & 0xff).to_u8
            pixels[index * 2 + 1] = (samples[index] >> 8).to_u8
          end
          return Decoded.new(width, height, PixelFormat::Gray16, pixels, nil)
        end
        pixels = Bytes.new(count) { |index| (samples[index] / max * 255_f32 + 0.5_f32).to_i.to_u8 }
        return Decoded.new(width, height, PixelFormat::Gray8, pixels, nil)
      end
      key = trns.try do |t|
        color_type == 0 && t.size >= 2 ? [(t[0].to_u16 << 8) | t[1]] : (color_type == 2 && t.size >= 6 ? (0..2).map { |i| (t[i * 2].to_u16 << 8) | t[i * 2 + 1] } : nil)
      end
      pixels = Bytes.new(count * 4)
      count.times do |index|
        base = index * channels
        scale = ->(value : UInt16) { (value / max * 255_f32 + 0.5_f32).to_i.to_u8 }
        r, g, b, a = case color_type
                     when 0 then {samples[base], samples[base], samples[base], nil}
                     when 2 then {samples[base], samples[base + 1], samples[base + 2], nil}
                     when 4 then {samples[base], samples[base], samples[base], samples[base + 1]}
                     else        {samples[base], samples[base + 1], samples[base + 2], samples[base + 3]}
                     end
        alpha = if a
                  scale.call(a)
                elsif (k = key) && (color_type == 0 ? samples[base] == k[0] : samples[base, 3] == k)
                  0_u8
                else
                  255_u8
                end
        pixels[index * 4] = scale.call(r)
        pixels[index * 4 + 1] = scale.call(g)
        pixels[index * 4 + 2] = scale.call(b)
        pixels[index * 4 + 3] = alpha
      end
      Decoded.new(width, height, PixelFormat::RGBA8, pixels, nil)
    end

    private def self.chunk(io : IO, type : String, body : Bytes) : Nil
      io.write_bytes(body.size.to_u32, IO::ByteFormat::BigEndian)
      io.write(type.to_slice)
      io.write(body)
      io.write_bytes(crc32(type.to_slice, body), IO::ByteFormat::BigEndian)
    end

    # zlib treats an empty (null) buffer as a request for the initial
    # value, so empty bodies are skipped.
    private def self.crc32(type : Bytes, body : Bytes) : UInt32
      crc = Digest::CRC32.update(type, Digest::CRC32.initial)
      body.empty? ? crc : Digest::CRC32.update(body, crc)
    end

    # The filter whose output has the smallest sum of absolute signed bytes
    # (the usual heuristic), and that output.
    private def self.best_filter(line : Bytes, previous : Bytes, bpp : Int32) : Tuple(Int32, Bytes)
      best = 0
      best_output = line.dup
      best_score = Int64::MAX
      5.times do |filter|
        output = Bytes.new(line.size)
        score = 0_i64
        line.size.times do |index|
          a = index >= bpp ? line[index - bpp].to_i : 0
          b = previous[index].to_i
          c = index >= bpp ? previous[index - bpp].to_i : 0
          predicted = case filter
                      when 1 then a
                      when 2 then b
                      when 3 then (a + b) // 2
                      when 4 then paeth(a, b, c)
                      else        0
                      end
          value = ((line[index].to_i - predicted) & 0xff).to_u8
          output[index] = value
          score += value < 128 ? value : 256 - value.to_i
        end
        if score < best_score
          best, best_output, best_score = filter, output, score
        end
      end
      {best, best_output}
    end

    private def self.unfilter(filter : UInt8, line : Bytes, previous : Bytes, bpp : Int32) : Nil
      line.size.times do |index|
        a = index >= bpp ? line[index - bpp].to_i : 0
        b = previous[index].to_i
        c = index >= bpp ? previous[index - bpp].to_i : 0
        predicted = case filter
                    when 0 then 0
                    when 1 then a
                    when 2 then b
                    when 3 then (a + b) // 2
                    when 4 then paeth(a, b, c)
                    else        raise Error.new("invalid_file", "Unknown PNG filter #{filter}")
                    end
        line[index] = ((line[index].to_i + predicted) & 0xff).to_u8
      end
    end

    private def self.paeth(a : Int32, b : Int32, c : Int32) : Int32
      p = a + b - c
      pa, pb, pc = (p - a).abs, (p - b).abs, (p - c).abs
      if pa <= pb && pa <= pc
        a
      elsif pb <= pc
        b
      else
        c
      end
    end
  end
end

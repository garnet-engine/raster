require "compress/zlib"

module Garnet::Raster
  # Writes half-float RGBA images as single-part scanline OpenEXR with ZIP
  # compression, which `Garnet::Graphics::OpenEXR` (and any EXR tool) reads.
  module EXR
    private LE    = IO::ByteFormat::LittleEndian
    private LINES = 16

    # *halves* holds top-down RGBA half floats (little-endian, 8 bytes per pixel).
    def self.encode(width : Int32, height : Int32, halves : Bytes) : Bytes
      raise ArgumentError.new("EXR pixel buffer has the wrong size") unless halves.size == width * height * 8
      io = IO::Memory.new
      io.write(Graphics::OpenEXR::MAGIC)
      io.write_bytes(2_u32, LE) # version 2, scanline, single part
      channels = IO::Memory.new
      "ABGR".each_char do |name|
        channels << name << '\0'
        channels.write_bytes(1_i32, LE) # HALF
        channels.write_bytes(0_u32, LE) # pLinear + reserved
        channels.write_bytes(1_i32, LE)
        channels.write_bytes(1_i32, LE)
      end
      channels.write_byte(0_u8)
      attribute(io, "channels", "chlist", channels.to_slice)
      attribute(io, "compression", "compression", Bytes[3])
      window = IO::Memory.new
      {0, 0, width - 1, height - 1}.each { |value| window.write_bytes(value.to_i32, LE) }
      attribute(io, "dataWindow", "box2i", window.to_slice)
      attribute(io, "displayWindow", "box2i", window.to_slice)
      attribute(io, "lineOrder", "lineOrder", Bytes[0])
      attribute(io, "pixelAspectRatio", "float", float_bytes(1_f32))
      attribute(io, "screenWindowCenter", "v2f", Bytes.new(8))
      attribute(io, "screenWindowWidth", "float", float_bytes(1_f32))
      io.write_byte(0_u8)
      chunks = (height + LINES - 1) // LINES
      table = io.pos
      chunks.times { io.write_bytes(0_u64, LE) }
      offsets = [] of UInt64
      chunks.times do |chunk|
        y0 = chunk * LINES
        count = {LINES, height - y0}.min
        raw = IO::Memory.new(count * width * 8)
        count.times do |line|
          y = y0 + line
          # Channels in A, B, G, R order; each a row of halves.
          {3, 2, 1, 0}.each do |channel|
            width.times do |x|
              base = (y * width + x) * 8 + channel * 2
              raw.write(halves[base, 2])
            end
          end
        end
        data = compress(raw.to_slice)
        offsets << io.pos.to_u64
        io.write_bytes(y0.to_i32, LE)
        io.write_bytes(data.size.to_i32, LE)
        io.write(data)
      end
      bytes = io.to_slice
      offsets.each_with_index { |offset, index| LE.encode(offset, bytes[table + index * 8, 8]) }
      bytes
    end

    private def self.compress(raw : Bytes) : Bytes
      shuffled = Bytes.new(raw.size)
      half = (raw.size + 1) // 2
      raw.each_with_index do |byte, index|
        shuffled[index.even? ? index // 2 : half + index // 2] = byte
      end
      previous = shuffled[0]? || 0_u8
      (1...shuffled.size).each do |index|
        current = shuffled[index]
        shuffled[index] = ((current.to_i - previous.to_i + 128 + 256) & 0xff).to_u8
        previous = current
      end
      io = IO::Memory.new
      Compress::Zlib::Writer.open(io, &.write(shuffled))
      io.size < raw.size ? io.to_slice : raw
    end

    private def self.attribute(io : IO, name : String, type : String, value : Bytes) : Nil
      io << name << '\0' << type << '\0'
      io.write_bytes(value.size.to_i32, LE)
      io.write(value)
    end

    private def self.float_bytes(value : Float32) : Bytes
      bytes = Bytes.new(4)
      LE.encode(value, bytes)
      bytes
    end
  end
end

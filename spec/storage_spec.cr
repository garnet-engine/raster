require "./spec_helper"

# Builds a PNG by hand (filter 0 rows) to exercise decoder paths the
# encoder never writes: low bit depths, RGB, 16-bit color, tRNS, Adam7.
private def handmade_png(width : Int32, height : Int32, color_type : Int32, depth : Int32, interlace : Bool,
                         extra = {} of String => Bytes, &sample : Int32, Int32 -> Array(Int32)) : Bytes
  raw = IO::Memory.new
  passes = interlace ? [{0, 0, 8, 8}, {4, 0, 8, 8}, {0, 4, 4, 8}, {2, 0, 4, 4}, {0, 2, 2, 4}, {1, 0, 2, 2}, {0, 1, 1, 2}] : [{0, 0, 1, 1}]
  passes.each do |x0, y0, dx, dy|
    xs = (x0...width).step(dx).to_a
    ys = (y0...height).step(dy).to_a
    next if xs.empty? || ys.empty?
    ys.each do |y|
      raw.write_byte(0_u8)
      bits = [] of Int32
      xs.each { |x| sample.call(x, y).each { |value| bits << value } }
      if depth >= 8
        bits.each do |value|
          raw.write_byte((value >> 8).to_u8) if depth == 16
          raw.write_byte((value & 0xff).to_u8)
        end
      else
        bits.each_slice(8 // depth) do |group|
          byte = 0
          group.each_with_index { |value, i| byte |= value << (8 - depth * (i + 1)) }
          raw.write_byte(byte.to_u8)
        end
      end
    end
  end
  io = IO::Memory.new
  io.write(R::PNG::SIGNATURE)
  chunk = ->(type : String, body : Bytes) do
    io.write_bytes(body.size.to_u32, IO::ByteFormat::BigEndian)
    io.write(type.to_slice)
    io.write(body)
    crc = Digest::CRC32.update(type.to_slice, Digest::CRC32.initial)
    crc = Digest::CRC32.update(body, crc) unless body.empty?
    io.write_bytes(crc, IO::ByteFormat::BigEndian)
  end
  header = IO::Memory.new
  header.write_bytes(width.to_u32, IO::ByteFormat::BigEndian)
  header.write_bytes(height.to_u32, IO::ByteFormat::BigEndian)
  header.write(Bytes[depth.to_u8, color_type.to_u8, 0, 0, interlace ? 1_u8 : 0_u8])
  chunk.call("IHDR", header.to_slice)
  extra.each { |type, body| chunk.call(type, body) }
  compressed = IO::Memory.new
  Compress::Zlib::Writer.open(compressed, &.write(raw.to_slice))
  chunk.call("IDAT", compressed.to_slice)
  chunk.call("IEND", Bytes.empty)
  io.to_slice
end

describe R::PNG do
  it "round-trips every format it writes" do
    palette = R::Palette.new([R::RGBA::TRANSPARENT, red, R::RGBA.hex("#11223380")])
    {
      R::PixelFormat::Gray8    => Bytes.new(7 * 5) { |i| (i * 7 % 256).to_u8 },
      R::PixelFormat::Gray16   => Bytes.new(7 * 5 * 2) { |i| (i * 13 % 256).to_u8 },
      R::PixelFormat::RGBA8    => Bytes.new(7 * 5 * 4) { |i| (i * 3 % 256).to_u8 },
      R::PixelFormat::Indexed8 => Bytes.new(7 * 5) { |i| (i % 3).to_u8 },
    }.each do |format, pixels|
      decoded = R::PNG.decode(R::PNG.encode(7, 5, format, pixels, palette))
      decoded.format.should eq(format)
      decoded.pixels.should eq(pixels)
      decoded.palette.should eq(palette) if format.indexed8?
    end
    expect_raises(R::Error, /half-float/) { R::PNG.encode(1, 1, R::PixelFormat::RGBA16F, Bytes.new(8)) }
  end

  it "decodes low bit depths, RGB, 16-bit color, transparency keys and Adam7" do
    gray2 = R::PNG.decode(handmade_png(5, 3, 0, 2, false) { |x, _| [x % 4] })
    gray2.format.should eq(R::PixelFormat::Gray8)
    gray2.pixels[0, 5].should eq(Bytes[0, 85, 170, 255, 0])

    rgb = R::PNG.decode(handmade_png(2, 1, 2, 8, false, {"tRNS" => Bytes[0, 10, 0, 20, 0, 30]}) { |x, _| x == 0 ? [10, 20, 30] : [1, 2, 3] })
    rgb.format.should eq(R::PixelFormat::RGBA8)
    rgb.pixels.should eq(Bytes[10, 20, 30, 0, 1, 2, 3, 255])

    deep = R::PNG.decode(handmade_png(1, 1, 6, 16, false) { [65535, 32896, 0, 65535] })
    deep.pixels.should eq(Bytes[255, 128, 0, 255])

    gray_alpha = R::PNG.decode(handmade_png(1, 1, 4, 8, false) { [200, 100] })
    gray_alpha.pixels.should eq(Bytes[200, 200, 200, 100])

    indexed = R::PNG.decode(handmade_png(3, 1, 3, 4, false, {"PLTE" => Bytes[255, 0, 0, 0, 255, 0, 0, 0, 255], "tRNS" => Bytes[128]}) { |x, _| [x] })
    indexed.format.should eq(R::PixelFormat::Indexed8)
    indexed.pixels.should eq(Bytes[0, 1, 2])
    indexed.palette.not_nil![0].a.should be_close(128 / 255.0, 1e-6)

    interlaced = R::PNG.decode(handmade_png(11, 9, 6, 8, true) { |x, y| [x * 20, y * 25, x + y, 255] })
    9.times do |y|
      11.times do |x|
        base = (y * 11 + x) * 4
        interlaced.pixels[base, 4].should eq(Bytes[x * 20, y * 25, x + y, 255])
      end
    end
  end

  it "rejects corrupt files" do
    bytes = R::PNG.encode(2, 2, R::PixelFormat::Gray8, Bytes.new(4))
    expect_raises(R::Error, /Not a PNG/) { R::PNG.decode(Bytes[1, 2, 3]) }
    broken = bytes.dup
    broken[20] ^= 0xff_u8
    expect_raises(R::Error, /Corrupt PNG chunk/) { R::PNG.decode(broken) }
    expect_raises(R::Error, /Truncated/) { R::PNG.decode(bytes[0, 30]) }
  end
end

describe R::EXR do
  it "writes half floats that Graphics::OpenEXR reads back exactly" do
    image = R::TiledImage.new(20, 18, R::PixelFormat::RGBA16F)
    20.times { |x| 18.times { |y| image[x, y] = R::RGBA.new(x * 0.5, y * -0.25, 3.0, 1.0) } }
    data = Garnet::Graphics::OpenEXR.read(IO::Memory.new(R::Storage.encode(image)))
    data.width.should eq(20)
    data.height.should eq(18)
    loaded = R::TiledImage.new(20, 18, R::PixelFormat::RGBA16F)
    R::Storage.blit(loaded, R::Storage.encode(image))
    loaded.checksum.should eq(image.checksum)
  end
end

describe R::Storage do
  it "saves and loads layers, groups, masks and formats exactly" do
    temp_dir do |dir|
      path = File.join(dir, "hero.paint.json")
      document = R::Document.new(150, 90)
      document.apply(ops(R::AddLayer.new("ink"), R::AddLayer.new("g", kind: "group", blend: R::BlendMode::Multiply, opacity: 0.75_f32),
        R::Stroke.new("ink", R::BrushRef.new("round_soft"), R::PaintColor.new(red), line_points(10, 10, 140, 80)),
        R::FillRect.new("ink", R::Rect.new(0, 0, 30, 30), R::PaintColor.new(R::RGBA::BLACK), target: "mask")))
      document.apply(ops(R::AddLayer.new("height", format: R::PixelFormat::Gray16, parent: "g"),
        R::AddLayer.new("hdr", format: R::PixelFormat::RGBA16F, parent: "g"),
        R::AddLayer.new("empty", parent: "g"),
        R::SetLayer.new("ink", alpha_locked: true, locked: true, visible: false)))
      height = document.pixel_layer("height").image
      height.set_value(70, 70, 0.123_f32)
      document.pixel_layer("hdr").image[100, 5] = R::RGBA.new(6.5, 0.5, 0.0, 1.0)
      document.save(path)

      side = File.join(dir, "hero.paint")
      files = Dir.children(side).sort
      files.size.should eq(4)
      files.count(&.ends_with?(".exr")).should eq(1)
      files.none?(&.includes?(".tmp-")).should be_true

      loaded = R::Document.load(path)
      loaded.root.children.map(&.id).should eq(["ink", "g"])
      ink = loaded.pixel_layer("ink")
      ink.image.checksum.should eq(document.pixel_layer("ink").image.checksum)
      ink.mask.not_nil!.checksum.should eq(document.pixel_layer("ink").mask.not_nil!.checksum)
      ink.alpha_locked?.should be_true
      ink.locked?.should be_true
      ink.visible?.should be_false
      group = loaded.layer("g")
      group.blend.should eq(R::BlendMode::Multiply)
      group.opacity.should eq(0.75_f32)
      loaded.pixel_layer("height").image.checksum.should eq(height.checksum)
      loaded.pixel_layer("hdr").image[100, 5].r.should eq(6.5_f32)
      loaded.pixel_layer("empty").image.tile_count.should eq(0)
      loaded.composite.should eq(document.composite)
      loaded.validate
    end
  end

  it "round-trips indexed documents with their palette" do
    temp_dir do |dir|
      path = File.join(dir, "sprite.json")
      palette = R::Palette.new([R::RGBA::TRANSPARENT, red, R::RGBA.hex("#00ff0080")])
      document = R::Document.new(16, 16, R::PixelFormat::Indexed8, palette)
      document.apply(ops(R::AddLayer.new("a"), R::Stroke.new("a", R::BrushRef.new("pixel"), R::PaintColor.new(index: 2), line_points(0, 0, 15, 9))))
      document.save(path)
      loaded = R::Document.load(path)
      loaded.palette.should eq(palette)
      loaded.pixel_layer("a").image.checksum.should eq(document.pixel_layer("a").image.checksum)
    end
  end

  it "replaces side files atomically and removes stale ones" do
    temp_dir do |dir|
      path = File.join(dir, "art.json")
      document = R::Document.new(32, 32)
      document.apply(ops(R::AddLayer.new("a"), R::FillRect.new("a", R::Rect.new(0, 0, 4, 4), R::PaintColor.new(red))))
      document.save(path)
      first = Dir.children(File.join(dir, "art"))
      document.save(path)
      Dir.children(File.join(dir, "art")).should eq(first)
      document.apply(ops(R::FillRect.new("a", R::Rect.new(10, 10, 4, 4), R::PaintColor.new(red))))
      document.save(path)
      second = Dir.children(File.join(dir, "art"))
      second.size.should eq(1)
      second.should_not eq(first)
      R::Document.load(path).pixel_layer("a").image[11, 11].should eq(red)
      Dir.children(dir).sort.should eq(["art", "art.json"])
    end
  end

  it "reports malformed documents and missing side files" do
    temp_dir do |dir|
      path = File.join(dir, "bad.json")
      File.write(path, %({"format": "other"}))
      expect_raises(R::Error, /not a garnet-raster-v1/) { R::Document.load(path) }
      File.write(path, <<-JSON)
        {"format": "garnet-raster-v1", "width": 4, "height": 4, "color_mode": "rgba8",
         "layers": [{"id": "a", "kind": "pixel", "file": "gone.png", "offset": [0, 0]}]}
        JSON
      error = expect_raises(R::Error) { R::Document.load(path) }
      error.code.should eq("invalid_file")
      File.write(path, %({"format": "garnet-raster-v1"}))
      expect_raises(R::Error, /Malformed/) { R::Document.load(path) }
    end
  end
end

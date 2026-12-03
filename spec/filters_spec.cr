require "./spec_helper"

private def params(json : String) : Hash(String, JSON::Any)
  Hash(String, JSON::Any).from_json(json)
end

describe R::Filters do
  it "blurs edges and keeps flat areas" do
    image = R::TiledImage.new(40, 10)
    image.fill_rect(R::Rect.new(0, 0, 20, 10), R::RGBA::WHITE)
    image.fill_rect(R::Rect.new(20, 0, 20, 10), R::RGBA::BLACK)
    R::Filters.apply(image, "blur", params(%({"radius": 3})))
    image[2, 5].r.should eq(1_f32)
    image[19, 5].r.should be < 0.9
    image[20, 5].r.should be > 0.1
    image[38, 5].r.should eq(0_f32)
  end

  it "sharpens, levels and curves" do
    image = R::TiledImage.new(20, 4)
    image.fill_rect(R::Rect.new(0, 0, 10, 4), R::RGBA.new(0.4, 0.4, 0.4))
    image.fill_rect(R::Rect.new(10, 0, 10, 4), R::RGBA.new(0.6, 0.6, 0.6))
    R::Filters.apply(image, "sharpen", params(%({"amount": 1, "radius": 1})))
    image[9, 2].r.should be < 0.39
    image[10, 2].r.should be > 0.61

    flat = R::TiledImage.new(4, 4)
    flat.fill_rect(flat.bounds, R::RGBA.new(0.5, 0.25, 0.75))
    R::Filters.apply(flat, "levels", params(%({"in_black": 0.25, "in_white": 0.75})))
    approx(flat[0, 0].r, 0.5)
    approx(flat[0, 0].g, 0.0)
    approx(flat[0, 0].b, 1.0)
    R::Filters.apply(flat, "curves", params(%({"rgb": [[0, 1], [1, 0]]})))
    approx(flat[0, 0].r, 0.5)
    approx(flat[0, 0].b, 0.0)
    R::Filters.apply(flat, "curves", params(%({"r": [[0, 0], [0.5, 0.8], [1, 1]]})))
    approx(flat[0, 0].r, 0.8)
  end

  it "rotates hue, inverts and posterizes" do
    image = R::TiledImage.new(2, 2)
    image.fill_rect(image.bounds, red)
    R::Filters.apply(image, "hue_sat", params(%({"hue": 120})))
    approx(image[0, 0].g, 1.0)
    approx(image[0, 0].r, 0.0)
    R::Filters.apply(image, "hue_sat", params(%({"saturation": -1})))
    approx(image[0, 0].r, image[0, 0].g)
    R::Filters.apply(image, "invert")
    approx(image[0, 0].r, 0.5)
    image[0, 0].a.should eq(1_f32)
    gradient = R::TiledImage.new(4, 1)
    4.times { |x| gradient[x, 0] = R::RGBA.new(x / 3.0, 0, 0) }
    R::Filters.apply(gradient, "posterize", params(%({"levels": 2})))
    (0..3).map { |x| gradient[x, 0].r }.should eq([0_f32, 0_f32, 1_f32, 1_f32])
  end

  it "reduces to a palette with or without dithering" do
    palette = %({"palette": ["#000000", "#ffffff"]})
    ["none", "ordered", "floyd_steinberg"].each do |dither|
      image = R::TiledImage.new(16, 16)
      image.fill_rect(image.bounds, R::RGBA.new(0.5, 0.5, 0.5))
      R::Filters.apply(image, "reduce_palette", params(palette.rchop("}") + %(, "dither": "#{dither}"})))
      values = (0...256).map { |i| image[i % 16, i // 16].r }
      values.all? { |value| value == 0 || value == 1 }.should be_true
      whites = values.count(1_f32)
      if dither == "none"
        [0, 256].should contain(whites)
      else
        whites.should be_close(128, 20)
      end
    end
  end

  it "offsets with wrap for tiling and builds normals from height" do
    image = R::TiledImage.new(8, 8)
    image[0, 0] = red
    R::Filters.apply(image, "offset", params(%({"dx": 3, "dy": 2})))
    image[3, 2].should eq(red)
    image[0, 0].a.should eq(0_f32)
    R::Filters.apply(image, "offset")
    image[7, 6].should eq(red)

    height = R::TiledImage.new(16, 4)
    16.times { |x| 4.times { |y| height[x, y] = R::RGBA.new(x / 15.0, x / 15.0, x / 15.0) } }
    R::Filters.apply(height, "normal_from_height", params(%({"strength": 2})))
    normal = height[8, 2]
    normal.r.should be < 0.5
    approx(normal.g, 0.5)
    normal.b.should be > 0.5
    flat = R::TiledImage.new(4, 4, R::PixelFormat::RGBA8)
    flat.fill_rect(flat.bounds, R::RGBA::WHITE)
    R::Filters.apply(flat, "normal_from_height", params(%({"wrap": true})))
    approx(flat[1, 1].r, 0.5)
    approx(flat[1, 1].b, 1.0)
  end

  it "limits filters to the region and the selection" do
    image = R::TiledImage.new(10, 10)
    image.fill_rect(image.bounds, R::RGBA::BLACK)
    selection = R::Selection.new(10, 10)
    selection.rect(R::Rect.new(0, 0, 5, 10))
    R::Filters.apply(image, "invert", selection: selection)
    image[2, 2].should eq(R::RGBA::WHITE)
    image[7, 2].should eq(R::RGBA::BLACK)
    R::Filters.apply(image, "invert", region: R::Rect.new(0, 0, 1, 1))
    image[0, 0].should eq(R::RGBA::BLACK)
    image[1, 0].should eq(R::RGBA::WHITE)
  end

  it "rejects unknown filters and bad parameters" do
    image = R::TiledImage.new(4, 4)
    image[0, 0] = red
    expect_raises(R::Error, /Unknown filter/) { R::Filters.apply(image, "glow") }
    error = expect_raises(R::Error) { R::Filters.apply(image, "blur", params(%({"radius": -1}))) }
    error.code.should eq("out_of_range")
    error.path.should eq("params.radius")
    expect_raises(R::Error, /must be a number/) { R::Filters.apply(image, "blur", params(%({"radius": "big"}))) }
  end
end

require "./spec_helper"

private def blend(backdrop, source, mode, opacity = 1_f32)
  R::Blend.composite(backdrop, source, mode, opacity)
end

private def close(color : R::RGBA, r, g, b, a = 1.0)
  approx(color.r, r, 0.002)
  approx(color.g, g, 0.002)
  approx(color.b, b, 0.002)
  approx(color.a, a, 0.002)
end

describe R::Blend do
  gray = R::RGBA.new(0.5, 0.5, 0.5)
  dark = R::RGBA.new(0.2, 0.4, 0.8)

  it "composites normal with opacity and alpha" do
    close(blend(R::RGBA.new(0, 0, 1), red, R::BlendMode::Normal, 0.5_f32), 0.5, 0, 0.5)
    close(blend(R::RGBA::TRANSPARENT, red.with_alpha(0.5), R::BlendMode::Normal), 1, 0, 0, 0.5)
    close(blend(R::RGBA.new(0, 0, 1, 0.5), red.with_alpha(0.5), R::BlendMode::Normal), 2.0 / 3, 0, 1.0 / 3, 0.75)
  end

  it "matches the W3C separable formulas on opaque colors" do
    close(blend(dark, gray, R::BlendMode::Multiply), 0.1, 0.2, 0.4)
    close(blend(dark, gray, R::BlendMode::Screen), 0.6, 0.7, 0.9)
    close(blend(dark, gray, R::BlendMode::Overlay), 0.2, 0.4, 0.8)
    close(blend(dark, R::RGBA.new(0.25, 0.75, 0.5), R::BlendMode::Overlay), 0.1, 0.6, 0.8)
    close(blend(dark, gray, R::BlendMode::Darken), 0.2, 0.4, 0.5)
    close(blend(dark, gray, R::BlendMode::Lighten), 0.5, 0.5, 0.8)
    close(blend(dark, gray, R::BlendMode::ColorDodge), 0.4, 0.8, 1.0)
    close(blend(dark, gray, R::BlendMode::ColorBurn), 0.0, 0.0, 0.6)
    close(blend(dark, R::RGBA.new(0.25, 0.75, 0.5), R::BlendMode::HardLight), 0.1, 0.7, 0.8)
    close(blend(dark, gray, R::BlendMode::SoftLight), 0.2, 0.4, 0.8)
    close(blend(dark, R::RGBA.new(1, 0, 0.5), R::BlendMode::SoftLight), 0.448, 0.16, 0.8)
    close(blend(dark, gray, R::BlendMode::Difference), 0.3, 0.1, 0.3)
    close(blend(dark, gray, R::BlendMode::Exclusion), 0.5, 0.5, 0.5)
    close(blend(dark, gray, R::BlendMode::Subtract), 0.0, 0.0, 0.3)
  end

  it "adds premultiplied color and saturates alpha" do
    close(blend(dark, gray, R::BlendMode::Add), 0.7, 0.9, 1.3)
    close(blend(R::RGBA.new(0.2, 0.2, 0.2, 0.5), R::RGBA.new(0.4, 0.4, 0.4, 0.25), R::BlendMode::Add), (0.1 + 0.1) / 0.75, (0.2) / 0.75, 0.2 / 0.75, 0.75)
  end

  it "keeps luminosity, hue and saturation in the non-separable modes" do
    result = blend(red, R::RGBA.new(0, 0, 1), R::BlendMode::Hue)
    result.b.should be > result.r
    approx(0.3 * result.r + 0.59 * result.g + 0.11 * result.b, 0.3)
    lum = blend(red, R::RGBA::WHITE, R::BlendMode::Luminosity)
    approx(0.3 * lum.r + 0.59 * lum.g + 0.11 * lum.b, 1.0)
    color = blend(gray, red, R::BlendMode::Color)
    approx(0.3 * color.r + 0.59 * color.g + 0.11 * color.b, 0.5)
    color.r.should be > color.g
    sat = blend(red, gray, R::BlendMode::Saturation)
    close(sat, 0.3, 0.3, 0.3)
  end

  it "shows the source unchanged over a transparent backdrop in every mode" do
    source = R::RGBA.new(0.3, 0.6, 0.9, 0.8)
    R::BlendMode.values.each do |mode|
      close(blend(R::RGBA::TRANSPARENT, source, mode), 0.3, 0.6, 0.9, 0.8)
    end
  end

  it "names modes in snake_case JSON" do
    R::BlendMode::ColorDodge.to_json.should eq(%("color_dodge"))
    R::BlendMode.from_json(%("soft_light")).should eq(R::BlendMode::SoftLight)
    expect_raises(R::Error, /Unknown blend mode/) { R::BlendMode.from_name("glow") }
  end
end

describe R::Compositor do
  it "flattens layers bottom to top with opacity, visibility and blend" do
    document = R::Document.new(4, 4)
    document.apply(ops(R::AddLayer.new("base"), R::AddLayer.new("top"),
      R::FillRect.new("base", R::Rect.new(0, 0, 4, 4), R::PaintColor.new(R::RGBA.new(0, 0, 1))),
      R::FillRect.new("top", R::Rect.new(0, 0, 2, 4), R::PaintColor.new(red))))
    pixels = document.composite
    pixels[0, 4].to_a.should eq([1_f32, 0_f32, 0_f32, 1_f32])
    pixels[12, 4].to_a.should eq([0_f32, 0_f32, 1_f32, 1_f32])
    document.apply(ops(R::SetLayer.new("top", opacity: 0.5_f32, blend: R::BlendMode::Screen)))
    document.composite[0, 4].to_a.should eq([0.5_f32, 0_f32, 1_f32, 1_f32])
    document.apply(ops(R::SetLayer.new("top", visible: false)))
    document.composite[0, 4].to_a.should eq([0_f32, 0_f32, 1_f32, 1_f32])
  end

  it "applies masks, isolates groups and clips to the layer below" do
    document = R::Document.new(4, 1)
    document.apply(ops(R::AddLayer.new("base"), R::AddLayer.new("g", kind: "group"),
      R::FillRect.new("base", R::Rect.new(0, 0, 2, 1), R::PaintColor.new(R::RGBA::WHITE))))
    document.apply(ops(R::AddLayer.new("inner", parent: "g"), R::FillRect.new("inner", R::Rect.new(0, 0, 4, 1), R::PaintColor.new(red)),
      R::SetLayer.new("g", opacity: 0.5_f32)))
    flat = document.composite
    flat[0, 4].to_a.should eq([1_f32, 0.5_f32, 0.5_f32, 1_f32])
    flat[12, 4].to_a.should eq([1_f32, 0_f32, 0_f32, 0.5_f32])

    document.apply(ops(R::FillRect.new("inner", R::Rect.new(1, 0, 1, 1), R::PaintColor.new(R::RGBA::BLACK), target: "mask")))
    document.composite[4, 4].to_a.should eq([1_f32, 1_f32, 1_f32, 1_f32])

    document.apply(ops(R::MoveLayer.new("inner", 1), R::SetLayer.new("inner", clip: true)))
    clipped = document.composite
    clipped[0, 4].to_a.should eq([1_f32, 0_f32, 0_f32, 1_f32])
    clipped[12, 4][3].should eq(0_f32)
  end
end

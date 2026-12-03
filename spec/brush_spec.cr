require "./spec_helper"

# Golden values for brush replay. Regenerate only for deliberate changes to
# the brush engine, and say so in the commit.
GOLDEN_DABS   =                      149
GOLDEN_ROUND  =  4204781666379480264_u64
GOLDEN_JITTER =  8010585226710948426_u64
GOLDEN_PIXEL  = 15203968087654863981_u64

private def stroke_image(brush : R::Brush, points : Array(R::StrokePoint), color = R::PaintColor.new(R::RGBA.hex("#204080")),
                         width = 128, height = 96, seed = 0_u64, format = R::PixelFormat::RGBA8, palette : R::Palette? = nil,
                         selection : R::Selection? = nil, wrap = false, alpha_locked = false, base : R::RGBA? = nil) : Tuple(R::TiledImage, R::StrokeRenderer)
  image = R::TiledImage.new(width, height, format, palette: palette)
  image.fill_rect(image.bounds, base) if base
  renderer = uninitialized R::StrokeRenderer
  image.edit do
    renderer = R::StrokeRenderer.new(image, brush, color, seed, selection: selection, wrap: wrap, alpha_locked: alpha_locked)
    points.each { |point| renderer.add(point) }
    renderer.finish
  end
  {image, renderer}
end

private def painted(image : R::TiledImage) : Int32
  count = 0
  image.height.times { |y| image.width.times { |x| count += 1 if image[x, y].a > 0 } }
  count
end

private def golden_brush : R::Brush
  brush = R::Brush.new(size: 14.0, hardness: 0.6, spacing: 0.15, opacity: 0.9, flow: 0.4)
  brush.size_pressure = R::Curve.new([{0.0, 0.2}, {1.0, 1.0}])
  brush.opacity_pressure = R::Curve.linear
  brush
end

private def golden_points : Array(R::StrokePoint)
  [R::StrokePoint.new(8.0, 10.0, 0.2), R::StrokePoint.new(40.5, 22.25, 0.6), R::StrokePoint.new(90.0, 70.0, 1.0),
   R::StrokePoint.new(118.0, 30.0, 0.4), R::StrokePoint.new(60.0, 50.0, 0.8)]
end

describe R::StrokeRenderer do
  it "replays a recorded stroke to golden pixels" do
    image, renderer = stroke_image(golden_brush, golden_points)
    renderer.dabs.should eq(GOLDEN_DABS)
    image.checksum.should eq(GOLDEN_ROUND)
  end

  it "replays jittered, smoothed and pixel-perfect strokes to golden pixels" do
    brush = R::Brush.new(size: 10.0, hardness: 0.0, spacing: 0.2, flow: 0.7)
    brush.size_jitter = 0.5
    brush.opacity_jitter = 0.3
    brush.position_jitter = 0.4
    brush.smoothing = 0.5
    image, _ = stroke_image(brush, golden_points, seed: 42_u64)
    image.checksum.should eq(GOLDEN_JITTER)

    palette = R::Palette.new([R::RGBA::TRANSPARENT, R::RGBA::BLACK, red])
    pixel, _ = stroke_image(R::Brush.builtin("pixel").not_nil!, golden_points, R::PaintColor.new(index: 2), format: R::PixelFormat::Indexed8, palette: palette)
    pixel.checksum.should eq(GOLDEN_PIXEL)
  end

  it "paints the same pixels live, point by point, as in one batch" do
    document = R::Document.new(128, 96)
    document.apply(ops(R::AddLayer.new("a")))
    session = document.begin_stroke(R::Stroke.new("a", R::BrushRef.new(golden_brush), R::PaintColor.new(R::RGBA.hex("#204080"))))
    golden_points.each { |point| session.add(point) }
    operation = session.commit.not_nil!
    document.pixel_layer("a").image.checksum.should eq(GOLDEN_ROUND)

    replay = R::Document.new(128, 96)
    replay.apply(ops(R::AddLayer.new("a")))
    replay.apply_json([JSON.parse(operation.to_json)])
    replay.pixel_layer("a").image.checksum.should eq(GOLDEN_ROUND)
    document.undo.should be_true
    document.pixel_layer("a").image.tile_count.should eq(0)
    document.redo.should be_true
    document.pixel_layer("a").image.checksum.should eq(GOLDEN_ROUND)
  end

  it "places dabs at the brush spacing" do
    _, renderer = stroke_image(R::Brush.new(size: 10.0, spacing: 0.25), [R::StrokePoint.new(10, 10), R::StrokePoint.new(110, 10)])
    renderer.dabs.should eq(41)
    # Carried across segments: the same distance in three pieces.
    _, split = stroke_image(R::Brush.new(size: 10.0, spacing: 0.25),
      [R::StrokePoint.new(10, 10), R::StrokePoint.new(43, 10), R::StrokePoint.new(77.5, 10), R::StrokePoint.new(110, 10)])
    split.dabs.should eq(41)
  end

  it "builds flow up to, but not past, the stroke opacity" do
    brush = R::Brush.new(size: 12.0, hardness: 1.0, opacity: 0.5, flow: 0.1, spacing: 0.05)
    points = line_points(10, 20, 100, 20) + line_points(100, 20, 10, 20)
    image, _ = stroke_image(brush, points)
    alpha = image[50, 20].a
    alpha.should be <= 0.5_f32 + 1 / 255_f32
    alpha.should be > 0.45_f32
    single, _ = stroke_image(R::Brush.new(size: 12.0, hardness: 1.0, flow: 0.1, spacing: 5.0), [R::StrokePoint.new(50, 20)])
    approx(single[50, 20].a, 0.1, 0.005)
  end

  it "scales size, opacity and flow by pressure and tilt curves" do
    brush = R::Brush.new(size: 20.0, hardness: 1.0)
    brush.size_pressure = R::Curve.linear
    light, _ = stroke_image(brush, line_points(20, 40, 100, 40, pressure: 0.25))
    heavy, _ = stroke_image(brush, line_points(20, 40, 100, 40, pressure: 1.0))
    painted(light).should be < painted(heavy) // 2

    tilted = R::Brush.new(size: 20.0, hardness: 1.0)
    tilted.opacity_tilt = R::Curve.new([{0.0, 1.0}, {1.0, 0.25}])
    upright, _ = stroke_image(tilted, [R::StrokePoint.new(50, 40)])
    leaning, _ = stroke_image(tilted, [R::StrokePoint.new(50, 40, 1.0, 1.0, 0.0)])
    upright[50, 40].a.should eq(1_f32)
    approx(leaning[50, 40].a, 0.25, 0.005)
  end

  it "erases, honors alpha lock, the selection and wrapping" do
    base = R::RGBA.hex("#ffffff")
    erased, _ = stroke_image(R::Brush.builtin("eraser").not_nil!, line_points(10, 10, 60, 10), base: base)
    erased[30, 10].a.should eq(0_f32)
    erased[30, 60].a.should eq(1_f32)

    image = R::TiledImage.new(64, 64)
    image.fill_rect(R::Rect.new(0, 0, 32, 64), base)
    image.edit do
      renderer = R::StrokeRenderer.new(image, R::Brush.new(size: 10.0, hardness: 1.0), R::PaintColor.new(red), alpha_locked: true)
      line_points(5, 30, 60, 30).each { |point| renderer.add(point) }
    end
    image[10, 30].should eq(red)
    image[50, 30].a.should eq(0_f32)

    selection = R::Selection.new(128, 96)
    selection.rect(R::Rect.new(0, 0, 50, 96))
    masked, _ = stroke_image(R::Brush.new(size: 8.0, hardness: 1.0), line_points(10, 40, 110, 40), selection: selection)
    masked[30, 40].a.should be > 0
    masked[80, 40].a.should eq(0_f32)

    wrapped, _ = stroke_image(R::Brush.new(size: 10.0, hardness: 1.0), [R::StrokePoint.new(126, 50)], wrap: true)
    wrapped[1, 50].a.should be > 0
    wrapped[126, 50].a.should be > 0
  end

  it "removes L-shaped corners in pixel-perfect mode" do
    image, _ = stroke_image(R::Brush.builtin("pixel").not_nil!,
      [R::StrokePoint.new(0.5, 0.5), R::StrokePoint.new(1.5, 0.5), R::StrokePoint.new(1.5, 1.5), R::StrokePoint.new(2.5, 1.5)],
      color: R::PaintColor.new(red), width: 8, height: 8)
    image[0, 0].should eq(red)
    image[1, 0].a.should eq(0_f32)
    image[1, 1].should eq(red)
    image[2, 1].should eq(red)
    painted(image).should eq(3)
    line, _ = stroke_image(R::Brush.builtin("pixel").not_nil!, [R::StrokePoint.new(0, 0), R::StrokePoint.new(7, 3)],
      color: R::PaintColor.new(red), width: 8, height: 8)
    painted(line).should eq(8)
  end

  it "keeps the same seed's jitter and changes it with another seed" do
    brush = R::Brush.new(size: 12.0, spacing: 0.3)
    brush.position_jitter = 0.5
    brush.angle_jitter = 30.0
    a, _ = stroke_image(brush, golden_points, seed: 7_u64)
    b, _ = stroke_image(brush, golden_points, seed: 7_u64)
    c, _ = stroke_image(brush, golden_points, seed: 8_u64)
    a.checksum.should eq(b.checksum)
    a.checksum.should_not eq(c.checksum)
  end

  it "smooths input and still reaches the last point" do
    brush = R::Brush.new(size: 6.0, hardness: 1.0, spacing: 0.1)
    brush.smoothing = 0.8
    image, _ = stroke_image(brush, [R::StrokePoint.new(10, 10), R::StrokePoint.new(100, 80)])
    image[100, 80].a.should be > 0
  end

  it "stamps image tips, square tips and rotated tips" do
    brush = R::Brush.new(size: 16.0, spacing: 5.0)
    brush.tip = "image"
    brush.tip_image = R::TipImage.new(2, 1, Bytes[255, 0])
    image, _ = stroke_image(brush, [R::StrokePoint.new(50.0, 50.0)])
    image[44, 50].a.should be > 0.9
    image[56, 50].a.should be < 0.1

    square = R::Brush.new(size: 10.0, hardness: 1.0, spacing: 5.0)
    square.tip = "square"
    boxed, _ = stroke_image(square, [R::StrokePoint.new(50.0, 50.0)])
    boxed[46, 46].a.should eq(1_f32)
    flat = R::Brush.new(size: 20.0, hardness: 1.0, spacing: 5.0)
    flat.roundness = 0.2
    wide, _ = stroke_image(flat, [R::StrokePoint.new(50.0, 50.0)])
    wide[58, 50].a.should eq(1_f32)
    wide[50, 58].a.should eq(0_f32)
    flat.angle = 90.0
    tall, _ = stroke_image(flat, [R::StrokePoint.new(50.0, 50.0)])
    tall[50, 58].a.should eq(1_f32)
    tall[58, 50].a.should eq(0_f32)
  end

  it "paints gray masks and heightmaps" do
    image, _ = stroke_image(R::Brush.new(size: 10.0, hardness: 1.0), [R::StrokePoint.new(20, 20)],
      color: R::PaintColor.new(R::RGBA::WHITE), format: R::PixelFormat::Gray16)
    image.value(20, 20).should eq(1_f32)
    image.value(40, 40).should eq(0_f32)
  end

  it "validates brushes and parses JSON points and curves" do
    expect_raises(R::Error, /size/) { stroke_image(R::Brush.new(size: 0.0), [R::StrokePoint.new(1, 1)]) }
    brush = R::Brush.from_json(%({"size": 3, "size_pressure": [[0, 0.5], [1, 1]], "blend": "multiply"}))
    brush.size.should eq(3.0)
    brush.blend.should eq(R::BlendMode::Multiply)
    brush.size_pressure.not_nil!.evaluate(0.5).should eq(0.75)
    points = Array(R::StrokePoint).from_json(%([[1, 2], [3, 4, 0.5], {"x": 5, "y": 6, "tilt_x": 0.6, "tilt_y": 0.8, "time": 16}]))
    points[1].pressure.should eq(0.5)
    points[2].tilt.should be_close(1.0, 1e-9)
    R::Curve.from_json("[[0, 0], [0.5, 1], [1, 0]]").evaluate(0.25).should eq(0.5)
  end
end

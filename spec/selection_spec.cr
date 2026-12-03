require "./spec_helper"

private def selected_area(selection : R::Selection) : Float64
  total = 0.0
  selection.height.times { |y| selection.width.times { |x| total += selection.mask.value(x, y) } }
  total
end

describe R::Selection do
  it "selects everything while inactive" do
    selection = R::Selection.new(32, 32)
    selection.active?.should be_false
    selection.weight(5, 5).should eq(1_f32)
    selection.bounds.should eq(R::Rect.new(0, 0, 32, 32))
  end

  it "selects rectangles, ellipses and polygons" do
    selection = R::Selection.new(100, 100)
    selection.rect(R::Rect.new(10, 10, 20, 30))
    selected_area(selection).should eq(600.0)
    selection.bounds.should eq(R::Rect.new(10, 10, 20, 30))

    selection.ellipse(R::Rect.new(10, 10, 40, 40))
    approx(selected_area(selection), ::Math::PI * 400, 8.0)
    selection.weight(30, 30).should eq(1_f32)
    selection.weight(11, 11).should eq(0_f32)

    selection.polygon([{10.0, 10.0}, {60.0, 10.0}, {10.0, 60.0}])
    approx(selected_area(selection), 1250.0, 8.0)
    selection.weight(12, 12).should eq(1_f32)
    selection.weight(50, 50).should eq(0_f32)
    selection.polygon([{0.0, 0.0}, {10.0, 0.0}, {0.0, 10.0}], antialias: false)
    selected_area(selection).should eq(45.0)
  end

  it "combines shapes with add, subtract and intersect" do
    selection = R::Selection.new(50, 50)
    selection.rect(R::Rect.new(0, 0, 20, 20))
    selection.rect(R::Rect.new(10, 0, 20, 20), R::SelectionMode::Add)
    selected_area(selection).should eq(600.0)
    selection.rect(R::Rect.new(0, 0, 10, 20), R::SelectionMode::Subtract)
    selected_area(selection).should eq(400.0)
    selection.rect(R::Rect.new(0, 0, 15, 50), R::SelectionMode::Intersect)
    selected_area(selection).should eq(100.0)
    selection.bounds.should eq(R::Rect.new(10, 0, 5, 20))
  end

  it "picks similar pixels with the magic wand, contiguous or not" do
    image = R::TiledImage.new(30, 10)
    image.fill_rect(R::Rect.new(0, 0, 10, 10), red)
    image.fill_rect(R::Rect.new(20, 0, 10, 10), R::RGBA.hex("#f00a00"))
    selection = R::Selection.new(30, 10)
    selection.magic_wand(image, 2, 2, 0_f32)
    selected_area(selection).should eq(100.0)
    selection.magic_wand(image, 2, 2, 0.07_f32, contiguous: false)
    selected_area(selection).should eq(200.0)
    selection.magic_wand(image, 15, 5, 0_f32)
    selected_area(selection).should eq(100.0)
    selection.weight(15, 5).should eq(1_f32)
  end

  it "grows, shrinks, feathers and inverts" do
    selection = R::Selection.new(64, 64)
    selection.rect(R::Rect.new(20, 20, 10, 10))
    selection.grow(2)
    selection.bounds.should eq(R::Rect.new(18, 18, 14, 14))
    selection.shrink(3)
    selection.bounds.should eq(R::Rect.new(21, 21, 8, 8))
    selection.feather(3.0)
    selection.weight(25, 25).should be > 0.8
    edge = selection.weight(21, 25)
    edge.should be > 0.2
    edge.should be < 0.9
    selection.weight(18, 25).should be > 0
    selection.rect(R::Rect.new(0, 0, 32, 64))
    selection.invert
    selected_area(selection).should eq(32.0 * 64)
    selection.weight(40, 3).should eq(1_f32)
  end

  it "outlines the selected area for marching ants" do
    selection = R::Selection.new(32, 32)
    selection.outline.should be_empty
    selection.rect(R::Rect.new(4, 6, 10, 5))
    selection.outline.sort.should eq([{4, 6, 4, 11}, {4, 6, 14, 6}, {4, 11, 14, 11}, {14, 6, 14, 11}])
  end
end

describe R::Fill do
  it "fills rects and buckets, weighted by the selection" do
    image = R::TiledImage.new(20, 20)
    image.fill_rect(R::Rect.new(0, 9, 20, 2), R::RGBA::BLACK)
    count = R::Fill.bucket(image, 2, 2, R::PaintColor.new(red))
    count.should eq(180)
    image[5, 5].should eq(red)
    image[5, 15].a.should eq(0_f32)
    R::Fill.bucket(image, 2, 15, R::PaintColor.new(red), tolerance: 1_f32, contiguous: false).should eq(400)

    selection = R::Selection.new(20, 20)
    selection.rect(R::Rect.new(0, 0, 5, 20))
    target = R::TiledImage.new(20, 20)
    R::Fill.rect(target, target.bounds, R::PaintColor.new(red), selection: selection, opacity: 0.5_f32)
    approx(target[2, 2].a, 0.5, 0.003)
    target[10, 2].a.should eq(0_f32)
  end
end

describe "R::Selection#active?" do
  it "follows changes to the mask" do
    selection = R::Selection.new(16, 16)
    selection.active?.should be_false
    selection.rect(R::Rect.new(1, 1, 2, 2))
    selection.active?.should be_true
    selection.clear
    selection.active?.should be_false
  end
end

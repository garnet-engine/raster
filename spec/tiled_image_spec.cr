require "./spec_helper"

describe R::TiledImage do
  it "stores only tiles that hold pixels" do
    image = R::TiledImage.new(200, 100)
    image.columns.should eq(4)
    image.rows.should eq(2)
    image.tile_count.should eq(0)
    image[10, 10].should eq(R::RGBA::TRANSPARENT)
    image[150, 70] = red
    image.tile_count.should eq(1)
    image.byte_size.should eq(64 * 64 * 4)
    image[150, 70].should eq(red)
    image[-1, 0].should eq(R::RGBA::TRANSPARENT)
  end

  it "records the tiles an edit replaced and swaps them on undo and redo" do
    image = R::TiledImage.new(256, 256)
    diff = image.edit { image.fill_rect(R::Rect.new(0, 0, 100, 10), red) }
    diff.changes.size.should eq(2)
    diff.changes.all? { |change| change.before.nil? && change.after.try(&.frozen?) }.should be_true
    diff.byte_size.should eq(2 * 64 * 64 * 4)
    diff.undo
    image.tile_count.should eq(0)
    image[5, 5].should eq(R::RGBA::TRANSPARENT)
    diff.redo
    image[99, 9].should eq(red)
  end

  it "copies frozen tiles on write so snapshots never change" do
    image = R::TiledImage.new(64, 64)
    first = image.edit { image[1, 1] = red }
    frozen = first.changes.first.after.not_nil!
    second = image.edit { image[2, 2] = R::RGBA.hex("#00ff00") }
    second.changes.first.before.should be(frozen)
    second.changes.first.after.should_not be(frozen)
    R::Codec.read(R::PixelFormat::RGBA8, frozen.data, R::Codec.offset(R::PixelFormat::RGBA8, 2, 2), nil).should eq(R::RGBA::TRANSPARENT)
    second.undo
    image[2, 2].should eq(R::RGBA::TRANSPARENT)
    image[1, 1].should eq(red)
  end

  it "freezes a tile written outside an edit before an edit changes it" do
    image = R::TiledImage.new(64, 64)
    image[0, 0] = red
    diff = image.edit { image[0, 0] = R::RGBA::WHITE }
    diff.undo
    image[0, 0].should eq(red)
  end

  it "drops tiles an edit emptied" do
    image = R::TiledImage.new(128, 64)
    image.edit { image.fill_rect(R::Rect.new(0, 0, 128, 64), red) }
    diff = image.edit { image.clear(R::Rect.new(0, 0, 64, 64)) }
    image.tile_count.should eq(1)
    diff.changes.first.after.should be_nil
    image.edit { image.clear(R::Rect.new(64, 0, 10, 10)) }
    image.tile_count.should eq(1)
    image[70, 5].should eq(R::RGBA::TRANSPARENT)
    image[100, 5].should eq(red)
  end

  it "advances revisions only for touched tiles" do
    image = R::TiledImage.new(128, 128)
    before = {image.tile_revision(0, 0), image.tile_revision(1, 1)}
    image.edit { image[70, 70] = red }
    image.tile_revision(0, 0).should eq(before[0])
    image.tile_revision(1, 1).should be > before[1]
    image.revision.should eq(image.tile_revision(1, 1))
  end

  it "restores everything when an edit is aborted or raises" do
    image = R::TiledImage.new(64, 64)
    image[0, 0] = red
    expect_raises(Exception, "boom") do
      image.edit do
        image[0, 0] = R::RGBA::WHITE
        image[30, 30] = R::RGBA::WHITE
        raise "boom"
      end
    end
    image[0, 0].should eq(red)
    image[30, 30].should eq(R::RGBA::TRANSPARENT)
    image.editing?.should be_false
  end

  it "reads the pre-edit pixels while an edit is open" do
    image = R::TiledImage.new(64, 64)
    image[3, 3] = red
    image.begin_edit
    image[3, 3] = R::RGBA::WHITE
    image.original(3, 3).should eq(red)
    image[3, 3].should eq(R::RGBA::WHITE)
    image.commit_edit
  end

  it "stores each pixel format" do
    gray = R::TiledImage.new(8, 8, R::PixelFormat::Gray16)
    gray.set_value(1, 1, 0.5_f32)
    gray.value(1, 1).should be_close(0.5, 1.0 / 65535)
    gray[1, 1].r.should be_close(0.5, 1.0 / 65535)
    gray[2, 2].should eq(R::RGBA::BLACK)

    hdr = R::TiledImage.new(8, 8, R::PixelFormat::RGBA16F)
    hdr[0, 0] = R::RGBA.new(4.5, 0.25, -1.0, 1.0)
    hdr[0, 0].should eq(R::RGBA.new(4.5, 0.25, -1.0, 1.0))

    palette = R::Palette.new([R::RGBA::TRANSPARENT, R::RGBA::BLACK, red])
    indexed = R::TiledImage.new(8, 8, R::PixelFormat::Indexed8, palette: palette)
    indexed[1, 1] = R::RGBA.hex("#ee1111")
    indexed.index(1, 1).should eq(2)
    indexed[1, 1].should eq(red)
    indexed[0, 0].should eq(R::RGBA::TRANSPARENT)
    expect_raises(R::Error, /palette/) { R::TiledImage.new(8, 8, R::PixelFormat::Indexed8) }
  end

  it "finds content bounds, shares tiles in snapshots and checksums pixels" do
    image = R::TiledImage.new(300, 300)
    image.content_bounds.empty?.should be_true
    image[10, 20] = red
    image[200, 250] = red
    image.content_bounds.should eq(R::Rect.new(10, 20, 191, 231))
    copy = image.snapshot
    copy.checksum.should eq(image.checksum)
    copy.tile(0, 0).should be(image.tile(0, 0))
    copy[10, 20] = R::RGBA::WHITE
    image[10, 20].should eq(red)
    copy.checksum.should_not eq(image.checksum)
  end

  it "converts to and from RGBA8 bytes and Graphics images" do
    image = R::TiledImage.new(3, 2)
    image[2, 1] = R::RGBA.bytes(1, 2, 3, 4)
    bytes = image.to_rgba8
    bytes[20, 4].should eq(Bytes[1, 2, 3, 4])
    other = R::TiledImage.new(3, 2)
    other.blit_rgba8(bytes, 3, 2)
    other.checksum.should eq(image.checksum)
    other.tile_count.should eq(1)
    graphics = image.to_graphics_image
    graphics.width.should eq(3)
    graphics.bytes.should eq(bytes)
  end

  it "rejects invalid sizes" do
    expect_raises(R::Error, /1 to 65536/) { R::TiledImage.new(0, 4) }
  end
end

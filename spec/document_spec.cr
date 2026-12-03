require "./spec_helper"

private def json_ops(text : String) : Array(JSON::Any)
  JSON.parse(text).as_a
end

private def png_base64(width, height, color : R::RGBA) : String
  image = R::TiledImage.new(width, height)
  image.fill_rect(image.bounds, color)
  Base64.strict_encode(R::Storage.encode(image))
end

describe R::Document do
  it "round-trips every operation through JSON" do
    text = <<-JSON
      [
        {"op": "add_layer", "id": "l1", "name": "ink", "blend": "multiply", "opacity": 0.5},
        {"op": "add_layer", "id": "g", "kind": "group"},
        {"op": "set_layer", "id": "l1", "visible": false, "alpha_locked": true},
        {"op": "move_layer", "id": "l1", "parent": "g", "index": 0},
        {"op": "add_mask", "layer": "l1"},
        {"op": "remove_mask", "layer": "l1"},
        {"op": "stroke", "layer": "l1", "brush": "pixel", "color": {"index": 3}, "points": [[1, 2], [3, 4]], "seed": 9},
        {"op": "stroke", "layer": "l1", "brush": {"size": 4, "hardness": 1}, "color": "#ff000080", "points": [{"x": 1, "y": 2, "pressure": 0.5}]},
        {"op": "fill_rect", "layer": "l1", "rect": [0, 0, 4, 4], "color": [1, 0, 0, 1], "blend": "screen"},
        {"op": "fill", "layer": "l1", "color": "#00ff00"},
        {"op": "flood_fill", "layer": "l1", "at": [3, 3], "color": "#0000ff", "tolerance": 10, "contiguous": false},
        {"op": "clear", "layer": "l1", "rect": [0, 0, 2, 2]},
        {"op": "apply_filter", "layer": "l1", "filter": "blur", "params": {"radius": 2}, "region": [0, 0, 8, 8]},
        {"op": "import_layer", "id": "l2", "file": "a.png", "offset": [4, 4]},
        {"op": "select", "shape": "polygon", "mode": "add", "points": [[0, 0], [5, 0], [0, 5]]},
        {"op": "modify_selection", "action": "feather", "amount": 2.5},
        {"op": "set_palette", "colors": ["#000000ff", "#ffffffff"]},
        {"op": "restore", "snapshot": 4},
        {"op": "remove_layer", "id": "l2"}
      ]
      JSON
    json_ops(text).each do |entry|
      operation = R::Operation.from_any(entry)
      again = R::Operation.from_any(operation.to_any)
      again.to_json.should eq(operation.to_json)
      operation.to_any["op"].should eq(entry["op"])
    end
    expect_raises(R::Error, /Invalid operation/) { R::Operation.from_any(JSON.parse(%({"op": "explode"}))) }
  end

  it "applies JSON batches, returns inverses and undoes and redoes them" do
    document = R::Document.new(64, 64)
    inverse = document.apply_json(json_ops(<<-JSON))
      [
        {"op": "add_layer", "id": "a"},
        {"op": "fill_rect", "layer": "a", "rect": [0, 0, 10, 10], "color": "#ff0000"}
      ]
      JSON
    inverse.map(&.["op"].as_s).should eq(["restore", "remove_layer"])
    document.revision.should eq(1)
    document.pixel_layer("a").image[5, 5].should eq(red)
    document.undo.should be_true
    document.layer?("a").should be_nil
    document.revision.should eq(2)
    document.can_redo?.should be_true
    document.redo.should be_true
    document.pixel_layer("a").image[5, 5].should eq(red)
    document.undo
    document.undo.should be_false
  end

  it "applies a batch atomically and reports the failing operation" do
    document = R::Document.new(32, 32)
    document.apply(ops(R::AddLayer.new("a")))
    error = expect_raises(R::Error) do
      document.apply_json(json_ops(<<-JSON))
        [
          {"op": "fill_rect", "layer": "a", "rect": [0, 0, 8, 8], "color": "#ff0000"},
          {"op": "set_layer", "id": "a", "name": "renamed"},
          {"op": "fill_rect", "layer": "missing", "rect": [0, 0, 8, 8], "color": "#ff0000"}
        ]
        JSON
    end
    error.code.should eq("unknown_layer")
    error.path.should eq("operations[2].layer")
    document.pixel_layer("a").image.tile_count.should eq(0)
    document.layer("a").name.should eq("a")
    document.revision.should eq(1)
  end

  it "guards revisions and locked layers" do
    document = R::Document.new(32, 32)
    document.apply(ops(R::AddLayer.new("a"), R::SetLayer.new("a", locked: true)))
    expect_raises(R::Error, /revision 1, not 0/) { document.apply(ops(R::AddLayer.new("b")), expected_revision: 0_u64) }
    error = expect_raises(R::Error) { document.apply(ops(R::FillRect.new("a", R::Rect.new(0, 0, 1, 1), R::PaintColor.new(red)))) }
    error.code.should eq("layer_locked")
    document.apply(ops(R::AddLayer.new("g", kind: "group"), R::MoveLayer.new("a", 0, "g"), R::SetLayer.new("a", locked: false), R::SetLayer.new("g", locked: true)))
    expect_raises(R::Error, /locked/) { document.apply(ops(R::Clear.new("a"))) }
    expect_raises(R::Error, /inside itself/) { document.apply(ops(R::MoveLayer.new("g", 0, "g"))) }
  end

  it "removes and restores layers with their pixels and masks" do
    document = R::Document.new(64, 64)
    document.apply(ops(R::AddLayer.new("a"), R::FillRect.new("a", R::Rect.new(0, 0, 64, 64), R::PaintColor.new(red)),
      R::FillRect.new("a", R::Rect.new(0, 0, 8, 8), R::PaintColor.new(R::RGBA::BLACK), target: "mask")))
    checksum = document.pixel_layer("a").image.checksum
    document.apply(ops(R::RemoveLayer.new("a")))
    document.layer?("a").should be_nil
    document.undo
    document.pixel_layer("a").image.checksum.should eq(checksum)
    document.pixel_layer("a").mask.not_nil!.value(1, 1).should eq(0_f32)
    document.apply(ops(R::RemoveMask.new("a")))
    document.pixel_layer("a").mask.should be_nil
    document.undo
    document.pixel_layer("a").mask.should_not be_nil
    expect_raises(R::Error, /already has a mask/) { document.apply(ops(R::AddMask.new("a"))) }
  end

  it "moves layers and restores order on undo" do
    document = R::Document.new(8, 8)
    document.apply(ops(R::AddLayer.new("a"), R::AddLayer.new("b"), R::AddLayer.new("c")))
    document.apply(ops(R::MoveLayer.new("c", 0)))
    document.root.children.map(&.id).should eq(["c", "a", "b"])
    document.undo
    document.root.children.map(&.id).should eq(["a", "b", "c"])
    expect_raises(R::Error, /outside/) { document.apply(ops(R::MoveLayer.new("a", 9))) }
    document.root.children.map(&.id).should eq(["a", "b", "c"])
  end

  it "keeps undo memory proportional to touched tiles and within budget" do
    document = R::Document.new(1024, 1024)
    document.apply(ops(R::AddLayer.new("a")))
    document.apply(ops(R::FillRect.new("a", R::Rect.new(0, 0, 100, 10), R::PaintColor.new(red))))
    document.history_bytes.should eq(2 * 64 * 64 * 4)
    document.apply(ops(R::FillRect.new("a", R::Rect.new(0, 0, 100, 10), R::PaintColor.new(R::RGBA::WHITE))))
    document.history_bytes.should eq(4 * 64 * 64 * 4)
    document.byte_size.should eq(2 * 64 * 64 * 4)
    document.history_budget = 3_i64 * 64 * 64 * 4
    document.apply(ops(R::FillRect.new("a", R::Rect.new(500, 500, 10, 10), R::PaintColor.new(red))))
    document.history_bytes.should be <= document.history_budget
    3.times { document.undo }
    document.can_undo?.should be_false
    document.pixel_layer("a").image[5, 5].should eq(R::RGBA::WHITE)
    expect_raises(R::Error, /no longer in memory/) { document.apply(ops(R::Restore.new(1_i64))) }
  end

  it "reports composite tile revisions that move only where pixels changed" do
    document = R::Document.new(256, 256)
    document.apply(ops(R::AddLayer.new("a")))
    before = {document.tile_revision(0, 0), document.tile_revision(3, 3)}
    document.apply(ops(R::FillRect.new("a", R::Rect.new(200, 200, 4, 4), R::PaintColor.new(red))))
    document.tile_revision(0, 0).should eq(before[0])
    document.tile_revision(3, 3).should be > before[1]
    document.apply(ops(R::SetLayer.new("a", opacity: 0.5_f32)))
    document.tile_revision(0, 0).should be > before[0]
  end

  it "imports layers from files and inline data" do
    temp_dir do |dir|
      File.write(File.join(dir, "a.png"), Base64.decode(png_base64(4, 4, red)))
      document = R::Document.new(16, 16)
      document.base_dir = dir
      document.apply_json(json_ops(<<-JSON))
        [
          {"op": "import_layer", "id": "a", "file": "a.png", "offset": [2, 3]},
          {"op": "import_layer", "id": "b", "data": "#{png_base64(2, 2, R::RGBA::WHITE)}"}
        ]
        JSON
      document.pixel_layer("a").image[2, 3].should eq(red)
      document.pixel_layer("a").image[1, 3].a.should eq(0_f32)
      document.pixel_layer("b").image[1, 1].should eq(R::RGBA::WHITE)
      error = expect_raises(R::Error) { document.apply(ops(R::ImportLayer.new("c", file: "missing.png"))) }
      error.code.should eq("invalid_file")
    end
  end

  it "fills, selects and filters through operations with undo" do
    document = R::Document.new(32, 32)
    document.apply(ops(R::AddLayer.new("a"), R::FillRect.new("a", R::Rect.new(0, 0, 16, 32), R::PaintColor.new(red))))
    document.apply_json(json_ops(%([{"op": "select", "shape": "wand", "at": [2, 2]}])))
    document.selection.bounds.should eq(R::Rect.new(0, 0, 16, 32))
    document.apply_json(json_ops(%([{"op": "fill", "layer": "a", "color": "#0000ff"}])))
    document.pixel_layer("a").image[2, 2].should eq(R::RGBA.hex("#0000ff"))
    document.pixel_layer("a").image[20, 2].a.should eq(0_f32)
    document.apply_json(json_ops(%([{"op": "modify_selection", "action": "invert"}])))
    document.apply_json(json_ops(%([{"op": "flood_fill", "layer": "a", "at": [20, 20], "color": "#00ff00", "sample": "composite"}])))
    document.pixel_layer("a").image[20, 20].should eq(R::RGBA.hex("#00ff00"))
    document.pixel_layer("a").image[2, 2].should eq(R::RGBA.hex("#0000ff"))
    document.apply_json(json_ops(%([{"op": "select", "shape": "none"}, {"op": "apply_filter", "layer": "a", "filter": "invert"}])))
    document.pixel_layer("a").image[2, 2].should eq(R::RGBA.hex("#ffff00"))
    document.undo
    document.undo
    document.undo
    document.selection.bounds.should eq(R::Rect.new(0, 0, 16, 32))
  end

  it "swaps palettes for indexed documents" do
    palette = R::Palette.new([R::RGBA::TRANSPARENT, red])
    document = R::Document.new(8, 8, R::PixelFormat::Indexed8, palette)
    document.apply_json(json_ops(<<-JSON))
      [
        {"op": "add_layer", "id": "a"},
        {"op": "stroke", "layer": "a", "brush": "pixel", "color": {"index": 1}, "points": [[0, 0], [3, 0]]}
      ]
      JSON
    document.pixel_layer("a").image[2, 0].should eq(red)
    document.apply(ops(R::SetPalette.new([R::RGBA::TRANSPARENT, R::RGBA::WHITE])))
    document.pixel_layer("a").image[2, 0].should eq(R::RGBA::WHITE)
    document.flatten.to_rgba8(R::Rect.new(2, 0, 1, 1)).should eq(Bytes[255, 255, 255, 255])
    document.undo
    document.pixel_layer("a").image[2, 0].should eq(red)
  end

  it "rejects a second open stroke and edits during one, and cancels cleanly" do
    document = R::Document.new(32, 32)
    document.apply(ops(R::AddLayer.new("a")))
    revision = document.revision
    session = document.begin_stroke(R::Stroke.new("a", R::BrushRef.new("round_hard"), R::PaintColor.new(red)))
    session.add(R::StrokePoint.new(10, 10))
    document.pixel_layer("a").image[10, 10].should eq(red)
    expect_raises(R::Error, /already open/) { document.begin_stroke(R::Stroke.new("a", R::BrushRef.new("round_hard"), R::PaintColor.new(red))) }
    expect_raises(R::Error, /open stroke/) { document.apply(ops(R::Clear.new("a"))) }
    session.cancel
    document.pixel_layer("a").image.tile_count.should eq(0)
    document.revision.should eq(revision)
    empty = document.begin_stroke(R::Stroke.new("a", R::BrushRef.new("round_hard"), R::PaintColor.new(red)))
    empty.commit.should be_nil
    document.revision.should eq(revision)
  end

  it "describes itself as a JSON tree and validates" do
    document = R::Document.new(100, 50)
    document.apply(ops(R::AddLayer.new("a"), R::FillRect.new("a", R::Rect.new(10, 5, 3, 2), R::PaintColor.new(red))))
    tree = document.tree
    tree["format"].should eq("garnet-raster-v1")
    tree["layers"][0]["offset"].should eq(JSON.parse("[10, 5]"))
    tree["layers"][0]["size"].should eq(JSON.parse("[3, 2]"))
    document.validate
    document.brushes["mine"] = R::Brush.new(size: 3.0)
    document.apply_json(json_ops(%([{"op": "stroke", "layer": "a", "brush": "mine", "points": [[50, 25]]}])))
    expect_raises(R::Error, /Unknown brush/) { document.apply_json(json_ops(%([{"op": "stroke", "layer": "a", "brush": "nope", "points": [[50, 25]]}]))) }
  end
end

describe R::Schema do
  it "describes every operation with its required fields" do
    schema = R::Schema.operations
    variants = schema["items"]["oneOf"].as_a
    names = variants.map(&.["properties"]["op"]["const"].as_s)
    names.sort.should eq(%w[add_layer add_mask apply_filter clear fill fill_rect flood_fill import_layer modify_selection move_layer remove_layer remove_mask restore select set_layer set_palette stroke])
    stroke = variants.find!(&.["properties"]["op"]["const"].==("stroke"))
    stroke["required"].as_a.map(&.as_s).should eq(%w[op layer brush points])
    stroke["properties"]["color"]["oneOf"].as_a.size.should eq(3)
    variants.find!(&.["properties"]["op"]["const"].==("apply_filter"))["properties"]["filter"]["enum"].as_a.size.should eq(R::Filters::NAMES.size)
  end
end

describe "R::Document#apply with a typed array" do
  it "accepts arrays of one operation type" do
    document = R::Document.new(8, 8)
    document.apply([R::AddLayer.new("a")])
    document.apply([R::FillRect.new("a", R::Rect.new(0, 0, 2, 2), R::PaintColor.new(red))])
    document.undo.should be_true
    document.pixel_layer("a").image.tile_count.should eq(0)
  end
end

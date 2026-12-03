module Garnet::Raster
  # JSON Schemas for operations, so an editor's `DocumentType` can return
  # them from `operations_schema` (and MCP clients can see the vocabulary).
  module Schema
    private COMMON = {
      "rect"   => %({"type": "array", "items": {"type": "integer"}, "minItems": 4, "maxItems": 4, "description": "[x, y, width, height]"}),
      "point"  => %({"type": "array", "items": {"type": "integer"}, "minItems": 2, "maxItems": 2}),
      "color"  => %({"oneOf": [{"type": "string", "pattern": "^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"}, {"type": "array", "items": {"type": "number"}, "minItems": 3, "maxItems": 4}, {"type": "object", "properties": {"index": {"type": "integer", "minimum": 0, "maximum": 255}}, "required": ["index"]}]}),
      "blend"  => %({"enum": #{BlendMode.values.map(&.json_name).to_json}}),
      "format" => %({"enum": #{PixelFormat.values.map(&.json_name).to_json}}),
      "target" => %({"enum": ["pixels", "mask"]}),
      "unit"   => %({"type": "number", "minimum": 0, "maximum": 1}),
    }

    # Each operation's properties (name → schema) and required names.
    private OPERATIONS = {
      "add_layer"        => {properties: %({"id": {"type": "string"}, "name": {"type": "string"}, "kind": {"enum": ["pixel", "group"]}, "format": $format, "parent": {"type": "string"}, "index": {"type": "integer"}, "blend": $blend, "opacity": $unit, "visible": {"type": "boolean"}}), required: %w[id]},
      "remove_layer"     => {properties: %({"id": {"type": "string"}}), required: %w[id]},
      "set_layer"        => {properties: %({"id": {"type": "string"}, "name": {"type": "string"}, "opacity": $unit, "blend": $blend, "visible": {"type": "boolean"}, "locked": {"type": "boolean"}, "alpha_locked": {"type": "boolean"}, "clip": {"type": "boolean"}}), required: %w[id]},
      "move_layer"       => {properties: %({"id": {"type": "string"}, "parent": {"type": "string"}, "index": {"type": "integer", "minimum": 0}}), required: %w[id index]},
      "add_mask"         => {properties: %({"layer": {"type": "string"}}), required: %w[layer]},
      "remove_mask"      => {properties: %({"layer": {"type": "string"}}), required: %w[layer]},
      "stroke"           => {properties: %({"layer": {"type": "string"}, "target": $target, "brush": {"oneOf": [{"type": "string"}, {"type": "object"}]}, "color": $color, "points": {"type": "array", "minItems": 1, "items": {"oneOf": [{"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 3}, {"type": "object", "properties": {"x": {"type": "number"}, "y": {"type": "number"}, "pressure": $unit, "tilt_x": {"type": "number"}, "tilt_y": {"type": "number"}, "time": {"type": "number"}}, "required": ["x", "y"]}]}}, "seed": {"type": "integer", "minimum": 0}, "wrap": {"type": "boolean"}, "use_selection": {"type": "boolean"}}), required: %w[layer brush points]},
      "fill_rect"        => {properties: %({"layer": {"type": "string"}, "target": $target, "rect": $rect, "color": $color, "blend": $blend, "opacity": $unit, "use_selection": {"type": "boolean"}}), required: %w[layer rect color]},
      "fill"             => {properties: %({"layer": {"type": "string"}, "target": $target, "color": $color, "blend": $blend, "opacity": $unit}), required: %w[layer color]},
      "flood_fill"       => {properties: %({"layer": {"type": "string"}, "target": $target, "at": $point, "color": $color, "tolerance": {"type": "integer", "minimum": 0, "maximum": 255}, "contiguous": {"type": "boolean"}, "sample": {"enum": ["layer", "composite"]}, "blend": $blend, "opacity": $unit, "use_selection": {"type": "boolean"}}), required: %w[layer at color]},
      "clear"            => {properties: %({"layer": {"type": "string"}, "target": $target, "rect": $rect, "use_selection": {"type": "boolean"}}), required: %w[layer]},
      "apply_filter"     => {properties: %({"layer": {"type": "string"}, "target": $target, "filter": {"enum": #{Filters::NAMES.to_json}}, "params": {"type": "object"}, "region": $rect, "use_selection": {"type": "boolean"}}), required: %w[layer filter]},
      "import_layer"     => {properties: %({"id": {"type": "string"}, "name": {"type": "string"}, "file": {"type": "string"}, "data": {"type": "string", "contentEncoding": "base64"}, "offset": $point, "format": $format, "parent": {"type": "string"}, "index": {"type": "integer"}}), required: %w[id]},
      "select"           => {properties: %({"shape": {"enum": ["rect", "ellipse", "polygon", "wand", "all", "none"]}, "mode": {"enum": ["replace", "add", "subtract", "intersect"]}, "rect": $rect, "points": {"type": "array", "items": {"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 2}}, "at": $point, "tolerance": {"type": "integer", "minimum": 0, "maximum": 255}, "contiguous": {"type": "boolean"}, "layer": {"type": "string"}, "antialias": {"type": "boolean"}}), required: %w[shape]},
      "modify_selection" => {properties: %({"action": {"enum": ["grow", "shrink", "feather", "invert"]}, "amount": {"type": "number", "minimum": 0, "maximum": 1024}}), required: %w[action]},
      "set_palette"      => {properties: %({"colors": {"type": "array", "minItems": 1, "maxItems": 256, "items": $color}}), required: %w[colors]},
      "restore"          => {properties: %({"snapshot": {"type": "integer"}}), required: %w[snapshot]},
    }

    # The schema of one operation object, any of the vocabulary.
    def self.operation : JSON::Any
      variants = OPERATIONS.map do |name, entry|
        properties, required = entry[:properties], entry[:required]
        expanded = COMMON.reduce(properties) { |text, (key, value)| text.gsub("$#{key}", value) }
        JSON.parse(%({"type": "object", "properties": {"op": {"const": #{name.to_json}}, #{expanded[1..]}, "required": #{(["op"] + required).to_json}}))
      end
      JSON::Any.new({"oneOf" => JSON::Any.new(variants)})
    end

    # The schema of an operation batch (what `Document#apply_json` takes).
    def self.operations : JSON::Any
      JSON::Any.new({"type" => JSON::Any.new("array"), "items" => operation})
    end

    # The operation names.
    def self.names : Array(String)
      OPERATIONS.keys
    end
  end
end

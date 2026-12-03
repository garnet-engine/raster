module Garnet::Raster
  # A rejected operation or malformed input, with a stable `#code` such as
  # `invalid_value`, `out_of_range`, `unknown_layer`, `layer_locked`,
  # `revision_conflict`, `snapshot_evicted` or `invalid_file`, the `#path`
  # of the offending value, and what was `#expected` versus the `#actual`
  # value. It mirrors `Garnet::SceneData::Error` so editors can report both
  # the same way.
  class Error < Exception
    getter code : String
    getter path : String?
    getter expected : String?
    getter actual : String?

    def initialize(@code : String, message : String, *, @path : String? = nil, @expected : String? = nil, @actual : String? = nil)
      super(message)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "code", code
        json.field "message", message
        json.field "path", path if path
        json.field "expected", expected if expected
        json.field "actual", actual if actual
      end
    end
  end
end

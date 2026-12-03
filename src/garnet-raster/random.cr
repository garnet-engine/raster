module Garnet::Raster
  # SplitMix64: a tiny, fully specified generator, so brush jitter replays
  # the same on every platform and Crystal version.
  struct SplitMix64
    def initialize(@state : UInt64)
    end

    def next_u64 : UInt64
      @state &+= 0x9E3779B97F4A7C15_u64
      z = @state
      z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9_u64
      z = (z ^ (z >> 27)) &* 0x94D049BB133111EB_u64
      z ^ (z >> 31)
    end

    # A float in [-1, 1).
    def signed : Float64
      (next_u64 >> 11).to_f64 / (1_u64 << 53).to_f64 * 2.0 - 1.0
    end
  end
end

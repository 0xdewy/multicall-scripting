// Generated from schema/offset-schema.json — run `bun run sync:schema`.
export default {
  "comment": "Canonical bit layouts for the 256-bit offset word. src/MulticallScripter.sol mirrors this by hand; js/encoding.js reads the generated mirror js/offset-schema.json (bun run sync:schema); rust/crates/codec/build.rs generates constants from it. Edit here first.",
  "version": 2,
  "field_size_bits": 256,
  "value_offset": 248,
  "partial_return_vars": 3,

  "flags": {
    "STATIC_CALL_FLAG":                { "value": "0xFF", "layout": "regular", "is_readonly": true  },
    "CALL_FLAG":                       { "value": "0xFE", "layout": "regular", "is_readonly": false },
    "STATIC_CALL_PARTIAL_RETURN_FLAG": { "value": "0xFC", "layout": "partial", "is_readonly": true  },
    "CALL_PARTIAL_RETURN_FLAG":        { "value": "0xFB", "layout": "partial", "is_readonly": false }
  },

  "layouts": {
    "regular": {
      "comment": "0xFF / 0xFE. [8:calltype][8:valueIndex][120:memTarget][120:returnSize]. memTarget is relative to the next call's calldata; returnSize bytes of return data are written there (callee must return at least that many).",
      "fields": [
        { "name": "calltype",     "bits": 8,   "position": 248 },
        { "name": "valueIndex",   "bits": 8,   "position": 240, "only_for": ["0xFE"] },
        { "name": "memTarget",    "bits": 120, "position": 120 },
        { "name": "resultLength", "bits": 120, "position": 0 }
      ]
    },
    "partial": {
      "comment": "0xFC / 0xFB. [8:calltype][8:valueIndex][120:memTargets(40×3)][48:resultLengths(16×3)][48:returnOffsets(16×3)][16:returnDataSize][8:num_vars]. Vars are packed MSB-first (var 0 in the highest bits). returnDataSize bytes are captured, then num_vars slices (returnOffset, resultLength) are copied to memTargets.",
      "fields": [
        { "name": "calltype",       "bits": 8,   "position": 248 },
        { "name": "valueIndex",     "bits": 8,   "position": 240, "only_for": ["0xFB"] },
        { "name": "memTargets",     "bits": 40,  "position": 120, "count": 3, "pack": "MSB" },
        { "name": "resultLengths",  "bits": 16,  "position": 72,  "count": 3, "pack": "MSB" },
        { "name": "returnOffsets",  "bits": 16,  "position": 24,  "count": 3, "pack": "MSB" },
        { "name": "returnDataSize", "bits": 16,  "position": 8 },
        { "name": "num_vars",       "bits": 8,   "position": 0 }
      ]
    }
  },

  "field_constraints": {
    "memTarget":      { "max_hex": "0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" },
    "resultLength":   { "max_hex": "0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" },
    "memTargets":     { "max_hex": "0xFFFFFFFFFF", "per_element": true },
    "resultLengths":  { "max_hex": "0xFFFF", "per_element": true },
    "returnOffsets":  { "max_hex": "0xFFFF", "per_element": true },
    "returnDataSize": { "max_hex": "0xFFFF" },
    "valueIndex":     { "max_hex": "0xFF" },
    "num_vars":       { "max_hex": "0x03" }
  }
};

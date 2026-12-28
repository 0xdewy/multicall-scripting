// Generated from schema/offset-schema.json — run `bun run sync:schema`.
export default {
  "comment": "Canonical binary layout for MulticallScripter packed scripts (v3). src/MulticallScripter.sol and src/MulticallScripterReadOnly.sol mirror this by hand; js/encoding.js reads the generated mirror js/offset-schema.js (bun run sync:schema); rust/crates/codec/build.rs generates constants from it. Edit here first.",
  "version": 3,
  "record_format": "[1:flags][20:target][optional 32:value][2:argsLen][argsLen:args][numSplices*7:splices]",
  "splice_format": "[3:dest][2:src][2:len]",

  "flags": {
    "FLAG_STATIC": "0x80",
    "FLAG_VALUE": "0x40",
    "SPLICE_COUNT_MASK": "0x3F"
  },

  "sizes": {
    "header_bytes": 21,
    "value_bytes": 32,
    "args_len_bytes": 2,
    "splice_bytes": 7,
    "splice_dest_bytes": 3,
    "splice_src_bytes": 2,
    "splice_len_bytes": 2
  },

  "limits": {
    "max_splices": 63,
    "max_args_len": 65535,
    "max_splice_dest": 16777215,
    "max_splice_src": 65535,
    "max_splice_len": 65535
  }
};

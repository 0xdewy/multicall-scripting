//! Property tests for packed script encode/decode roundtrips and malformed-input rejection.

use alloy_primitives::{Address, Bytes, U256};
use multicall_scripter_codec::*;
use proptest::prelude::*;

fn arb_splice() -> impl Strategy<Value = Splice> {
    (0u32..=MAX_SPLICE_DEST as u32, any::<u16>(), any::<u16>())
        .prop_map(|(dest, src, len)| Splice { dest, src, len })
}

fn arb_record() -> impl Strategy<Value = CallRecord> {
    (
        any::<[u8; 20]>(),
        prop::collection::vec(any::<u8>(), 0..128),
        any::<bool>(),
        any::<bool>(),
        any::<[u64; 4]>(),
        prop::collection::vec(arb_splice(), 0..=8),
    )
        .prop_map(|(addr, data, is_static, has_value_raw, limbs, splices)| {
            let has_value = !is_static && has_value_raw;
            let value = if has_value {
                U256::from_limbs(limbs)
            } else {
                U256::ZERO
            };
            CallRecord {
                target: Address::from(addr),
                calldata: Bytes::from(data),
                is_static,
                has_value,
                value,
                splices,
            }
        })
}

proptest! {
    #[test]
    fn script_roundtrip(records in prop::collection::vec(arb_record(), 0..8)) {
        let encoded = encode_script(&records).unwrap();
        let decoded = decode_script(&encoded).unwrap();
        prop_assert_eq!(decoded, records);
    }

    #[test]
    fn arbitrary_bytes_never_panic_on_decode(raw in prop::collection::vec(any::<u8>(), 0..256)) {
        let _ = decode_script(&raw);
    }
}

#[test]
fn rejects_invalid_records() {
    let base = CallRecord {
        target: Address::ZERO,
        calldata: Bytes::new(),
        is_static: true,
        has_value: true,
        value: U256::ZERO,
        splices: vec![],
    };
    assert_eq!(encode_call(&base), Err(CodecError::StaticCallWithValue));

    let too_many = CallRecord {
        is_static: false,
        has_value: false,
        splices: vec![Splice { dest: 0, src: 0, len: 0 }; 64],
        ..base.clone()
    };
    assert_eq!(encode_call(&too_many), Err(CodecError::TooManySplices(64)));

    let bad_dest = CallRecord {
        is_static: false,
        has_value: false,
        splices: vec![Splice { dest: (MAX_SPLICE_DEST as u32) + 1, src: 0, len: 0 }],
        ..base
    };
    assert_eq!(encode_call(&bad_dest), Err(CodecError::SpliceDestTooLarge));

    assert_eq!(decode_script(&[FLAG_STATIC]), Err(CodecError::TruncatedScript));
    assert_eq!(
        decode_script(&[FLAG_STATIC | FLAG_VALUE; 60]),
        Err(CodecError::InvalidFlags)
    );
}

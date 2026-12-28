use alloy_dyn_abi::DynSolValue;
use alloy_json_abi::JsonAbi;
use alloy_primitives::{Address, U256};
use multicall_scripter::{Arg, TransactionBuilder};
use multicall_scripter_codec as codec;

const CD: u32 = (codec::HEADER_BYTES + codec::ARGS_LEN_BYTES) as u32;

const ABI: &str = r#"[
  {"type":"function","name":"add","stateMutability":"view",
   "inputs":[{"name":"a","type":"uint256"},{"name":"b","type":"uint256"}],
   "outputs":[{"name":"","type":"uint256"}]},
  {"type":"function","name":"setNum","stateMutability":"nonpayable",
   "inputs":[{"name":"n","type":"uint256"}],"outputs":[]}
]"#;

const ABI2: &str = r#"[
  {"type":"function","name":"getFour","stateMutability":"pure","inputs":[],
   "outputs":[{"name":"","type":"uint256"},{"name":"","type":"uint256"},{"name":"","type":"uint256"},{"name":"","type":"uint256"}]},
  {"type":"function","name":"setFour","stateMutability":"nonpayable",
   "inputs":[{"name":"a","type":"uint256"},{"name":"b","type":"uint256"},{"name":"c","type":"uint256"},{"name":"d","type":"uint256"}],"outputs":[]},
  {"type":"function","name":"getString","stateMutability":"pure","inputs":[],"outputs":[{"name":"","type":"string"}]},
  {"type":"function","name":"setText","stateMutability":"nonpayable","inputs":[{"name":"t","type":"string"}],"outputs":[]}
]"#;

fn uint(n: u64) -> Arg {
    Arg::Value(DynSolValue::Uint(U256::from(n), 256))
}

#[test]
fn scalar_chaining_splices_match_codec() {
    let abi: JsonAbi = serde_json::from_str(ABI).unwrap();
    let add = &abi.function("add").unwrap()[0];
    let set_num = &abi.function("setNum").unwrap()[0];
    let target = Address::ZERO;

    let mut b = TransactionBuilder::new();
    let x = b
        .add_call(add, target, vec![uint(2), uint(2)], U256::ZERO)
        .unwrap();
    let y = b
        .add_call(
            add,
            target,
            vec![uint(2), Arg::Ref(x[0].clone())],
            U256::ZERO,
        )
        .unwrap();
    b.add_call(set_num, target, vec![Arg::Ref(y[0].clone())], U256::ZERO)
        .unwrap();

    let script = b.build().unwrap();
    let recs = codec::decode_script(&script).unwrap();
    assert_eq!(recs.len(), 3);
    assert!(recs[0].is_static);
    assert_eq!(
        recs[0].splices,
        vec![codec::Splice {
            dest: CD + 36,
            src: 0,
            len: 32
        }]
    );
    assert_eq!(
        recs[1].splices,
        vec![codec::Splice {
            dest: CD + 4,
            src: 0,
            len: 32
        }]
    );
    assert!(!recs[2].is_static);
    assert!(recs[2].splices.is_empty());
}

#[test]
fn descriptor_can_feed_multiple_consumers() {
    let abi: JsonAbi = serde_json::from_str(ABI).unwrap();
    let add = &abi.function("add").unwrap()[0];
    let mut b = TransactionBuilder::new();
    let x = b
        .add_call(add, Address::ZERO, vec![uint(1), uint(2)], U256::ZERO)
        .unwrap();
    b.add_call(
        add,
        Address::ZERO,
        vec![Arg::Ref(x[0].clone()), Arg::Ref(x[0].clone())],
        U256::ZERO,
    )
    .unwrap();
    b.add_call(
        add,
        Address::ZERO,
        vec![uint(5), Arg::Ref(x[0].clone())],
        U256::ZERO,
    )
    .unwrap();
    let recs = codec::decode_script(&b.build().unwrap()).unwrap();
    // call 1 record size = 23 + 68 = 91
    assert_eq!(
        recs[0].splices,
        vec![
            codec::Splice {
                dest: CD + 4,
                src: 0,
                len: 32
            },
            codec::Splice {
                dest: CD + 36,
                src: 0,
                len: 32
            },
            codec::Splice {
                dest: 91 + CD + 36,
                src: 0,
                len: 32
            },
        ]
    );
}

#[test]
fn rejects_arg_count_mismatch() {
    let abi: JsonAbi = serde_json::from_str(ABI).unwrap();
    let add = &abi.function("add").unwrap()[0];
    let mut b = TransactionBuilder::new();
    let err = b
        .add_call(add, Address::ZERO, vec![uint(1)], U256::ZERO)
        .unwrap_err();
    assert!(format!("{err}").contains("argument count mismatch"));
}

#[test]
fn rejects_dynamic_ref_without_length() {
    let abi: JsonAbi = serde_json::from_str(ABI2).unwrap();
    let get_string = &abi.function("getString").unwrap()[0];
    let set_text = &abi.function("setText").unwrap()[0];
    let mut b = TransactionBuilder::new();
    let s = b
        .add_call(get_string, Address::ZERO, vec![], U256::ZERO)
        .unwrap();
    let err = b
        .add_call(
            set_text,
            Address::ZERO,
            vec![Arg::Ref(s[0].clone())],
            U256::ZERO,
        )
        .unwrap_err();
    assert!(format!("{err}").contains("requires with_length"));
}

#[test]
fn contiguous_slices_merge_and_rejects_over_63_splices() {
    let abi: JsonAbi = serde_json::from_str(ABI2).unwrap();
    let get_four = &abi.function("getFour").unwrap()[0];
    let set_four = &abi.function("setFour").unwrap()[0];
    let mut ordered = TransactionBuilder::new();
    let o = ordered
        .add_call(get_four, Address::ZERO, vec![], U256::ZERO)
        .unwrap();
    ordered
        .add_call(
            set_four,
            Address::ZERO,
            vec![
                Arg::Ref(o[0].clone()),
                Arg::Ref(o[1].clone()),
                Arg::Ref(o[2].clone()),
                Arg::Ref(o[3].clone()),
            ],
            U256::ZERO,
        )
        .unwrap();
    let recs = codec::decode_script(&ordered.build().unwrap()).unwrap();
    assert_eq!(
        recs[0].splices,
        vec![codec::Splice {
            dest: CD + 4,
            src: 0,
            len: 128
        }]
    );

    let abi1: JsonAbi = serde_json::from_str(ABI).unwrap();
    let add = &abi1.function("add").unwrap()[0];
    let set_num = &abi1.function("setNum").unwrap()[0];
    let mut b = TransactionBuilder::new();
    let x = b
        .add_call(add, Address::ZERO, vec![uint(1), uint(2)], U256::ZERO)
        .unwrap();
    for _ in 0..63 {
        b.add_call(set_num, Address::ZERO, vec![Arg::Ref(x[0].clone())], U256::ZERO)
            .unwrap();
    }
    let err = b
        .add_call(set_num, Address::ZERO, vec![Arg::Ref(x[0].clone())], U256::ZERO)
        .unwrap_err();
    assert!(format!("{err}").contains("too many variables"));
    assert_eq!(codec::decode_script(&b.build().unwrap()).unwrap().len(), 64);
}

#[test]
fn mismatched_array_layout_is_rejected_without_poisoning_builder() {
    let abi: JsonAbi = serde_json::from_str(
        r#"[
        {"type":"function","name":"get","stateMutability":"pure","inputs":[],"outputs":[{"type":"uint256[2][]"}]},
        {"type":"function","name":"bad","stateMutability":"pure","inputs":[{"type":"uint256[]"}],"outputs":[]},
        {"type":"function","name":"good","stateMutability":"pure","inputs":[{"type":"uint256[2][]"}],"outputs":[]}
    ]"#,
    )
    .unwrap();
    let mut b = TransactionBuilder::new();
    let r = b
        .add_call(
            &abi.function("get").unwrap()[0],
            Address::ZERO,
            vec![],
            U256::ZERO,
        )
        .unwrap()[0]
        .clone()
        .with_length(2);
    assert!(b
        .add_call(
            &abi.function("bad").unwrap()[0],
            Address::ZERO,
            vec![Arg::Ref(r.clone())],
            U256::ZERO
        )
        .is_err());
    b.add_call(
        &abi.function("good").unwrap()[0],
        Address::ZERO,
        vec![Arg::Ref(r)],
        U256::ZERO,
    )
    .unwrap();
    let recs = codec::decode_script(&b.build().unwrap()).unwrap();
    assert_eq!(
        recs[0].splices,
        vec![codec::Splice {
            dest: CD + 36,
            src: 32,
            len: 160
        }]
    );
}

#[test]
fn oversized_dynamic_length_returns_error_without_allocating() {
    let abi: JsonAbi = serde_json::from_str(ABI2).unwrap();
    let mut b = TransactionBuilder::new();
    let r = b
        .add_call(
            &abi.function("getString").unwrap()[0],
            Address::ZERO,
            vec![],
            U256::ZERO,
        )
        .unwrap()[0]
        .clone()
        .with_length(u64::MAX);
    let error = b
        .add_call(
            &abi.function("setText").unwrap()[0],
            Address::ZERO,
            vec![Arg::Ref(r)],
            U256::ZERO,
        )
        .unwrap_err();
    assert!(error.to_string().contains("too large"));
}

#[test]
fn rejects_reference_from_another_builder_without_mutating() {
    let abi: JsonAbi = serde_json::from_str(ABI).unwrap();
    let add = &abi.function("add").unwrap()[0];
    let set_num = &abi.function("setNum").unwrap()[0];
    let mut a = TransactionBuilder::new();
    let mut b = TransactionBuilder::new();
    let own = a
        .add_call(add, Address::ZERO, vec![uint(1), uint(2)], U256::ZERO)
        .unwrap()
        .remove(0);
    let foreign = b
        .add_call(add, Address::ZERO, vec![uint(10), uint(20)], U256::ZERO)
        .unwrap()
        .remove(0);
    let before = a.build().unwrap();
    let err = a
        .add_call(set_num, Address::ZERO, vec![Arg::Ref(foreign)], U256::ZERO)
        .unwrap_err();
    assert!(err.to_string().contains("another builder"));
    assert_eq!(a.build().unwrap(), before);
    a.add_call(set_num, Address::ZERO, vec![Arg::Ref(own)], U256::ZERO)
        .unwrap();
}

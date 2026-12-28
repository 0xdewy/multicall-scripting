//! Transaction builder for multicall-scripting — Rust port of `js/index.js`.
//!
//! Composes a sequence of calls where a value returned by one call can be spliced into the
//! calldata or ETH value of a later call, emitting a single packed `bytes script` for
//! `MulticallScripter.execute(bytes script)`.
//!
//! ## Supported (parity-tested against the JS layer)
//! - scalar return values chained as scalar arguments or dynamic `msg.value`, any number of calls apart
//! - multiple scalar return values (tuple of statics), referenced positionally; a sole struct
//!   output is flattened one level
//! - a single dynamic (`bytes` / `string` / `T[]` of statics) return sized via
//!   [`ReturnRef::with_length`]
//! - up to 63 return-value splices per call, and unlimited calls with static or dynamic `msg.value`
//!
//! ## Not ported (use the JS builder)
//! - a [`ReturnRef`] nested inside an array/tuple *argument* (top-level arguments only)
//! - element access into a returned array (`result[i]`) and struct field access by name

use alloy_dyn_abi::{DynSolType, DynSolValue};
use alloy_json_abi::{Function, Param, StateMutability};
use alloy_primitives::{Address, Bytes, FixedBytes, I256, U256};
use thiserror::Error;

use multicall_scripter_codec as codec;

#[derive(Debug, Error)]
pub enum BuildError {
    #[error("argument count mismatch: {got} vs {expected}")]
    ArgCountMismatch { got: usize, expected: usize },
    #[error("{0} is view/pure; it cannot receive msg.value")]
    ValueOnStaticCall(String),
    #[error("{ty} return value requires with_length() before use")]
    RequiresLength { ty: String },
    #[error("cannot pass a {from} return value as a {to} argument")]
    TypeMismatch { from: String, to: String },
    #[error("call #{call}: too many variables ({count}) from one call")]
    TooManyVars { call: usize, count: usize },
    #[error("unsupported: {0}")]
    Unsupported(String),
    #[error("type resolution failed: {0}")]
    TypeResolve(String),
    #[error(transparent)]
    Codec(#[from] codec::CodecError),
}

/// A reference to a value returned by a previously added call. Pass it as [`Arg::Ref`] or
/// [`MsgValue::Dynamic`] to a later `add_call` to chain it.
#[derive(Debug, Clone)]
pub struct ReturnRef {
    owner: Option<std::sync::Arc<()>>,
    call_index: usize,
    offset: u64,
    size: u64,
    is_dynamic: bool,
    requires_length: bool,
    element_size: Option<u64>,
    length: Option<u64>,
    unsupported: Option<String>,
    ty: String,
}

impl ReturnRef {
    /// Construct a static return reference from raw fields. Used by the CLI, where references
    /// arrive as `{callIndex, offset, size}` JSON.
    pub fn raw(call_index: usize, offset: u64, size: u64) -> Self {
        Self {
            owner: None,
            call_index,
            offset,
            size,
            is_dynamic: false,
            requires_length: false,
            element_size: None,
            length: None,
            unsupported: None,
            ty: "ref".into(),
        }
    }

    /// Declare the runtime length of a dynamic return value: byte length for `bytes`/`string`,
    /// element count for `T[]`. It must be exact.
    pub fn with_length(mut self, n: u64) -> Self {
        if self.unsupported.is_some() {
            return self;
        }
        if !self.is_dynamic {
            self.unsupported = Some(format!(
                "{} is static; with_length() is only for bytes, string and T[] return values",
                self.ty
            ));
            return self;
        }
        let size = match self.element_size {
            Some(elem) => n.checked_mul(elem).and_then(|n| n.checked_add(32)),
            None => n
                .div_ceil(32)
                .checked_mul(32)
                .and_then(|n| n.checked_add(32)),
        };
        match size {
            Some(size) if self.offset <= codec::MAX_SPLICE_SRC && size <= codec::MAX_SPLICE_LEN => {
                self.size = size
            }
            _ => {
                self.unsupported = Some("returnDataSize is too large".into());
                return self;
            }
        }
        self.requires_length = false;
        self.length = Some(n);
        self
    }
}

/// An argument to a call: either a literal value or a reference to a prior call's return value.
pub enum Arg {
    Value(DynSolValue),
    Ref(ReturnRef),
}

/// ETH value for a call: either a static `U256` amount or a runtime-computed [`ReturnRef`].
pub enum MsgValue {
    Static(U256),
    Dynamic(ReturnRef),
}

impl From<U256> for MsgValue {
    fn from(value: U256) -> Self {
        Self::Static(value)
    }
}

impl From<ReturnRef> for MsgValue {
    fn from(r: ReturnRef) -> Self {
        Self::Dynamic(r)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum TargetKind {
    Arg,
    Value,
}

#[derive(Clone, Copy)]
struct LogicalSplice {
    consumer: usize,
    kind: TargetKind,
    target_offset: u64,
    src: u64,
    len: u64,
}

struct Call {
    target: Address,
    calldata: Bytes,
    is_static: bool,
    has_value: bool,
    value: U256,
    splices: Vec<LogicalSplice>,
}

fn merge_logical_splices(splices: &[LogicalSplice]) -> Vec<LogicalSplice> {
    let mut sorted = splices.to_vec();
    sorted.sort_by_key(|s| (s.consumer, s.kind, s.src, s.target_offset));
    let mut merged: Vec<LogicalSplice> = Vec::with_capacity(sorted.len());
    for s in sorted {
        match merged.last_mut() {
            Some(last)
                if last.consumer == s.consumer
                    && last.kind == s.kind
                    && last.src + last.len == s.src
                    && last.target_offset + last.len == s.target_offset
                    && last.len + s.len <= codec::MAX_SPLICE_LEN =>
            {
                last.len += s.len;
            }
            _ => merged.push(s),
        }
    }
    merged
}

#[derive(Default)]
pub struct TransactionBuilder {
    owner: std::sync::Arc<()>,
    calls: Vec<Call>,
}

impl TransactionBuilder {
    pub fn new() -> Self {
        Self::default()
    }

    fn validate_ref(&self, r: &ReturnRef) -> Result<(), BuildError> {
        if r.owner
            .as_ref()
            .is_some_and(|owner| !std::sync::Arc::ptr_eq(owner, &self.owner))
        {
            return Err(BuildError::Unsupported(
                "Return reference belongs to another builder".into(),
            ));
        }
        if let Some(reason) = &r.unsupported {
            return Err(BuildError::Unsupported(reason.clone()));
        }
        if r.is_dynamic && r.requires_length {
            return Err(BuildError::RequiresLength { ty: r.ty.clone() });
        }
        if r.call_index >= self.calls.len()
            || r.offset > codec::MAX_SPLICE_SRC
            || r.size > codec::MAX_SPLICE_LEN
        {
            return Err(BuildError::Unsupported("Invalid return reference".into()));
        }
        Ok(())
    }

    /// Mirrors `addCall`. Returns one [`ReturnRef`] per declared output (positional; a sole
    /// struct output is flattened into its components).
    pub fn add_call(
        &mut self,
        function: &Function,
        target: Address,
        args: Vec<Arg>,
        msg_value: impl Into<MsgValue>,
    ) -> Result<Vec<ReturnRef>, BuildError> {
        if args.len() != function.inputs.len() {
            return Err(BuildError::ArgCountMismatch {
                got: args.len(),
                expected: function.inputs.len(),
            });
        }
        let is_static = matches!(
            function.state_mutability,
            StateMutability::Pure | StateMutability::View
        );
        let msg_value = msg_value.into();
        let (has_value, static_value, dynamic_value_ref) = match msg_value {
            MsgValue::Static(v) => {
                if is_static && v > U256::ZERO {
                    return Err(BuildError::ValueOnStaticCall(function.name.clone()));
                }
                (v > U256::ZERO, v, None)
            }
            MsgValue::Dynamic(r) => {
                if is_static {
                    return Err(BuildError::ValueOnStaticCall(function.name.clone()));
                }
                if r.is_dynamic || r.size != 32 {
                    return Err(BuildError::TypeMismatch {
                        from: r.ty.clone(),
                        to: "uint256".into(),
                    });
                }
                self.validate_ref(&r)?;
                (true, U256::ZERO, Some(r))
            }
        };

        let input_types: Vec<DynSolType> = function
            .inputs
            .iter()
            .map(|p| {
                p.selector_type()
                    .parse::<DynSolType>()
                    .map_err(|e| BuildError::TypeResolve(e.to_string()))
            })
            .collect::<Result<_, _>>()?;

        for (arg, ty) in args.iter().zip(&input_types) {
            let Arg::Ref(r) = arg else { continue };
            self.validate_ref(r)?;
            if r.is_dynamic != is_dynamic(ty)
                || (if r.is_dynamic {
                    r.ty != ty.to_string()
                } else {
                    r.size != static_size(ty)
                })
            {
                return Err(BuildError::TypeMismatch {
                    from: r.ty.clone(),
                    to: ty.to_string(),
                });
            }
        }

        let values: Vec<DynSolValue> = args
            .iter()
            .zip(&input_types)
            .map(|(arg, ty)| match arg {
                Arg::Value(v) => v.clone(),
                Arg::Ref(r) if r.is_dynamic => placeholder_value(ty, r.length.unwrap_or(0)),
                Arg::Ref(_) => default_value(ty),
            })
            .collect();
        if !DynSolValue::matches_many(&values, &input_types) {
            return Err(BuildError::TypeResolve(
                "literal argument does not match its ABI type".into(),
            ));
        }
        let calldata = encode_calldata(function, &values);
        if calldata.len() as u64 > codec::MAX_ARGS_LEN {
            return Err(BuildError::Codec(codec::CodecError::CalldataTooLarge));
        }

        let consumer = self.calls.len();
        let mut patches: Vec<(usize, LogicalSplice)> = Vec::new();
        if let Some(r) = dynamic_value_ref {
            patches.push((
                r.call_index,
                LogicalSplice {
                    consumer,
                    kind: TargetKind::Value,
                    target_offset: 0,
                    src: r.offset,
                    len: r.size,
                },
            ));
        }

        let mut head_pos = 4u64;
        for (arg, ty) in args.iter().zip(&input_types) {
            if let Arg::Ref(r) = arg {
                let pos = if is_dynamic(ty) {
                    4 + read_word(&calldata, head_pos)
                } else {
                    head_pos
                };
                patches.push((
                    r.call_index,
                    LogicalSplice {
                        consumer,
                        kind: TargetKind::Arg,
                        target_offset: pos,
                        src: r.offset,
                        len: r.size,
                    },
                ));
            }
            head_pos += head_size(ty);
        }

        // Validate every affected producer before mutating state so a failed add_call is retryable.
        let mut producers: Vec<usize> = patches.iter().map(|(i, _)| *i).collect();
        producers.sort_unstable();
        producers.dedup();
        for index in producers {
            let mut trial = self.calls[index].splices.clone();
            for (_, s) in patches.iter().filter(|(i, _)| *i == index) {
                trial.push(*s);
            }
            let merged = merge_logical_splices(&trial);
            if merged.len() as u64 > codec::MAX_SPLICES {
                return Err(BuildError::TooManyVars {
                    call: index,
                    count: merged.len(),
                });
            }
        }

        for (index, s) in patches {
            self.calls[index].splices.push(s);
        }

        self.calls.push(Call {
            target,
            calldata,
            is_static,
            has_value,
            value: static_value,
            splices: Vec::new(),
        });

        self.build_function_outputs(function)
    }

    fn build_function_outputs(&self, function: &Function) -> Result<Vec<ReturnRef>, BuildError> {
        let call_index = self.calls.len() - 1;
        let (params, base): (Vec<&Param>, u64) = match function.outputs.as_slice() {
            [only] if only.ty == "tuple" => {
                let comps: Vec<&Param> = only.components.iter().collect();
                let base = if comps.iter().any(|c| param_is_dynamic(c)) {
                    32
                } else {
                    0
                };
                (comps, base)
            }
            outputs => (outputs.iter().collect(), 0),
        };

        let dynamics = params.iter().filter(|p| param_is_dynamic(p)).count();
        let heads: u64 = params.iter().map(|p| param_head_size(p)).sum();
        let mut head_pos = base;
        let mut refs = Vec::with_capacity(params.len());
        for p in params {
            let dynamic = param_is_dynamic(p);
            let (offset, unsupported) = if dynamic {
                let reason = if dynamics > 1 {
                    Some(format!(
                        "{} return value: more than one dynamic value in the return data",
                        p.ty
                    ))
                } else if p.ty != "bytes" && p.ty != "string" && !p.ty.ends_with("[]") {
                    Some(format!("{} return value: whole dynamic tuples and fixed arrays of dynamic elements are not supported", p.ty))
                } else if p.ty.ends_with("[]") && param_is_dynamic(&element_param(p)) {
                    Some(format!(
                        "{} return value: arrays of dynamic elements are not supported",
                        p.ty
                    ))
                } else {
                    None
                };
                (base + heads, reason)
            } else {
                (head_pos, None)
            };
            let element_size = if dynamic && p.ty.ends_with("[]") {
                Some(param_static_size(&element_param(p)))
            } else {
                None
            };
            refs.push(ReturnRef {
                owner: Some(self.owner.clone()),
                call_index,
                offset,
                size: if dynamic { 32 } else { param_static_size(p) },
                is_dynamic: dynamic,
                requires_length: dynamic,
                element_size,
                length: None,
                unsupported,
                ty: p.selector_type().into_owned(),
            });
            head_pos += param_head_size(p);
        }
        Ok(refs)
    }

    /// Build the packed `bytes script` for `MulticallScripter.execute(bytes script)`.
    pub fn build(&self) -> Result<Bytes, BuildError> {
        let merged_per_call: Vec<Vec<LogicalSplice>> = self
            .calls
            .iter()
            .map(|c| merge_logical_splices(&c.splices))
            .collect();

        let mut rec_start = Vec::with_capacity(self.calls.len());
        let mut rec_end = Vec::with_capacity(self.calls.len());
        let mut cursor = 0usize;
        for (c, merged) in self.calls.iter().zip(&merged_per_call) {
            rec_start.push(cursor);
            let size = codec::HEADER_BYTES
                + if c.has_value { codec::VALUE_BYTES } else { 0 }
                + codec::ARGS_LEN_BYTES
                + c.calldata.len()
                + merged.len() * codec::SPLICE_BYTES;
            cursor += size;
            rec_end.push(cursor);
        }

        let mut records = Vec::with_capacity(self.calls.len());
        for (i, (c, merged)) in self.calls.iter().zip(&merged_per_call).enumerate() {
            let mut splices = Vec::with_capacity(merged.len());
            for s in merged {
                let consumer = &self.calls[s.consumer];
                let abs_dest = match s.kind {
                    TargetKind::Value => rec_start[s.consumer] + codec::HEADER_BYTES,
                    TargetKind::Arg => {
                        rec_start[s.consumer]
                            + codec::HEADER_BYTES
                            + if consumer.has_value {
                                codec::VALUE_BYTES
                            } else {
                                0
                            }
                            + codec::ARGS_LEN_BYTES
                            + s.target_offset as usize
                    }
                };
                let rel_dest = abs_dest
                    .checked_sub(rec_end[i])
                    .ok_or(BuildError::Codec(codec::CodecError::SpliceDestTooLarge))?;
                if rel_dest as u64 > codec::MAX_SPLICE_DEST {
                    return Err(BuildError::Codec(codec::CodecError::SpliceDestTooLarge));
                }
                splices.push(codec::Splice {
                    dest: rel_dest as u32,
                    src: s.src as u16,
                    len: s.len as u16,
                });
            }
            records.push(codec::CallRecord {
                target: c.target,
                calldata: c.calldata.clone(),
                is_static: c.is_static,
                has_value: c.has_value,
                value: c.value,
                splices,
            });
        }

        Ok(codec::encode_script(&records)?)
    }
}

fn encode_calldata(function: &Function, values: &[DynSolValue]) -> Bytes {
    let encoded = DynSolValue::Tuple(values.to_vec()).abi_encode_params();
    let mut data = function.selector().to_vec();
    data.extend_from_slice(&encoded);
    Bytes::from(data)
}

fn read_word(data: &Bytes, pos: u64) -> u64 {
    let pos = pos as usize;
    let word = U256::from_be_slice(&data[pos..pos + 32]);
    u64::try_from(word).expect("head pointer fits in u64")
}

fn is_dynamic(ty: &DynSolType) -> bool {
    match ty {
        DynSolType::Bytes | DynSolType::String | DynSolType::Array(_) => true,
        DynSolType::FixedArray(inner, _) => is_dynamic(inner),
        DynSolType::Tuple(tys) => tys.iter().any(is_dynamic),
        _ => false,
    }
}

fn static_size(ty: &DynSolType) -> u64 {
    match ty {
        DynSolType::FixedArray(inner, n) => *n as u64 * static_size(inner),
        DynSolType::Tuple(tys) => tys.iter().map(static_size).sum(),
        _ => 32,
    }
}

fn head_size(ty: &DynSolType) -> u64 {
    if is_dynamic(ty) {
        32
    } else {
        static_size(ty)
    }
}

fn array_suffix(ty: &str) -> Option<(&str, Option<usize>)> {
    let open = ty.rfind('[')?;
    if !ty.ends_with(']') {
        return None;
    }
    let inner = &ty[open + 1..ty.len() - 1];
    let count = if inner.is_empty() {
        None
    } else {
        Some(inner.parse().ok()?)
    };
    Some((&ty[..open], count))
}

fn element_param(p: &Param) -> Param {
    let (base, _) = array_suffix(&p.ty).expect("array type");
    Param {
        ty: base.to_string(),
        name: p.name.clone(),
        components: p.components.clone(),
        internal_type: None,
    }
}

fn param_is_dynamic(p: &Param) -> bool {
    if let Some((_, count)) = array_suffix(&p.ty) {
        return count.is_none() || param_is_dynamic(&element_param(p));
    }
    match p.ty.as_str() {
        "bytes" | "string" => true,
        "tuple" => p.components.iter().any(param_is_dynamic),
        _ => false,
    }
}

fn param_static_size(p: &Param) -> u64 {
    if let Some((_, Some(count))) = array_suffix(&p.ty) {
        return count as u64 * param_static_size(&element_param(p));
    }
    if p.ty == "tuple" {
        return p.components.iter().map(param_static_size).sum();
    }
    32
}

fn param_head_size(p: &Param) -> u64 {
    if param_is_dynamic(p) {
        32
    } else {
        param_static_size(p)
    }
}

fn placeholder_value(ty: &DynSolType, n: u64) -> DynSolValue {
    let n = n as usize;
    match ty {
        DynSolType::String => DynSolValue::String(" ".repeat(n)),
        DynSolType::Bytes => DynSolValue::Bytes(vec![0u8; n]),
        DynSolType::Array(inner) => {
            DynSolValue::Array((0..n).map(|_| default_value(inner)).collect())
        }
        _ => default_value(ty),
    }
}

fn default_value(ty: &DynSolType) -> DynSolValue {
    match ty {
        DynSolType::Bool => DynSolValue::Bool(false),
        DynSolType::Int(n) => DynSolValue::Int(I256::ZERO, *n),
        DynSolType::Uint(n) => DynSolValue::Uint(U256::ZERO, *n),
        DynSolType::Address => DynSolValue::Address(Address::ZERO),
        DynSolType::Function => DynSolValue::Function(Default::default()),
        DynSolType::FixedBytes(n) => DynSolValue::FixedBytes(FixedBytes::<32>::ZERO, *n),
        DynSolType::Bytes => DynSolValue::Bytes(Vec::new()),
        DynSolType::String => DynSolValue::String(String::new()),
        DynSolType::Array(_) => DynSolValue::Array(Vec::new()),
        DynSolType::FixedArray(inner, n) => {
            DynSolValue::FixedArray((0..*n).map(|_| default_value(inner)).collect())
        }
        DynSolType::Tuple(tys) => DynSolValue::Tuple(tys.iter().map(default_value).collect()),
    }
}

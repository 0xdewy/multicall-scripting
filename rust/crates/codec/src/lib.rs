//! Packed script binary codec for multicall-scripting.
//!
//! Direct port of `js/encoding.js`. Constants are generated at build time from
//! `schema/offset-schema.json` (shared with Solidity and JavaScript).

use alloy_primitives::{Address, Bytes, U256};
use thiserror::Error;

include!(concat!(env!("OUT_DIR"), "/schema_constants.rs"));

#[derive(Debug, Error, PartialEq, Eq)]
pub enum CodecError {
    #[error("Static call cannot have ETH value")]
    StaticCallWithValue,
    #[error("Too many splices ({0}); at most 63 per call")]
    TooManySplices(usize),
    #[error("calldata exceeds 65535 bytes")]
    CalldataTooLarge,
    #[error("splice dest exceeds 16777215")]
    SpliceDestTooLarge,
    #[error("Truncated script")]
    TruncatedScript,
    #[error("Invalid script: FLAG_STATIC combined with FLAG_VALUE")]
    InvalidFlags,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Splice {
    pub dest: u32,
    pub src: u16,
    pub len: u16,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CallRecord {
    pub target: Address,
    pub calldata: Bytes,
    pub is_static: bool,
    pub has_value: bool,
    pub value: U256,
    pub splices: Vec<Splice>,
}

impl CallRecord {
    pub fn byte_length(&self) -> usize {
        let include_value = self.has_value || self.value > U256::ZERO;
        HEADER_BYTES
            + if include_value { VALUE_BYTES } else { 0 }
            + ARGS_LEN_BYTES
            + self.calldata.len()
            + self.splices.len() * SPLICE_BYTES
    }
}

pub fn encode_call_into(record: &CallRecord, out: &mut Vec<u8>) -> Result<(), CodecError> {
    let include_value = record.has_value || record.value > U256::ZERO;
    if record.is_static && include_value {
        return Err(CodecError::StaticCallWithValue);
    }
    if record.splices.len() as u64 > MAX_SPLICES {
        return Err(CodecError::TooManySplices(record.splices.len()));
    }
    let args_len = u16::try_from(record.calldata.len()).map_err(|_| CodecError::CalldataTooLarge)?;

    let mut flags = record.splices.len() as u8;
    if record.is_static {
        flags |= FLAG_STATIC;
    }
    if include_value {
        flags |= FLAG_VALUE;
    }

    out.push(flags);
    out.extend_from_slice(record.target.as_slice());
    if include_value {
        out.extend_from_slice(&record.value.to_be_bytes::<32>());
    }
    out.extend_from_slice(&args_len.to_be_bytes());
    out.extend_from_slice(&record.calldata);

    for s in &record.splices {
        if s.dest as u64 > MAX_SPLICE_DEST {
            return Err(CodecError::SpliceDestTooLarge);
        }
        let d = s.dest.to_be_bytes();
        out.extend_from_slice(&d[1..4]);
        out.extend_from_slice(&s.src.to_be_bytes());
        out.extend_from_slice(&s.len.to_be_bytes());
    }
    Ok(())
}

pub fn encode_call(record: &CallRecord) -> Result<Bytes, CodecError> {
    let mut out = Vec::with_capacity(record.byte_length());
    encode_call_into(record, &mut out)?;
    Ok(Bytes::from(out))
}

pub fn encode_script(records: &[CallRecord]) -> Result<Bytes, CodecError> {
    let total: usize = records.iter().map(CallRecord::byte_length).sum();
    let mut out = Vec::with_capacity(total);
    for r in records {
        encode_call_into(r, &mut out)?;
    }
    Ok(Bytes::from(out))
}

pub fn decode_script(script: &[u8]) -> Result<Vec<CallRecord>, CodecError> {
    let mut records = Vec::new();
    let mut pos = 0usize;
    let total = script.len();

    let take = |pos: &mut usize, n: usize| -> Result<&[u8], CodecError> {
        let end = pos.checked_add(n).ok_or(CodecError::TruncatedScript)?;
        if end > total {
            return Err(CodecError::TruncatedScript);
        }
        let slice = &script[*pos..end];
        *pos = end;
        Ok(slice)
    };

    while pos < total {
        let flags = take(&mut pos, 1)?[0];
        let is_static = (flags & FLAG_STATIC) != 0;
        let has_value = (flags & FLAG_VALUE) != 0;
        let num_splices = (flags & SPLICE_COUNT_MASK) as usize;
        if is_static && has_value {
            return Err(CodecError::InvalidFlags);
        }

        let target = Address::from_slice(take(&mut pos, 20)?);
        let value = if has_value {
            U256::from_be_slice(take(&mut pos, 32)?)
        } else {
            U256::ZERO
        };
        let len_bytes = take(&mut pos, 2)?;
        let args_len = u16::from_be_bytes([len_bytes[0], len_bytes[1]]) as usize;
        let calldata = Bytes::copy_from_slice(take(&mut pos, args_len)?);

        let mut splices = Vec::with_capacity(num_splices);
        for _ in 0..num_splices {
            let sb = take(&mut pos, 7)?;
            let dest = u32::from_be_bytes([0, sb[0], sb[1], sb[2]]);
            let src = u16::from_be_bytes([sb[3], sb[4]]);
            let len = u16::from_be_bytes([sb[5], sb[6]]);
            splices.push(Splice { dest, src, len });
        }

        records.push(CallRecord {
            target,
            calldata,
            is_static,
            has_value,
            value,
            splices,
        });
    }

    Ok(records)
}

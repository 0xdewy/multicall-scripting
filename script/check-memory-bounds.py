# /// script
# dependencies = ["z3-solver==5.1.0.0"]
# ///
# Run: uv run script/check-memory-bounds.py
# Models the range checks in both executors; changes to those checks require model review.
from z3 import BitVec, BitVecVal, ULE, UGE, ULT, UGT, Or, Solver, unsat
B = lambda n: BitVecVal(n, 256)
ptr, end, args_len, num_splices, off, size, source, actual = [
    BitVec(n, 256) for n in ('ptr', 'end', 'args_len', 'num_splices', 'off', 'size', 'source', 'actual')
]
# Assumption: allocated memory addresses are below 2**64, far above feasible EVM memory.
allocated = [UGE(ptr, B(128)), ULE(ptr, end), ULT(end, B(2**64))]
def prove(name, assumptions, violation):
    s = Solver(); s.set(timeout=30000); s.add(*assumptions, violation)
    result = s.check()
    assert result == unsat, (name, result, s.model() if str(result) == 'sat' else '')
    print('UNSAT:', name)

# 1. Record without FLAG_VALUE: [1 flags][20 target][2 argsLen][args][numSplices * 7]
p0 = ptr + B(21)
args0 = p0 + B(2)
sptr0 = args0 + args_len
next0 = sptr0 + num_splices * B(7)
prove('accepted record (no value) cannot wrap or read past the region',
      allocated + [ULT(args_len, B(2**16)), ULT(num_splices, B(64)), ULE(args0, end), ULE(next0, end)],
      Or(ULT(p0, ptr), ULT(args0, p0), ULT(sptr0, args0), ULT(next0, sptr0), UGT(next0, end)))

# 2. Record with FLAG_VALUE: [1 flags][20 target][32 value][2 argsLen][args][numSplices * 7]
p1 = ptr + B(21)
val_end = p1 + B(32)
args1 = p1 + B(34)
sptr1 = args1 + args_len
next1 = sptr1 + num_splices * B(7)
prove('accepted record (with value) cannot wrap or read past the region',
      allocated + [ULT(args_len, B(2**16)), ULT(num_splices, B(64)), ULE(args1, end), ULE(next1, end)],
      Or(ULT(p1, ptr), ULT(val_end, p1), ULT(args1, val_end), ULT(sptr1, args1), ULT(next1, sptr1), UGT(next1, end)))

# 3. Splice destination: 24-bit offset relative to nextRec, 16-bit length
dest = ptr + off
prove('accepted 24/16-bit splice destination cannot wrap or write backwards',
      allocated + [ULT(off, B(2**24)), ULT(size, B(2**16)), ULE(dest + size, end)],
      Or(ULT(dest, ptr), ULT(dest + size, dest), UGT(dest, end)))

# 4. Splice source: 16-bit src, 16-bit len contained in actual returndatasize()
prove('accepted 16/16-bit splice source is contained in actual returndata',
      [ULT(source, B(2**16)), ULT(size, B(2**16)), ULE(source + size, actual)],
      Or(ULT(source + size, source), UGT(source + size, actual)))

print('These are scoped bit-vector checks, not a proof of the complete contracts or compiler.')

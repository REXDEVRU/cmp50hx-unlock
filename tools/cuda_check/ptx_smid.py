#!/usr/bin/env python3
"""Locate defective SMs: INT-mix kernel that also stores %smid per thread.

After the run, print the set of SM ids whose threads produced wrong
results (or zero), i.e. the physical SM numbering of defective units.
Usage: ptx_smid.py [device]
"""
import ctypes
import sys
from collections import Counter

PTX = r"""
.version 8.3
.target sm_75
.address_size 64

.visible .entry k_int_smid(.param .u64 outp, .param .u64 smidp, .param .u32 n) {
    .reg .b32 %r<14>;
    .reg .u64 %rd<6>;
    .reg .pred %p<2>;
    mov.u32 %r0, %tid.x;
    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mad.lo.u32 %r3, %r1, %r2, %r0;
    ld.param.u32 %r4, [n];
    setp.ge.u32 %p0, %r3, %r4;
    @%p0 bra DONE;
    mul.lo.u32 %r5, %r3, 2654435761;
    add.u32 %r5, %r5, 305419896;
    mov.u32 %r6, 0;
LOOPINT:
    add.u32 %r7, %r5, %r3;
    add.u32 %r7, %r7, %r6;
    mov.u32 %r8, %r7;
    shr.u32 %r9, %r8, 16;
    xor.b32 %r8, %r8, %r9;
    mul.lo.u32 %r8, %r8, 0x7feb352d;
    shr.u32 %r9, %r8, 15;
    xor.b32 %r8, %r8, %r9;
    mul.lo.u32 %r8, %r8, 0x846ca68b;
    shr.u32 %r9, %r8, 16;
    xor.b32 %r8, %r8, %r9;
    mov.u32 %r5, %r8;
    add.u32 %r6, %r6, 1;
    setp.lt.u32 %p1, %r6, 16;
    @%p1 bra LOOPINT;
    cvt.u64.u32 %rd0, %r3;
    shl.b64 %rd0, %rd0, 2;
    ld.param.u64 %rd1, [outp];
    add.u64 %rd2, %rd1, %rd0;
    st.global.u32 [%rd2], %r5;
    ld.param.u64 %rd3, [smidp];
    add.u64 %rd3, %rd3, %rd0;
    mov.u32 %r10, %smid;
    st.global.u32 [%rd3], %r10;
DONE:
    ret;
}
"""

cuda = ctypes.CDLL("libcuda.so")


def chk(rc, what):
    if rc != 0:
        err = ctypes.c_char_p()
        cuda.cuGetErrorString(rc, ctypes.byref(err))
        print(f"FAIL {what}: CUDA {rc}: {err.value.decode(errors='replace')}")
        sys.exit(1)


def mix(x):
    x ^= x >> 16
    x = (x * 0x7FEB352D) & 0xFFFFFFFF
    x ^= x >> 15
    x = (x * 0x846CA68B) & 0xFFFFFFFF
    x ^= x >> 16
    return x


def main():
    dev = int(sys.argv[1]) if len(sys.argv) > 1 else 1
    chk(cuda.cuInit(0), "init")
    d = ctypes.c_int()
    chk(cuda.cuDeviceGet(ctypes.byref(d), dev), "getdev")
    sm = ctypes.c_int()
    chk(cuda.cuDeviceGetAttribute(ctypes.byref(sm), 16, d), "smcount")
    ctx = ctypes.c_void_p()
    chk(cuda.cuCtxCreate(ctypes.byref(ctx), 0, d), "ctx")
    mod = ctypes.c_void_p()
    chk(cuda.cuModuleLoadData(ctypes.byref(mod), PTX.encode()), "load")
    fn = ctypes.c_void_p()
    chk(cuda.cuModuleGetFunction(ctypes.byref(fn), mod, b"k_int_smid"), "getfun")

    N = 1 << 20
    blocks = (N + 255) // 256
    outs = {}
    for name in ("out", "smid"):
        p = ctypes.c_uint64()
        chk(cuda.cuMemAlloc(ctypes.byref(p), N * 4), "alloc")
        outs[name] = p.value
    p_out = ctypes.c_uint64(outs["out"])
    p_smid = ctypes.c_uint64(outs["smid"])
    p_n = ctypes.c_uint32(N)
    args = (ctypes.c_void_p * 3)(ctypes.addressof(p_out), ctypes.addressof(p_smid),
                                  ctypes.addressof(p_n))
    chk(cuda.cuLaunchKernel(fn, blocks, 1, 1, 256, 1, 1, 0, None, args, None), "launch")
    chk(cuda.cuCtxSynchronize(), "sync")
    res = (ctypes.c_uint32 * N)()
    smids = (ctypes.c_uint32 * N)()
    chk(cuda.cuMemcpyDtoH(res, ctypes.c_uint64(outs["out"]), N * 4), "dtoh out")
    chk(cuda.cuMemcpyDtoH(smids, ctypes.c_uint64(outs["smid"]), N * 4), "dtoh smid")

    bad_by_smid = Counter()
    total_by_smid = Counter()
    for i in range(N):
        total_by_smid[smids[i]] += 1
        x = (i * 2654435761 + 0x12345678) & 0xFFFFFFFF
        for k in range(16):
            x = mix((x + i + k) & 0xFFFFFFFF)
        if res[i] != x:
            bad_by_smid[smids[i]] += 1
    print(f"device={dev} SMcount={sm.value} distinct_smids={len(total_by_smid)}")
    for s in sorted(total_by_smid):
        b = bad_by_smid.get(s, 0)
        if b:
            print(f"SMID {s}: bad={b}/{total_by_smid[s]}")
    bad_idx = []
    for i in range(N):
        x = (i * 2654435761 + 0x12345678) & 0xFFFFFFFF
        for k in range(16):
            x = mix((x + i + k) & 0xFFFFFFFF)
        if res[i] != x:
            bad_idx.append(i)
    print("BAD_COUNT:", len(bad_idx))
    print("BAD_FIRST20:", bad_idx[:20])
    from collections import Counter as C
    print("BAD_BY_BLOCK:", dict(sorted(C(i//256 for i in bad_idx).items())[:20]))
    print("BAD_SMIDS:", ",".join(str(s) for s in sorted(bad_by_smid)) or "none")
    return 1 if bad_by_smid else 0


if __name__ == "__main__":
    raise SystemExit(main())

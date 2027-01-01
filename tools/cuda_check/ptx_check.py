#!/usr/bin/env python3
"""CMP 50HX SM correctness screen via driver-API PTX (no nvcc needed).

Kernels: FP32 FMA chain, FP64 FMA chain, INT32 mix, global atomicAdd.
Every result is recomputed on the host (libm fmaf/fma for exact FMA
semantics) and compared bit-exactly. A defective/unlocked-wrongly SM
shows up as a mismatch or a CUDA launch/sync error.
Exit 0 iff all checks pass.
"""
import ctypes
import struct
import sys

PTX = r"""
.version 8.3
.target sm_75
.address_size 64

.visible .entry k_fma32(.param .u64 outp, .param .u32 n) {
    .reg .f32 %f<4>;
    .reg .b32 %r<10>;
    .reg .u64 %rd<4>;
    .reg .pred %p<2>;
    mov.u32 %r0, %tid.x;
    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mad.lo.u32 %r3, %r1, %r2, %r0;
    ld.param.u32 %r4, [n];
    setp.ge.u32 %p0, %r3, %r4;
    @%p0 bra DONE;
    and.b32 %r5, %r3, 1023;
    cvt.rn.f32.u32 %f0, %r5;
    mul.rn.f32 %f0, %f0, 0.125;
    add.rn.f32 %f0, %f0, 1.0;
    mov.u32 %r6, 48;
LOOP32:
    fma.rn.f32 %f0, %f0, 1.0009765625, 0.5;
    sub.u32 %r6, %r6, 1;
    setp.gt.u32 %p1, %r6, 0;
    @%p1 bra LOOP32;
    cvt.u64.u32 %rd0, %r3;
    shl.b64 %rd0, %rd0, 2;
    ld.param.u64 %rd1, [outp];
    add.u64 %rd1, %rd1, %rd0;
    st.global.f32 [%rd1], %f0;
DONE:
    ret;
}

.visible .entry k_fma64(.param .u64 outp, .param .u32 n) {
    .reg .f64 %dval<3>;
    .reg .b32 %r<10>;
    .reg .u64 %rd<4>;
    .reg .pred %p<2>;
    mov.u32 %r0, %tid.x;
    mov.u32 %r1, %ctaid.x;
    mov.u32 %r2, %ntid.x;
    mad.lo.u32 %r3, %r1, %r2, %r0;
    ld.param.u32 %r4, [n];
    setp.ge.u32 %p0, %r3, %r4;
    @%p0 bra DONE;
    and.b32 %r5, %r3, 1023;
    cvt.rn.f64.u32 %dval0, %r5;
    mul.rn.f64 %dval0, %dval0, 0.25;
    add.rn.f64 %dval0, %dval0, 1.0;
    mov.u32 %r6, 24;
LOOP64:
    fma.rn.f64 %dval0, %dval0, 1.00000011920928955078125, 0.125;
    sub.u32 %r6, %r6, 1;
    setp.gt.u32 %p1, %r6, 0;
    @%p1 bra LOOP64;
    cvt.u64.u32 %rd0, %r3;
    shl.b64 %rd0, %rd0, 3;
    ld.param.u64 %rd1, [outp];
    add.u64 %rd1, %rd1, %rd0;
    st.global.f64 [%rd1], %dval0;
DONE:
    ret;
}

.visible .entry k_int(.param .u64 outp, .param .u32 n) {
    .reg .b32 %r<12>;
    .reg .u64 %rd<4>;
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
    add.u64 %rd1, %rd1, %rd0;
    st.global.u32 [%rd1], %r5;
DONE:
    ret;
}

.visible .entry k_atomic(.param .u64 cntp) {
    .reg .b32 %r<2>;
    .reg .u64 %rd<2>;
    ld.param.u64 %rd0, [cntp];
    atom.global.add.u32 %r0, [%rd0], 1;
    ret;
}
"""

libm = ctypes.CDLL("libm.so.6")
libm.fmaf.restype = ctypes.c_float
libm.fmaf.argtypes = [ctypes.c_float, ctypes.c_float, ctypes.c_float]
libm.fma.restype = ctypes.c_double
libm.fma.argtypes = [ctypes.c_double, ctypes.c_double, ctypes.c_double]

cuda = ctypes.CDLL("libcuda.so")


def chk(rc, what):
    if rc != 0:
        err = ctypes.c_char_p()
        cuda.cuGetErrorString(rc, ctypes.byref(err))
        print(f"FAIL {what}: CUDA error {rc}: {err.value.decode(errors='replace')}")
        sys.exit(1)


def main():
    dev = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    chk(cuda.cuInit(0), "cuInit")
    d = ctypes.c_int()
    chk(cuda.cuDeviceGet(ctypes.byref(d), dev), "cuDeviceGet")
    sm = ctypes.c_int()
    chk(cuda.cuDeviceGetAttribute(ctypes.byref(sm), 16, d), "SM count")
    ctx = ctypes.c_void_p()
    chk(cuda.cuCtxCreate(ctypes.byref(ctx), 0, d), "ctx create")

    mod = ctypes.c_void_p()
    chk(cuda.cuModuleLoadData(ctypes.byref(mod), PTX.encode()), "module load")
    funcs = {}
    for name in ("k_fma32", "k_fma64", "k_int", "k_atomic"):
        f = ctypes.c_void_p()
        chk(cuda.cuModuleGetFunction(ctypes.byref(f), mod, name.encode()), f"getfun {name}")
        funcs[name] = f

    def alloc(nbytes):
        p = ctypes.c_uint64()
        chk(cuda.cuMemAlloc(ctypes.byref(p), nbytes), "alloc")
        return p.value

    def launch(name, grid, block, args):
        arr = (ctypes.c_void_p * len(args))(*[ctypes.addressof(a) for a in args])
        rc = cuda.cuLaunchKernel(funcs[name], grid, 1, 1, block, 1, 1, 0, None, arr, None)
        chk(rc, f"launch {name}")
        chk(cuda.cuCtxSynchronize(), f"sync {name}")

    def copy_d2h(host_buf, dev_ptr, nbytes):
        chk(cuda.cuMemcpyDtoH(host_buf, ctypes.c_uint64(dev_ptr), nbytes), "dtoh")

    N = 1 << 20
    blocks = (N + 255) // 256
    total_bad = 0

    # --- FP32 FMA chain (1024 distinct seeds) ---
    out = alloc(N * 4)
    p_out = ctypes.c_uint64(out)
    p_n = ctypes.c_uint32(N)
    launch("k_fma32", blocks, 256, [p_out, p_n])
    res = (ctypes.c_float * N)()
    copy_d2h(res, out, N * 4)
    expect = {}
    for s in range(1024):
        v = ctypes.c_float(s * 0.125 + 1.0).value
        for _ in range(48):
            v = libm.fmaf(v, ctypes.c_float(1.0009765625).value, ctypes.c_float(0.5).value)
        expect[s] = struct.pack("<f", v)
    bad = sum(1 for i in range(N) if struct.pack("<f", res[i]) != expect[i & 1023])
    print(f"FP32 fma chain: checked={N} bad={bad} {'FAIL' if bad else 'OK'}")
    total_bad += bad
    cuda.cuMemFree(ctypes.c_uint64(out))

    # --- FP64 FMA chain (1024 distinct seeds) ---
    out = alloc(N * 8)
    p_out = ctypes.c_uint64(out)
    launch("k_fma64", blocks, 256, [p_out, p_n])
    res = (ctypes.c_double * N)()
    copy_d2h(res, out, N * 8)
    expect = {}
    for s in range(1024):
        v = s * 0.25 + 1.0
        for _ in range(24):
            v = libm.fma(v, 1.00000011920928955078125, 0.125)
        expect[s] = struct.pack("<d", v)
    bad = sum(1 for i in range(N) if struct.pack("<d", res[i]) != expect[i & 1023])
    print(f"FP64 fma chain: checked={N} bad={bad} {'FAIL' if bad else 'OK'}")
    total_bad += bad
    cuda.cuMemFree(ctypes.c_uint64(out))

    # --- INT32 mix (full recompute, python uint32 wrap) ---
    out = alloc(N * 4)
    p_out = ctypes.c_uint64(out)
    launch("k_int", blocks, 256, [p_out, p_n])
    res = (ctypes.c_uint32 * N)()
    copy_d2h(res, out, N * 4)

    def mix(x):
        x ^= x >> 16
        x = (x * 0x7FEB352D) & 0xFFFFFFFF
        x ^= x >> 15
        x = (x * 0x846CA68B) & 0xFFFFFFFF
        x ^= x >> 16
        return x

    bad = 0
    for i in range(N):
        x = (i * 2654435761 + 0x12345678) & 0xFFFFFFFF
        for k in range(16):
            x = mix((x + i + k) & 0xFFFFFFFF)
        if res[i] != x:
            bad += 1
            if bad <= 3:
                print(f"INT mismatch i={i} got={res[i]:08x} want={x:08x}")
    print(f"INT32 mix: checked={N} bad={bad} {'FAIL' if bad else 'OK'}")
    total_bad += bad
    cuda.cuMemFree(ctypes.c_uint64(out))

    # --- atomicAdd ---
    cnt = alloc(4)
    chk(cuda.cuMemsetD32(ctypes.c_uint64(cnt), 0, 1), "memset")
    p_cnt = ctypes.c_uint64(cnt)
    launch("k_atomic", blocks, 256, [p_cnt])
    h = ctypes.c_uint32()
    chk(cuda.cuMemcpyDtoH(ctypes.byref(h), ctypes.c_uint64(cnt), 4), "cnt dtoh")
    ok = h.value == blocks * 256
    print(f"AtomicAdd: count={h.value} expected={blocks * 256} {'OK' if ok else 'FAIL'}")
    total_bad += 0 if ok else 1
    cuda.cuMemFree(ctypes.c_uint64(cnt))

    print(f"RESULT {'FAIL' if total_bad else 'PASS'} total_bad={total_bad} device={dev} SM={sm.value}")
    return 1 if total_bad else 0


if __name__ == "__main__":
    raise SystemExit(main())

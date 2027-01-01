/*
 * Pure guard/validation logic for the CMP 50HX NVJPG fuse-shadow check.
 * Shared by the second-stage UEFI application and the host guard test.
 * No EFI headers here.
 *
 * TU102 CMP 50HX ships NVJPG enabled: OPT_NVJPG_DISABLE (0x21370) reads 0
 * and STATUS_OPT_NVJPG (0x21C0C) reads 1 (recorded by ArseniiGoPro10
 * HS55/HS56 on Windows; see docs/NVDEC_NVENC_UNLOCK.md). Unlike NVDEC/NVENC
 * there is normally nothing to write. This logic only permits the single
 * repair write 1 -> 0 when the status confirms the disabled state, and is
 * fail-closed on every other combination. The NVJPG outcome never gates the
 * proven NVDEC/NVENC/RT path.
 */
#ifndef CMP50_CODEC_SHADOW_LOGIC_H
#define CMP50_CODEC_SHADOW_LOGIC_H

#include <stdint.h>

#define NVJPG_OPT_DISABLE 0x00021370u
#define NVJPG_OPT_DISABLE_CP 0x00021488u
#define NVJPG_OPT_DEFECTIVE 0x000215BCu
#define NVJPG_CTRL 0x0002180Cu
#define NVJPG_STATUS 0x00021C0Cu

enum nvjpg_action {
    NVJPG_ALLOW_WRITE = 0,      /* (disable=1, status=0): write 0 and verify */
    NVJPG_ALREADY_ENABLED = 1,  /* (disable=0, status=1): no write needed    */
    NVJPG_SKIP = 2              /* implausible/poisoned read: leave untouched */
};

static inline int nvjpg_is_bad_value(uint32_t v) {
    return (v == 0xFFFFFFFFu) || ((v & 0xFFFF0000u) == 0xBADF0000u);
}

/*
 * Decide the NVJPG action from one pre-write DISABLE/STATUS pair.
 * Only the exact stock-enabled pair (0/1) and the exact disabled pair
 * (1/0) are recognised; poisoned or transient reads never become writes.
 */
static inline enum nvjpg_action nvjpg_decide(uint32_t disable,
                                             uint32_t status) {
    if (nvjpg_is_bad_value(disable) || nvjpg_is_bad_value(status)) {
        return NVJPG_SKIP;
    }
    if (disable == 0u && status == 1u) {
        return NVJPG_ALREADY_ENABLED;
    }
    if (disable == 1u && status == 0u) {
        return NVJPG_ALLOW_WRITE;
    }
    return NVJPG_SKIP;
}

/* Exact post-write state: DISABLE readback 0 and STATUS mirror 1. */
static inline int nvjpg_readback_ok(uint32_t disable, uint32_t status) {
    return disable == 0u && status == 1u;
}

/* Value to restore after a failed repair write (only accepted old value). */
static inline uint32_t nvjpg_restore_value(uint32_t disable_old) {
    return (disable_old == 1u) ? 1u : 0u;
}

#endif /* CMP50_CODEC_SHADOW_LOGIC_H */

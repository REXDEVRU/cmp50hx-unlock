#include <assert.h>
#include <stdio.h>
#include "codec_shadow_logic.h"

int main(void) {
    /* 1. Stock CMP 50HX state: already enabled, no write. */
    assert(nvjpg_decide(0u, 1u) == NVJPG_ALREADY_ENABLED);

    /* 2. Exact disabled pair: the only permitted repair write. */
    assert(nvjpg_decide(1u, 0u) == NVJPG_ALLOW_WRITE);

    /* 3. Inconsistent pairs never become writes. */
    assert(nvjpg_decide(0u, 0u) == NVJPG_SKIP);
    assert(nvjpg_decide(1u, 1u) == NVJPG_SKIP);
    assert(nvjpg_decide(2u, 1u) == NVJPG_SKIP);
    assert(nvjpg_decide(0u, 2u) == NVJPG_SKIP);

    /* 4. Poisoned / dead-bus reads never become writes. */
    assert(nvjpg_decide(0xFFFFFFFFu, 1u) == NVJPG_SKIP);
    assert(nvjpg_decide(0u, 0xFFFFFFFFu) == NVJPG_SKIP);
    assert(nvjpg_decide(0xBADF5040u, 1u) == NVJPG_SKIP);
    assert(nvjpg_decide(0u, 0xBADF1301u) == NVJPG_SKIP);

    /* 5. Readback must be exactly DISABLE=0 / STATUS=1. */
    assert(nvjpg_readback_ok(0u, 1u) == 1);
    assert(nvjpg_readback_ok(1u, 0u) == 0);
    assert(nvjpg_readback_ok(0u, 0u) == 0);
    assert(nvjpg_readback_ok(0u, 0xFFFFFFFFu) == 0);

    /* 6. Restore returns the only accepted pre-write value. */
    assert(nvjpg_restore_value(1u) == 1u);
    assert(nvjpg_restore_value(0u) == 0u);

    printf("PASS: 6 NVJPG guard/readback cases\n");
    return 0;
}

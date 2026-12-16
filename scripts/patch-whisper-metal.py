#!/usr/bin/env python3
"""Backport ggml's defensive Metal residency-set teardown into pinned Whisper.

Only the exact, reviewed function in ggml-org/whisper.cpp at source commit
927cfce34f31707e17f2bff35c349632fb9e2c3a is patched. Do not silently
apply against an unknown upstream revision. This does not alter public ABI.

Source fix: https://github.com/ggml-org/whisper.cpp/commit/4d3ed9d8c93b0afc268b0d65dd8681a8b17e3fb0
"""
from __future__ import annotations

import pathlib
import sys

START = "void ggml_metal_rsets_free(ggml_metal_rsets_t rsets) {\n"
END = "\n}\n\nstatic const struct {"
OLD = """void ggml_metal_rsets_free(ggml_metal_rsets_t rsets) {
    if (rsets == NULL) {
        return;
    }

    // note: if you hit this assert, most likely you haven't deallocated all Metal resources before exiting
    GGML_ASSERT([rsets->data count] == 0);

    atomic_store_explicit(&rsets->d_stop, true, memory_order_relaxed);

    dispatch_group_wait(rsets->d_group, DISPATCH_TIME_FOREVER);
    dispatch_release(rsets->d_group);

    [rsets->data release];
    [rsets->lock release];

    free(rsets);
}"""
NEW = """void ggml_metal_rsets_free(ggml_metal_rsets_t rsets) {
    if (rsets == NULL) {
        return;
    }

    // Stop the keep-alive heartbeat before touching the collection, so the
    // drain cannot race the background thread's residency requests.
    atomic_store_explicit(&rsets->d_stop, true, memory_order_relaxed);

    dispatch_group_wait(rsets->d_group, DISPATCH_TIME_FOREVER);
    dispatch_release(rsets->d_group);

    // The Metal device is destroyed from a C++ static destructor on exit.
    // Residency sets for buffers the host did not free may still be registered.
    // Freeing them is the *buffer owner's* responsibility; here we only wind
    // down residency, leaving ownership untouched. Do NOT release each rset.
#if defined(GGML_METAL_HAS_RESIDENCY_SETS)
    if (@available(macOS 15.0, iOS 18.0, tvOS 18.0, visionOS 2.0, *)) {
        [rsets->lock lock];
        if ([rsets->data count] != 0) {
            GGML_LOG_INFO("%s: %ld residency set(s) still registered at teardown; winding down\\n",
                           __func__, (long) [rsets->data count]);
            for (id rset in rsets->data) {
                [rset endResidency];
                [rset removeAllAllocations];
                [rset commit];
            }
            [rsets->data removeAllObjects];
        }
        [rsets->lock unlock];
    }
#endif

    [rsets->data release];
    [rsets->lock release];

    free(rsets);
}"""


def patch_source(source: str) -> str:
    if source.count(START) != 1:
        raise ValueError("expected one ggml_metal_rsets_free() in pinned source")
    start = source.index(START)
    end = source.find(END, start)
    if end < 0:
        raise ValueError("cannot locate pinned function boundary")
    old = source[start : end + 2]
    if old == NEW:
        return source  # safe repeat on pinned checkout
    if old != OLD:
        raise ValueError("refusing to patch an unknown ggml Metal teardown")
    return source[:start] + NEW + source[end + 2 :]


def main() -> int:
    if len(sys.argv) != 2:
        print(f"usage: {sys.argv[0]} ggml-metal-device.m", file=sys.stderr)
        return 2
    path = pathlib.Path(sys.argv[1])
    original = path.read_text()
    patched = patch_source(original)
    if patched != original:
        path.write_text(patched)
    print("Metal residency teardown backport: verified")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

// Native process-exit smoke for the *actual patched* Whisper Mach-O.
//
// The leak case deliberately leaves a Metal buffer's MTLResidencySet
// registered at process exit. Old b5130 calls GGML_ASSERT in its global
// device destructor, crashes with SIGABRT, and fails the test. Patched ggml
// winds down the residency set and exits normally. There is no speech model
// download, microphone access, or external service.
// Compiled as Objective-C by test-whisper-metal-teardown.sh.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "ggml.h"
#include "ggml-backend.h"
#include "ggml-metal.h"
#include <stdio.h>
#include <string.h>
#include <stdlib.h>

static void report(enum ggml_log_level level, const char *text, void *context) {
    (void)level;
    (void)context;
    fputs(text, stderr);
    fflush(stderr);
}

int main(int argc, char **argv) {
#if !defined(__arm64__) || !defined(__APPLE__)
    fputs("FAIL: native Apple Silicon required\n", stderr);
    return 77;
#else
    if (__builtin_available(macOS 15.0, *)) {
        @autoreleasepool {
            id<MTLDevice> device = MTLCreateSystemDefaultDevice();
            if (!device) {
                fputs("FAIL: MTLCreateSystemDefaultDevice returned nil\n", stderr);
                return 77;
            }
            // Match ggml_metal_buffer_rset_init for one small allocation.
            MTLResidencySetDescriptor *desc = [MTLResidencySetDescriptor new];
            desc.label = @"ggml_metal";
            desc.initialCapacity = 1;
            NSError *error = nil;
            id<MTLResidencySet> set = [device newResidencySetWithDescriptor:desc error:&error];
            fprintf(stderr, "METAL_PROBE device=%s\n", device.name.UTF8String);
            fprintf(stderr, "METAL_PROBE residency_set=%s\n", set ? "created" : "nil");
            fprintf(stderr, "METAL_PROBE NSError=%s\n", error ? error.description.UTF8String : "nil");
            fflush(stderr);
        }
        ggml_log_set(report, NULL);
    } else {
        fputs("FAIL: macOS 15 or newer required\n", stderr);
        return 77;
    }
#endif
    ggml_backend_t backend = ggml_backend_metal_init();
    if (!backend) {
        fprintf(stderr, "FAIL: no Metal device on this CI runner\n");
        return 77;
    }
    ggml_backend_buffer_t buffer = ggml_backend_alloc_buffer(backend, 1024 * 1024);
    if (!buffer) {
        fprintf(stderr, "FAIL: could not allocate Metal buffer for teardown test\n");
        ggml_backend_free(backend);
        return 2;
    }

    if (argc > 1 && strcmp(argv[1], "--clean") == 0) {
        ggml_backend_buffer_free(buffer);
        ggml_backend_free(backend);
        puts("clean Metal buffer shutdown");
    } else if (argc > 1 && strcmp(argv[1], "--leak") == 0) {
        // Emulates interrupted model unload. Do not explicitly free the
        // buffer; the C++ static device destructor must NOT abort on exit.
        puts("unreleased Metal buffer shutdown");
    } else {
        fputs("usage: test_whisper_metal_teardown --clean|--leak\n", stderr);
        return 2;
    }
    fflush(stdout);
    return 0;
}

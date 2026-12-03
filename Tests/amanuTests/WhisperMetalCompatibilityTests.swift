import Foundation
import Testing
@testable import amanu

struct WhisperMetalCompatibilityTests {
    @Test("Whisper disables buggy Metal residency sets before model initialization")
    func disablesMetalResidencySets() {
        // The b5130 XCFramework's Metal device gates its residency-set
        // allocator on the *presence* of this environment variable. Leaving
        // that feature on aborts in ggml_metal_rsets_free() at app shutdown.
        #expect(WhisperMetalCompatibility.configureBeforeInitialization())
        #expect(getenv("GGML_METAL_NO_RESIDENCY") != nil)
        #expect(WhisperMetalCompatibility.configureBeforeInitialization())
        #expect(String(cString: getenv("GGML_METAL_NO_RESIDENCY")!) == "1")
    }
}

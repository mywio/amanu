using Amanu.App;
using Xunit;

namespace Amanu.Live.Tests;

public sealed class DictationNativeAbiTests
{
    [NativeRuntimeFact]
    public void Bundled_runtime_exports_the_expected_batch_api_and_struct_layouts()
    {
        DictationSpeechRuntime.ValidateRuntime(Environment.GetEnvironmentVariable("AMANU_DICTATION_RUNTIME")!);
    }
}

internal sealed class NativeRuntimeFactAttribute : FactAttribute
{
    public NativeRuntimeFactAttribute()
    {
        if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable("AMANU_DICTATION_RUNTIME")))
            Skip = "Set AMANU_DICTATION_RUNTIME to a built transcribe.cpp 0.2.4 runtime directory for the native ABI test.";
    }
}

using System.IO;
using System.Runtime.InteropServices;

namespace Amanu.App;

/// <summary>The batch C API from the pinned transcribe.cpp 0.2.4 runtime. Used only in the isolated worker.</summary>
internal sealed unsafe class DictationSpeechRuntime : IDisposable
{
    private readonly IntPtr library;
    private IntPtr model;
    private IntPtr session;
    private readonly string language;
    private readonly Dictionary<(Type, string), Delegate> functions = [];

    private T Function<T>(string name) where T : Delegate
    {
        var key = (typeof(T), name);
        if (!functions.TryGetValue(key, out var function))
            functions[key] = function = Marshal.GetDelegateForFunctionPointer<T>(NativeLibrary.GetExport(library, name));
        return (T)function;
    }

    private DictationSpeechRuntime(string directory)
    {
        language = "auto";
        library = NativeLibrary.Load(Path.Combine(directory, "transcribe.dll"), typeof(DictationSpeechRuntime).Assembly,
            DllImportSearchPath.UseDllDirectoryForDependencies);
        try
        {
            if (Marshal.PtrToStringUTF8(Function<Version>("transcribe_version")()) != "0.2.4")
                throw new InvalidDataException("Dictation requires the bundled transcribe.cpp 0.2.4 runtime.");
            CheckSize(0, sizeof(ModelParams)); CheckSize(1, sizeof(SessionParams)); CheckSize(2, sizeof(RunParams));
            Check(Function<InitBackends>("transcribe_init_backends")(directory));
            foreach (var name in new[] { "transcribe_model_load_params_init", "transcribe_model_load_file", "transcribe_model_free", "transcribe_session_params_init", "transcribe_session_init", "transcribe_session_free", "transcribe_run_params_init", "transcribe_run", "transcribe_full_text" })
                NativeLibrary.GetExport(library, name);
        }
        catch { Dispose(); throw; }
    }

    internal static void ValidateRuntime(string directory) { using var runtime = new DictationSpeechRuntime(directory); }

    public DictationSpeechRuntime(string directory, string modelPath, string language, int threads) : this(directory)
    {
        this.language = language;
        try
        {
            var load = new ModelParams(); Function<InitModel>("transcribe_model_load_params_init")(ref load);
            load.backend = 1; // CPU is available on every supported installation.
            Check(Function<LoadModel>("transcribe_model_load_file")(modelPath, ref load, out model));
            var parameters = new SessionParams(); Function<InitSessionParams>("transcribe_session_params_init")(ref parameters);
            parameters.n_threads = threads;
            Check(Function<InitSession>("transcribe_session_init")(model, ref parameters, out session));
        }
        catch { Dispose(); throw; }
    }

    public string Transcribe(ReadOnlySpan<float> samples)
    {
        var run = new RunParams(); Function<InitRun>("transcribe_run_params_init")(ref run);
        run.language = string.IsNullOrEmpty(language) || string.Equals(language, "auto", StringComparison.OrdinalIgnoreCase) ? IntPtr.Zero : Marshal.StringToCoTaskMemUTF8(language);
        try
        {
            fixed (float* pcm = samples) Check(Function<Run>("transcribe_run")(session, pcm, samples.Length, ref run));
            return (Marshal.PtrToStringUTF8(Function<FullText>("transcribe_full_text")(session)) ?? "").Trim();
        }
        finally { Marshal.FreeCoTaskMem(run.language); }
    }

    private void CheckSize(int id, int size)
    {
        if (Function<AbiSize>("transcribe_abi_struct_size")(id) != (nuint)size)
            throw new InvalidDataException($"Dictation runtime ABI mismatch (struct {id}).");
    }

    private void Check(int status)
    {
        if (status != 0) throw new InvalidDataException("Local dictation: " + Marshal.PtrToStringUTF8(Function<StatusText>("transcribe_status_string")(status)));
    }

    public void Dispose()
    {
        if (session != IntPtr.Zero) { Function<Free>("transcribe_session_free")(session); session = IntPtr.Zero; }
        if (model != IntPtr.Zero) { Function<Free>("transcribe_model_free")(model); model = IntPtr.Zero; }
        // Backend function tables can outlive a model. Keep the DLL loaded until this worker exits.
    }

    [StructLayout(LayoutKind.Sequential)] private struct ModelParams { public ulong size; public int backend; public IntPtr device; }
    [StructLayout(LayoutKind.Sequential)] private struct SessionParams { public ulong size; public int n_threads, kv_type, n_ctx; }
    [StructLayout(LayoutKind.Sequential)] private struct RunParams
    {
        public ulong size; public int task, timestamps, pnc, itn, diarize;
        public IntPtr language, target_language; public byte keep_special_tags; public IntPtr family; public int spec_k_drafts;
    }
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate IntPtr Version();
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate nuint AbiSize(int id);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate IntPtr StatusText(int status);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int InitBackends([MarshalAs(UnmanagedType.LPUTF8Str)] string path);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void InitModel(ref ModelParams parameters);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int LoadModel([MarshalAs(UnmanagedType.LPUTF8Str)] string path, ref ModelParams parameters, out IntPtr model);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void InitSessionParams(ref SessionParams parameters);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int InitSession(IntPtr model, ref SessionParams parameters, out IntPtr session);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void InitRun(ref RunParams parameters);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate int Run(IntPtr session, float* samples, int count, ref RunParams parameters);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate IntPtr FullText(IntPtr session);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] private delegate void Free(IntPtr pointer);
}

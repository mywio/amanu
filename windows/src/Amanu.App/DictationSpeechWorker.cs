using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;
using Amanu.Core.Dictation;

namespace Amanu.App;

/// <summary>Separate process for native inference; cancellation terminates it, including a stuck native decoder.</summary>
internal interface IDictationSpeechWorker : IAsyncDisposable
{
    string ModelKey { get; }
    DateTimeOffset LastUsed { get; }
    Task<string> TranscribeAsync(DictationAudio audio, CancellationToken token);
    void Cancel();
}

internal sealed class DictationSpeechWorker : IDictationSpeechWorker
{
    private const string Prefix = "AmanuDictation:";
    private readonly Process process;
    private readonly Task errors;
    private int disposed;
    public string ModelKey { get; }
    public DateTimeOffset LastUsed { get; private set; } = DateTimeOffset.UtcNow;

    private DictationSpeechWorker(Process process, string modelKey)
    {
        this.process = process;
        ModelKey = modelKey;
        errors = Task.Run(async () =>
        {
            var buffer = new char[4096];
            while (await process.StandardError.ReadAsync(buffer).ConfigureAwait(false) != 0) Array.Clear(buffer);
        });
    }

    public static string Key(string model, string language, int threads) => $"{model}\n{language}\n{threads}";

    public static async Task<DictationSpeechWorker> CreateAsync(string runtime, string model, string language, int threads, CancellationToken token)
    {
        var start = new ProcessStartInfo(Path.Combine(Path.GetDirectoryName(runtime)!, "Amanu.exe"))
        {
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
        };
        foreach (var argument in new[] { "--dictation-worker", runtime, model, language, threads.ToString(System.Globalization.CultureInfo.InvariantCulture) })
            start.ArgumentList.Add(argument);
        var process = Process.Start(start) ?? throw new IOException("Could not start the dictation decoder.");
        var worker = new DictationSpeechWorker(process, Key(model, language, threads));
        try
        {
            await worker.ReadAsync(token).WaitAsync(TimeSpan.FromMinutes(3), token).ConfigureAwait(false);
            return worker;
        }
        catch { await worker.DisposeAsync().ConfigureAwait(false); throw; }
    }

    public async Task<string> TranscribeAsync(DictationAudio audio, CancellationToken token)
    {
        // Pipe writes can block while the child is reading a large utterance. Keep them off the dispatcher.
        await Task.Run(() =>
        {
            token.ThrowIfCancellationRequested();
            using var writer = new BinaryWriter(process.StandardInput.BaseStream, System.Text.Encoding.UTF8, leaveOpen: true);
            writer.Write(audio.Count);
            const int chunk = 16_384;
            for (var offset = 0; offset < audio.Count; offset += chunk)
            {
                token.ThrowIfCancellationRequested();
                writer.Write(MemoryMarshal.AsBytes(audio.Samples.AsSpan(offset, Math.Min(chunk, audio.Count - offset))));
            }
            writer.Flush();
        }, token).ConfigureAwait(false);
        var text = await ReadAsync(token).ConfigureAwait(false);
        LastUsed = DateTimeOffset.UtcNow;
        return text;
    }

    private async Task<string> ReadAsync(CancellationToken token)
    {
        while (true)
        {
            var line = await process.StandardOutput.ReadLineAsync(token).ConfigureAwait(false)
                ?? throw new IOException("The local dictation decoder stopped unexpectedly.");
            if (!line.StartsWith(Prefix, StringComparison.Ordinal)) continue;
            var reply = JsonSerializer.Deserialize<Reply>(line[Prefix.Length..]) ?? throw new IOException("Invalid dictation response.");
            if (reply.Error is not null) throw new IOException(reply.Error);
            return reply.Text;
        }
    }

    public void Cancel()
    {
        try { if (!process.HasExited) process.Kill(entireProcessTree: true); }
        catch (Exception error) when (error is InvalidOperationException or System.ComponentModel.Win32Exception) { }
    }

    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        Cancel();
        try { await process.WaitForExitAsync().ConfigureAwait(false); await errors.ConfigureAwait(false); }
        finally { process.Dispose(); }
    }

    private sealed record Reply(string Text, string? Error = null);

    public static int Main(string[] arguments)
    {
        void ReplyWith(string text, string? error = null)
        {
            // Native libraries may leave a partial diagnostic line on stdout.
            Console.WriteLine();
            Console.WriteLine(Prefix + JsonSerializer.Serialize(new Reply(text, error)));
            Console.Out.Flush();
        }
        try
        {
            using var runtime = new DictationSpeechRuntime(arguments[1], arguments[2], arguments[3], int.Parse(arguments[4], System.Globalization.CultureInfo.InvariantCulture));
            using var reader = new BinaryReader(Console.OpenStandardInput());
            ReplyWith("");
            while (true)
            {
                int count;
                try { count = reader.ReadInt32(); } catch (EndOfStreamException) { return 0; }
                if (count is <= 0 or > 57_600_000) throw new InvalidDataException("Invalid dictation audio length.");
                var audio = new float[count];
                try
                {
                    reader.BaseStream.ReadExactly(MemoryMarshal.AsBytes(audio.AsSpan()));
                    ReplyWith(runtime.Transcribe(audio));
                }
                finally { Array.Clear(audio); }
            }
        }
        catch (Exception exception) { ReplyWith("", exception.Message); return 1; }
    }
}

using System.IO;
using System.Runtime.InteropServices;

namespace Amanu.App;

internal static class DictationCue
{
    private static readonly Lock soundGate = new();
    private static IntPtr activeSound;

    // Generated in memory and pinned until asynchronous playback is stopped. The
    // short cue has its own token so a call can silence it without cancelling ASR.
    public static Task PlayAsync(string sound, double volume, CancellationToken token)
    {
        if (sound == "none" || volume == 0) return Task.CompletedTask;
        return Task.Run(async () =>
        {
            token.ThrowIfCancellationRequested();
            const int rate = 22_050, count = 2_646;
            using var stream = new MemoryStream();
            using var writer = new BinaryWriter(stream);
            writer.Write("RIFF"u8); writer.Write(36 + count * 2); writer.Write("WAVEfmt "u8);
            writer.Write(16); writer.Write((short)1); writer.Write((short)1); writer.Write(rate);
            writer.Write(rate * 2); writer.Write((short)2); writer.Write((short)16); writer.Write("data"u8); writer.Write(count * 2);
            for (var index = 0; index < count; index++)
            {
                var envelope = Math.Sin(Math.PI * index / count);
                var frequency = sound == "bright" ? 880 : 520;
                writer.Write((short)(Math.Sin(2 * Math.PI * frequency * index / rate) * envelope * volume * 10_000));
            }
            var pinned = GCHandle.Alloc(stream.ToArray(), GCHandleType.Pinned);
            var pointer = pinned.AddrOfPinnedObject();
            void Stop()
            {
                lock (soundGate)
                {
                    if (activeSound != pointer) return;
                    PlaySound(IntPtr.Zero, IntPtr.Zero, 0);
                    activeSound = IntPtr.Zero;
                }
            }
            try
            {
                using var registration = token.Register(Stop);
                try
                {
                    lock (soundGate)
                    {
                        // Cancellation and native startup are serialized: once a
                        // handoff cancels the token, playback cannot begin afterward.
                        token.ThrowIfCancellationRequested();
                        activeSound = pointer;
                        PlaySound(pointer, IntPtr.Zero, 0x0001 | 0x0004 | 0x0002); // ASYNC | MEMORY | NODEFAULT
                    }
                    await Task.Delay(TimeSpan.FromSeconds((double)count / rate + 0.03), token).ConfigureAwait(false);
                }
                finally { Stop(); }
            }
            finally { pinned.Free(); }
        }, token);
    }
    [DllImport("winmm.dll", EntryPoint = "PlaySoundW")] private static extern bool PlaySound(IntPtr data, IntPtr module, uint flags);
}

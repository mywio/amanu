using System.IO;
using System.Runtime.InteropServices;

namespace Amanu.App;

internal static class DictationCue
{
    // Generated in memory; PlaySound's synchronous call keeps the pinned buffer alive until playback finishes.
    public static Task PlayAsync(string sound, double volume, CancellationToken token)
    {
        if (sound == "none" || volume == 0) return Task.CompletedTask;
        return Task.Run(() =>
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
            PlaySound(stream.ToArray(), IntPtr.Zero, 0x0004 | 0x0002); // SND_MEMORY | SND_NODEFAULT; synchronous.
        }, token);
    }
    [DllImport("winmm.dll", EntryPoint = "PlaySoundW")] private static extern bool PlaySound(byte[] data, IntPtr module, uint flags);
}

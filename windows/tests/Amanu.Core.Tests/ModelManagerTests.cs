using Amanu.App;
using Amanu.Core.Processing;

namespace Amanu.Core.Tests;

public sealed class ModelManagerTests
{
    [Fact]
    public async Task Missing_cli_reports_unavailable_runtime_without_downloading_native_library()
    {
        using var temp = new TemporaryDirectory();
        using var client = new HttpClient(new RejectDownloads());
        var manager = new ModelManager(temp.Path, client);

        var error = await Assert.ThrowsAsync<InvalidOperationException>(() => manager.EnsureReadyAsync("parakeet"));

        Assert.Contains("runtime", error.Message, StringComparison.OrdinalIgnoreCase);
        Assert.False(manager.IsReady("parakeet"));
    }

    [Fact]
    public void Bundled_cli_and_existing_model_are_ready_without_legacy_runtime_cache()
    {
        using var temp = new TemporaryDirectory();
        using var client = new HttpClient(new RejectDownloads());
        var appDirectory = Path.Combine(temp.Path, "app");
        var cliDirectory = Path.Combine(appDirectory, "local-runtime");
        Directory.CreateDirectory(cliDirectory);
        File.WriteAllBytes(Path.Combine(cliDirectory, "transcribe-cli.exe"), [1]);
        var models = Path.Combine(temp.Path, "data", "models");
        Directory.CreateDirectory(models);
        File.WriteAllBytes(Path.Combine(models, ModelCatalog.Models["parakeet"].FileName), [1]);

        var manager = new ModelManager(Path.Combine(temp.Path, "data"), client, appDirectory);

        Assert.True(manager.IsReady("parakeet"));
        Assert.Equal(Path.Combine(cliDirectory, "transcribe-cli.exe"), manager.CliPath);
    }

    [Fact]
    public async Task Dictation_requires_the_bundled_batch_library_before_downloading()
    {
        using var temp = new TemporaryDirectory();
        using var client = new HttpClient(new RejectDownloads());
        var manager = new ModelManager(temp.Path, client, temp.Path);
        Assert.False(manager.IsDictationReady("whisper"));
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() => manager.EnsureDictationReadyAsync("whisper"));
        Assert.Contains("dictation runtime", error.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void Dictation_uses_the_library_without_requiring_a_meeting_cli()
    {
        using var temp = new TemporaryDirectory();
        using var client = new HttpClient(new RejectDownloads());
        var manager = new ModelManager(Path.Combine(temp.Path, "data"), client, temp.Path);
        Directory.CreateDirectory(manager.LiveRuntimeDirectory);
        Directory.CreateDirectory(manager.ModelDirectory);
        File.WriteAllBytes(Path.Combine(manager.LiveRuntimeDirectory, "transcribe.dll"), [1]);
        File.WriteAllBytes(manager.ModelPath("whisper"), [1]);
        Assert.True(manager.IsDictationReady("whisper"));
        Assert.Null(manager.CliPath);
        Assert.False(manager.IsDictationReady("nemotron-live"));
        Assert.False(manager.IsDictationReady("cloud"));
    }

    private sealed class RejectDownloads : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            throw new HttpRequestException("Unexpected download: " + request.RequestUri);
    }
}

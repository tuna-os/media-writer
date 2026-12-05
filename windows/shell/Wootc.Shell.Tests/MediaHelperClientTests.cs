using Wootc.Shell.Core.MediaWriter;
using Xunit;

namespace Wootc.Shell.Tests;

// A fake tunaos-media-helper: it receives the real launch (arguments,
// elevation) and appends JSON Lines to the --events file the client tails,
// exactly as the elevated helper does when no stdout reaches the shell.
internal sealed class FakeHelperLauncher : IHelperProcessLauncher
{
    private readonly Func<FakeHelperRun, Task<int>> script;
    public List<HelperLaunch> Launches { get; } = [];
    public List<FakeHelperRun> Runs { get; } = [];
    public bool DeclineElevation { get; init; }

    public FakeHelperLauncher(Func<FakeHelperRun, Task<int>> script) => this.script = script;

    public IHelperProcess Start(HelperLaunch launch)
    {
        Launches.Add(launch);
        if (launch.Elevated && DeclineElevation) throw new HelperElevationDeclinedException();
        var run = new FakeHelperRun(launch);
        Runs.Add(run);
        return new FakeProcess(Task.Run(() => script(run)), run);
    }

    private sealed class FakeProcess(Task<int> exited, FakeHelperRun run) : IHelperProcess
    {
        public Task<int> Exited => exited;
        public void Kill() => run.Killed = true;
        public void Dispose() { }
    }
}

internal sealed class FakeHelperRun(HelperLaunch launch)
{
    public HelperLaunch Launch => launch;
    public bool Killed { get; set; }
    public string EventsPath => After("--events");
    public string CancelPath => After("--cancel-file");
    public IReadOnlyList<string> Subcommand => launch.Arguments.TakeWhile(argument => argument != "--events").ToArray();

    private string After(string flag)
    {
        int index = launch.Arguments.ToList().IndexOf(flag);
        Assert.True(index >= 0 && index + 1 < launch.Arguments.Count, $"{flag} PATH was not passed");
        return launch.Arguments[index + 1];
    }

    public void Emit(string line) => File.AppendAllText(EventsPath, line + "\n");
    public void EmitRaw(string text) => File.AppendAllText(EventsPath, text);
    public void StandardError(string line) => launch.StandardError?.Invoke(line);

    public async Task<bool> WaitForCancelFileAsync(TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            if (File.Exists(CancelPath)) return true;
            await Task.Delay(10);
        }
        return false;
    }
}

public sealed class MediaHelperClientTests : IDisposable
{
    private readonly string work = Path.Combine(Path.GetTempPath(), $"wootc-media-helper-{Guid.NewGuid():N}");
    private const string HelperPath = @"C:\Program Files\wootc Native\tunaos\bundle\tunaos-media-helper.exe";

    public void Dispose()
    {
        if (Directory.Exists(work)) Directory.Delete(work, true);
    }

    private MediaHelperClient Client(FakeHelperLauncher launcher) =>
        new(HelperPath, launcher, work, pollInterval: TimeSpan.FromMilliseconds(20), cancelGrace: TimeSpan.FromSeconds(5));

    private static async Task<(HelperOutcome Outcome, List<HelperEvent> Events)> Run(MediaHelperClient client, string[] arguments, bool elevated = false, CancellationToken cancel = default)
    {
        var events = new List<HelperEvent>();
        var outcome = await client.RunAsync(arguments, elevated, events.Add, cancel);
        return (outcome, events);
    }

    [Fact]
    public async Task ProgressThenDoneWithExitZeroSucceeds()
    {
        var launcher = new FakeHelperLauncher(async run =>
        {
            run.Emit("""{"event":"progress","phase":"write","current":1048576,"total":4194304,"unit":"bytes","message":"Writing"}""");
            await Task.Delay(60);
            run.Emit("""{"event":"done","device":"usb-SanDisk_123","bytes":4194304,"verified":true}""");
            return 0;
        });
        var (outcome, events) = await Run(Client(launcher), ["write", "--iso", @"C:\cache\staged.img", "--device", "usb-SanDisk_123"], elevated: true);

        Assert.Equal(HelperOutcomeKind.Succeeded, outcome.Kind);
        Assert.True(outcome.Done!.Verified);
        Assert.Equal(4194304, outcome.Done.Bytes);
        var progress = Assert.IsType<HelperProgress>(events[0]);
        Assert.Equal(0.25, progress.Fraction);
        Assert.IsType<HelperDone>(events[1]);
        // The elevated launch carries the subcommand, then --events and --cancel-file.
        var launch = Assert.Single(launcher.Launches);
        Assert.True(launch.Elevated);
        Assert.Equal(HelperPath, launch.FileName);
        Assert.Equal(["write", "--iso", @"C:\cache\staged.img", "--device", "usb-SanDisk_123"], launcher.Runs[0].Subcommand);
        Assert.StartsWith(work, launcher.Runs[0].EventsPath);
        Assert.StartsWith(work, launcher.Runs[0].CancelPath);
        // The run's files do not outlive it, and no cancel was requested.
        Assert.False(File.Exists(launcher.Runs[0].EventsPath));
        Assert.False(File.Exists(launcher.Runs[0].CancelPath));
    }

    [Fact]
    public async Task DeviceChangedErrorFailsWithTheHelpersMessage()
    {
        const string message = "The USB stick changed since it was chosen; choose it again.";
        var launcher = new FakeHelperLauncher(run =>
        {
            run.Emit("""{"event":"progress","phase":"write","current":0,"total":0,"unit":"bytes","message":"Preparing"}""");
            run.Emit($$"""{"event":"error","kind":"device-changed","message":"{{message}}"}""");
            return Task.FromResult(1);
        });
        var (outcome, _) = await Run(Client(launcher), ["write", "--iso", "x", "--device", "y"], elevated: true);

        Assert.Equal(HelperOutcomeKind.Failed, outcome.Kind);
        Assert.Equal("device-changed", outcome.ErrorKind);
        Assert.Equal(message, outcome.Message);
        Assert.Equal(1, outcome.ExitCode);
    }

    [Fact]
    public async Task ExitCode130IsCancelled()
    {
        var launcher = new FakeHelperLauncher(run =>
        {
            run.Emit("""{"event":"progress","phase":"download","current":5,"total":10,"unit":"bytes","message":"Downloading"}""");
            return Task.FromResult(130);
        });
        var (outcome, _) = await Run(Client(launcher), ["medium", "--cell", "ghcr.io/tuna-os/bonito:gnome-installer", "--out", "staged.img"]);

        Assert.Equal(HelperOutcomeKind.Cancelled, outcome.Kind);
        Assert.Equal(130, outcome.ExitCode);
    }

    [Fact]
    public async Task ExitZeroWithoutDoneIsAFailure()
    {
        var launcher = new FakeHelperLauncher(run =>
        {
            run.Emit("""{"event":"progress","phase":"verify","current":10,"total":10,"unit":"bytes","message":"Checking"}""");
            run.StandardError("verify: read back 10 bytes");
            return Task.FromResult(0);
        });
        var (outcome, _) = await Run(Client(launcher), ["write", "--iso", "x", "--device", "y"]);

        Assert.Equal(HelperOutcomeKind.Failed, outcome.Kind);
        Assert.Null(outcome.Done);
        Assert.Contains("without reporting a result", outcome.Message);
        Assert.Contains("verify: read back 10 bytes", outcome.Message);
    }

    [Fact]
    public async Task DoneWithANonZeroExitIsNotASuccess()
    {
        var launcher = new FakeHelperLauncher(run =>
        {
            run.Emit("""{"event":"done","device":"d","bytes":1,"verified":true}""");
            return Task.FromResult(1);
        });
        var (outcome, _) = await Run(Client(launcher), ["write", "--iso", "x", "--device", "d"]);

        Assert.Equal(HelperOutcomeKind.Failed, outcome.Kind);
        Assert.Contains("exit code 1", outcome.Message);
    }

    // catalog and drives answer with their own event, not done; a run
    // without its subcommand's result event did not succeed.
    [Fact]
    public async Task EachSubcommandSucceedsOnlyWithItsOwnResultEvent()
    {
        var launcher = new FakeHelperLauncher(run =>
        {
            if (run.Subcommand[0] == "drives") run.Emit("""{"event":"drives","drives":[{"id":"usb-1","path":"\\\\.\\PhysicalDrive2","name":"Stick","sizeBytes":8000000000,"bus":"usb","removable":true,"mounted":[],"systemDisk":false}]}""");
            else run.Emit("""{"event":"done","path":"x","bytes":1}""");
            return Task.FromResult(0);
        });
        var client = Client(launcher);
        var (drives, _) = await Run(client, ["drives", "--exclude", work]);
        var (catalog, _) = await Run(client, ["catalog"]);

        Assert.Equal(HelperOutcomeKind.Succeeded, drives.Kind);
        Assert.Equal(@"\\.\PhysicalDrive2", Assert.Single(Assert.IsType<HelperDrives>(drives.Result).Drives).Path);
        Assert.Equal(HelperOutcomeKind.Failed, catalog.Kind);
    }

    [Fact]
    public async Task UnknownEventsAndFieldsAreIgnored()
    {
        var launcher = new FakeHelperLauncher(run =>
        {
            run.Emit("""{"event":"telemetry","sessions":3}""");
            run.Emit("not json at all");
            run.Emit("""["event","progress"]""");
            run.Emit("""{"event":"progress","phase":"write","current":5,"total":10,"unit":"bytes","message":"Half","eta":{"seconds":4},"newer":[1,2]}""");
            run.Emit("""{"event":"done","path":"C:\\cache\\staged.img","bytes":10,"sha256":"ab","manifest":"sha256:cd","verified":true,"chunks":12,"signature":{"state":"stub"}}""");
            return Task.FromResult(0);
        });
        var (outcome, events) = await Run(Client(launcher), ["medium", "--cell", "c", "--out", "staged.img"]);

        Assert.Equal(HelperOutcomeKind.Succeeded, outcome.Kind);
        Assert.Collection(events,
            first => Assert.Equal(0.5, Assert.IsType<HelperProgress>(first).Fraction),
            second => Assert.Equal("sha256:cd", Assert.IsType<HelperDone>(second).Manifest));
        Assert.Equal(@"C:\cache\staged.img", outcome.Done!.Path);
    }

    [Fact]
    public async Task ALineSplitAcrossWritesAndAFinalLineWithoutNewlineAreRead()
    {
        var launcher = new FakeHelperLauncher(async run =>
        {
            run.EmitRaw("""{"event":"progress","phase":"write",""");
            await Task.Delay(100);
            run.EmitRaw("""
                "current":3,"total":4,"unit":"bytes","message":"Writing"}
                {"event":"done","device":"d","bytes":4,"verified":true}
                """);
            return 0;
        });
        var (outcome, events) = await Run(Client(launcher), ["write", "--iso", "x", "--device", "d"]);

        Assert.Equal(HelperOutcomeKind.Succeeded, outcome.Kind);
        Assert.Equal(0.75, Assert.IsType<HelperProgress>(events[0]).Fraction);
        Assert.Equal(2, events.Count);
    }

    [Fact]
    public async Task CancellingCreatesTheCancelFileTheHelperPolls()
    {
        using var cancel = new CancellationTokenSource();
        var launcher = new FakeHelperLauncher(async run =>
        {
            run.Emit("""{"event":"progress","phase":"write","current":1,"total":100,"unit":"bytes","message":"Writing"}""");
            if (!await run.WaitForCancelFileAsync(TimeSpan.FromSeconds(5))) return 0;
            run.Emit("""{"event":"error","kind":"cancelled","message":"Cancelled."}""");
            return 130;
        });
        var client = Client(launcher);
        var events = new List<HelperEvent>();
        var running = client.RunAsync(["write", "--iso", "x", "--device", "d"], true, update => { events.Add(update); if (update is HelperProgress) cancel.Cancel(); }, cancel.Token);
        var outcome = await running;

        Assert.Equal(HelperOutcomeKind.Cancelled, outcome.Kind);
        Assert.Equal(130, outcome.ExitCode);
        // The helper stopped on the cancel file within the grace period.
        Assert.False(launcher.Runs[0].Killed);
    }

    [Fact]
    public async Task DeclinedElevationIsReportedAndNothingRuns()
    {
        var launcher = new FakeHelperLauncher(_ => Task.FromResult(0)) { DeclineElevation = true };
        var (outcome, events) = await Run(Client(launcher), ["write", "--iso", "x", "--device", "d"], elevated: true);

        Assert.Equal(HelperOutcomeKind.ElevationDeclined, outcome.Kind);
        Assert.Contains("nothing was written", outcome.Message);
        Assert.Empty(events);
        Assert.Empty(launcher.Runs);
    }

    [Fact]
    public async Task AMissingHelperIsAFailureNamingIt()
    {
        var client = new MediaHelperClient(Path.Combine(work, "absent", MediaHelperClient.HelperFileName), new SystemHelperProcessLauncher(), work);
        var outcome = await client.RunAsync(["drives"], false, _ => { }, CancellationToken.None);

        Assert.Equal(HelperOutcomeKind.Failed, outcome.Kind);
        Assert.Contains(MediaHelperClient.HelperFileName, outcome.Message);
    }

    // ShellExecute passes one string; CommandLineToArgvW must split it back
    // into the same arguments, or the elevated helper writes the wrong file.
    [Theory]
    [InlineData(@"C:\Users\Ann Lee\AppData\Local\Escape Hatch\staged.img", @"""C:\Users\Ann Lee\AppData\Local\Escape Hatch\staged.img""")]
    [InlineData(@"C:\dir with space\", @"""C:\dir with space\\""")]
    [InlineData(@"a""b", @"""a\""b""")]
    [InlineData(@"a\""b c", @"""a\\\""b c""")]
    [InlineData("", @"""""")]
    [InlineData(@"usb-SanDisk_Ultra_4C53", @"usb-SanDisk_Ultra_4C53")]
    public void WindowsCommandLineQuotesForCommandLineToArgvW(string argument, string expected) =>
        Assert.Equal(expected, WindowsCommandLine.Quote(argument));
}

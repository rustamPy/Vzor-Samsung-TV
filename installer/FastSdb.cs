using System.Diagnostics;
using System.IO.Compression;
using System.Net;
using System.Runtime.CompilerServices;
using System.Xml.Linq;
using Apps2Samsung.Interfaces;
using Apps2Samsung.Models;
using Apps2Samsung.Sdb;
using TizenSdb.SdbClient;

namespace KinoletInstaller;

/// <summary>
/// The engine, but with its own way of sending the app. The engine sends 4 KB at a time and waits for the TV's
/// answer after each: over 3000 waits for Kinolet, which on slow Wi-Fi is minutes, and it says nothing meanwhile.
/// TVs take up to 256 KB at a time; this asks for that and tells how far it is.
/// </summary>
/// <param name="sending">How much is sent, 0 to 1. At 1 the TV has the whole file.</param>
/// <param name="log">A line for the log: speed, and what the TV says.</param>
internal sealed class FastSdb(ISdbEngine engine, Action<double> sending, Action<string> log) : ISdbEngine
{
    private const uint Large = 256 * 1024, Small = 4096;

    // The library has no setting for it, only a value it starts the talk with the TV from.
    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "set_MaxData")]
    private static extern void SetMaxData(SdbTcpDevice device, uint value);

    public async Task<ProcessResult> InstallAsync(string ip, string package, string sdkToolPath, IProgress<int>? progress = null)
    {
        var said = new List<string>();
        SdbTcpDevice? tv = null;
        try
        {
            var native = Path.GetExtension(package).Equals(".tpk", StringComparison.OrdinalIgnoreCase);
            if (!native) return await engine.InstallAsync(ip, package, sdkToolPath, progress);
            var to = $"/home/owner/share/tmp/sdk_tools/{Path.GetFileName(package)}"; // the only folder a TV takes a .tpk in
            await engine.DisconnectAsync(ip); // a TV talks to one connection at a time
            try { tv = await SendAsync(ip, package, to, Large); }
            catch (Exception e)
            {
                log($"{e.Message} → 4 KB");
                tv = await SendAsync(ip, package, to, Small);
            }
            await foreach (var line in tv.ShellCommandLinesAsync($"0 vd_appinstall {PackageId(package)} {to}"))
            {
                said.Add(line);
                log("TV: " + line.Trim());
                if (TizenInstallProgress.TryParsePercent(line, out var percent)) progress?.Report(percent);
            }
            return new ProcessResult { ExitCode = 0, Output = string.Join('\n', said), Error = "" };
        }
        catch (Exception e)
        {
            // What the TV said stays in: the engine finds the reason of a failure by it.
            return new ProcessResult { ExitCode = 1, Output = string.Join('\n', said.Append(e.Message)), Error = e.Message };
        }
        finally { if (tv is not null) await tv.DisposeAsync(); }
    }

    /// <summary>Sends the file and gives back the connection, still open.</summary>
    internal async Task<SdbTcpDevice> SendAsync(string ip, string file, string to, uint piece)
    {
        var tv = new SdbTcpDevice(IPAddress.Parse(ip), await SdbEndpoint.ResolvePortAsync(ip));
        try
        {
            SetMaxData(tv, piece);
            await tv.ConnectAsync();
            await using var from = File.OpenRead(file);
            var (size, clock, told) = (from.Length / 1048576.0, Stopwatch.StartNew(), 0);
            log($"{size:0.0} MB, {tv.MaxData / 1024} KB ×");
            await tv.PushAsync(from, to, new Now(percent =>
            {
                sending(percent / 100);
                if ((int)percent / 10 <= told) return;
                told = (int)percent / 10;
                log($"{told * 10}%, {size * 1024 * percent / 100 / Math.Max(clock.Elapsed.TotalSeconds, 0.001):0} KB/s");
            }));
            return tv;
        }
        catch { await tv.DisposeAsync(); throw; }
    }

    private static string PackageId(string package)
    {
        using var zip = ZipFile.OpenRead(package);
        using var manifest = (zip.GetEntry("tizen-manifest.xml") ?? throw new InvalidDataException("tizen-manifest.xml is missing")).Open();
        return XDocument.Load(manifest).Root?.Attribute("package")?.Value is { Length: > 0 } id ? id : throw new InvalidDataException("tizen-manifest.xml has no package");
    }

    /// <summary>In order and at once; .NET's own Progress hands the values to other threads.</summary>
    private sealed class Now(Action<double> go) : IProgress<double> { public void Report(double value) => go(value); }

    public Task<ProcessResult> DevicesAsync(string ip) => engine.DevicesAsync(ip);
    public Task<ProcessResult> DisconnectAsync(string ip) => engine.DisconnectAsync(ip);
    public Task<ProcessResult> CapabilityAsync(string ip) => engine.CapabilityAsync(ip);
    public Task<ProcessResult> DuidAsync(string ip) => engine.DuidAsync(ip);
    public Task<ProcessResult> DiagnoseAsync(string ip) => engine.DiagnoseAsync(ip);
    public Task<ProcessResult> AppsAsync(string ip) => engine.AppsAsync(ip);
    public Task<ProcessResult> LaunchAsync(string ip, string appId) => engine.LaunchAsync(ip, appId);
    public Task<ProcessResult> ExecuteAsync(string ip, string appId) => engine.ExecuteAsync(ip, appId);
    public Task<ProcessResult> ResignAsync(string package, string author, string distributor, string pass) => engine.ResignAsync(package, author, distributor, pass);
    public Task<ProcessResult> UninstallAsync(string ip, string packageId) => engine.UninstallAsync(ip, packageId);
    public Task<ProcessResult> PermitInstallAsync(string ip, string xml, string sdkToolPath) => engine.PermitInstallAsync(ip, xml, sdkToolPath);
    public Task<ProcessResult> ShellAsync(string ip, string command) => engine.ShellAsync(ip, command);
    public Task<IAsyncDisposable> ForwardAsync(string ip, int localPort, int remotePort) => engine.ForwardAsync(ip, localPort, remotePort);
}

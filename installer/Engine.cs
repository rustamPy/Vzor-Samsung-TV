using System.Security.Cryptography;
using System.Text.Json;
using Apps2Samsung.Certificate;
using Apps2Samsung.Design;
using Apps2Samsung.Helpers.Core;
using Apps2Samsung.Install;
using Apps2Samsung.Interfaces;
using Apps2Samsung.Models;
using Apps2Samsung.Sdb;
using Apps2Samsung.Services;
using TizenSdb.SdbClient;
using static KinoletInstaller.Text;

namespace KinoletInstaller;

/// <summary>A TV on the network and what still has to be done on it.</summary>
/// <param name="Problem">A Samsung's Developer mode (None: set).</param>
/// <param name="Android">An Android TV, not a Samsung.</param>
/// <param name="Debug">The Android TV lets a computer in.</param>
public sealed record Tv(string Ip, string Name, string Model, DevModeProblem Problem, bool Android = false, bool Debug = false)
{
    public bool Ready => Android ? Debug : Problem == DevModeProblem.None;
}

/// <summary>Kinolet on a TV and on GitHub. <paramref name="Known"/> is false when the TV did not list its apps.</summary>
/// <param name="OnTv">The version installed; null: not installed.</param>
/// <param name="Earlier">This app under the ID it had up to 1.0.7: to the TV another app, so it is not updated.</param>
/// <param name="Newest">The version on GitHub; null: could not be looked up.</param>
public sealed record Found(bool Known, string? OnTv, string? Earlier, string? Newest)
{
    public bool IsNew => OnTv is not null && Newest is not null && Number(Newest) > Number(OnTv);
    public bool IsCurrent => OnTv is not null && Newest is not null && Number(Newest) <= Number(OnTv);

    /// <summary>"v1.0" and "1.0.0" are the same version.</summary>
    internal static Version Number(string s)
    {
        var n = System.Text.RegularExpressions.Regex.Matches(s, @"\d+").Select(m => int.TryParse(m.Value, out var x) ? x : 0).Take(4).ToList();
        while (n.Count < 4) n.Add(0);
        return new Version(n[0], n[1], n[2], n[3]);
    }
}

public enum Step { Download, Certificate, Install }

/// <summary>What the window can answer while an install goes on.</summary>
public interface IAsk
{
    void At(Step step, string note, double? part);
    /// <summary>A line for the log only; the notes of <see cref="At"/> get there by themselves.</summary>
    void Log(string line);
    /// <summary>Before the browser opens for the Samsung sign-in.</summary>
    Task SignInAsync(CancellationToken ct);
    /// <summary>The TV has Kinolet signed by someone else: only removing it, with its history, lets this one in.</summary>
    Task<bool> RemoveOldAsync();
}

public sealed class Engine : IAsyncDisposable
{
    private const string Releases = "https://api.github.com/repos/rustamPy/KinoLet-TV/releases?per_page=30";

    public const string AppId = "com.rustampy.kinolet";

    private readonly HttpClient _http = new(new HttpClientHandler { AllowAutoRedirect = true }) { Timeout = TimeSpan.FromMinutes(10) };
    private readonly InProcessSdbEngine _sdb = new();
    private readonly NetworkService _network = new(customIpProvider: () => null, maxConcurrentHosts: 64);
    private readonly Settings _settings = new();

    public Engine()
    {
        Settings.Prepare();
        _http.DefaultRequestHeaders.UserAgent.ParseAdd("KinoletInstaller");
        SdbTcpDevice.KeyDirectory = Settings.Folder;
    }

    /// <summary>macOS has not let this app look at the local network (System Settings, Privacy).</summary>
    public bool Blocked => _network.LastScanBlockedByOs;

    public string? AddressFor(string? tvIp) =>
        (tvIp is null ? null : _network.GetLocalIpOnSubnetOf(tvIp)) ?? _network.GetLocalIPAddress();

    /// A TV talks to one computer program at a time and resets everyone else's connection. Samsung's own
    /// sdb (Tizen Studio) keeps running in the background and holding it, so it is asked to let go of
    /// this TV. Without sdb on this computer nothing answers, and there is nothing to free.
    internal static async Task FreeTvAsync(string ip)
    {
        try
        {
            using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(3));
            using var sdb = new System.Net.Sockets.TcpClient();
            await sdb.ConnectAsync(System.Net.IPAddress.Loopback, 26099, stop.Token);
            var ask = $"host:disconnect:{ip}:26101";
            await sdb.GetStream().WriteAsync(System.Text.Encoding.ASCII.GetBytes($"{ask.Length:x4}{ask}"), stop.Token);
            await sdb.GetStream().ReadExactlyAsync(new byte[4], stop.Token); // OKAY, or FAIL: not connected
            await Task.Delay(500, stop.Token); // the TV needs a moment to notice
        }
        catch (Exception e) when (e is System.Net.Sockets.SocketException or IOException or OperationCanceledException) { }
    }

    public async Task<List<Tv>> FindAsync(CancellationToken ct)
    {
        var android = AndroidTv.FindAsync(_network.GetRelevantLocalIPs(), _http, ct);
        var samsung = (await TizenDeveloperInfo.ScanAsync(_network, ct)).Select(Read).ToList();
        return samsung.Concat((await android).Where(a => samsung.All(s => s.Ip != a.Ip))).OrderBy(t => !t.Ready).ThenBy(t => t.Ip, StringComparer.Ordinal).ToList();
    }

    /// <summary>One address, asked again: after Developer mode was turned on, or typed in by hand. Null: no TV there.</summary>
    public async Task<Tv?> LookAsync(string ip, CancellationToken ct)
    {
        var open = await _network.IsPortOpenAsync(ip, Constants.Ports.TizenDevPort, ct);
        if (!open && !await _network.IsPortOpenAsync(ip, Constants.Ports.SamsungTvApiPort, ct)) return await AndroidTv.LookAsync(ip, _http, ct);
        var d = (await TizenDeveloperInfo.EnrichAsync(_network, [new NetworkDevice { IpAddress = ip, DebugPortOpen = open }], ct)).First();
        return Read(d);
    }

    private Tv Read(NetworkDevice d)
    {
        var mine = _network.GetRelevantLocalIPs().Select(a => a.ToString()).ToList();
        var problem = TvCardStates.ForDevice(d, mine, AddressFor(d.IpAddress), k => k).Problem;
        // The TV gives its name as it is in HTML: 65&quot; Neo QLED.
        return new Tv(d.IpAddress, System.Net.WebUtility.HtmlDecode(d.DeviceName ?? "") is { Length: > 0 } n ? n : "Samsung TV", d.ModelName ?? "", problem);
    }

    /// <summary>What is on the TV and what is newer on GitHub. Never throws for a TV or a site that does not answer.</summary>
    public async Task<Found> CheckAsync(Tv tv, CancellationToken ct)
    {
        async Task<IReadOnlyList<InstalledApp>?> Listed()
        {
            try
            {
                await FreeTvAsync(tv.Ip);
                return TizenInstalledApps.ParseOrThrow(await _sdb.AppsAsync(tv.Ip));
            }
            catch (Exception) { return null; }
        }
        async Task<string?> Newest()
        {
            try { return (await LatestAsync(tv.Android, ct)).Version; }
            catch (Exception) { return null; }
        }
        if (tv.Android)
        {
            var (have, fresh) = (AndroidTv.VersionAsync(tv, ct), Newest());
            await Task.WhenAll(have, fresh);
            return new Found(have.Result.Known, have.Result.Version, null, fresh.Result);
        }
        var limit = TimeSpan.FromSeconds(20);
        var (listed, newest) = (Listed(), Newest());
        try { await Task.WhenAll(listed, newest).WaitAsync(limit, ct); } catch (TimeoutException) { }
        var apps = listed.IsCompletedSuccessfully ? listed.Result : null;
        string? VersionOf(string id) => apps?.FirstOrDefault(a => a.TizenId.Equals(id, StringComparison.OrdinalIgnoreCase))?.Version;
        return new Found(apps is not null, VersionOf(AppId), apps?.FirstOrDefault(a => a.TizenId.StartsWith("com.rustampy.") && a.TizenId.EndsWith("-tizen"))?.Version, newest.IsCompletedSuccessfully ? newest.Result : null);
    }

    /// <summary>The newest release that carries this TV's file (.tpk, or .apk for Android): its address, version and checksum.</summary>
    private async Task<(string Url, string Name, string? Sha, string Version)> LatestAsync(bool android, CancellationToken ct)
    {
        using var answer = await _http.GetAsync(Releases, ct);
        answer.EnsureSuccessStatusCode();
        using var json = JsonDocument.Parse(await answer.Content.ReadAsStringAsync(ct));
        foreach (var release in json.RootElement.EnumerateArray())
        {
            if (release.GetProperty("draft").GetBoolean()) continue;
            foreach (var a in release.GetProperty("assets").EnumerateArray())
            {
                var name = a.GetProperty("name").GetString() ?? "";
                if (!name.EndsWith(android ? ".apk" : ".tpk", StringComparison.OrdinalIgnoreCase)) continue;
                var sha = a.TryGetProperty("digest", out var g) && g.GetString() is { } s && s.StartsWith("sha256:") ? s[7..] : null;
                return (a.GetProperty("browser_download_url").GetString()!, name, sha, (release.GetProperty("tag_name").GetString() ?? "").TrimStart('v'));
            }
        }
        if (android)
            throw new InvalidOperationException(T("На GitHub пока нет Kinolet для Android TV. Можно выбрать файл .apk вручную.",
                "GitHub has no Kinolet for Android TV yet. You can choose an .apk file by hand."));
        throw new InvalidOperationException(T("На GitHub пока нет Kinolet для Samsung TV. Можно выбрать файл .tpk вручную.",
            "GitHub has no Kinolet for Samsung TV yet. You can choose a .tpk file by hand."));
    }

    private async Task DownloadAsync(string to, bool android, IAsk ask, CancellationToken ct)
    {
        ask.At(Step.Download, T("Ищу последнюю версию на GitHub", "Looking for the newest version on GitHub"), null);
        var (url, name, sha, _) = await LatestAsync(android, ct);
        using var answer = await _http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, ct);
        answer.EnsureSuccessStatusCode();
        var size = answer.Content.Headers.ContentLength;
        await using (var from = await answer.Content.ReadAsStreamAsync(ct))
        await using (var file = File.Create(to))
        {
            var buf = new byte[1 << 16];
            long done = 0;
            for (int n; (n = await from.ReadAsync(buf, ct)) > 0;)
            {
                await file.WriteAsync(buf.AsMemory(0, n), ct);
                done += n;
                ask.At(Step.Download, name, size > 0 ? (double)done / size : null);
            }
        }
        if (sha is null) return;
        await using var check = File.OpenRead(to);
        if (!Convert.ToHexString(await SHA256.HashDataAsync(check, ct)).Equals(sha, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException(T("Файл скачался с ошибкой. Попробуй ещё раз.", "The download is damaged. Try again."));
    }

    /// <summary>The whole way, from GitHub (or the given file) to Kinolet open on the TV.</summary>
    public async Task InstallAsync(Tv tv, string? file, IAsk ask, CancellationToken ct)
    {
        var dir = Directory.CreateTempSubdirectory("kinolet-installer-").FullName;
        try
        {
            var package = Path.Combine(dir, "kinolet.tpk");
            if (file is null) await DownloadAsync(package, tv.Android, ask, ct);
            else File.Copy(file, package);
            if (tv.Android)
            {
                await AndroidTv.InstallAsync(tv, package, ask, ct);
                return;
            }

            ask.At(Step.Certificate, T("Читаю номер телевизора", "Reading the TV's ID"), null);
            await FreeTvAsync(tv.Ip);
            var duid = await TizenDuidReader.ReadAsync(_sdb, tv.Ip);
            ct.ThrowIfCancellationRequested();
            var provisioning = new CertificateProvisioningService(new TizenCertificateService(_http, CertificateEndpoints.Default), new SamsungLogin());
            var made = await provisioning.EnsureAsync(duid, CertificatePrivilegeLevel.Public, Settings.Certificates, Settings.Authorities(),
                progress: _ => ask.At(Step.Certificate, T("Делаю сертификат для этого телевизора", "Making the certificate for this TV"), null),
                beforeLoginAsync: (_, c) => ask.SignInAsync(c), ct: ct);
            var profile = new SigningProfile(made.AuthorP12, made.DistributorP12, made.Password, made.ProfileDir);

            var onTv = T("Телевизор устанавливает, это может занять пару минут", "The TV is installing, it can take a couple of minutes");
            var sending = T("Передаю на телевизор", "Sending to the TV");
            var sdb = new FastSdb(_sdb, part => ask.At(Step.Install, part < 1 ? sending : onTv, part < 1 ? part : null), ask.Log);
            var installer = new PackageInstaller(sdb, _settings, []);
            for (var until = DateTime.UtcNow.AddMinutes(20); ;)
            {
                // The engine signs the file in place, so every try gets a fresh copy.
                var copy = Path.Combine(dir, "signed.tpk");
                File.Copy(package, copy, true);
                try
                {
                    await installer.InstallAsync(tv.Ip, copy, profile,
                        stage: (s, percent) => ask.At(Step.Install, s switch
                        {
                            InstallStage.Sign => T("Подписываю Kinolet", "Signing Kinolet"),
                            InstallStage.Open => T("Открываю на телевизоре", "Opening it on the TV"),
                            _ => percent is null ? sending : onTv,
                        }, percent / 100.0),
                        ct: ct, confirmRemove: ask.RemoveOldAsync);
                    return;
                }
                catch (CertificateNotYetValidException) when (DateTime.UtcNow < until)
                {
                    // Samsung may date a new certificate a little ahead, and the TV refuses it until then.
                    ask.At(Step.Certificate, T("Сертификат начнёт действовать через несколько минут, жду", "The certificate starts working in a few minutes, waiting"), null);
                    await Task.Delay(TimeSpan.FromSeconds(15), ct);
                }
            }
        }
        finally
        {
            try { Directory.Delete(dir, true); } catch (IOException) { }
        }
    }

    public async ValueTask DisposeAsync()
    {
        await _sdb.DisposeAsync();
        _http.Dispose();
    }
}

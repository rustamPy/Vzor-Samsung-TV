using Apps2Samsung.Certificate;
using Apps2Samsung.Design;
using Apps2Samsung.Install;
using Avalonia;
using Avalonia.Controls;
using Avalonia.Controls.Primitives;
using Avalonia.Input.Platform;
using Avalonia.Layout;
using Avalonia.Media;
using Avalonia.Media.Imaging;
using Avalonia.Platform;
using Avalonia.Platform.Storage;
using Avalonia.Threading;
using static KinoletInstaller.Text;

namespace KinoletInstaller;

public enum Page { Searching, Tvs, Guide, Working, SignIn, RemoveOld, Done, Failed }

/// <summary>The only window: one page at a time, each with one main button.</summary>
public sealed class MainWindow : Window, IAsk
{
    private static readonly IBrush Back = Brush.Parse("#07080C"), Card = Brush.Parse("#141722"), Ink = Brush.Parse("#F5EFE4"),
        Dim = Brush.Parse("#A7ABB8"), Accent = Brush.Parse("#F5B342"), OnAccent = Brush.Parse("#15100A"), Good = Brush.Parse("#4CC38A");
    private static readonly FontFamily Sans = new("avares://KinoletInstaller/fonts#Sofia Sans"), Heading = new("avares://KinoletInstaller/fonts#Sofia Sans Condensed");

    private readonly Engine? _engine;
    private readonly StackPanel _body = new() { Spacing = 16 };
    private readonly TextBlock _note = new() { Foreground = Dim, FontSize = 15, TextWrapping = TextWrapping.Wrap };
    private readonly ProgressBar _bar = new() { Minimum = 0, Maximum = 1, Height = 6, MinWidth = 0, Foreground = Accent, Background = Card };
    private CancellationTokenSource? _work;
    private TaskCompletionSource? _signIn;
    private TaskCompletionSource<bool>? _remove;
    private Step _step;
    // The log: what happened and when, to see which part is slow and to send it to whoever helps.
    private readonly SelectableTextBlock _log = new() { Foreground = Dim, FontSize = 12, FontFamily = new("Menlo, Consolas, monospace"), TextWrapping = TextWrapping.Wrap };
    private readonly TextBlock _time = new() { Foreground = Dim, FontSize = 14, VerticalAlignment = VerticalAlignment.Center };
    private readonly ScrollViewer _logView;
    private readonly System.Diagnostics.Stopwatch _clock = new();

    public List<Tv> Tvs = [];
    public Tv? Chosen;
    /// <summary>What the chosen TV has; null while it is being asked.</summary>
    public Found? Found;
    public string? File, Problem, Details;
    public string Address = "";
    public Page Page { get; private set; }

    /// <param name="live">False for tests: no network, pages are shown by hand.</param>
    public MainWindow(bool live = true)
    {
        Title = "Kinolet Installer";
        Width = 560; Height = 700; MinWidth = 460; MinHeight = 560;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Background = Back; Foreground = Ink; FontFamily = Sans; FontSize = 17;
        using (var png = AssetLoader.Open(new Uri("avares://KinoletInstaller/kinolet-icon.png"))) Icon = new WindowIcon(png);
        using var logo = AssetLoader.Open(new Uri("avares://KinoletInstaller/kinolet-icon.png"));
        var head = new StackPanel
        {
            Orientation = Orientation.Horizontal, Spacing = 14, Margin = new Thickness(0, 0, 0, 26),
            Children =
            {
                new Image { Source = new Bitmap(logo), Width = 52, Height = 52 },
                new StackPanel
                {
                    VerticalAlignment = VerticalAlignment.Center,
                    Children = { Words("Kinolet", 28, Ink, Heading, FontWeight.Black), Words(T("Установка на твой телевизор", "Install on your TV"), 14, Dim) },
                },
            },
        };
        Content = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Content = new StackPanel { Margin = new Thickness(32, 30, 32, 28), Children = { head, _body } },
        };
        _logView = new ScrollViewer { Height = 150, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, Content = _log };
        if (!live) return;
        var tick = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        tick.Tick += (_, _) => ShowTime();
        tick.Start();
        _engine = new Engine();
        Opened += (_, _) => Search();
        Closing += (_, e) =>
        {
            if (_work is not null && _step == Step.Install && Page == Page.Working) e.Cancel = true; // the TV is being written to
            else _work?.Cancel();
        };
    }

    private static string Blocked => T("Если телевизор включён, его может скрывать macOS. Открой Системные настройки → Конфиденциальность и безопасность → Локальная сеть, включи Kinolet Installer (если уже включён, выключи и включи) и открой программу заново.",
        "If the TV is on, macOS may be hiding it. Open System Settings → Privacy & Security → Local Network, turn on Kinolet Installer (if it is on already, turn it off and on) and open this app again.");

    // ---- pages ----

    public void Show(Page page)
    {
        Page = page;
        _body.Children.Clear();
        switch (page)
        {
            case Page.Searching:
                Add(Head(T("Ищу телевизор", "Looking for your TV")), Say(T("Телевизор должен быть включён и в той же сети, что и компьютер.",
                    "The TV must be on and in the same network as this computer.")), Busy());
                break;
            case Page.Tvs:
                Add(Head(Tvs.Count == 0 ? T("Телевизор не найден", "No TV found") : T("Выбери телевизор", "Choose your TV")));
                if (Tvs.Count == 0)
                    Add(Say(_engine?.Blocked == true
                        ? Blocked
                        : T("Включи телевизор и проверь, что он в той же сети Wi-Fi. Подойдёт Samsung 2021 года или новее, или телевизор с Android TV 7 или новее.",
                            "Turn the TV on and check that it uses the same Wi-Fi. It must be a Samsung from 2021 or later, or a TV with Android TV 7 or later.")));
                foreach (var tv in Tvs) Add(TvCard(tv));
                Add(Primary(T("Искать ещё раз", "Search again"), Search, Tvs.Count == 0), ByHand());
                break;
            case Page.Guide: Guide(); break;
            case Page.Working: Working(); break;
            case Page.SignIn:
                Add(Head(T("Войди в Samsung", "Sign in to Samsung")),
                    Say(T("Телевизор Samsung принимает только приложения с сертификатом, который сделан для него. Сертификат бесплатный и делается через твою учётную запись Samsung.",
                        "A Samsung TV only takes apps with a certificate made for it. The certificate is free and is made through your Samsung account.")),
                    Say(T("Сейчас в браузере откроется страница Samsung. Войди там и вернись сюда. Kinolet не видит твой пароль. Это нужно один раз, пока сертификат не закончится.",
                        "Samsung's page will open in your browser. Sign in there and come back. Kinolet never sees your password. You do this once, until the certificate expires.")),
                    Primary(T("Открыть страницу Samsung", "Open Samsung's page"), () => { Show(Page.Working); _signIn?.TrySetResult(); }),
                    Quiet(T("Отмена", "Cancel"), Cancel));
                break;
            case Page.RemoveOld:
                Add(Head(T("Kinolet уже есть на телевизоре", "Kinolet is already on this TV")),
                    Say(T("Он подписан другим сертификатом, поэтому обновить его нельзя: сначала его нужно удалить.",
                        "It is signed with another certificate, so it can't be updated: it has to be removed first.")),
                    Say(T("Вместе с ним сотрутся история и списки на телевизоре. Если ты вошёл в него по почте, они вернутся после входа. Если нет, сначала войди в нём.",
                        "Its history and lists on the TV go with it. If you signed in to it by email, they come back after you sign in. If not, open it on the TV and sign in first."), Ink),
                    Primary(T("Не удалять", "Keep it"), () => _remove?.TrySetResult(false)),
                    Quiet(T("Удалить старый и поставить новый", "Remove the old one and install"), () => { Show(Page.Working); _remove?.TrySetResult(true); }));
                break;
            case Page.Done:
                Add(Head(Rewriting ? T("Kinolet переустановлен", "Kinolet is reinstalled") : Updating ? T("Kinolet обновлён", "Kinolet is updated") : T("Kinolet установлен", "Kinolet is installed")),
                    Say(T($"Он открывается на телевизоре «{Chosen?.Name}». Потом ищи его в Apps.", $"It is opening on “{Chosen?.Name}”. Later, find it in Apps.")),
                    Say(T("Когда выйдет новая версия, открой эту программу: она сама её найдёт и предложит обновить. Списки и история останутся.",
                        "When a new version comes out, open this app: it finds it and offers the update. Your lists and history stay.")),
                    Primary(T("Закрыть", "Close"), Close), LogPanel());
                break;
            case Page.Failed:
                Add(Head(T("Не получилось", "That didn't work")), Say(Problem ?? "", Ink));
                if (!string.IsNullOrEmpty(Details)) Add(new Border { Background = Card, CornerRadius = new CornerRadius(10), Padding = new Thickness(14, 10), Child = Small(Details) });
                Add(Primary(T("Попробовать ещё раз", "Try again"), () => { if (Chosen is null) Search(); else Choose(Chosen); }));
                if (!string.IsNullOrEmpty(Details)) Add(Quiet(T("Скопировать текст ошибки", "Copy the error text"), () => _ = Clipboard?.SetTextAsync(Problem + "\n" + Details)));
                if (_log.Text is { Length: > 0 }) Add(LogPanel());
                break;
        }
    }

    private void Guide()
    {
        var tv = Chosen!;
        if (tv.Ready)
        {
            if (Found is null)
            {
                Add(Head(T("Проверяю телевизор", "Checking the TV")), TvCard(tv),
                    Say(T("Смотрю, есть ли на нём Kinolet и нет ли новой версии.", "Looking for Kinolet on it and for a newer version.")), Busy());
                if (tv.Android) Add(Say(T("Если на телевизоре появился вопрос про отладку, поставь галочку «Всегда разрешать» и нажми ОК.",
                    "If the TV asks about debugging, tick “Always allow” and press OK."), Ink));
                return;
            }
            Ready(tv, Found);
            Add(File is null
                ? Quiet(tv.Android ? T("Установить из файла .apk", "Install from an .apk file") : T("Установить из файла .tpk", "Install from a .tpk file"), PickFile)
                : Small(T("Из файла: ", "From the file: ") + Path.GetFileName(File)), Quiet(T("Другой телевизор", "Another TV"), () => Show(Page.Tvs)));
            return;
        }
        if (tv.Android)
            Add(Head(T("Разреши отладку на телевизоре", "Allow debugging on the TV")),
                StepLine(1, T("На телевизоре открой Настройки → Об устройстве.", "On the TV, open Settings → About.")),
                StepLine(2, T("Наведи на строку «Сборка» и нажми ОК семь раз, пока телевизор не скажет, что ты разработчик.",
                    "Go to the “Build” line and press OK seven times, until the TV says you are a developer.")),
                StepLine(3, T("Вернись в Настройки, открой «Для разработчиков» и включи «Отладка по USB». Если есть «Отладка по сети», включи и её.",
                    "Back in Settings, open “Developer options” and turn on “USB debugging”. If there is “Network debugging”, turn it on too.")),
                StepLine(4, T("Телевизор спросит, разрешить ли этот компьютер. Поставь галочку «Всегда разрешать» и нажми ОК.",
                    "The TV asks whether to allow this computer. Tick “Always allow” and press OK.")));
        else if (tv.Problem == DevModeProblem.RestartRequired)
            Add(Head(T("Перезапусти телевизор", "Restart the TV")),
                Say(T("Режим разработчика включён правильно. Держи кнопку питания на пульте, пока телевизор не выключится и не включится снова.",
                    "Developer mode is set correctly. Hold the power button on the remote until the TV turns off and on again.")));
        else
        {
            Add(Head(T("Включи режим разработчика", "Turn on Developer mode")),
                StepLine(1, T("На телевизоре открой Apps.", "On the TV, open Apps.")),
                StepLine(2, T("Набери на пульте 1 2 3 4 5. Если на пульте нет цифр, нажми кнопку 123.", "Type 1 2 3 4 5 on the remote. If it has no digits, press the 123 button.")),
                StepLine(3, T("Включи Developer mode и впиши адрес этого компьютера:", "Turn Developer mode on and enter this computer's address:")),
                new Border
                {
                    Background = Card, CornerRadius = new CornerRadius(12), Padding = new Thickness(0, 14),
                    Child = new SelectableTextBlock { Text = Address, FontSize = 34, FontWeight = FontWeight.ExtraBold, Foreground = Accent, HorizontalAlignment = HorizontalAlignment.Center },
                },
                StepLine(4, T("Держи кнопку питания, пока телевизор не выключится и не включится снова.", "Hold the power button until the TV turns off and on again.")));
            if (tv.Problem is DevModeProblem.IpMismatch or DevModeProblem.IpReversed)
                Add(Say(T("Сейчас на телевизоре вписан другой адрес.", "The TV has a different address right now."), Accent));
        }
        Add(Busy(), Small(T("Жду телевизор. Дальше программа перейдёт сама.", "Waiting for the TV. The app will go on by itself.")), Quiet(T("Назад", "Back"), () => Show(Page.Tvs)));
    }

    /// <summary>Install, update, or nothing to do: by what the TV has and what is on GitHub.</summary>
    private void Ready(Tv tv, Found f)
    {
        if (File is not null)
        {
            Add(Head(T("Телевизор готов", "The TV is ready")), TvCard(tv));
            if (f.OnTv is not null) Add(Say(T($"На телевизоре сейчас версия {f.OnTv}. Файл встанет поверх неё.", $"The TV has version {f.OnTv} now. The file will be installed over it.")));
            Add(Primary(T("Установить из файла", "Install from the file"), Install));
        }
        else if (f.IsNew)
            Add(Head(T("Есть обновление", "Update available")), TvCard(tv),
                Say(T($"На телевизоре версия {f.OnTv}, новая: {f.Newest}.", $"The TV has version {f.OnTv}. The new one is {f.Newest}."), Ink),
                Say(T("Списки и история останутся. Не выключай телевизор.", "Your lists and history stay. Keep the TV on.")),
                Primary(T($"Обновить до {f.Newest}", $"Update to {f.Newest}"), Install), Again());
        else if (f.IsCurrent)
            Add(Head(T("Всё уже обновлено", "You're up to date")), TvCard(tv),
                Say(T($"На телевизоре последняя версия Kinolet: {f.OnTv}.", $"The TV has the newest Kinolet: {f.OnTv}."), Ink),
                Primary(T("Закрыть", "Close"), Close), Again(),
                Small(T("Переустановка запишет приложение поверх. Списки и история останутся.", "Reinstalling writes the app over the one on the TV. Your lists and history stay.")));
        else if (f.OnTv is not null)
            Add(Head(T("Kinolet уже установлен", "Kinolet is installed")), TvCard(tv),
                Say(T($"На телевизоре версия {f.OnTv}. Проверить, есть ли новая, не удалось: GitHub не отвечает.", $"The TV has version {f.OnTv}. Could not check for a newer one: GitHub does not answer.")),
                Primary(T("Проверить ещё раз", "Check again"), () => Choose(tv)));
        else
        {
            Add(Head(T("Телевизор готов", "The TV is ready")), TvCard(tv));
            if (f.Earlier is not null)
                Add(Say(T($"На телевизоре есть прежняя версия приложения ({f.Earlier}), под старым названием. Обновить её нельзя: у Kinolet другой номер приложения, и телевизор поставит его рядом.",
                        $"The TV has an earlier version of the app ({f.Earlier}), under its old name. It can't be updated: Kinolet has another app ID, so the TV puts it next to the old one."), Ink),
                    Say(T("Списки появятся в новом, когда войдёшь по почте. Сначала войди в старом, чтобы они сохранились. Потом старый можно удалить на телевизоре.",
                        "Your lists appear in the new one after you sign in by email. Sign in on the old one first, so they are saved. Then you can delete the old one on the TV.")));
            else
                Add(Say(tv.Android
                    ? T("Программа скачает Kinolet и поставит его. Не выключай телевизор.", "The app will download Kinolet and install it. Keep the TV on.")
                    : T("Программа скачает Kinolet, сделает сертификат и поставит приложение. Не выключай телевизор.",
                    "The app will download Kinolet, make the certificate and install it. Keep the TV on.")));
            if (!f.Known) Add(Small(T("Телевизор не сказал, какие приложения на нём есть. Если Kinolet уже стоит, он обновится.",
                "The TV did not say which apps it has. If Kinolet is already there, it is updated.")));
            Add(Primary(T("Установить Kinolet", "Install Kinolet"), Install));
        }
    }

    private bool Updating => Found?.OnTv is not null;

    /// <summary>The app is being written over itself on request, not because it is old.</summary>
    public bool Rewriting;

    private Button Again() => Primary(T("Переустановить", "Reinstall"), () => { Rewriting = true; Install(); }, false);

    private void Working()
    {
        Add(Head(Rewriting ? T("Переустанавливаю Kinolet", "Reinstalling Kinolet") : Updating ? T("Обновляю Kinolet", "Updating Kinolet") : T("Ставлю Kinolet", "Installing Kinolet")));
        foreach (var (step, name) in new[] { (Step.Download, T("Скачать Kinolet", "Download Kinolet")), (Step.Certificate, T("Сделать сертификат", "Make the certificate")), (Step.Install, T("Поставить на телевизор", "Install on the TV")) })
        {
            if (step == Step.Certificate && Chosen?.Android == true) continue; // Samsung's only
            var (mark, color) = step < _step ? ("✓", Good) : step == _step ? ("●", Accent) : ("○", Dim);
            Add(new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12, Children = { new TextBlock { Text = mark, Foreground = color, Width = 20, FontSize = 18 }, Words(name, 18, step <= _step ? Ink : Dim, weight: step == _step ? FontWeight.SemiBold : FontWeight.Normal) } });
        }
        Add(_bar, _note, LogPanel());
        if (_step != Step.Install) Add(Quiet(T("Отмена", "Cancel"), Cancel));
    }

    // ---- what happens ----

    private async void Search()
    {
        Chosen = null;
        Show(Page.Searching);
        try { Tvs = await _engine!.FindAsync(CancellationToken.None); }
        catch (Exception e) { Fail(T("Не удалось осмотреть сеть.", "Could not search the network."), e.Message); return; }
        Show(Page.Tvs);
        if (Tvs.Count == 1) Choose(Tvs[0]);
    }

    private async void Choose(Tv tv)
    {
        if (File is not null && File.EndsWith(".apk", StringComparison.OrdinalIgnoreCase) != tv.Android) File = null; // the other kind of TV's
        Chosen = tv;
        Found = null;
        Rewriting = false;
        Address = _engine?.AddressFor(tv.Ip) ?? "";
        Show(Page.Guide);
        // The TV goes away for its restart and comes back with its mode changed: keep asking.
        while (Page == Page.Guide && Chosen?.Ip == tv.Ip && !Chosen.Ready)
        {
            await Task.Delay(4000);
            Tv? now = null;
            try { now = await _engine!.LookAsync(tv.Ip, CancellationToken.None); } catch (Exception) { }
            if (now is null || Page != Page.Guide || Chosen?.Ip != tv.Ip || (now.Problem, now.Ready) == (Chosen.Problem, Chosen.Ready)) continue;
            Chosen = now;
            Show(Page.Guide);
        }
        if (Page != Page.Guide || Chosen?.Ip != tv.Ip) return;
        var found = await Task.Run(() => _engine!.CheckAsync(tv, CancellationToken.None));
        if (Page != Page.Guide || Chosen?.Ip != tv.Ip) return;
        Found = found;
        Show(Page.Guide);
    }

    private async void Install()
    {
        var tv = Chosen!;
        _work = new CancellationTokenSource();
        _step = Step.Download;
        _note.Text = _log.Text = "";
        _clock.Restart();
        Log($"Kinolet Installer {typeof(MainWindow).Assembly.GetName().Version?.ToString(3)}, {System.Runtime.InteropServices.RuntimeInformation.OSDescription}, {(tv.Model is "" ? tv.Name : tv.Model)}");
        Show(Page.Working);
        try
        {
            // Off the window's thread: signing 12 MB would freeze it.
            await Task.Run(() => _engine!.InstallAsync(tv, File, this, _work.Token));
            _clock.Stop();
            Log(T("Готово", "Done"));
            Show(Page.Done);
        }
        catch (OperationCanceledException) { Choose(tv); }
        catch (RemovalDeclinedException) { Choose(tv); }
        catch (SamsungAccountEmailMissingException)
        {
            Fail(T("У учётной записи Samsung нет почты. Добавь и подтверди её на account.samsung.com, затем попробуй снова.",
                "Your Samsung account has no email address. Add and confirm one at account.samsung.com, then try again."), null);
        }
        catch (HttpRequestException e) { Fail(T("Нет связи с интернетом или сайт не отвечает.", "No internet connection, or the site does not answer."), e.Message); }
        catch (Exception e)
        {
            Fail(_step == Step.Download ? e.Message : T("Проверь, что телевизор включён, в той же сети и с правильной датой, и попробуй снова.",
                "Check that the TV is on, in the same network and has the right date, then try again."), _step == Step.Download ? null : e.Message);
        }
        finally { _work = null; _clock.Stop(); }
    }

    private void Cancel()
    {
        _work?.Cancel();
        _signIn?.TrySetCanceled();
    }

    public void Fail(string problem, string? details)
    {
        (Problem, Details) = (problem, details);
        if (_work is not null) Log(details ?? problem);
        Show(Page.Failed);
    }

    private async void PickFile()
    {
        var files = await StorageProvider.OpenFilePickerAsync(new FilePickerOpenOptions { FileTypeFilter = [Chosen!.Android ? new FilePickerFileType("Android") { Patterns = ["*.apk"] } : new FilePickerFileType("Tizen") { Patterns = ["*.tpk"] }] });
        if (files.Count == 0 || files[0].TryGetLocalPath() is not { } path) return;
        File = path;
        Show(Page.Guide);
    }

    public void At(Step step, string note, double? part) => Dispatcher.UIThread.Post(() =>
    {
        var moved = step != _step;
        _step = step;
        if (_note.Text != note) Log(note);
        _note.Text = note;
        _bar.IsIndeterminate = part is null;
        _bar.Value = part ?? 0;
        if (moved && Page == Page.Working) Show(Page.Working);
    });

    public void Log(string line)
    {
        // The engine writes from its own threads.
        if (!Dispatcher.UIThread.CheckAccess()) { Dispatcher.UIThread.Post(() => Log(line)); return; }
        _log.Text += $"{(string.IsNullOrEmpty(_log.Text) ? "" : "\n")}{Passed}  {line}";
        ShowTime();
        Dispatcher.UIThread.Post(_logView.ScrollToEnd, DispatcherPriority.Background); // after the new line is laid out
    }

    private string Passed => $"{(int)_clock.Elapsed.TotalMinutes}:{_clock.Elapsed.Seconds:00}";
    private void ShowTime() => _time.Text = T("Журнал", "Log") + "  ·  " + Passed;

    private Control LogPanel()
    {
        var copy = Quiet(T("Скопировать", "Copy"), () => _ = Clipboard?.SetTextAsync(_log.Text));
        copy.HorizontalAlignment = HorizontalAlignment.Right;
        copy.FontSize = 14;
        copy.Padding = new Thickness(8, 4);
        // Every page is built anew, and a control can only be in one place.
        (_time.Parent as Panel)?.Children.Remove(_time);
        if (_logView.Parent is Border old) old.Child = null;
        DockPanel.SetDock(copy, Dock.Right);
        ShowTime();
        return new StackPanel
        {
            Spacing = 4, Margin = new Thickness(0, 8, 0, 0),
            Children =
            {
                new DockPanel { Children = { copy, _time } },
                new Border { Background = Card, CornerRadius = new CornerRadius(10), Padding = new Thickness(14, 10), Child = _logView },
            },
        };
    }

    public async Task SignInAsync(CancellationToken ct)
    {
        _signIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Dispatcher.UIThread.Post(() => Show(Page.SignIn));
        await _signIn.Task.WaitAsync(ct);
        At(Step.Certificate, T("Жду вход на странице Samsung в браузере", "Waiting for the sign-in on Samsung's page in your browser"), null);
    }

    public async Task<bool> RemoveOldAsync()
    {
        _remove = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        Dispatcher.UIThread.Post(() => Show(Page.RemoveOld));
        return await _remove.Task;
    }

    // ---- pieces ----

    private void Add(params Control[] all)
    {
        foreach (var c in all)
        {
            (c.Parent as Panel)?.Children.Remove(c);
            _body.Children.Add(c);
        }
    }

    private static TextBlock Words(string s, double size, IBrush color, FontFamily? font = null, FontWeight weight = FontWeight.Normal)
    {
        var t = new TextBlock { Text = s, FontSize = size, Foreground = color, FontWeight = weight, TextWrapping = TextWrapping.Wrap };
        if (font is not null) t.FontFamily = font;
        return t;
    }

    private static TextBlock Head(string s) => Words(s, 32, Ink, Heading, FontWeight.Black);
    private static TextBlock Say(string s, IBrush? color = null) => Words(s, 17, color ?? Dim);
    private static TextBlock Small(string s) => Words(s, 14, Dim);
    private static ProgressBar Busy() => new() { IsIndeterminate = true, Height = 6, MinWidth = 0, Foreground = Accent, Background = Card };

    private static Control StepLine(int n, string s)
    {
        var number = new Border
        {
            Width = 28, Height = 28, CornerRadius = new CornerRadius(14), Background = Card, VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(0, 0, 12, 0),
            Child = new TextBlock { Text = $"{n}", Foreground = Accent, FontWeight = FontWeight.ExtraBold, FontSize = 15, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center },
        };
        DockPanel.SetDock(number, Dock.Left);
        var text = Words(s, 17, Ink);
        text.VerticalAlignment = VerticalAlignment.Center;
        return new DockPanel { Children = { number, text } };
    }

    private static Button Primary(string s, Action go, bool strong = true)
    {
        var b = new Button
        {
            Content = s, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Center,
            Padding = new Thickness(0, 14), CornerRadius = new CornerRadius(12), FontSize = 18, FontWeight = FontWeight.SemiBold,
            Background = strong ? Accent : Card, Foreground = strong ? OnAccent : Ink, Margin = new Thickness(0, 6, 0, 0),
        };
        // The theme repaints a pressed or hovered button in its own greys: keep ours.
        foreach (var state in new[] { "PointerOver", "Pressed" })
        {
            b.Resources["ButtonBackground" + state] = strong ? Brush.Parse("#FFC862") : Brush.Parse("#1E2230");
            b.Resources["ButtonForeground" + state] = b.Foreground;
        }
        b.Click += (_, _) => go();
        return b;
    }

    private static Button Quiet(string s, Action go)
    {
        var b = Primary(s, go, false);
        b.Background = Brushes.Transparent;
        b.Foreground = Dim;
        b.FontSize = 16;
        b.FontWeight = FontWeight.Normal;
        b.Padding = new Thickness(0, 8);
        b.Margin = default;
        return b;
    }

    private Control TvCard(Tv tv)
    {
        var b = Primary("", () => Choose(tv), false);
        b.HorizontalContentAlignment = HorizontalAlignment.Left;
        b.Padding = new Thickness(18, 14);
        b.Content = new StackPanel
        {
            Spacing = 3,
            Children =
            {
                Words(tv.Name, 19, Ink, weight: FontWeight.SemiBold), Words(string.Join("  ·  ", new[] { tv.Model, tv.Ip }.Where(x => x != "")), 14, Dim),
                Words(tv.Ready ? T("Готов к установке", "Ready to install") : tv.Android ? T("Нужно разрешить отладку", "Debugging has to be allowed") : T("Нужно включить режим разработчика", "Developer mode has to be turned on"), 14, tv.Ready ? Good : Accent),
            },
        };
        return b;
    }

    private Control ByHand()
    {
        var box = new TextBox { Watermark = T("Адрес телевизора, например 192.168.0.10", "The TV's address, e.g. 192.168.0.10"), CornerRadius = new CornerRadius(10), Padding = new Thickness(14, 11), FontSize = 15 };
        var go = Quiet(T("Подключиться по адресу", "Connect by address"), async () =>
        {
            if (!System.Net.IPAddress.TryParse(box.Text?.Trim(), out var ip)) { box.Focus(); return; }
            Show(Page.Searching);
            Tv? tv = null;
            try { tv = await _engine!.LookAsync(ip.ToString(), CancellationToken.None); } catch (Exception) { }
            if (tv is null) { Chosen = null; Fail(T($"По адресу {ip} телевизор не отвечает. Проверь, что он включён.", $"No TV answers at {ip}. Check that it is on.")
                + (OperatingSystem.IsMacOS() ? "\n\n" + Blocked : ""), null); return; }
            if (Tvs.All(t => t.Ip != tv.Ip)) Tvs.Add(tv);
            Choose(tv);
        });
        return new StackPanel { Spacing = 6, Margin = new Thickness(0, 8, 0, 0), Children = { box, go } };
    }
}

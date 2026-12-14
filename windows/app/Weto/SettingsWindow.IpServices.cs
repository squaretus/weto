// Карточка «Сервисы адреса» окна настроек (спецификация §7, мокап, вариант А):
// строки сервисов с тумблером и корзиной, строка «Согласие» и форма добавления
// в самой карточке — поле адреса и «Проверить», под ним (пока в поле есть текст)
// поле JSON, заголовки и «Добавить заголовок»; после проверки — ответ, вывод
// и «Название / Отменить / Сохранить» («Сохранить» — только при годной проверке).
//
// Слова и решения — из моста (weto-ffi/src/ip_services.rs): подписи строк, вывод
// проверки, подсказки, отказы списка. Здесь только раскладка и черновик формы.
// Черновик живёт в полях окна и переживает Rebuild() (смена вкладки, темы), а правка
// поля не пересобирает форму: иначе поле теряло бы фокус на каждой букве.
using System;
using System.Collections.Generic;
using System.Threading.Tasks;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Weto.Bridge;
using Weto.Ui;
using static Weto.Ui.Components;

namespace Weto;

public sealed partial class SettingsWindow
{
    /// <summary>Строка заголовка в форме. Значение секретного уходит только в мост.</summary>
    private sealed class HeaderDraft
    {
        public string Name = "";
        public string Value = "";
        public bool Secret;
    }

    /// <summary>Потолок показываемого тела ответа: страница-заглушка не должна растягивать окно.</summary>
    private const int BodyDisplayLimit = 4096;

    private readonly Dictionary<string, (TextBlock Address, TextBlock Millis)> _serviceLast = new();
    private readonly List<HeaderDraft> _draftHeaders = new();
    private string _draftUrl = "";
    private string _draftField = "";
    private string _draftName = "";
    private IpServiceTest? _draftTest;
    private string? _draftError;
    private string? _saveError;
    private bool _testing;
    private Hints? _hints;
    private StackPanel _draftForm = new();
    private StackPanel _draftHeaderRows = new();
    private StackPanel _draftResult = new();
    private Button? _testButton;
    private ProgressRing? _testRing;
    private TextBlock? _saveErrorText;

    private Border IpServicesCard(SettingsView settings)
    {
        _hints = settings.Hints;
        _serviceLast.Clear();
        var rows = new List<UIElement>();
        foreach (var service in settings.IpServices.Rows)
        {
            rows.Add(ServiceRow(service, settings.Hints));
        }
        rows.Add(Row(
            LabelWithHint("Согласие", settings.Hints.Consent),
            Text(settings.IpServices.Consent, "Value", "Dim")));
        if (ErrorRow("ipservice") is { } error)
        {
            rows.Add(error);
        }
        rows.Add(AddServiceRow(settings.Hints));
        rows.Add(WithoutDivider(DraftForm(settings.Hints)));
        return Card("Сервисы адреса", rows);
    }

    /// <summary>
    /// Имя над описанием, справа последний адрес и время ответа, тумблер «активен»
    /// (у последнего активного заблокирован) и корзина (у встроенного — пустое место
    /// той же ширины, чтобы тумблеры стояли на одной вертикали).
    /// </summary>
    private UIElement ServiceRow(IpServiceRow service, Hints hints)
    {
        var grid = new Grid
        {
            Padding = new Thickness(0, Number("Space2"), 0, Number("Space2")),
            ColumnSpacing = Number("Space3"),
        };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        for (var i = 0; i < 3; i++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        }
        grid.Children.Add(Described(service.Name, service.Caption));

        var last = new StackPanel { VerticalAlignment = VerticalAlignment.Center, MinWidth = 96 };
        var address = Text("", "Data", "Dim");
        address.HorizontalAlignment = HorizontalAlignment.Right;
        var millis = Text("", "Caption", "Faint");
        millis.HorizontalAlignment = HorizontalAlignment.Right;
        last.Children.Add(address);
        last.Children.Add(millis);
        _serviceLast[service.Id] = (address, millis);
        ApplyLast(address, millis, service.Last);
        Grid.SetColumn(last, 1);
        grid.Children.Add(last);

        var toggle = Toggle(service.Enabled);
        toggle.IsEnabled = !service.Locked;
        toggle.Toggled += (_, _) => Run(
            "setIpServiceEnabled",
            new Dictionary<string, object?> { ["id"] = service.Id, ["enabled"] = toggle.IsOn },
            "ipservice");
        // Подсказка — на обёртке: у выключенного элемента она может не показаться.
        var holder = new Border
        {
            Child = toggle,
            Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent),
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (service.Locked)
        {
            ToolTipService.SetToolTip(holder, hints.LastActive);
        }
        Grid.SetColumn(holder, 2);
        grid.Children.Add(holder);

        var trash = IconButton("", "Удалить сервис", () => Run(
            "removeIpService",
            new Dictionary<string, object?> { ["id"] = service.Id },
            "ipservice"));
        if (!service.Removable)
        {
            trash.Opacity = 0;
            trash.IsHitTestVisible = false;
            trash.IsTabStop = false;
        }
        Grid.SetColumn(trash, 3);
        grid.Children.Add(trash);
        return grid;
    }

    /// <summary>Адрес — dim, «нет ответа» — янтарным; время ответа — под адресом.</summary>
    private static void ApplyLast(TextBlock address, TextBlock millis, LastAnswer? last)
    {
        address.Text = last?.Text ?? "";
        address.Foreground = Brush(last is { Silent: true } ? "Amber" : "Dim");
        millis.Text = last?.Milliseconds is { } ms ? $"{ms} мс" : "";
        millis.Visibility = millis.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    /// <summary>Адреса в строках обновляет такт: проверка идёт раз в пять секунд.</summary>
    private void ShowServiceAddresses(IReadOnlyList<ServiceLast> services)
    {
        foreach (var service in services)
        {
            if (_serviceLast.TryGetValue(service.Id, out var cell))
            {
                ApplyLast(cell.Address, cell.Millis, service.Last);
            }
        }
    }

    // --- форма добавления ---------------------------------------------------------

    private bool CanTest() => !_testing && !string.IsNullOrWhiteSpace(_draftUrl);

    /// <summary>Поле адреса и «Проверить» — как поле и кнопка у целей и списков.</summary>
    private UIElement AddServiceRow(Hints hints)
    {
        var field = Field("URL сервиса адреса");
        field.Text = _draftUrl;
        var button = PillButton("Проверить", ButtonKind.Primary, () => _ = TestDraftAsync());
        _testButton = button;
        SetEnabled(button, CanTest());
        var ring = new ProgressRing
        {
            Width = 16,
            Height = 16,
            IsActive = true,
            Visibility = _testing ? Visibility.Visible : Visibility.Collapsed,
        };
        _testRing = ring;
        field.TextChanged += (_, _) =>
        {
            _draftUrl = field.Text;
            SetEnabled(button, CanTest());
            _draftForm.Visibility = string.IsNullOrWhiteSpace(_draftUrl) ? Visibility.Collapsed : Visibility.Visible;
            ClearTest();
        };
        field.KeyDown += (_, args) =>
        {
            if (args.Key == Windows.System.VirtualKey.Enter && CanTest())
            {
                _ = TestDraftAsync();
            }
        };

        var grid = new Grid
        {
            Padding = new Thickness(0, Number("Space2"), 0, Number("Space2")),
            ColumnSpacing = Number("Space3"),
        };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.Children.Add(HintedField(field, hints.IpServiceUrl));
        Grid.SetColumn(ring, 1);
        grid.Children.Add(ring);
        Grid.SetColumn(button, 2);
        grid.Children.Add(button);
        return grid;
    }

    /// <summary>Поле JSON, заголовки и ответ проверки — видны, пока в поле адреса есть текст.</summary>
    private StackPanel DraftForm(Hints hints)
    {
        _draftForm = new StackPanel
        {
            Visibility = string.IsNullOrWhiteSpace(_draftUrl) ? Visibility.Collapsed : Visibility.Visible,
        };

        var field = Field("data.ip");
        field.Text = _draftField;
        field.TextChanged += (_, _) =>
        {
            _draftField = field.Text;
            ClearTest();
        };
        _draftForm.Children.Add(FieldRow(LabelWithHint("Поле JSON", hints.JsonField), field));

        _draftHeaderRows = new StackPanel();
        RenderHeaders();
        _draftForm.Children.Add(_draftHeaderRows);

        var add = new HyperlinkButton
        {
            Content = Text("Добавить заголовок", "Value", "Violet"),
            Padding = new Thickness(0),
            Margin = new Thickness(0, Number("Space1"), 0, Number("Space2")),
        };
        add.Click += (_, _) =>
        {
            _draftHeaders.Add(new HeaderDraft());
            ClearTest();
            RenderHeaders();
        };
        _draftForm.Children.Add(add);

        _draftResult = new StackPanel();
        RenderResult();
        _draftForm.Children.Add(_draftResult);
        return _draftForm;
    }

    private void RenderHeaders()
    {
        _draftHeaderRows.Children.Clear();
        foreach (var draft in _draftHeaders)
        {
            _draftHeaderRows.Children.Add(HeaderRow(draft));
        }
    }

    /// <summary>
    /// «Заголовок»: поле имени, поле значения (у секретного — как пароль), замок
    /// секрета и корзина. Имя начинается там же, где поля других строк карточки.
    /// </summary>
    private UIElement HeaderRow(HeaderDraft draft)
    {
        var grid = new Grid
        {
            Padding = new Thickness(0, Number("Space1"), 0, Number("Space1")),
            ColumnSpacing = Number("Space2"),
        };
        grid.ColumnDefinitions.Add(new ColumnDefinition
        {
            Width = new GridLength(LabelColumn + Number("Space5") - Number("Space2")),
        });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(130) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.Children.Add(Text("Заголовок", "Label"));

        var name = Field("X-Api-Key");
        name.Text = draft.Name;
        name.TextChanged += (_, _) =>
        {
            draft.Name = name.Text;
            ClearTest();
        };
        Grid.SetColumn(name, 1);
        grid.Children.Add(name);

        FrameworkElement value;
        if (draft.Secret)
        {
            var box = new PasswordBox
            {
                PlaceholderText = "Значение",
                Password = draft.Value,
                Background = Brush("Sunk"),
                BorderBrush = Brush("SunkLine"),
                BorderThickness = new Thickness(1),
                CornerRadius = Radius("RadiusPill"),
                MinHeight = Number("ControlHeight"),
                Padding = new Thickness(11, 6, 11, 6),
                FontSize = 13,
                Foreground = Brush("Ink"),
                VerticalAlignment = VerticalAlignment.Center,
            };
            box.PasswordChanged += (_, _) =>
            {
                draft.Value = box.Password;
                ClearTest();
            };
            value = box;
        }
        else
        {
            var plain = Field("Значение");
            plain.Text = draft.Value;
            plain.TextChanged += (_, _) =>
            {
                draft.Value = plain.Text;
                ClearTest();
            };
            value = plain;
        }
        Grid.SetColumn(value, 2);
        grid.Children.Add(value);

        var secretHint = _hints?.SecretLock ?? "";
        var padlock = IconButton(draft.Secret ? "" : "", secretHint, () =>
        {
            draft.Secret = !draft.Secret;
            ClearTest();
            RenderHeaders();
        });
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(padlock, secretHint);
        if (draft.Secret && padlock.Content is FontIcon icon)
        {
            icon.Foreground = Brush("Violet");
        }
        Grid.SetColumn(padlock, 3);
        grid.Children.Add(padlock);

        var trash = IconButton("", "Удалить заголовок", () =>
        {
            _draftHeaders.Remove(draft);
            ClearTest();
            RenderHeaders();
        });
        Grid.SetColumn(trash, 4);
        grid.Children.Add(trash);
        return grid;
    }

    // --- проверка и сохранение ----------------------------------------------------

    /// <summary>Проверка меняется любой правкой формы: прежний вывод больше не про эти поля.</summary>
    private void ClearTest()
    {
        if (_draftTest is null && _draftError is null && _saveError is null)
        {
            return;
        }
        _draftTest = null;
        _draftError = null;
        _saveError = null;
        RenderResult();
    }

    private string? DraftField() => string.IsNullOrWhiteSpace(_draftField) ? null : _draftField.Trim();

    private List<Dictionary<string, object?>> DraftHeaders()
    {
        var headers = new List<Dictionary<string, object?>>();
        foreach (var draft in _draftHeaders)
        {
            headers.Add(new Dictionary<string, object?>
            {
                ["name"] = draft.Name,
                ["value"] = draft.Value,
                ["secret"] = draft.Secret,
            });
        }
        return headers;
    }

    private void ShowTesting()
    {
        if (_testButton is { } button)
        {
            SetEnabled(button, CanTest());
        }
        if (_testRing is { } ring)
        {
            ring.Visibility = _testing ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    /// <summary>
    /// Запрос идёт в сеть до пяти секунд, поэтому не на потоке интерфейса: мост
    /// потокобезопасен, ответ возвращается на поток окна.
    /// </summary>
    private async Task TestDraftAsync()
    {
        if (!CanTest())
        {
            return;
        }
        _testing = true;
        _draftTest = null;
        _draftError = null;
        _saveError = null;
        ShowTesting();
        RenderResult();

        var fields = new Dictionary<string, object?>
        {
            ["url"] = _draftUrl.Trim(),
            ["jsonField"] = DraftField(),
            ["headers"] = DraftHeaders(),
        };
        try
        {
            var result = await Task.Run(() => App.Current.Bridge.Command("testIpService", fields));
            _draftTest = WetoBridge.TestOf(result);
            _draftError = _draftTest is null ? result.Error ?? "Мост не ответил" : null;
        }
        catch (Exception error)
        {
            _draftTest = null;
            _draftError = error.Message;
        }
        _testing = false;
        if (_draftTest is not null && _draftName.Length == 0)
        {
            _draftName = NameFromHost(_draftUrl);
        }
        ShowTesting();
        RenderResult();
    }

    /// <summary>Название по умолчанию — второй уровень домена: <c>api.myip.example</c> → <c>myip</c>.</summary>
    private static string NameFromHost(string url)
    {
        if (!Uri.TryCreate(url.Trim(), UriKind.Absolute, out var uri))
        {
            return "";
        }
        var parts = uri.Host.Split('.');
        return parts.Length >= 2 ? parts[^2] : parts[0];
    }

    private void RenderResult()
    {
        _draftResult.Children.Clear();
        _saveErrorText = null;
        if (_draftError is { } refusal)
        {
            _draftResult.Children.Add(WithoutDivider(Text(refusal, "Caption", "Red", wrap: true)));
            return;
        }
        if (_draftTest is not { } test)
        {
            return;
        }

        _draftResult.Children.Add(Row(
            Text("Ответ", "Label"),
            Text($"{test.Status?.ToString() ?? "нет ответа"} · {test.Milliseconds} мс", "Data", "Faint")));
        if (!string.IsNullOrWhiteSpace(test.Body))
        {
            _draftResult.Children.Add(BodyBlock(test));
        }
        var verdict = Text(test.Text, "Caption", "Ink", wrap: true);
        verdict.Foreground = ToneBrush(test.Tone);
        verdict.Margin = new Thickness(0, Number("Space2"), 0, Number("Space1"));
        _draftResult.Children.Add(verdict);
        _draftResult.Children.Add(SaveRow(test));

        _saveErrorText = Text(_saveError ?? "", "Caption", "Red", wrap: true);
        _saveErrorText.Visibility = _saveError is null ? Visibility.Collapsed : Visibility.Visible;
        _draftResult.Children.Add(_saveErrorText);
    }

    /// <summary>Сырой ответ моноширинно; найденный адрес выделен цветом и насыщенностью.</summary>
    private static Border BodyBlock(IpServiceTest test)
    {
        var body = test.Body ?? "";
        if (body.Length > BodyDisplayLimit)
        {
            body = body[..BodyDisplayLimit] + "…";
        }
        var block = new TextBlock
        {
            FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"),
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            IsTextSelectionEnabled = true,
            Foreground = Brush("Dim"),
        };
        var at = test.Address is { Length: > 0 } address
            ? body.IndexOf(address, StringComparison.Ordinal)
            : -1;
        if (at < 0)
        {
            block.Text = body;
        }
        else
        {
            var found = test.Address!;
            block.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = body[..at] });
            block.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run
            {
                Text = found,
                Foreground = Brush("Violet"),
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            });
            block.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = body[(at + found.Length)..] });
        }
        return new Border
        {
            Background = Brush("Sunk"),
            BorderBrush = Brush("SunkLine"),
            BorderThickness = new Thickness(1),
            CornerRadius = Radius("RadiusPill"),
            Padding = new Thickness(11, 9, 11, 9),
            Child = new ScrollViewer
            {
                MaxHeight = 120,
                VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
                Content = block,
            },
        };
    }

    /// <summary>Название, «Отменить» и «Сохранить» — активна только при годной проверке.</summary>
    private UIElement SaveRow(IpServiceTest test)
    {
        var grid = new Grid
        {
            Padding = new Thickness(0, Number("Space2"), 0, Number("Space2")),
            ColumnSpacing = Number("Space3"),
        };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var name = Field("Название");
        name.Text = _draftName;
        name.TextChanged += (_, _) =>
        {
            _draftName = name.Text;
            _saveError = null;
            if (_saveErrorText is { } shown)
            {
                shown.Visibility = Visibility.Collapsed;
            }
        };
        name.KeyDown += (_, args) =>
        {
            if (args.Key == Windows.System.VirtualKey.Enter && test.Saveable)
            {
                SaveDraft();
            }
        };
        grid.Children.Add(name);

        var cancel = PillButton("Отменить", ButtonKind.Muted, CancelDraft);
        Grid.SetColumn(cancel, 1);
        grid.Children.Add(cancel);

        var save = PillButton("Сохранить", ButtonKind.Primary, SaveDraft);
        SetEnabled(save, test.Saveable);
        Grid.SetColumn(save, 2);
        grid.Children.Add(save);
        return grid;
    }

    private void SaveDraft()
    {
        var result = App.Current.Bridge.Command("addIpService", new Dictionary<string, object?>
        {
            ["name"] = _draftName.Trim(),
            ["url"] = _draftUrl.Trim(),
            ["jsonField"] = DraftField(),
            ["headers"] = DraftHeaders(),
        });
        if (!result.Ok)
        {
            // Отказ списка — повтор имени, пустое имя: под строкой, форма остаётся.
            _saveError = result.Error ?? "";
            if (_saveErrorText is { } shown)
            {
                shown.Text = _saveError;
                shown.Visibility = Visibility.Visible;
            }
            return;
        }
        CancelDraft();
    }

    /// <summary>Форма очищается целиком: и после «Отменить», и после успешного сохранения.</summary>
    private void CancelDraft()
    {
        _draftUrl = "";
        _draftField = "";
        _draftName = "";
        _draftHeaders.Clear();
        _draftTest = null;
        _draftError = null;
        _saveError = null;
        Rebuild();
    }
}

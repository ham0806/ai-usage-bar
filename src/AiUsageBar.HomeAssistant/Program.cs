using System.Net.Http.Headers;
using System.Net.Http.Json;
using AiUsageBar.Core;

var checkOnly = args is ["--check"];
if (!checkOnly && (args.Length != 1 || !Uri.TryCreate(args[0], UriKind.Absolute, out var url)
    || url.Scheme is not ("http" or "https") || url.UserInfo.Length != 0
    || url.AbsolutePath != "/" || url.Query.Length != 0 || url.Fragment.Length != 0))
{
    Console.Error.WriteLine("AiUsageBar.HomeAssistant <HA のベース URL> または --check");
    return 2;
}

using var providers = new HttpClient { Timeout = TimeSpan.FromSeconds(25) };
using var ha = new HttpClient(new HttpClientHandler { AllowAutoRedirect = false })
{
    Timeout = TimeSpan.FromSeconds(10),
};
if (!checkOnly)
{
    var token = Environment.GetEnvironmentVariable("HOME_ASSISTANT_TOKEN", EnvironmentVariableTarget.User)
        ?? Environment.GetEnvironmentVariable("HOME_ASSISTANT_TOKEN");
    if (string.IsNullOrWhiteSpace(token))
    {
        Console.Error.WriteLine("HOME_ASSISTANT_TOKEN が設定されていません。");
        return 2;
    }

    ha.BaseAddress = new Uri(args[0]);
    ha.DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", token);
    try
    {
        using var response = await ha.GetAsync("api/");
        response.EnsureSuccessStatusCode();
    }
    catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException)
    {
        Console.Error.WriteLine($"Home Assistant に接続できません ({ex.GetType().Name})。");
        return 1;
    }
}

var options = ProviderOptions.From(AppConfig.Load());
var snapshots = await Task.WhenAll(ProviderRegistry.All
    .Where(provider => provider.Id is "claude" or "codex" or "opencode")
    .Select(provider => provider.Fetch(providers, options, CancellationToken.None)));

var failed = false;
foreach (var snapshot in snapshots.Append(new ProviderSnapshot(
    "gemini", "Gemini", false, "", [], "source_unavailable", DateTimeOffset.UtcNow)))
{
    var windows = snapshot.MetricList
        .Where(metric => metric.UsedPercent is double used && double.IsFinite(used))
        .Select(metric => new
        {
            label = metric.Label,
            remaining_percent = Math.Round(100 - Math.Clamp(metric.UsedPercent!.Value, 0, 100), 2),
            resets_at = metric.ResetsAt,
        })
        .ToArray();
    var status = windows.Length > 0 ? "available" : snapshot.Error switch
    {
        ProviderErrors.AuthRequired => "auth_required",
        null => "no_quota",
        _ => snapshot.Error,
    };
    Console.WriteLine($"{snapshot.ProviderId}: {status} ({windows.Length})"
        + string.Concat(windows.Select(window => $" | {window.label} {window.remaining_percent}% {window.resets_at:O}")));
    if (checkOnly)
    {
        continue;
    }

    try
    {
        using var response = await ha.PostAsJsonAsync($"api/states/sensor.ai_quota_{snapshot.ProviderId}", new
        {
            state = status,
            attributes = new
            {
                friendly_name = $"{snapshot.Title} 利用枠",
                icon = "mdi:gauge",
                observed_at = snapshot.UpdatedAt ?? DateTimeOffset.UtcNow,
                windows,
            },
        });
        response.EnsureSuccessStatusCode();
    }
    catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException)
    {
        Console.Error.WriteLine($"{snapshot.ProviderId}: HA への同期に失敗しました ({ex.GetType().Name})。");
        failed = true;
    }
}

return failed ? 1 : 0;

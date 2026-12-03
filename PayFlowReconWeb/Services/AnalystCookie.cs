namespace PayFlowReconWeb.Services;

/// <summary>
/// Remembers the name the analyst typed last time, so they don't retype it on every form.
/// Convenience only, NOT authentication: there is no login in v1 (see README, Limitations).
/// </summary>
public static class AnalystCookie
{
    private const string Name = "pf_analyst";

    public static string? Read(HttpRequest request) => request.Cookies[Name];

    public static void Remember(HttpResponse response, string? analyst)
    {
        if (string.IsNullOrWhiteSpace(analyst)) return;
        response.Cookies.Append(Name, analyst.Trim(), new CookieOptions
        {
            HttpOnly = true, SameSite = SameSiteMode.Lax, MaxAge = TimeSpan.FromDays(30)
        });
    }
}

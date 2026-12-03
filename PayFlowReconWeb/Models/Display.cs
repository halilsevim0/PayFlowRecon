using System.Globalization;

namespace PayFlowReconWeb.Models;

/// <summary>Formatting and labels shared by all views, so every screen says the same thing the same way.</summary>
public static class Display
{
    private static readonly CultureInfo En = CultureInfo.GetCultureInfo("en-US");

    public static string Money(decimal v, string? currency = "TRY") => $"{v.ToString("N2", En)} {currency}";
    public static string Money(decimal? v, string? currency = "TRY") => v.HasValue ? Money(v.Value, currency) : "–";
    public static string Signed(decimal v, string? currency = "TRY") => (v > 0 ? "+" : "") + Money(v, currency);
    public static string Count(int v) => v.ToString("N0", En);
    public static string Pct(decimal? v) => v.HasValue ? v.Value.ToString("N2", En) + "%" : "–";

    public static string MatchLabel(string s) => s switch
    {
        "MATCHED" => "Matched",
        "AMOUNT_MISMATCH" => "Amount mismatch",
        "MISSING_IN_BANK" => "Missing in bank",
        "MISSING_IN_SYSTEM" => "Missing in system",
        "DUPLICATE_SETTLEMENT" => "Duplicate settlement",
        "DUPLICATE_CHARGE" => "Duplicate charge",
        _ => s
    };

    /// <summary>What the operations team should do about each type (FRD section 5.2, "Business meaning").</summary>
    public static string MatchAction(string s) => s switch
    {
        "AMOUNT_MISMATCH" => "Claim the difference from the bank",
        "MISSING_IN_BANK" => "Chase the bank: merchant was not paid",
        "MISSING_IN_SYSTEM" => "Investigate: money moved without our record",
        "DUPLICATE_SETTLEMENT" => "Return the extra payout to the bank",
        "DUPLICATE_CHARGE" => "Refund the cardholder",
        _ => ""
    };

    public static string ResolutionLabel(string s) => s == "WrittenOff" ? "Written off" : s;

    public static string RuleLabel(string s) => s switch
    {
        "CARD_TESTING" => "Card testing",
        "IMPOSSIBLE_TRAVEL" => "Impossible travel",
        "AMOUNT_SPIKE" => "Amount spike",
        _ => s
    };

    /// <summary>CSS class for a status badge. The text label is always shown, so color is never the only cue.</summary>
    public static string ResolutionClass(string s) => s switch
    {
        "Open" => "pf-status pf-critical",
        "Investigating" => "pf-status pf-warning",
        _ => "pf-status pf-good"
    };

    public static string AlertStatusLabel(string s) => s switch
    {
        "Open" => "Open",
        "Confirmed" => "Confirmed fraud",
        "FalsePositive" => "False positive",
        _ => s
    };

    /// <summary>Confirmed fraud is the serious outcome; a false positive is closed and harmless.</summary>
    public static string AlertStatusClass(string s) => s switch
    {
        "Open" => "pf-status pf-warning",
        "Confirmed" => "pf-status pf-critical",
        _ => "pf-status pf-good"
    };

    public static string ScoreClass(int score) => score >= 80 ? "pf-status pf-critical"
        : score >= 60 ? "pf-status pf-warning" : "pf-status pf-serious";
}

namespace PayFlowReconWeb.Models;

/// <summary>
/// dbo.ReconciliationLogs - the one table the web app WRITES to (status changes only).
/// The engine (usp_RunReconciliation) creates the rows; analysts move them through the workflow.
/// </summary>
public class ReconciliationLog
{
    public long ReconLogId { get; set; }
    public DateOnly ReconDate { get; set; }
    public long? TransactionId { get; set; }
    public long? SettlementId { get; set; }
    public string MatchStatus { get; set; } = "";
    public decimal? ExpectedAmount { get; set; }
    public decimal? ActualAmount { get; set; }
    public decimal DifferenceAmount { get; set; }      // computed column in SQL, read-only here
    public string? Detail { get; set; }
    public string ResolutionStatus { get; set; } = ResolutionStatuses.Open;
    public string? ResolutionNote { get; set; }
    public string? ResolvedBy { get; set; }
    public DateTime? ResolvedAt { get; set; }
    public DateTime CreatedAt { get; set; }
}

/// <summary>dbo.ReconciliationAudit - one row per status change, never updated or deleted by the app.</summary>
public class ReconciliationAudit
{
    public long AuditId { get; set; }
    public long ReconLogId { get; set; }
    public string OldStatus { get; set; } = "";
    public string NewStatus { get; set; } = "";
    public string Note { get; set; } = "";
    public string ChangedBy { get; set; } = "";
    public DateTime ChangedAt { get; set; }
}

/// <summary>Read-only lookups for the detail screen: our side and the bank side of a finding.</summary>
public class TransactionRow
{
    public long TransactionId { get; set; }
    public string TransactionRef { get; set; } = "";
    public DateTime TransactionDateTime { get; set; }
    public decimal Amount { get; set; }
    public string Currency { get; set; } = "";
    public string Channel { get; set; } = "";
    public string CardBin { get; set; } = "";
    public string CardLast4 { get; set; } = "";
    public string City { get; set; } = "";
    public string Status { get; set; } = "";
    public int MerchantId { get; set; }
    public string CardToken { get; set; } = "";     // only used to find the same card's other transactions; never displayed
}

public class MerchantRow
{
    public int MerchantId { get; set; }
    public string MerchantCode { get; set; } = "";
    public string MerchantName { get; set; } = "";
}

/// <summary>dbo.FraudAlerts - created by usp_RunFraudRules; the app only records the analyst's decision.</summary>
public class FraudAlert
{
    public long AlertId { get; set; }
    public long TransactionId { get; set; }
    public string RuleCode { get; set; } = "";
    public byte RiskScore { get; set; }
    public string? Detail { get; set; }
    public string AlertStatus { get; set; } = AlertStatuses.Open;
    public DateTime CreatedAt { get; set; }
    public string? ReviewNote { get; set; }
    public string? ReviewedBy { get; set; }
    public DateTime? ReviewedAt { get; set; }
}

public static class AlertStatuses
{
    public const string Open = "Open";
    public const string Confirmed = "Confirmed";
    public const string FalsePositive = "FalsePositive";

    public static readonly string[] All = { Open, Confirmed, FalsePositive };
    public static readonly string[] Decisions = { Confirmed, FalsePositive };
}

public class BankSettlementRow
{
    public long SettlementId { get; set; }
    public DateOnly SettlementFileDate { get; set; }
    public string BankReference { get; set; } = "";
    public string TransactionRef { get; set; } = "";
    public string MerchantCode { get; set; } = "";
    public DateOnly TransactionDate { get; set; }
    public decimal GrossAmount { get; set; }
    public decimal CommissionAmount { get; set; }
    public decimal NetAmount { get; set; }
    public string Currency { get; set; } = "";
    public DateOnly ValueDate { get; set; }
}

public static class ResolutionStatuses
{
    public const string Open = "Open";
    public const string Investigating = "Investigating";
    public const string Resolved = "Resolved";
    public const string WrittenOff = "WrittenOff";

    public static readonly string[] All = { Open, Investigating, Resolved, WrittenOff };
    public static bool IsClosed(string s) => s is Resolved or WrittenOff;
}

public static class MatchStatuses
{
    public const string Matched = "MATCHED";
    public static readonly string[] Exceptions =
        { "AMOUNT_MISMATCH", "MISSING_IN_BANK", "MISSING_IN_SYSTEM", "DUPLICATE_SETTLEMENT", "DUPLICATE_CHARGE" };
}

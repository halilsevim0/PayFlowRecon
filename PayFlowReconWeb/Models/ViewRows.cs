using Microsoft.EntityFrameworkCore;

namespace PayFlowReconWeb.Models;

// Keyless entities mapped to the SQL views in database/06_app_objects.sql.
// The business logic (what counts as an exception, the match rate formula) lives in SQL;
// C# only reads, sorts and displays it.

[Keyless]
public class ReconExceptionRow
{
    public long ReconLogId { get; set; }
    public DateOnly ReconDate { get; set; }
    public string MatchStatus { get; set; } = "";
    public string? MerchantCode { get; set; }
    public string? MerchantName { get; set; }
    public string? TransactionRef { get; set; }
    public string? BankReference { get; set; }
    public string? Currency { get; set; }
    public decimal? ExpectedAmount { get; set; }
    public decimal? ActualAmount { get; set; }
    public decimal DifferenceAmount { get; set; }
    public string? Detail { get; set; }
    public string ResolutionStatus { get; set; } = "";
    public string? ResolutionNote { get; set; }
    public string? ResolvedBy { get; set; }
    public DateTime? ResolvedAt { get; set; }
    public DateTime CreatedAt { get; set; }
}

[Keyless]
public class ReconStatusSummaryRow
{
    public string MatchStatus { get; set; } = "";
    public string ResolutionStatus { get; set; } = "";
    public string? Currency { get; set; }
    public int Items { get; set; }
    public decimal NetDifference { get; set; }
    public decimal AbsDifference { get; set; }
}

[Keyless]
public class DailyReconSummaryRow
{
    public DateOnly ReconDate { get; set; }
    public int JudgedTransactions { get; set; }
    public int Matched { get; set; }
    public int Exceptions { get; set; }
    public decimal? MatchRatePercent { get; set; }
}

[Keyless]
public class MerchantExposureRow
{
    public string? MerchantCode { get; set; }
    public string? MerchantName { get; set; }
    public string? Currency { get; set; }
    public int OpenItems { get; set; }
    public decimal OpenNetDifference { get; set; }
    public decimal OpenAbsDifference { get; set; }
    public string? MainIssue { get; set; }
}

[Keyless]
public class FraudAlertRow
{
    public long AlertId { get; set; }
    public string RuleCode { get; set; } = "";
    public byte RiskScore { get; set; }
    public string? Detail { get; set; }
    public string AlertStatus { get; set; } = "";
    public DateTime CreatedAt { get; set; }
    public string? ReviewNote { get; set; }
    public string? ReviewedBy { get; set; }
    public DateTime? ReviewedAt { get; set; }
    public long TransactionId { get; set; }
    public string TransactionRef { get; set; } = "";
    public DateTime TransactionDateTime { get; set; }
    public decimal Amount { get; set; }
    public string Currency { get; set; } = "";
    public string Channel { get; set; } = "";
    public string City { get; set; } = "";
    public string TransactionStatus { get; set; } = "";
    public string MaskedCard { get; set; } = "";
    public string MerchantCode { get; set; } = "";
    public string MerchantName { get; set; } = "";
}

[Keyless]
public class PendingSettlementRow
{
    public string Currency { get; set; } = "";
    public int Transactions { get; set; }
    public decimal GrossAmount { get; set; }
}

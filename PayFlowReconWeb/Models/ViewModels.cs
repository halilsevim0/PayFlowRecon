namespace PayFlowReconWeb.Models;

public class DashboardViewModel
{
    public List<ReconStatusSummaryRow> StatusSummary { get; set; } = new();
    public List<DailyReconSummaryRow> Daily { get; set; } = new();
    public List<MerchantExposureRow> TopMerchants { get; set; } = new();
    public List<FraudAlertRow> FraudAlerts { get; set; } = new();
    public List<PendingSettlementRow> Pending { get; set; } = new();

    // KPIs, derived from the lists above in the controller
    public decimal? MatchRatePercent { get; set; }
    public int JudgedTransactions { get; set; }
    public int OpenExceptions { get; set; }
    public decimal OpenNetDifferenceTry { get; set; }
    public decimal OpenAbsDifferenceTry { get; set; }
    public int PendingCount { get; set; }
    public decimal PendingGrossTry { get; set; }
    public int OpenFraudAlerts { get; set; }
    public int FraudCards { get; set; }
    public decimal FraudAmountAtRiskTry { get; set; }

    /// <summary>Open exception totals per type (TRY), worst cash impact first. Feeds chart + table.</summary>
    public List<ExceptionTypeTotal> OpenByType { get; set; } = new();
}

public record ExceptionTypeTotal(string MatchStatus, int Items, decimal NetDifference, decimal AbsDifference);

/// <summary>Query-string filter for the Exception Management list. Bound by name from the URL.</summary>
public class ExceptionFilter
{
    public const string ActiveStatuses = "Active";            // Open + Investigating

    public string? MatchStatus { get; set; }
    public string? Resolution { get; set; } = ActiveStatuses;
    public string? Merchant { get; set; }
    public string? Search { get; set; }
    public int Page { get; set; } = 1;

    /// <summary>Bulk changes need ONE starting status, so they are offered only when the filter pins it.</summary>
    public bool PinsSingleStatus => Resolution is ResolutionStatuses.Open or ResolutionStatuses.Investigating;
}

public class ExceptionListViewModel
{
    public ExceptionFilter Filter { get; set; } = new();
    public List<ReconExceptionRow> Items { get; set; } = new();
    public int TotalCount { get; set; }
    public decimal TotalNetDifference { get; set; }
    public int PageSize { get; set; }
    public int PageCount => Math.Max(1, (int)Math.Ceiling(TotalCount / (double)PageSize));
    public List<string> MerchantCodes { get; set; } = new();
    public IReadOnlyList<string> BulkTargets { get; set; } = Array.Empty<string>();
}

public class ExceptionDetailViewModel
{
    public ReconExceptionRow Item { get; set; } = new();
    public TransactionRow? Transaction { get; set; }
    public BankSettlementRow? BankLine { get; set; }
    public decimal? ContractRate { get; set; }
    public List<ReconciliationAudit> History { get; set; } = new();
    public IReadOnlyList<string> NextStatuses { get; set; } = Array.Empty<string>();
    public string? AnalystName { get; set; }
}

/// <summary>Posted by the status-change form (single item or bulk).</summary>
public class StatusChangeInput
{
    public string CurrentStatus { get; set; } = "";
    public string NewStatus { get; set; } = "";
    public string? Note { get; set; }
    public string? Analyst { get; set; }
    public int ExpectedCount { get; set; } = 1;
}

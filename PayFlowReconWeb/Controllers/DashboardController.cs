using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using PayFlowReconWeb.Data;
using PayFlowReconWeb.Models;

namespace PayFlowReconWeb.Controllers;

public class DashboardController : Controller
{
    /// <summary>Fixed "today", the same reference date the SQL scripts and tests use.</summary>
    public static readonly DateOnly ReferenceDate = new(2026, 12, 1);

    private readonly PayFlowContext _db;
    public DashboardController(PayFlowContext db) => _db = db;

    public async Task<IActionResult> Index(CancellationToken ct)
    {
        // Every list here is small (pre-aggregated in SQL views), so loading them fully is cheap.
        // The queries run one after another: a DbContext does not support parallel queries.
        var model = new DashboardViewModel
        {
            StatusSummary = await _db.ReconStatusSummary.AsNoTracking().ToListAsync(ct),
            Daily = (await _db.DailyReconSummary.AsNoTracking().ToListAsync(ct)).OrderBy(d => d.ReconDate).ToList(),
            TopMerchants = await _db.MerchantExposure.AsNoTracking()
                .OrderByDescending(m => m.OpenAbsDifference).Take(10).ToListAsync(ct),
            FraudAlerts = await _db.FraudAlertDetails.AsNoTracking()
                .OrderByDescending(f => f.RiskScore).ThenByDescending(f => f.TransactionDateTime).ToListAsync(ct),
            Pending = await _db.PendingSettlements.AsNoTracking().ToListAsync(ct),
        };

        // Match rate over the whole period = total matched / total judged (NOT the average of the
        // daily rates: that would give a quiet Sunday the same weight as Black Friday).
        var judged = model.Daily.Sum(d => d.JudgedTransactions);
        model.JudgedTransactions = judged;
        model.MatchRatePercent = judged == 0 ? null : Math.Round(100m * model.Daily.Sum(d => d.Matched) / judged, 2);

        var open = model.StatusSummary
            .Where(s => s.MatchStatus != MatchStatuses.Matched && !ResolutionStatuses.IsClosed(s.ResolutionStatus))
            .ToList();
        model.OpenExceptions = open.Sum(s => s.Items);
        model.OpenNetDifferenceTry = open.Where(s => s.Currency == "TRY").Sum(s => s.NetDifference);
        model.OpenAbsDifferenceTry = open.Where(s => s.Currency == "TRY").Sum(s => s.AbsDifference);
        model.OpenByType = open
            .GroupBy(s => s.MatchStatus)
            .Select(g => new ExceptionTypeTotal(g.Key, g.Sum(s => s.Items),
                g.Where(s => s.Currency == "TRY").Sum(s => s.NetDifference),
                g.Where(s => s.Currency == "TRY").Sum(s => s.AbsDifference)))
            .OrderByDescending(t => t.AbsDifference)
            .ToList();

        model.PendingCount = model.Pending.Sum(p => p.Transactions);
        model.PendingGrossTry = model.Pending.Where(p => p.Currency == "TRY").Sum(p => p.GrossAmount);

        var openAlerts = model.FraudAlerts.Where(f => f.AlertStatus == "Open").ToList();
        model.OpenFraudAlerts = openAlerts.Count;
        model.FraudCards = openAlerts.Select(f => f.MaskedCard).Distinct().Count();
        // Money at risk = approved transactions only (a declined card-testing attempt moved no money),
        // each transaction once even if several rules flagged it.
        model.FraudAmountAtRiskTry = openAlerts
            .Where(f => f.TransactionStatus == "Approved" && f.Currency == "TRY")
            .DistinctBy(f => f.TransactionRef)
            .Sum(f => f.Amount);

        return View(model);
    }

    /// <summary>Runs both SQL engines. Safe to repeat: they only add new findings (FRD AC3).</summary>
    [HttpPost, ValidateAntiForgeryToken]
    public async Task<IActionResult> Run(CancellationToken ct)
    {
        var started = DateTime.Now;
        // ExecuteSqlInterpolated turns {ReferenceDate} into a SQL parameter, never string concatenation,
        // so this is safe from SQL injection even if the date came from user input.
        var date = ReferenceDate.ToDateTime(TimeOnly.MinValue);
        await _db.Database.ExecuteSqlInterpolatedAsync($"EXEC dbo.usp_RunReconciliation @ReferenceDate = {date}", ct);
        await _db.Database.ExecuteSqlInterpolatedAsync($"EXEC dbo.usp_RunFraudRules @ReferenceDate = {date}", ct);
        TempData["Message"] = $"Reconciliation and fraud rules ran for {ReferenceDate:yyyy-MM-dd} " +
                              $"in {(DateTime.Now - started).TotalSeconds:N1} s.";
        return RedirectToAction(nameof(Index));
    }
}

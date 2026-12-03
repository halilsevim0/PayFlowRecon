using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using PayFlowReconWeb.Data;
using PayFlowReconWeb.Models;
using PayFlowReconWeb.Services;

namespace PayFlowReconWeb.Controllers;

/// <summary>Exception Management: the operations team's work queue (FRD sections 5.4 and 8).</summary>
public class ExceptionsController : Controller
{
    private const int PageSize = 50;
    private const string AnalystCookie = "pf_analyst";

    private readonly PayFlowContext _db;
    private readonly ExceptionWorkflow _workflow;

    public ExceptionsController(PayFlowContext db, ExceptionWorkflow workflow)
    {
        _db = db;
        _workflow = workflow;
    }

    /// <summary>
    /// The filter as an IQueryable: nothing runs until ToListAsync/CountAsync. The same query is
    /// reused for the page, the totals and the bulk action, so "what you see" is exactly
    /// "what a bulk change touches".
    /// </summary>
    private IQueryable<ReconExceptionRow> Filtered(ExceptionFilter f)
    {
        var q = _db.ReconExceptions.AsNoTracking().Where(e => e.MatchStatus != MatchStatuses.Matched);

        if (!string.IsNullOrEmpty(f.MatchStatus)) q = q.Where(e => e.MatchStatus == f.MatchStatus);
        if (f.Resolution == ExceptionFilter.ActiveStatuses)
            q = q.Where(e => e.ResolutionStatus == ResolutionStatuses.Open || e.ResolutionStatus == ResolutionStatuses.Investigating);
        else if (!string.IsNullOrEmpty(f.Resolution)) q = q.Where(e => e.ResolutionStatus == f.Resolution);
        if (!string.IsNullOrEmpty(f.Merchant)) q = q.Where(e => e.MerchantCode == f.Merchant);
        if (!string.IsNullOrWhiteSpace(f.Search))
        {
            var s = f.Search.Trim();
            q = q.Where(e => e.TransactionRef == s || e.BankReference == s);
        }
        return q;
    }

    public async Task<IActionResult> Index([FromQuery] ExceptionFilter filter, CancellationToken ct)
    {
        var q = Filtered(filter);
        var total = await q.CountAsync(ct);
        var page = Math.Clamp(filter.Page, 1, Math.Max(1, (int)Math.Ceiling(total / (double)PageSize)));
        filter.Page = page;

        var model = new ExceptionListViewModel
        {
            Filter = filter,
            TotalCount = total,
            TotalNetDifference = await q.SumAsync(e => e.DifferenceAmount, ct),
            PageSize = PageSize,
            // Biggest cash impact first: the queue is worked from the top.
            Items = await q.OrderByDescending(e => Math.Abs(e.DifferenceAmount))
                           .ThenBy(e => e.ReconDate).ThenBy(e => e.ReconLogId)
                           .Skip((page - 1) * PageSize).Take(PageSize).ToListAsync(ct),
            MerchantCodes = await _db.ReconExceptions.AsNoTracking()
                .Where(e => e.MatchStatus != MatchStatuses.Matched && e.MerchantCode != null)
                .Select(e => e.MerchantCode!).Distinct().OrderBy(c => c).ToListAsync(ct),
            BulkTargets = filter.PinsSingleStatus ? ExceptionWorkflow.NextStatuses(filter.Resolution!) : Array.Empty<string>(),
        };
        ViewBag.Analyst = Request.Cookies[AnalystCookie];
        return View(model);
    }

    [HttpPost, ValidateAntiForgeryToken]
    public async Task<IActionResult> Bulk(ExceptionFilter filter, StatusChangeInput input, CancellationToken ct)
    {
        if (!filter.PinsSingleStatus)
        {
            TempData["Error"] = "Filter on a single status (Open or Investigating) before a bulk change.";
            return RedirectToAction(nameof(Index), RouteOf(filter));
        }

        // Turn the view filter into the set of log rows to change: ... WHERE ReconLogId IN (SELECT ...).
        var ids = Filtered(filter).Select(e => e.ReconLogId);
        var items = _db.ReconciliationLogs.Where(l => ids.Contains(l.ReconLogId));

        var result = await _workflow.ChangeManyAsync(items, filter.Resolution!, input.NewStatus,
            input.Note, input.Analyst, input.ExpectedCount, ct);
        Report(result, input.Analyst);

        // After a successful move the items left this status; show where they went.
        if (result.Success) filter.Resolution = input.NewStatus;
        filter.Page = 1;
        return RedirectToAction(nameof(Index), RouteOf(filter));
    }

    public async Task<IActionResult> Details(long id, CancellationToken ct)
    {
        var item = await _db.ReconExceptions.AsNoTracking().FirstOrDefaultAsync(e => e.ReconLogId == id, ct);
        if (item is null) return NotFound();

        var log = await _db.ReconciliationLogs.AsNoTracking().FirstAsync(l => l.ReconLogId == id, ct);
        var model = new ExceptionDetailViewModel
        {
            Item = item,
            Transaction = log.TransactionId is null ? null
                : await _db.Transactions.AsNoTracking().FirstOrDefaultAsync(t => t.TransactionId == log.TransactionId, ct),
            BankLine = log.SettlementId is null ? null
                : await _db.BankSettlements.AsNoTracking().FirstOrDefaultAsync(b => b.SettlementId == log.SettlementId, ct),
            History = await _db.ReconciliationAudits.AsNoTracking()
                .Where(a => a.ReconLogId == id).OrderBy(a => a.ChangedAt).ThenBy(a => a.AuditId).ToListAsync(ct),
            NextStatuses = item.MatchStatus == MatchStatuses.Matched
                ? Array.Empty<string>() : ExceptionWorkflow.NextStatuses(item.ResolutionStatus),
            AnalystName = Request.Cookies[AnalystCookie],
        };
        if (item.MerchantCode is not null)
        {
            // SqlQuery<T> for a single scalar: EF expects the column to be called "Value".
            model.ContractRate = await _db.Database
                .SqlQuery<decimal>($"SELECT CommissionRate AS Value FROM dbo.Merchants WHERE MerchantCode = {item.MerchantCode}")
                .FirstOrDefaultAsync(ct);
        }
        return View(model);
    }

    [HttpPost, ValidateAntiForgeryToken]
    public async Task<IActionResult> Change(long id, StatusChangeInput input, CancellationToken ct)
    {
        var result = await _workflow.ChangeAsync(id, input.CurrentStatus, input.NewStatus, input.Note, input.Analyst, ct);
        Report(result, input.Analyst);
        if (!result.Success) TempData["Note"] = input.Note;    // don't make the analyst retype it
        return RedirectToAction(nameof(Details), new { id });
    }

    private void Report(WorkflowResult result, string? analyst)
    {
        TempData[result.Success ? "Message" : "Error"] = result.Message;
        if (result.Success && !string.IsNullOrWhiteSpace(analyst))
        {
            // Convenience only, not authentication: remembers the name typed last time.
            Response.Cookies.Append(AnalystCookie, analyst.Trim(), new CookieOptions
            {
                HttpOnly = true, SameSite = SameSiteMode.Lax, MaxAge = TimeSpan.FromDays(30)
            });
        }
    }

    private static object RouteOf(ExceptionFilter f) =>
        new { f.MatchStatus, f.Resolution, f.Merchant, f.Search, f.Page };
}

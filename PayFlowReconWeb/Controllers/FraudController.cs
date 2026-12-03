using Microsoft.AspNetCore.Mvc;
using Microsoft.EntityFrameworkCore;
using PayFlowReconWeb.Data;
using PayFlowReconWeb.Models;
using PayFlowReconWeb.Services;

namespace PayFlowReconWeb.Controllers;

/// <summary>Fraud review queue: the risk team confirms each alert as fraud or dismisses it as a false positive.</summary>
public class FraudController : Controller
{
    private const int CardActivityLimit = 200;
    private readonly PayFlowContext _db;
    private readonly FraudReview _review;

    public FraudController(PayFlowContext db, FraudReview review)
    {
        _db = db;
        _review = review;
    }

    public async Task<IActionResult> Index(string? rule, string? status = AlertStatuses.Open, CancellationToken ct = default)
    {
        var q = _db.FraudAlertDetails.AsNoTracking();
        if (!string.IsNullOrEmpty(rule)) q = q.Where(a => a.RuleCode == rule);

        var model = new FraudListViewModel
        {
            Rule = rule,
            Status = status,
            // Counts ignore the status filter so the tabs always show how much is in each pile.
            CountByStatus = await q.GroupBy(a => a.AlertStatus)
                .Select(g => new { g.Key, Count = g.Count() }).ToDictionaryAsync(x => x.Key, x => x.Count, ct),
        };
        if (!string.IsNullOrEmpty(status)) q = q.Where(a => a.AlertStatus == status);
        model.Alerts = await q.OrderByDescending(a => a.RiskScore).ThenByDescending(a => a.TransactionDateTime).ToListAsync(ct);
        return View(model);
    }

    public async Task<IActionResult> Details(long id, CancellationToken ct)
    {
        var alert = await _db.FraudAlertDetails.AsNoTracking().FirstOrDefaultAsync(a => a.AlertId == id, ct);
        if (alert is null) return NotFound();

        // The card's whole history is what an analyst needs to judge an alert: a card-testing burst
        // followed by a big purchase looks very different from a lone small charge.
        var token = await _db.Transactions.Where(t => t.TransactionId == alert.TransactionId)
            .Select(t => t.CardToken).FirstAsync(ct);
        var cardTxns = _db.Transactions.AsNoTracking().Where(t => t.CardToken == token);

        var activity = await (from t in cardTxns
                              join m in _db.Merchants on t.MerchantId equals m.MerchantId
                              orderby t.TransactionDateTime
                              select new { t, m.MerchantCode, m.MerchantName })
                             .Take(CardActivityLimit).ToListAsync(ct);
        var cardAlerts = await _db.FraudAlertDetails.AsNoTracking()
            .Where(a => cardTxns.Select(t => t.TransactionId).Contains(a.TransactionId)).ToListAsync(ct);
        var alertsByTxn = cardAlerts.ToLookup(a => a.TransactionId);

        var model = new FraudDetailViewModel
        {
            Alert = alert,
            CardTransactionCount = await cardTxns.CountAsync(ct),
            CardActivity = activity.Select(x => new CardActivityRow(x.t, x.MerchantCode, x.MerchantName,
                alertsByTxn[x.t.TransactionId].ToList(), x.t.TransactionId == alert.TransactionId)).ToList(),
            OpenAlertsOnCard = cardAlerts.Count(a => a.AlertStatus == AlertStatuses.Open),
            AnalystName = AnalystCookie.Read(Request),
        };
        return View(model);
    }

    [HttpPost, ValidateAntiForgeryToken]
    public async Task<IActionResult> Review(long id, FraudDecisionInput input, CancellationToken ct)
    {
        IQueryable<FraudAlert> scope = _db.FraudAlerts.Where(a => a.AlertId == id);
        if (input.WholeCard)
        {
            // Every alert on any transaction made with the same card as this alert.
            var token = await (from a in _db.FraudAlerts
                               join t in _db.Transactions on a.TransactionId equals t.TransactionId
                               where a.AlertId == id
                               select t.CardToken).FirstOrDefaultAsync(ct);
            if (token is null) return NotFound();
            var cardTxnIds = _db.Transactions.Where(t => t.CardToken == token).Select(t => t.TransactionId);
            scope = _db.FraudAlerts.Where(a => cardTxnIds.Contains(a.TransactionId));
        }

        var result = await _review.DecideAsync(scope, input.Decision, input.Note, input.Analyst,
            input.WholeCard ? input.ExpectedCount : 1, ct);
        TempData[result.Success ? "Message" : "Error"] = result.Message;
        if (result.Success) AnalystCookie.Remember(Response, input.Analyst);
        else TempData["Note"] = input.Note;
        return RedirectToAction(nameof(Details), new { id });
    }
}

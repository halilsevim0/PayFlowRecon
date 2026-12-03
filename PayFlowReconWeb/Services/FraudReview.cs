using Microsoft.EntityFrameworkCore;
using PayFlowReconWeb.Data;
using PayFlowReconWeb.Models;

namespace PayFlowReconWeb.Services;

/// <summary>
/// Fraud alert review: Open ──► Confirmed | FalsePositive. A decision is final and records
/// who made it, when and why (CK_FraudAlerts_ReviewedHasAudit enforces this in the database too).
///
/// Same safety pattern as ExceptionWorkflow: the analyst confirms how many alerts they are deciding
/// on, and the UPDATE only touches alerts that are still Open, so two analysts cannot overwrite
/// each other's decision.
/// </summary>
public class FraudReview
{
    public const int MinNoteLength = 10;
    private readonly PayFlowContext _db;

    public FraudReview(PayFlowContext db) => _db = db;

    public async Task<WorkflowResult> DecideAsync(IQueryable<FraudAlert> alerts, string decision,
        string? note, string? analyst, int expectedCount, CancellationToken ct)
    {
        if (!AlertStatuses.Decisions.Contains(decision))
            return new(false, $"'{decision}' is not a review decision.");
        if (string.IsNullOrWhiteSpace(analyst))
            return new(false, "Enter your name: every decision is recorded on the alert.");
        if (string.IsNullOrWhiteSpace(note) || note.Trim().Length < MinNoteLength)
            return new(false, $"Explain the decision in at least {MinNoteLength} characters.");
        note = note.Trim();
        analyst = analyst.Trim();
        var now = DateTime.Now;

        await using var tx = await _db.Database.BeginTransactionAsync(ct);

        var ids = await alerts.Where(a => a.AlertStatus == AlertStatuses.Open).Select(a => a.AlertId).ToListAsync(ct);
        if (ids.Count != expectedCount)
            return new(false, $"Expected {expectedCount} open alert(s), found {ids.Count}. " +
                              "Someone may have reviewed them meanwhile. Reload the page and try again.");

        var updated = await _db.FraudAlerts
            .Where(a => ids.Contains(a.AlertId) && a.AlertStatus == AlertStatuses.Open)
            .ExecuteUpdateAsync(s => s
                .SetProperty(a => a.AlertStatus, decision)
                .SetProperty(a => a.ReviewNote, note)
                .SetProperty(a => a.ReviewedBy, analyst)
                .SetProperty(a => a.ReviewedAt, now), ct);
        if (updated != ids.Count)
        {
            await tx.RollbackAsync(ct);
            return new(false, "Another user reviewed some of these alerts at the same time. Nothing was saved.");
        }
        await tx.CommitAsync(ct);

        var label = decision == AlertStatuses.Confirmed ? "confirmed as fraud" : "marked as false positive";
        return new(true, $"{updated} alert(s) {label}.", updated);
    }
}

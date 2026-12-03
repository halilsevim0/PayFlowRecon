using Microsoft.EntityFrameworkCore;
using PayFlowReconWeb.Data;
using PayFlowReconWeb.Models;

namespace PayFlowReconWeb.Services;

public record WorkflowResult(bool Success, string Message, int Affected = 0);

/// <summary>
/// The exception lifecycle from FRD section 5.4, in ONE place. Controllers never set a status
/// themselves; they ask this service, so the rules cannot be bypassed by a new screen later.
///
///   Open ──► Investigating ──► Resolved
///     │             │
///     └─────────────┴──────► WrittenOff
/// </summary>
public class ExceptionWorkflow
{
    private static readonly Dictionary<string, string[]> Allowed = new()
    {
        [ResolutionStatuses.Open] = new[] { ResolutionStatuses.Investigating, ResolutionStatuses.WrittenOff },
        [ResolutionStatuses.Investigating] = new[] { ResolutionStatuses.Resolved, ResolutionStatuses.WrittenOff },
        [ResolutionStatuses.Resolved] = Array.Empty<string>(),     // closed items are final
        [ResolutionStatuses.WrittenOff] = Array.Empty<string>(),
    };

    public const int MinNoteLength = 10;
    private readonly PayFlowContext _db;

    public ExceptionWorkflow(PayFlowContext db) => _db = db;

    public static IReadOnlyList<string> NextStatuses(string current) =>
        Allowed.TryGetValue(current, out var next) ? next : Array.Empty<string>();

    private static string? Validate(string from, string to, string? note, string? analyst)
    {
        if (!NextStatuses(from).Contains(to)) return $"An item cannot move from {from} to {to}.";
        if (string.IsNullOrWhiteSpace(analyst)) return "Enter your name: every change is recorded in the audit trail.";
        if (string.IsNullOrWhiteSpace(note) || note.Trim().Length < MinNoteLength)
            return $"Explain the change in at least {MinNoteLength} characters.";
        return null;
    }

    /// <summary>Move one item. <paramref name="expectedCurrent"/> is the status the analyst SAW on screen.</summary>
    public Task<WorkflowResult> ChangeAsync(long reconLogId, string expectedCurrent, string newStatus,
        string? note, string? analyst, CancellationToken ct) =>
        ApplyAsync(_db.ReconciliationLogs.Where(l => l.ReconLogId == reconLogId), expectedCurrent, newStatus,
                   note, analyst, expectedCount: 1, ct);

    /// <summary>
    /// Move every item matching a filter, e.g. all 935 commission mismatches of one merchant after a
    /// single claim to the bank. <paramref name="expectedCount"/> is the count the analyst confirmed;
    /// if the data changed since the page was loaded, nothing is changed.
    /// </summary>
    public Task<WorkflowResult> ChangeManyAsync(IQueryable<ReconciliationLog> items, string expectedCurrent,
        string newStatus, string? note, string? analyst, int expectedCount, CancellationToken ct) =>
        ApplyAsync(items, expectedCurrent, newStatus, note, analyst, expectedCount, ct);

    private async Task<WorkflowResult> ApplyAsync(IQueryable<ReconciliationLog> items, string from, string to,
        string? note, string? analyst, int expectedCount, CancellationToken ct)
    {
        var error = Validate(from, to, note, analyst);
        if (error is not null) return new(false, error);
        note = note!.Trim();
        analyst = analyst!.Trim();

        var now = DateTime.Now;
        // Only a closing move records who closed it and when (CK_ReconLogs_ClosedHasAudit).
        // Intermediate moves are still fully recorded in ReconciliationAudit.
        string? resolvedBy = ResolutionStatuses.IsClosed(to) ? analyst : null;
        DateTime? resolvedAt = ResolutionStatuses.IsClosed(to) ? now : null;

        // Status change and audit rows succeed or fail together.
        await using var tx = await _db.Database.BeginTransactionAsync(ct);

        var ids = await items
            .Where(l => l.ResolutionStatus == from && l.MatchStatus != MatchStatuses.Matched)
            .Select(l => l.ReconLogId)
            .ToListAsync(ct);
        if (ids.Count != expectedCount)
            return new(false, $"Expected {expectedCount} item(s) in status {from}, found {ids.Count}. " +
                              "Someone may have changed them meanwhile. Reload the page and try again.");

        // Compare-and-set: the WHERE repeats "ResolutionStatus == from", so if another analyst changed a
        // row between our read and this UPDATE, that row is not updated and the counts no longer match.
        // This is optimistic concurrency without adding a rowversion column.
        var updated = await _db.ReconciliationLogs
            .Where(l => ids.Contains(l.ReconLogId) && l.ResolutionStatus == from)
            .ExecuteUpdateAsync(s => s
                .SetProperty(l => l.ResolutionStatus, to)
                .SetProperty(l => l.ResolutionNote, note)
                .SetProperty(l => l.ResolvedBy, resolvedBy)
                .SetProperty(l => l.ResolvedAt, resolvedAt), ct);
        if (updated != ids.Count)
        {
            await tx.RollbackAsync(ct);
            return new(false, "Another user changed some of these items at the same time. Nothing was saved.");
        }

        _db.ReconciliationAudits.AddRange(ids.Select(id => new ReconciliationAudit
        {
            ReconLogId = id, OldStatus = from, NewStatus = to, Note = note, ChangedBy = analyst, ChangedAt = now
        }));
        await _db.SaveChangesAsync(ct);
        await tx.CommitAsync(ct);

        return new(true, $"{updated} item(s) moved from {from} to {to}.", updated);
    }
}

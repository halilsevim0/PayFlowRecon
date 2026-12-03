using Microsoft.EntityFrameworkCore;
using PayFlowReconWeb.Models;

namespace PayFlowReconWeb.Data;

/// <summary>
/// Database-first: the SQL scripts in /database own the schema. EF never creates or migrates
/// anything here, it only maps to existing tables and views.
/// </summary>
public class PayFlowContext : DbContext
{
    public PayFlowContext(DbContextOptions<PayFlowContext> options) : base(options) { }

    // Tables
    public DbSet<ReconciliationLog> ReconciliationLogs => Set<ReconciliationLog>();
    public DbSet<ReconciliationAudit> ReconciliationAudits => Set<ReconciliationAudit>();
    public DbSet<TransactionRow> Transactions => Set<TransactionRow>();
    public DbSet<BankSettlementRow> BankSettlements => Set<BankSettlementRow>();
    public DbSet<MerchantRow> Merchants => Set<MerchantRow>();
    public DbSet<FraudAlert> FraudAlerts => Set<FraudAlert>();

    // Views (read-only)
    public DbSet<ReconExceptionRow> ReconExceptions => Set<ReconExceptionRow>();
    public DbSet<ReconStatusSummaryRow> ReconStatusSummary => Set<ReconStatusSummaryRow>();
    public DbSet<DailyReconSummaryRow> DailyReconSummary => Set<DailyReconSummaryRow>();
    public DbSet<MerchantExposureRow> MerchantExposure => Set<MerchantExposureRow>();
    public DbSet<FraudAlertRow> FraudAlertDetails => Set<FraudAlertRow>();
    public DbSet<PendingSettlementRow> PendingSettlements => Set<PendingSettlementRow>();

    protected override void OnModelCreating(ModelBuilder b)
    {
        b.Entity<ReconciliationLog>(e =>
        {
            e.ToTable("ReconciliationLogs").HasKey(x => x.ReconLogId);
            // Computed in SQL (ActualAmount - ExpectedAmount). Telling EF it is computed means
            // EF reads it but never tries to write it.
            e.Property(x => x.DifferenceAmount).HasComputedColumnSql("[ActualAmount] - [ExpectedAmount]", stored: true);
        });
        b.Entity<ReconciliationAudit>(e => e.ToTable("ReconciliationAudit").HasKey(x => x.AuditId));
        b.Entity<TransactionRow>(e => e.ToTable("Transactions").HasKey(x => x.TransactionId));
        b.Entity<BankSettlementRow>(e => e.ToTable("BankSettlements").HasKey(x => x.SettlementId));
        b.Entity<MerchantRow>(e => e.ToTable("Merchants").HasKey(x => x.MerchantId));
        b.Entity<FraudAlert>(e => e.ToTable("FraudAlerts").HasKey(x => x.AlertId));

        b.Entity<ReconExceptionRow>().ToView("vw_ReconExceptions");
        b.Entity<ReconStatusSummaryRow>().ToView("vw_ReconStatusSummary");
        b.Entity<DailyReconSummaryRow>().ToView("vw_DailyReconSummary");
        b.Entity<MerchantExposureRow>().ToView("vw_MerchantExceptionExposure");
        b.Entity<FraudAlertRow>().ToView("vw_FraudAlertDetails");
        b.Entity<PendingSettlementRow>().ToView("vw_PendingSettlements");

        // Every decimal in this database is DECIMAL(18,2) money, except the match rate (5,2).
        // Declaring it once here avoids EF's "no store type specified for decimal" warnings.
        foreach (var p in b.Model.GetEntityTypes().SelectMany(t => t.GetProperties())
                     .Where(p => p.ClrType == typeof(decimal) || p.ClrType == typeof(decimal?)))
        {
            p.SetPrecision(18);
            p.SetScale(2);
        }
        b.Entity<DailyReconSummaryRow>().Property(x => x.MatchRatePercent).HasPrecision(5, 2);
    }
}

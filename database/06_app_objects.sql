/* =====================================================================
   PayFlow Recon - Phase 4: objects used by the web application

   * dbo.ReconciliationAudit : full history of every status change an
     analyst makes. ReconciliationLogs only holds the CURRENT state (who
     closed it); auditors also need every step in between
     ("Open -> Investigating by Ayse, then Resolved by Mehmet").
   * Views: the dashboard reads small, pre-aggregated views, so the web app
     never pulls 46,000 log rows into memory to count them.

   Run after 03/04. Safe to re-run.
   ===================================================================== */
USE PayFlowReconDB;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID('dbo.ReconciliationAudit') IS NULL
CREATE TABLE dbo.ReconciliationAudit (
    AuditId     BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_ReconciliationAudit PRIMARY KEY,
    ReconLogId  BIGINT        NOT NULL
        CONSTRAINT FK_ReconAudit_ReconLogs REFERENCES dbo.ReconciliationLogs(ReconLogId) ON DELETE CASCADE,
    OldStatus   VARCHAR(15)   NOT NULL,
    NewStatus   VARCHAR(15)   NOT NULL,
    Note        NVARCHAR(500) NOT NULL,
    ChangedBy   NVARCHAR(100) NOT NULL,
    ChangedAt   DATETIME2(0)  NOT NULL CONSTRAINT DF_ReconAudit_ChangedAt DEFAULT (SYSDATETIME()),
    CONSTRAINT CK_ReconAudit_Changed CHECK (OldStatus <> NewStatus)
);
GO
/* Why ON DELETE CASCADE? The engine deletes stale rows only while they are
   still 'Open' and untouched - an audited row has been touched, so in
   practice the cascade only fires when the test script wipes the table. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_ReconAudit_Log')
    CREATE INDEX IX_ReconAudit_Log ON dbo.ReconciliationAudit (ReconLogId, ChangedAt);
GO

/* ---------------------------------------------------------------------
   vw_ReconExceptions: one readable row per reconciliation result.
   The merchant comes from our transaction when we have one, otherwise
   from the merchant code on the bank line (MISSING_IN_SYSTEM rows).
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_ReconExceptions
AS
SELECT  l.ReconLogId, l.ReconDate, l.MatchStatus,
        m.MerchantCode, m.MerchantName,
        COALESCE(t.TransactionRef, b.TransactionRef)  AS TransactionRef,
        b.BankReference,
        COALESCE(t.Currency, b.Currency)              AS Currency,
        l.ExpectedAmount, l.ActualAmount, l.DifferenceAmount, l.Detail,
        l.ResolutionStatus, l.ResolutionNote, l.ResolvedBy, l.ResolvedAt, l.CreatedAt
FROM    dbo.ReconciliationLogs AS l
LEFT JOIN dbo.Transactions    AS t ON t.TransactionId = l.TransactionId
LEFT JOIN dbo.BankSettlements AS b ON b.SettlementId  = l.SettlementId
LEFT JOIN dbo.Merchants       AS m ON m.MerchantId    = COALESCE(t.MerchantId,
                                       (SELECT mm.MerchantId FROM dbo.Merchants AS mm WHERE mm.MerchantCode = b.MerchantCode));
GO

/* ---------------------------------------------------------------------
   vw_ReconStatusSummary: counts and cash impact per status and currency.
   AbsDifference matters because + and - differences cancel out in a plain
   SUM: 100 TL overpaid + 100 TL underpaid looks like "0 difference".
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_ReconStatusSummary
AS
SELECT  e.MatchStatus, e.ResolutionStatus, e.Currency,
        COUNT(*)                    AS Items,
        SUM(e.DifferenceAmount)     AS NetDifference,
        SUM(ABS(e.DifferenceAmount)) AS AbsDifference
FROM    dbo.vw_ReconExceptions AS e
GROUP BY e.MatchStatus, e.ResolutionStatus, e.Currency;
GO

/* ---------------------------------------------------------------------
   vw_DailyReconSummary: one row per business day.
   Match rate = MATCHED / (all approved transactions the engine judged on
   that day: MATCHED + AMOUNT_MISMATCH + MISSING_IN_BANK). NULLIF avoids a
   divide-by-zero on a day with nothing to judge.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_DailyReconSummary
AS
SELECT  l.ReconDate,
        SUM(CASE WHEN l.MatchStatus IN ('MATCHED', 'AMOUNT_MISMATCH', 'MISSING_IN_BANK') THEN 1 ELSE 0 END) AS JudgedTransactions,
        SUM(CASE WHEN l.MatchStatus = 'MATCHED' THEN 1 ELSE 0 END)                                      AS Matched,
        SUM(CASE WHEN l.MatchStatus <> 'MATCHED' THEN 1 ELSE 0 END)                                     AS Exceptions,
        CAST(100.0 * SUM(CASE WHEN l.MatchStatus = 'MATCHED' THEN 1 ELSE 0 END)
             / NULLIF(SUM(CASE WHEN l.MatchStatus IN ('MATCHED', 'AMOUNT_MISMATCH', 'MISSING_IN_BANK') THEN 1 ELSE 0 END), 0)
             AS DECIMAL(5,2))                                                                           AS MatchRatePercent
FROM    dbo.ReconciliationLogs AS l
GROUP BY l.ReconDate;
GO

/* ---------------------------------------------------------------------
   vw_MerchantExceptionExposure: open work per merchant, for "who do we
   need to call first?". Only Open / Investigating items count.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_MerchantExceptionExposure
AS
SELECT  e.MerchantCode, e.MerchantName, e.Currency,
        COUNT(*)                      AS OpenItems,
        SUM(e.DifferenceAmount)       AS OpenNetDifference,
        SUM(ABS(e.DifferenceAmount))  AS OpenAbsDifference,
        -- the status that accounts for most of this merchant's open items
        (SELECT TOP (1) x.MatchStatus
         FROM   dbo.vw_ReconExceptions AS x
         WHERE  x.MerchantCode = e.MerchantCode AND x.ResolutionStatus IN ('Open', 'Investigating')
         GROUP BY x.MatchStatus ORDER BY COUNT(*) DESC)  AS MainIssue
FROM    dbo.vw_ReconExceptions AS e
WHERE   e.ResolutionStatus IN ('Open', 'Investigating')
GROUP BY e.MerchantCode, e.MerchantName, e.Currency;
GO

/* ---------------------------------------------------------------------
   vw_FraudAlertDetails: alert + transaction + merchant, card shown masked
   (BIN + ****** + last 4) the way it would appear to an analyst.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_FraudAlertDetails
AS
SELECT  f.AlertId, f.RuleCode, f.RiskScore, f.Detail, f.AlertStatus, f.CreatedAt,
        f.ReviewNote, f.ReviewedBy, f.ReviewedAt,
        t.TransactionId, t.TransactionRef, t.TransactionDateTime, t.Amount, t.Currency, t.Channel, t.City, t.Status AS TransactionStatus,
        t.CardBin + '******' + t.CardLast4 AS MaskedCard,
        m.MerchantCode, m.MerchantName
FROM    dbo.FraudAlerts  AS f
JOIN    dbo.Transactions AS t ON t.TransactionId = f.TransactionId
JOIN    dbo.Merchants    AS m ON m.MerchantId    = t.MerchantId;
GO

/* ---------------------------------------------------------------------
   vw_PendingSettlements: approved transactions the engine has not judged
   yet (no MATCHED / AMOUNT_MISMATCH / MISSING_IN_BANK row) - normally the
   last day or two, still inside their T+1 window.
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_PendingSettlements
AS
SELECT  t.Currency, COUNT(*) AS Transactions, SUM(t.Amount) AS GrossAmount
FROM    dbo.Transactions AS t
WHERE   t.Status = 'Approved'
  AND   NOT EXISTS (SELECT 1 FROM dbo.ReconciliationLogs AS l
                    WHERE l.TransactionId = t.TransactionId
                      AND l.MatchStatus IN ('MATCHED', 'AMOUNT_MISMATCH', 'MISSING_IN_BANK'))
GROUP BY t.Currency;
GO

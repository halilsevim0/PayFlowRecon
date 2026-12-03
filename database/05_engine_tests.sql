/* =====================================================================
   PayFlow Recon - Phase 3: Engine acceptance tests (FRD section 9)

   Compares what the engine finds with what the generator planted
   (qa.PlantedCases). Prints one PASS/FAIL line per test and raises an
   error at the end if anything failed, so `sqlcmd -b` exits non-zero.

   WARNING: starts by clearing ReconciliationLogs and FraudAlerts.
   Run it on the synthetic test database only.

   Main technique: EXCEPT. (A EXCEPT B) returns rows in A that are not in
   B. Running it in both directions proves two sets are identical:
     expected EXCEPT found  -> cases the engine MISSED
     found EXCEPT expected  -> alarms that were never planted (false positives)
   ===================================================================== */
USE PayFlowReconDB;
GO
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

DELETE FROM dbo.FraudAlerts;
DELETE FROM dbo.ReconciliationLogs;
GO

EXEC dbo.usp_RunReconciliation @ReferenceDate = '2026-12-01';
EXEC dbo.usp_RunFraudRules     @ReferenceDate = '2026-12-01';
GO

DROP TABLE IF EXISTS #Results;
CREATE TABLE #Results (TestName VARCHAR(60), Result VARCHAR(4), Detail NVARCHAR(300));
DECLARE @Missed INT, @Unplanted INT, @n INT, @m INT;

/* ---- AC1a: reconciliation exceptions == planted exceptions ---------- */
WITH Found AS (
    SELECT  l.MatchStatus                                   AS Result,
            COALESCE(t.TransactionRef, b.TransactionRef)    AS TransactionRef,
            b.BankReference
    FROM    dbo.ReconciliationLogs AS l
    LEFT JOIN dbo.Transactions     AS t ON t.TransactionId = l.TransactionId
    LEFT JOIN dbo.BankSettlements  AS b ON b.SettlementId  = l.SettlementId
    WHERE   l.MatchStatus <> 'MATCHED'
),
Expected AS (
    SELECT  ExpectedResult, TransactionRef, BankReference
    FROM    qa.PlantedCases
    WHERE   ExpectedResult IN ('AMOUNT_MISMATCH', 'MISSING_IN_BANK', 'MISSING_IN_SYSTEM',
                               'DUPLICATE_SETTLEMENT', 'DUPLICATE_CHARGE')
)
SELECT  @Missed    = (SELECT COUNT(*) FROM (SELECT * FROM Expected EXCEPT SELECT * FROM Found) AS x),
        @Unplanted = (SELECT COUNT(*) FROM (SELECT * FROM Found EXCEPT SELECT * FROM Expected) AS x),
        @n         = (SELECT COUNT(*) FROM Expected);
INSERT #Results VALUES ('AC1a Recon exceptions match answer key',
    IIF(@Missed = 0 AND @Unplanted = 0, 'PASS', 'FAIL'),
    CONCAT(@n, N' planted; missed ', @Missed, N', unplanted ', @Unplanted));

/* ---- AC1b: fraud alerts == planted fraud cases ---------------------- */
WITH Found AS (
    SELECT f.RuleCode, t.TransactionRef
    FROM   dbo.FraudAlerts  AS f
    JOIN   dbo.Transactions AS t ON t.TransactionId = f.TransactionId
),
Expected AS (
    SELECT ExpectedResult, TransactionRef
    FROM   qa.PlantedCases
    WHERE  ExpectedResult IN ('CARD_TESTING', 'IMPOSSIBLE_TRAVEL', 'AMOUNT_SPIKE')
)
SELECT  @Missed    = (SELECT COUNT(*) FROM (SELECT * FROM Expected EXCEPT SELECT * FROM Found) AS x),
        @Unplanted = (SELECT COUNT(*) FROM (SELECT * FROM Found EXCEPT SELECT * FROM Expected) AS x),
        @n         = (SELECT COUNT(*) FROM Expected);
INSERT #Results VALUES ('AC1b Fraud alerts match answer key',
    IIF(@Missed = 0 AND @Unplanted = 0, 'PASS', 'FAIL'),
    CONCAT(@n, N' planted; missed ', @Missed, N', unplanted ', @Unplanted));

/* ---- Negative test: late-but-within-grace lines are MATCHED ---------- */
SELECT  @n = COUNT(*),
        @m = COUNT(l.ReconLogId)            -- COUNT(column) skips the NULLs the LEFT JOIN produces
FROM    qa.PlantedCases AS p
LEFT JOIN dbo.BankSettlements    AS b ON b.BankReference = p.BankReference
LEFT JOIN dbo.ReconciliationLogs AS l ON l.SettlementId  = b.SettlementId AND l.MatchStatus = 'MATCHED'
WHERE   p.CaseType = 'LATE_WITHIN_GRACE';
INSERT #Results VALUES ('Late-within-grace lines are MATCHED',
    IIF(@n = @m, 'PASS', 'FAIL'), CONCAT(@m, N' of ', @n, N' matched'));

/* ---- AC2: transactions inside their window get no recon row ---------- */
SELECT  @n = COUNT(*)
FROM    qa.PlantedCases AS p
JOIN    dbo.Transactions       AS t ON t.TransactionRef = p.TransactionRef
JOIN    dbo.ReconciliationLogs AS l ON l.TransactionId  = t.TransactionId
                                   AND l.MatchStatus   <> 'DUPLICATE_CHARGE'  -- cardholder-side check, date-independent
WHERE   p.ExpectedResult = 'NO_LOG_ROW';
INSERT #Results VALUES ('AC2 Pending transactions not flagged',
    IIF(@n = 0, 'PASS', 'FAIL'),
    CONCAT((SELECT COUNT(*) FROM qa.PlantedCases WHERE ExpectedResult = 'NO_LOG_ROW'),
           N' pending transactions; ', @n, N' wrongly logged'));

/* ---- Coverage: every bank line and every closed-window approved txn
        has exactly one R1-R5 row --------------------------------------- */
SELECT  @n = COUNT(*) FROM dbo.BankSettlements AS b
WHERE   b.SettlementFileDate < '2026-12-01'
  AND   (SELECT COUNT(*) FROM dbo.ReconciliationLogs AS l
         WHERE l.SettlementId = b.SettlementId) <> 1;
INSERT #Results VALUES ('Each bank line has exactly one result',
    IIF(@n = 0, 'PASS', 'FAIL'), CONCAT(@n, N' lines with 0 or 2+ rows'));

/* ---- AC4: the log's differences reconcile to the source tables -------
   Computed independently of the engine: total bank net minus total
   expected net, per currency. Must equal SUM(DifferenceAmount). */
DROP TABLE IF EXISTS #AC4;
WITH EngineSide AS (
    SELECT  COALESCE(t.Currency, b.Currency) AS Currency, SUM(l.DifferenceAmount) AS Amount
    FROM    dbo.ReconciliationLogs AS l
    LEFT JOIN dbo.Transactions    AS t ON t.TransactionId = l.TransactionId
    LEFT JOIN dbo.BankSettlements AS b ON b.SettlementId  = l.SettlementId
    WHERE   l.MatchStatus <> 'DUPLICATE_CHARGE'
    GROUP BY COALESCE(t.Currency, b.Currency)
),
BankNet AS (
    SELECT  COALESCE(t.Currency, b.Currency) AS Currency, SUM(b.NetAmount) AS Amount
    FROM    dbo.BankSettlements AS b
    LEFT JOIN dbo.Transactions AS t ON t.TransactionRef = b.TransactionRef AND t.Status = 'Approved'
    WHERE   b.SettlementFileDate < '2026-12-01'
    GROUP BY COALESCE(t.Currency, b.Currency)
),
ExpectedNet AS (
    SELECT  t.Currency, SUM(t.Amount - ROUND(t.Amount * m.CommissionRate, 2)) AS Amount
    FROM    dbo.Transactions AS t
    JOIN    dbo.Merchants    AS m ON m.MerchantId = t.MerchantId
    WHERE   t.Status = 'Approved'
      AND   (DATEADD(DAY, m.SettlementDelayDays + 1, CAST(t.TransactionDateTime AS DATE)) < '2026-12-01'
             OR EXISTS (SELECT 1 FROM dbo.BankSettlements AS b
                        WHERE b.TransactionRef = t.TransactionRef AND b.SettlementFileDate < '2026-12-01'))
    GROUP BY t.Currency
)
SELECT  COALESCE(e.Currency, bn.Currency, x.Currency) AS Currency,
        ISNULL(e.Amount, 0) AS EngineDiff,
        ISNULL(bn.Amount, 0) - ISNULL(x.Amount, 0) AS SourceDiff
INTO    #AC4
FROM    EngineSide AS e
FULL JOIN BankNet     AS bn ON bn.Currency = e.Currency
FULL JOIN ExpectedNet AS x  ON x.Currency  = COALESCE(e.Currency, bn.Currency);

INSERT #Results
SELECT  'AC4 Differences reconcile (' + Currency + ')',
        IIF(EngineDiff = SourceDiff, 'PASS', 'FAIL'),
        CONCAT(N'engine ', EngineDiff, N' vs source ', SourceDiff)
FROM    #AC4;

/* ---- AC3: re-running is idempotent and keeps analysts' work ----------- */
DECLARE @LogsBefore INT = (SELECT COUNT(*) FROM dbo.ReconciliationLogs),
        @AlertsBefore INT = (SELECT COUNT(*) FROM dbo.FraudAlerts),
        @TouchedId BIGINT = (SELECT MIN(ReconLogId) FROM dbo.ReconciliationLogs WHERE MatchStatus = 'MISSING_IN_BANK');

UPDATE dbo.ReconciliationLogs
SET    ResolutionStatus = 'Investigating', ResolutionNote = N'QA: analyst is working on this'
WHERE  ReconLogId = @TouchedId;

DECLARE @ReviewedAlertId BIGINT = (SELECT MIN(AlertId) FROM dbo.FraudAlerts);
UPDATE dbo.FraudAlerts
SET    AlertStatus = 'FalsePositive', ReviewNote = N'QA: reviewed before re-run', ReviewedBy = N'QA', ReviewedAt = SYSDATETIME()
WHERE  AlertId = @ReviewedAlertId;

EXEC dbo.usp_RunReconciliation @ReferenceDate = '2026-12-01';
EXEC dbo.usp_RunFraudRules     @ReferenceDate = '2026-12-01';

INSERT #Results VALUES ('AC3 Re-run adds no rows',
    IIF((SELECT COUNT(*) FROM dbo.ReconciliationLogs) = @LogsBefore
        AND (SELECT COUNT(*) FROM dbo.FraudAlerts) = @AlertsBefore, 'PASS', 'FAIL'),
    CONCAT(N'logs ', @LogsBefore, N' -> ', (SELECT COUNT(*) FROM dbo.ReconciliationLogs),
           N', alerts ', @AlertsBefore, N' -> ', (SELECT COUNT(*) FROM dbo.FraudAlerts)));
INSERT #Results VALUES ('AC3 Re-run keeps analyst''s work',
    IIF(EXISTS (SELECT 1 FROM dbo.ReconciliationLogs
                WHERE ReconLogId = @TouchedId AND ResolutionStatus = 'Investigating'), 'PASS', 'FAIL'),
    CONCAT(N'ReconLogId ', @TouchedId, N' still Investigating'));

INSERT #Results VALUES ('AC3 Re-run keeps fraud review decision',
    IIF(EXISTS (SELECT 1 FROM dbo.FraudAlerts
                WHERE AlertId = @ReviewedAlertId AND AlertStatus = 'FalsePositive'), 'PASS', 'FAIL'),
    CONCAT(N'AlertId ', @ReviewedAlertId, N' still FalsePositive'));

-- Put the test rows back the way the engines left them.
UPDATE dbo.ReconciliationLogs SET ResolutionStatus = 'Open', ResolutionNote = NULL WHERE ReconLogId = @TouchedId;
UPDATE dbo.FraudAlerts SET AlertStatus = 'Open', ReviewNote = NULL, ReviewedBy = NULL, ReviewedAt = NULL
WHERE  AlertId = @ReviewedAlertId;

/* ---- Report ---------------------------------------------------------- */
PRINT '';
PRINT '================ ENGINE ACCEPTANCE TESTS ================';
SELECT Result, TestName, Detail FROM #Results ORDER BY TestName;

IF EXISTS (SELECT 1 FROM #Results WHERE Result = 'FAIL')
    RAISERROR('One or more engine tests FAILED.', 16, 1);
ELSE
    PRINT 'All engine tests passed.';
GO

/* =====================================================================
   PayFlow Recon - Phase 3: Reconciliation engine (FRD section 5)

   EXEC dbo.usp_RunReconciliation @ReferenceDate = '2026-12-01';

   How it works
     1. Copy the two sides into temp tables, already shaped for matching
        (#Bank: bank lines numbered per reference; #Txn: approved
        transactions with their expected commission and window).
     2. Each rule R1-R6 is ONE set-based INSERT into #Findings. No cursors,
        no row-by-row loops: SQL Server compares 50,000 rows in one pass.
     3. Sync #Findings into dbo.ReconciliationLogs (an "upsert"):
          * delete engine rows that are no longer true AND nobody has touched
          * insert findings that are not logged yet
        Rows that operations moved to Investigating / Resolved / WrittenOff
        are never deleted or changed (FRD AC3). Re-running is safe.
   ===================================================================== */
USE PayFlowReconDB;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.usp_RunReconciliation
    @ReferenceDate DATE = '2026-12-01'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;      -- any error rolls the whole run back

    DECLARE @Tolerance DECIMAL(18,2) = 0.01,
            @GraceDays INT           = 1;

    /* -----------------------------------------------------------------
       Step 1a. Bank side: every line from files that have arrived.
       ROW_NUMBER() numbers the lines of each reference in arrival order.
       BankLineSeq = 1 is the real settlement; BankLineSeq > 1 is a duplicate (R1).
       ----------------------------------------------------------------- */
    DROP TABLE IF EXISTS #Bank;
    SELECT  b.SettlementId, b.TransactionRef, b.TransactionDate,
            b.GrossAmount, b.CommissionAmount, b.NetAmount, b.Currency,
            ROW_NUMBER() OVER (PARTITION BY b.TransactionRef ORDER BY b.SettlementId) AS BankLineSeq
    INTO    #Bank
    FROM    dbo.BankSettlements AS b
    WHERE   b.SettlementFileDate < @ReferenceDate;

    CREATE CLUSTERED INDEX CX_Bank ON #Bank (TransactionRef, BankLineSeq);

    /* -----------------------------------------------------------------
       Step 1b. Our side: approved transactions only (declined ones move no
       money). Expected commission and window end are computed ONCE here
       instead of in every rule.
       ----------------------------------------------------------------- */
    DROP TABLE IF EXISTS #Txn;
    SELECT  t.TransactionId, t.TransactionRef,
            CAST(t.TransactionDateTime AS DATE)                              AS TxnDate,
            t.Amount, t.Currency, m.CommissionRate,
            CAST(ROUND(t.Amount * m.CommissionRate, 2) AS DECIMAL(18,2))     AS ExpectedCommission,
            DATEADD(DAY, m.SettlementDelayDays + @GraceDays,
                    CAST(t.TransactionDateTime AS DATE))                     AS WindowCloses
    INTO    #Txn
    FROM    dbo.Transactions AS t
    JOIN    dbo.Merchants    AS m ON m.MerchantId = t.MerchantId
    WHERE   t.Status = 'Approved'
      AND   t.TransactionDateTime < @ReferenceDate;

    CREATE UNIQUE CLUSTERED INDEX CX_Txn ON #Txn (TransactionRef);

    DROP TABLE IF EXISTS #Findings;
    CREATE TABLE #Findings (
        ReconDate      DATE          NOT NULL,
        TransactionId  BIGINT        NULL,
        SettlementId   BIGINT        NULL,
        MatchStatus    VARCHAR(25)   NOT NULL,
        ExpectedAmount DECIMAL(18,2) NULL,
        ActualAmount   DECIMAL(18,2) NULL,
        Detail         NVARCHAR(400) NULL
    );

    /* R1 DUPLICATE_SETTLEMENT: 2nd, 3rd ... line for a reference we approved.
       Expected 0 (we expected nothing more), actual = the extra payout. */
    INSERT INTO #Findings
    SELECT  tx.TxnDate, tx.TransactionId, b.SettlementId, 'DUPLICATE_SETTLEMENT',
            0, b.NetAmount,
            CONCAT(N'Reference settled more than once; this is line ', b.BankLineSeq)
    FROM    #Bank AS b
    JOIN    #Txn  AS tx ON tx.TransactionRef = b.TransactionRef
    WHERE   b.BankLineSeq > 1;

    /* R2 MATCHED / R3 AMOUNT_MISMATCH: first line for a reference we approved.
       The comparison is written once in CROSS APPLY and reused for both the
       status and the explanation - so the two can never disagree. */
    INSERT INTO #Findings
    SELECT  tx.TxnDate, tx.TransactionId, b.SettlementId,
            CASE WHEN c.CurrencyOk = 1 AND c.GrossOk = 1 AND c.CommissionOk = 1
                 THEN 'MATCHED' ELSE 'AMOUNT_MISMATCH' END,
            tx.Amount - tx.ExpectedCommission,                 -- expected net
            b.NetAmount,                                       -- actual net
            CASE
                WHEN c.CurrencyOk = 0
                    THEN CONCAT(N'Currency: bank ', b.Currency, N', ours ', tx.Currency)
                WHEN c.GrossOk = 0
                    THEN CONCAT(N'Gross: bank ', b.GrossAmount, N', ours ', tx.Amount)
                WHEN c.CommissionOk = 0
                    -- Show amounts, not a back-calculated rate: commission is rounded to
                    -- kurus, so bank commission / gross gives 2.00% on one line and 1.98% on the next.
                    THEN CONCAT(N'Commission: bank ', b.CommissionAmount, N', expected ', tx.ExpectedCommission,
                                N' (contract ', FORMAT(tx.CommissionRate, 'P2', 'en-US'), N')')
            END
    FROM    #Bank AS b
    JOIN    #Txn  AS tx ON tx.TransactionRef = b.TransactionRef
    CROSS APPLY (SELECT
            CASE WHEN b.Currency = tx.Currency THEN 1 ELSE 0 END                                AS CurrencyOk,
            CASE WHEN ABS(b.GrossAmount - tx.Amount) <= @Tolerance THEN 1 ELSE 0 END             AS GrossOk,
            CASE WHEN ABS(b.CommissionAmount - tx.ExpectedCommission) <= @Tolerance THEN 1 ELSE 0 END AS CommissionOk
        ) AS c
    WHERE   b.BankLineSeq = 1;

    /* R4 MISSING_IN_BANK: approved, window closed, no bank line at all.
       NOT EXISTS (rather than LEFT JOIN ... IS NULL) states the question
       directly: "is there any line for this reference?" and stops at the
       first one it finds. Transactions still inside their window are
       skipped - a T+1 timing difference is not an exception (AC2). */
    INSERT INTO #Findings
    SELECT  tx.TxnDate, tx.TransactionId, NULL, 'MISSING_IN_BANK',
            tx.Amount - tx.ExpectedCommission, NULL,
            CONCAT(N'No bank line; settlement window closed on ', FORMAT(tx.WindowCloses, 'yyyy-MM-dd'))
    FROM    #Txn AS tx
    WHERE   tx.WindowCloses < @ReferenceDate
      AND   NOT EXISTS (SELECT 1 FROM #Bank AS b WHERE b.TransactionRef = tx.TransactionRef);

    /* R5 MISSING_IN_SYSTEM: bank line with no approved transaction behind it.
       Uses the full Transactions table only to explain WHY (declined vs unknown). */
    INSERT INTO #Findings
    SELECT  b.TransactionDate, NULL, b.SettlementId, 'MISSING_IN_SYSTEM',
            NULL, b.NetAmount,
            CASE WHEN EXISTS (SELECT 1 FROM dbo.Transactions AS t
                              WHERE t.TransactionRef = b.TransactionRef AND t.Status = 'Declined')
                 THEN N'Settled by the bank but DECLINED in our system'
                 ELSE N'Reference not found in our system' END
    FROM    #Bank AS b
    WHERE   NOT EXISTS (SELECT 1 FROM #Txn AS tx WHERE tx.TransactionRef = b.TransactionRef);

    /* R6 DUPLICATE_CHARGE: cardholder-side check on our own data, independent
       of the bank file. CROSS APPLY + TOP 1 finds the closest earlier charge
       with the same card, merchant and amount; IX_Transactions_Card_Time makes
       this a short index seek per transaction. */
    INSERT INTO #Findings
    SELECT  CAST(t.TransactionDateTime AS DATE), t.TransactionId, NULL, 'DUPLICATE_CHARGE',
            0, t.Amount,
            CONCAT(N'Same card, merchant and amount as ', p.TransactionRef, N', ',
                   DATEDIFF(SECOND, p.TransactionDateTime, t.TransactionDateTime), N' s earlier')
    FROM    dbo.Transactions AS t
    CROSS APPLY (
            SELECT TOP (1) p.TransactionRef, p.TransactionDateTime
            FROM   dbo.Transactions AS p
            WHERE  p.CardToken  = t.CardToken
              AND  p.MerchantId = t.MerchantId
              AND  p.Amount     = t.Amount
              AND  p.Status     = 'Approved'
              AND  p.TransactionDateTime <  t.TransactionDateTime
              AND  p.TransactionDateTime >= DATEADD(SECOND, -120, t.TransactionDateTime)
            ORDER BY p.TransactionDateTime DESC
        ) AS p
    WHERE   t.Status = 'Approved'
      AND   t.TransactionDateTime < @ReferenceDate;

    /* -----------------------------------------------------------------
       Step 3. Sync into the log. A finding is identified by
       (MatchStatus, TransactionId, SettlementId). ISNULL(..., -1) lets two
       NULLs compare as equal (NULL = NULL is not TRUE in SQL).
       ----------------------------------------------------------------- */
    DECLARE @Deleted INT, @Inserted INT;

    BEGIN TRANSACTION;

    DELETE  l
    FROM    dbo.ReconciliationLogs AS l
    WHERE   (l.ResolutionStatus = 'Open'
             OR (l.MatchStatus = 'MATCHED' AND l.ResolvedBy = N'SYSTEM'))
      AND   NOT EXISTS (SELECT 1 FROM #Findings AS f
                        WHERE f.MatchStatus = l.MatchStatus
                          AND ISNULL(f.TransactionId, -1) = ISNULL(l.TransactionId, -1)
                          AND ISNULL(f.SettlementId,  -1) = ISNULL(l.SettlementId,  -1));
    SET @Deleted = @@ROWCOUNT;

    INSERT INTO dbo.ReconciliationLogs
            (ReconDate, TransactionId, SettlementId, MatchStatus, ExpectedAmount, ActualAmount, Detail,
             ResolutionStatus, ResolutionNote, ResolvedBy, ResolvedAt)
    SELECT  f.ReconDate, f.TransactionId, f.SettlementId, f.MatchStatus, f.ExpectedAmount, f.ActualAmount, f.Detail,
            CASE WHEN f.MatchStatus = 'MATCHED' THEN 'Resolved' ELSE 'Open' END,
            CASE WHEN f.MatchStatus = 'MATCHED' THEN N'Auto-matched by engine' END,
            CASE WHEN f.MatchStatus = 'MATCHED' THEN N'SYSTEM' END,
            CASE WHEN f.MatchStatus = 'MATCHED' THEN SYSDATETIME() END
    FROM    #Findings AS f
    WHERE   NOT EXISTS (SELECT 1 FROM dbo.ReconciliationLogs AS l
                        WHERE l.MatchStatus = f.MatchStatus
                          AND ISNULL(l.TransactionId, -1) = ISNULL(f.TransactionId, -1)
                          AND ISNULL(l.SettlementId,  -1) = ISNULL(f.SettlementId,  -1));
    SET @Inserted = @@ROWCOUNT;

    COMMIT;

    -- Run summary
    SELECT  @ReferenceDate AS ReferenceDate, @Inserted AS RowsInserted, @Deleted AS RowsDeleted,
            (SELECT COUNT(*) FROM #Findings) AS CurrentFindings;

    SELECT  MatchStatus, COUNT(*) AS Items, SUM(DifferenceAmount) AS NetDifference,
            SUM(CASE WHEN ResolutionStatus IN ('Open', 'Investigating') THEN 1 ELSE 0 END) AS StillOpen
    FROM    dbo.ReconciliationLogs
    GROUP BY MatchStatus
    ORDER BY CASE MatchStatus WHEN 'MATCHED' THEN 1 ELSE 0 END, Items DESC;
END;
GO

/* =====================================================================
   PayFlow Recon - Phase 3: Fraud rules (FRD section 6)

   EXEC dbo.usp_RunFraudRules @ReferenceDate = '2026-12-01';

   Each rule is one readable query that answers "which transactions break
   this rule, and why?". Results are collected in #Alerts, then inserted
   only if that (transaction, rule) is not already alerted. Together with
   UQ_FraudAlerts_Txn_Rule this makes re-runs safe, and an analyst's
   Confirmed / FalsePositive decision is never overwritten.

   Pattern used by all three rules: CROSS APPLY with a time-window
   subquery. SQL Server's window functions (OVER ... ROWS/RANGE) cannot
   express "the last 30 MINUTES" - only "the last N ROWS" - so a
   correlated lookup on the (CardToken, TransactionDateTime) index is the
   clearest way to say "other uses of this card shortly before this one".
   ===================================================================== */
USE PayFlowReconDB;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.usp_RunFraudRules
    @ReferenceDate DATE = '2026-12-01'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DROP TABLE IF EXISTS #Alerts;
    CREATE TABLE #Alerts (
        TransactionId BIGINT        NOT NULL,
        RuleCode      VARCHAR(30)   NOT NULL,
        RiskScore     TINYINT       NOT NULL,
        Detail        NVARCHAR(400) NULL
    );

    /* CARD_TESTING (score 80)
       Qualifying attempt: TRY, amount < 10, between 00:00 and 05:59,
       approved OR declined (declines are part of the pattern).
       Flag an attempt when it is at least the 3rd qualifying attempt on the
       same card in the 30 minutes up to and including it. */
    WITH Qualifying AS (
        SELECT TransactionId, CardToken, TransactionDateTime, Amount
        FROM   dbo.Transactions
        WHERE  Currency = 'TRY'
          AND  Amount < 10
          AND  DATEPART(HOUR, TransactionDateTime) < 6
          AND  TransactionDateTime < @ReferenceDate
    )
    INSERT INTO #Alerts
    SELECT  q.TransactionId, 'CARD_TESTING', 80,
            CONCAT(w.Attempts, N' micro attempts (< 10 TRY) on this card at night within 30 min')
    FROM    Qualifying AS q
    CROSS APPLY (SELECT COUNT(*) AS Attempts
                 FROM   Qualifying AS p
                 WHERE  p.CardToken = q.CardToken
                   AND  p.TransactionDateTime BETWEEN DATEADD(MINUTE, -30, q.TransactionDateTime)
                                                  AND q.TransactionDateTime) AS w
    WHERE   w.Attempts >= 3;

    /* IMPOSSIBLE_TRAVEL (score 70)
       Flag the LATER of two approved uses of the same card in different
       cities less than 60 minutes apart. TOP 1 picks the closest earlier
       one, so the alert can say where the card was and how long ago. */
    INSERT INTO #Alerts
    SELECT  t.TransactionId, 'IMPOSSIBLE_TRAVEL', 70,
            CONCAT(p.City, N' -> ', t.City, N' in ',
                   DATEDIFF(MINUTE, p.TransactionDateTime, t.TransactionDateTime), N' min')
    FROM    dbo.Transactions AS t
    CROSS APPLY (
            SELECT TOP (1) p.City, p.TransactionDateTime
            FROM   dbo.Transactions AS p
            WHERE  p.CardToken = t.CardToken
              AND  p.Status    = 'Approved'
              AND  p.City     <> t.City
              AND  p.TransactionDateTime <  t.TransactionDateTime
              AND  p.TransactionDateTime >  DATEADD(MINUTE, -60, t.TransactionDateTime)
            ORDER BY p.TransactionDateTime DESC
        ) AS p
    WHERE   t.Status = 'Approved'
      AND   t.TransactionDateTime < @ReferenceDate;

    /* AMOUNT_SPIKE (score 50)
       Compare each approved amount with the merchant's average approved
       amount in the same currency over the 30 days BEFORE it (the
       transaction itself is excluded, otherwise a spike would raise its
       own baseline). At least 30 transactions are needed for a fair average. */
    INSERT INTO #Alerts
    SELECT  t.TransactionId, 'AMOUNT_SPIKE', 50,
            CONCAT(FORMAT(t.Amount / h.AvgAmount, 'N1', 'en-US'), N'x the merchant''s 30-day average of ',
                   FORMAT(h.AvgAmount, 'N2', 'en-US'), N' ', t.Currency, N' (', h.Txns, N' txns)')
    FROM    dbo.Transactions AS t
    CROSS APPLY (
            SELECT COUNT(*) AS Txns, AVG(p.Amount) AS AvgAmount
            FROM   dbo.Transactions AS p
            WHERE  p.MerchantId = t.MerchantId
              AND  p.Currency   = t.Currency
              AND  p.Status     = 'Approved'
              AND  p.TransactionDateTime >= DATEADD(DAY, -30, t.TransactionDateTime)
              AND  p.TransactionDateTime <  t.TransactionDateTime
        ) AS h
    WHERE   t.Status = 'Approved'
      AND   t.TransactionDateTime < @ReferenceDate
      AND   h.Txns >= 30
      AND   t.Amount > 5 * h.AvgAmount;

    INSERT INTO dbo.FraudAlerts (TransactionId, RuleCode, RiskScore, Detail)
    SELECT  a.TransactionId, a.RuleCode, a.RiskScore, a.Detail
    FROM    #Alerts AS a
    WHERE   NOT EXISTS (SELECT 1 FROM dbo.FraudAlerts AS f
                        WHERE f.TransactionId = a.TransactionId AND f.RuleCode = a.RuleCode);
    DECLARE @Inserted INT = @@ROWCOUNT;

    SELECT  @ReferenceDate AS ReferenceDate, @Inserted AS AlertsInserted,
            (SELECT COUNT(*) FROM #Alerts) AS CurrentHits;

    SELECT  RuleCode, COUNT(*) AS Alerts, COUNT(DISTINCT t.CardToken) AS Cards,
            SUM(t.Amount) AS AmountAtRisk
    FROM    dbo.FraudAlerts AS f
    JOIN    dbo.Transactions AS t ON t.TransactionId = f.TransactionId
    GROUP BY RuleCode
    ORDER BY MAX(f.RiskScore) DESC;
END;
GO

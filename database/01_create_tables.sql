/* =====================================================================
   PayFlow Recon - Phase 1: Database & Tables
   Run order: 01_create_tables.sql -> 02_seed_data.sql (phase 2)
              -> 03_recon_engine.sql / 04_fraud_rules.sql (phase 3)

   Two worlds meet in this database:
     * OUR side   : Merchants, Transactions   (what our POS / virtual POS recorded)
     * BANK side  : BankSettlements           (the bank's end-of-day file)
     * RESULT side: ReconciliationLogs, FraudAlerts (what the engine found)
   The bank side is EXTERNAL data, so it is deliberately loosely coupled
   (no foreign keys into our tables). See comments on BankSettlements.
   ===================================================================== */

IF DB_ID('PayFlowReconDB') IS NULL
    CREATE DATABASE PayFlowReconDB;
GO

USE PayFlowReconDB;
GO

-- SSMS turns these on by default, but sqlcmd does not. A PERSISTED computed
-- column (ReconciliationLogs.DifferenceAmount) requires both to be ON.
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

-- Drop in reverse FK order so the script can be re-run safely.
-- (ReconciliationAudit is created by 06_app_objects.sql but references ReconciliationLogs.)
DROP TABLE IF EXISTS dbo.ReconciliationAudit;
DROP TABLE IF EXISTS dbo.FraudAlerts;
DROP TABLE IF EXISTS dbo.ReconciliationLogs;
DROP TABLE IF EXISTS dbo.BankSettlements;
DROP TABLE IF EXISTS dbo.Transactions;
DROP TABLE IF EXISTS dbo.Merchants;
GO

/* ---------------------------------------------------------------------
   Merchants: the businesses that accept card payments through us.
   CommissionRate is the contractual Merchant Service Charge the bank
   deducts, e.g. 0.0179 = 1.79 %. DECIMAL(6,4) keeps 4 decimals exactly
   (never FLOAT for money or rates: FLOAT cannot store 0.0179 exactly).
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Merchants (
    MerchantId          INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_Merchants PRIMARY KEY,
    MerchantCode        VARCHAR(20)       NOT NULL CONSTRAINT UQ_Merchants_Code UNIQUE,
    MerchantName        NVARCHAR(150)     NOT NULL,
    Sector              NVARCHAR(50)      NOT NULL,          -- e.g. Retail, Electronics, Travel
    City                NVARCHAR(50)      NOT NULL,          -- where the physical POS terminals are
    CommissionRate      DECIMAL(6,4)      NOT NULL
        CONSTRAINT CK_Merchants_CommissionRate CHECK (CommissionRate >= 0 AND CommissionRate < 0.10),
    SettlementDelayDays TINYINT           NOT NULL
        CONSTRAINT DF_Merchants_SettlementDelay DEFAULT (1)  -- T+1: settled the next day
        CONSTRAINT CK_Merchants_SettlementDelay CHECK (SettlementDelayDays BETWEEN 0 AND 30),
    IsActive            BIT               NOT NULL CONSTRAINT DF_Merchants_IsActive DEFAULT (1),
    CreatedDate         DATE              NOT NULL
);

/* ---------------------------------------------------------------------
   Transactions: every authorisation attempt our system recorded.

   Card data (PCI DSS): we NEVER store the full card number (PAN).
     CardBin   = first 6 digits (identifies the issuing bank / card type)
     CardLast4 = last 4 digits (what a human sees on a receipt)
     CardToken = an irreversible hash that identifies "the same card"
                 without revealing it. BIN + last4 is NOT unique enough
                 for fraud rules (thousands of cards share them), so the
                 rules group by CardToken instead.

   TransactionRef is the reference our system sends to the bank. It is
   the MATCHING KEY for reconciliation, so it must be unique here.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.Transactions (
    TransactionId       BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_Transactions PRIMARY KEY,
    TransactionRef      VARCHAR(30)       NOT NULL CONSTRAINT UQ_Transactions_Ref UNIQUE,
    MerchantId          INT               NOT NULL
        CONSTRAINT FK_Transactions_Merchants REFERENCES dbo.Merchants(MerchantId),
    TransactionDateTime DATETIME2(0)      NOT NULL,          -- second precision is enough
    Amount              DECIMAL(18,2)     NOT NULL
        CONSTRAINT CK_Transactions_Amount CHECK (Amount > 0),
    Currency            CHAR(3)           NOT NULL
        CONSTRAINT CK_Transactions_Currency CHECK (Currency IN ('TRY', 'USD', 'EUR')),
    Channel             VARCHAR(10)       NOT NULL
        CONSTRAINT CK_Transactions_Channel CHECK (Channel IN ('POS', 'VirtualPOS')),
    CardBin             CHAR(6)           NOT NULL
        CONSTRAINT CK_Transactions_CardBin   CHECK (CardBin   NOT LIKE '%[^0-9]%'),
    CardLast4           CHAR(4)           NOT NULL
        CONSTRAINT CK_Transactions_CardLast4 CHECK (CardLast4 NOT LIKE '%[^0-9]%'),
    CardToken           CHAR(64)          NOT NULL,          -- SHA-256 hex of a synthetic card id
    City                NVARCHAR(50)      NOT NULL,          -- POS: terminal city; VirtualPOS: IP geolocation
    IpAddress           VARCHAR(45)       NULL,              -- 45 chars fits IPv6
    Status              VARCHAR(10)       NOT NULL
        CONSTRAINT CK_Transactions_Status CHECK (Status IN ('Approved', 'Declined')),
    -- Business consistency: an online payment always has an IP; a card-present one has none.
    CONSTRAINT CK_Transactions_IpByChannel CHECK (
        (Channel = 'VirtualPOS' AND IpAddress IS NOT NULL) OR
        (Channel = 'POS'        AND IpAddress IS NULL)
    )
);

-- Fraud rules look at "the same card within N minutes", so this index
-- lets SQL Server seek by card and scan a short time range.
CREATE INDEX IX_Transactions_Card_Time
    ON dbo.Transactions (CardToken, TransactionDateTime)
    INCLUDE (Amount, City, MerchantId, Status);

-- Daily reconciliation and merchant averages filter by merchant + date.
CREATE INDEX IX_Transactions_Merchant_Time
    ON dbo.Transactions (MerchantId, TransactionDateTime)
    INCLUDE (Amount, Currency, Status);

/* ---------------------------------------------------------------------
   BankSettlements: one row per line of the bank's end-of-day file.

   Why no foreign keys to Merchants / Transactions?
     This is data we RECEIVE, not data we own. A bank line may point to a
     transaction we never recorded (MISSING_IN_SYSTEM) - an FK would
     reject exactly the rows we most need to see. So the bank's own
     identifiers are stored as-is and matched by the engine.

   Why is TransactionRef NOT unique here?
     If the bank settles the same transaction twice, the file contains
     the same reference twice. A UNIQUE constraint would make the load
     fail and hide a DUPLICATE_SETTLEMENT. BankReference (the bank's own
     line id) is the unique key instead.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.BankSettlements (
    SettlementId        BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_BankSettlements PRIMARY KEY,
    SettlementFileDate  DATE              NOT NULL,          -- which end-of-day file the line came in
    BankReference       VARCHAR(30)       NOT NULL CONSTRAINT UQ_BankSettlements_BankRef UNIQUE,
    TransactionRef      VARCHAR(30)       NOT NULL,          -- matching key (see header)
    MerchantCode        VARCHAR(20)       NOT NULL,
    TransactionDate     DATE              NOT NULL,          -- bank only reports the day, not the time
    GrossAmount         DECIMAL(18,2)     NOT NULL CONSTRAINT CK_BankSettlements_Gross      CHECK (GrossAmount > 0),
    CommissionAmount    DECIMAL(18,2)     NOT NULL CONSTRAINT CK_BankSettlements_Commission CHECK (CommissionAmount >= 0),
    NetAmount           DECIMAL(18,2)     NOT NULL,
    Currency            CHAR(3)           NOT NULL,          -- no CHECK: external file, validated by the engine
    ValueDate           DATE              NOT NULL,          -- valör: the day the money reaches the merchant
    LoadedAt            DATETIME2(0)      NOT NULL CONSTRAINT DF_BankSettlements_LoadedAt DEFAULT (SYSDATETIME()),
    -- These two ARE enforced: a file that breaks its own arithmetic is corrupt, not a recon case.
    CONSTRAINT CK_BankSettlements_NetMath   CHECK (NetAmount = GrossAmount - CommissionAmount),
    CONSTRAINT CK_BankSettlements_ValueDate CHECK (ValueDate >= TransactionDate)
);

CREATE INDEX IX_BankSettlements_TransactionRef
    ON dbo.BankSettlements (TransactionRef)
    INCLUDE (GrossAmount, CommissionAmount, Currency, SettlementFileDate);

CREATE INDEX IX_BankSettlements_FileDate
    ON dbo.BankSettlements (SettlementFileDate);

/* ---------------------------------------------------------------------
   ReconciliationLogs: one row per finding of the reconciliation engine,
   plus the operations team's work on it (Exception Management, phase 4).

   A row may refer to our transaction, the bank line, or both:
     MATCHED / AMOUNT_MISMATCH  -> both
     MISSING_IN_BANK            -> TransactionId only
     MISSING_IN_SYSTEM          -> SettlementId only
     DUPLICATE_SETTLEMENT       -> both (the extra bank line + the original txn)
     DUPLICATE_CHARGE           -> TransactionId only (the second charge)
   The CHECK below enforces exactly this, so a bug in the engine cannot
   write an impossible row.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.ReconciliationLogs (
    ReconLogId          BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_ReconciliationLogs PRIMARY KEY,
    ReconDate           DATE              NOT NULL,          -- business day being reconciled
    TransactionId       BIGINT            NULL
        CONSTRAINT FK_ReconLogs_Transactions REFERENCES dbo.Transactions(TransactionId),
    SettlementId        BIGINT            NULL
        CONSTRAINT FK_ReconLogs_BankSettlements REFERENCES dbo.BankSettlements(SettlementId),
    MatchStatus         VARCHAR(25)       NOT NULL
        CONSTRAINT CK_ReconLogs_MatchStatus CHECK (MatchStatus IN (
            'MATCHED', 'AMOUNT_MISMATCH', 'MISSING_IN_BANK', 'MISSING_IN_SYSTEM',
            'DUPLICATE_SETTLEMENT', 'DUPLICATE_CHARGE')),
    ExpectedAmount      DECIMAL(18,2)     NULL,              -- what we expected (our side)
    ActualAmount        DECIMAL(18,2)     NULL,              -- what the bank reported
    DifferenceAmount    AS (ISNULL(ActualAmount, 0) - ISNULL(ExpectedAmount, 0)) PERSISTED,
    Detail              NVARCHAR(400)     NULL,              -- e.g. 'Commission 1.99% applied, contract 1.79%'

    -- Exception management. MATCHED rows are born 'Resolved' by the engine.
    ResolutionStatus    VARCHAR(15)       NOT NULL CONSTRAINT DF_ReconLogs_Resolution DEFAULT ('Open')
        CONSTRAINT CK_ReconLogs_Resolution CHECK (ResolutionStatus IN ('Open', 'Investigating', 'Resolved', 'WrittenOff')),
    ResolutionNote      NVARCHAR(500)     NULL,
    ResolvedBy          NVARCHAR(100)     NULL,
    ResolvedAt          DATETIME2(0)      NULL,
    CreatedAt           DATETIME2(0)      NOT NULL CONSTRAINT DF_ReconLogs_CreatedAt DEFAULT (SYSDATETIME()),

    CONSTRAINT CK_ReconLogs_Sides CHECK (
        (MatchStatus IN ('MATCHED', 'AMOUNT_MISMATCH', 'DUPLICATE_SETTLEMENT')
            AND TransactionId IS NOT NULL AND SettlementId IS NOT NULL) OR
        (MatchStatus IN ('MISSING_IN_BANK', 'DUPLICATE_CHARGE')
            AND TransactionId IS NOT NULL AND SettlementId IS NULL) OR
        (MatchStatus = 'MISSING_IN_SYSTEM'
            AND TransactionId IS NULL AND SettlementId IS NOT NULL)
    ),
    -- Audit: a closed exception must say when it was closed and by whom.
    CONSTRAINT CK_ReconLogs_ClosedHasAudit CHECK (
        ResolutionStatus IN ('Open', 'Investigating')
        OR (ResolvedAt IS NOT NULL AND ResolvedBy IS NOT NULL)
    )
);

-- The Exception Management screen lists open items by day.
CREATE INDEX IX_ReconLogs_Date_Status
    ON dbo.ReconciliationLogs (ReconDate, MatchStatus, ResolutionStatus);

/* ---------------------------------------------------------------------
   FraudAlerts: one row per (transaction, rule) hit.
   The UNIQUE constraint makes the rules idempotent: running the fraud
   job twice cannot create the same alert twice.
   --------------------------------------------------------------------- */
CREATE TABLE dbo.FraudAlerts (
    AlertId             BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_FraudAlerts PRIMARY KEY,
    TransactionId       BIGINT            NOT NULL
        CONSTRAINT FK_FraudAlerts_Transactions REFERENCES dbo.Transactions(TransactionId),
    RuleCode            VARCHAR(30)       NOT NULL
        CONSTRAINT CK_FraudAlerts_RuleCode CHECK (RuleCode IN ('CARD_TESTING', 'IMPOSSIBLE_TRAVEL', 'AMOUNT_SPIKE')),
    RiskScore           TINYINT           NOT NULL
        CONSTRAINT CK_FraudAlerts_RiskScore CHECK (RiskScore BETWEEN 0 AND 100),
    Detail              NVARCHAR(400)     NULL,
    AlertStatus         VARCHAR(15)       NOT NULL CONSTRAINT DF_FraudAlerts_Status DEFAULT ('Open')
        CONSTRAINT CK_FraudAlerts_Status CHECK (AlertStatus IN ('Open', 'Confirmed', 'FalsePositive')),
    CreatedAt           DATETIME2(0)      NOT NULL CONSTRAINT DF_FraudAlerts_CreatedAt DEFAULT (SYSDATETIME()),

    -- Analyst review. A decision is final, so the decision itself is the audit record.
    ReviewNote          NVARCHAR(500)     NULL,
    ReviewedBy          NVARCHAR(100)     NULL,
    ReviewedAt          DATETIME2(0)      NULL,

    CONSTRAINT UQ_FraudAlerts_Txn_Rule UNIQUE (TransactionId, RuleCode),
    -- A Confirmed / FalsePositive decision must say who decided, when and why.
    CONSTRAINT CK_FraudAlerts_ReviewedHasAudit CHECK (
        AlertStatus = 'Open'
        OR (ReviewedBy IS NOT NULL AND ReviewedAt IS NOT NULL AND ReviewNote IS NOT NULL)
    )
);
GO

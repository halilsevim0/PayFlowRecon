# Functional Requirements Document — PayFlow Recon

| | |
|---|---|
| **Product** | PayFlow Recon — Payment Reconciliation & Fraud Detection Engine |
| **Client (fictional)** | PayFlow Ödeme Hizmetleri A.Ş. (payment service provider for ~200 merchants) |
| **Version** | 1.0 |
| **Status** | Implemented (v1 scope): engine, tests, dashboard and exception management |
| **Related** | [README](../README.md) · [`database/01_create_tables.sql`](../database/01_create_tables.sql) |

---

## 1. Purpose

PayFlow processes card payments for its merchants through physical POS terminals and a virtual POS (online checkout). Every day the acquiring bank sends an end-of-day **settlement file** listing the transactions it paid out, the commission it deducted and the value date of each payment.

Today the operations team compares PayFlow's own transaction records with that file in Excel. The comparison takes hours, misses differences that are only a few kuruş per line, and keeps no record of who resolved what. Finance cannot answer simple questions such as *"Did the bank pay us for everything we processed yesterday, at the contracted commission?"*

PayFlow Recon must:

1. **Reconcile** every approved transaction against the bank file and classify each difference.
2. **Detect suspicious transactions** using explainable rules.
3. Give operations a screen to **work through exceptions** and close them with an audit trail.

## 2. Scope

### In scope (v1)
- Daily, rule-based reconciliation of `Transactions` against `BankSettlements` (§5).
- Rule-based fraud detection on transactions (§6).
- End-of-day dashboard and Exception Management screen (Phase 4).
- Synthetic data of about 50,000 transactions with deliberately planted differences and fraud patterns (Phase 2).

### Out of scope (v1)
- Refunds, chargebacks, partial captures and reversals. Every transaction is a single sale.
- Currency conversion. Amounts are compared in their own currency, and totals are reported per currency.
- Real card data. Only BIN, last 4 digits and a one-way token are stored (§4.3).
- Statistical / ML anomaly detection (Z-score, Isolation Forest). Optional, after v1.
- Authentication and role-based access control.

## 3. Stakeholders & Users

| Stakeholder | Interest | Primary use |
|---|---|---|
| Operations / Reconciliation team | Clear the daily differences quickly | Exception Management screen |
| Finance / Treasury | Cash actually received vs. expected; commission overcharges | End-of-day dashboard, mismatch totals |
| Risk / Fraud team | Stop card testing and stolen-card use early | Fraud alert list, sorted by risk score |
| Merchant relations | Explaining missing or short payouts to merchants | Per-merchant reconciliation status |
| Internal audit | Who closed which exception, when and why | Resolution fields on `ReconciliationLogs` |

## 4. Data Requirements

### 4.1 Entities

| Entity | Owner | Grain | Purpose |
|---|---|---|---|
| `Merchants` | PayFlow | One row per merchant | Contract terms: `CommissionRate`, `SettlementDelayDays` (T+n) |
| `Transactions` | PayFlow | One row per authorisation attempt | Our record of what was charged. `TransactionRef` is the matching key |
| `BankSettlements` | Bank (external) | One row per line of the end-of-day file | What the bank says it paid: gross, commission, net, value date |
| `ReconciliationLogs` | Engine + Ops | One row per reconciliation finding | Match result and its resolution (audit) |
| `FraudAlerts` | Engine + Risk | One row per (transaction, rule) hit | Rule, risk score, review status |

### 4.2 Design decisions

| Decision | Reason |
|---|---|
| `BankSettlements` has **no foreign keys** to our tables | It is external data. A bank line for a transaction we never recorded is a finding (`MISSING_IN_SYSTEM`), not something to reject on load. |
| `BankSettlements.TransactionRef` is **not unique** | The bank can settle the same transaction twice. A unique key would make the file fail to load and hide the duplicate. The bank's own `BankReference` is unique instead. |
| Money is `DECIMAL(18,2)`, rates `DECIMAL(6,4)` | Exact arithmetic. `FLOAT` cannot store values such as 0.0179 exactly, and reconciliation compares to the kuruş. |
| `DifferenceAmount` is a **persisted computed column** | Always `ActualAmount − ExpectedAmount`. It cannot drift from its inputs, and it can be indexed and summed. |
| `CommissionRate` is stored on `Merchants`, not per transaction | v1 assumption: contract rates do not change inside the 30-day data window. If rates changed, a rate history table (or a rate snapshot on each transaction, like `UnitCostAtSale` in CorpPulse) would be needed. |

### 4.3 Card data (PCI DSS principle)

The full card number (PAN) is **never** stored or generated. Each transaction carries:

- `CardBin`: the first 6 digits, which identify the issuer and card type.
- `CardLast4`: the last 4 digits, which is what appears on receipts.
- `CardToken`: a SHA-256 hash of a synthetic card identifier. Fraud rules need to recognise "the same card", and BIN + last 4 cannot do that because thousands of cards share each combination. The token identifies the card without revealing its number.

### 4.4 Integrity rules enforced by the database

| Rule | Constraint |
|---|---|
| Amounts are positive; commission is not negative | `CK_Transactions_Amount`, `CK_BankSettlements_Gross`, `CK_BankSettlements_Commission` |
| Bank line arithmetic holds: Net = Gross − Commission | `CK_BankSettlements_NetMath` |
| Value date is not before the transaction date | `CK_BankSettlements_ValueDate` |
| Virtual POS transactions have an IP address; physical POS transactions do not | `CK_Transactions_IpByChannel` |
| BIN and last 4 digits are numeric | `CK_Transactions_CardBin`, `CK_Transactions_CardLast4` |
| A reconciliation row references the side(s) its status implies (see §5.2) | `CK_ReconLogs_Sides` |
| A Resolved or WrittenOff exception records who closed it and when | `CK_ReconLogs_ClosedHasAudit` |
| The same rule cannot raise the same alert twice for a transaction | `UQ_FraudAlerts_Txn_Rule` |

A file line that breaks its own arithmetic is treated as a corrupt file and rejected on load. A file line that disagrees with *our* records is a reconciliation finding and is accepted.

## 5. Reconciliation Rules

### 5.1 Definitions

- **Reference date:** fixed at `'2026-12-01'` in all queries, so results are reproducible.
- **Matching key:** `Transactions.TransactionRef = BankSettlements.TransactionRef`.
- **Expected commission:** `ROUND(Amount × Merchants.CommissionRate, 2)`.
- **Tolerance:** 0.01 in the transaction's currency. Differences within this tolerance count as rounding, not mismatches.
- **Bank files available:** files dated up to the day before the reference date (`'2026-11-30'`). Today's file has not arrived yet.
- **Settlement window:** a transaction made on day D is expected in a bank file dated no later than D + `SettlementDelayDays` + 1 grace day. The window is **closed** when that date is before the reference date (`D + SettlementDelayDays + 1 < '2026-12-01'`).
- Only transactions with `Status = 'Approved'` are expected in the bank file. Declined transactions move no money.

### 5.2 Match statuses

R1–R5 compare our records with the bank file, in the order below. Each bank line receives exactly one of these statuses, and so does each approved transaction whose window is closed. A transaction whose reference was settled twice therefore has two rows: the result for its first line and a `DUPLICATE_SETTLEMENT` for the extra one.

R6 is a separate, cardholder-side check on our own data. It runs independently of R1–R5, so a duplicate charge that the bank settled correctly has both a `MATCHED` row and a `DUPLICATE_CHARGE` row.

| # | Status | Condition | Sides | Business meaning |
|---|---|---|---|---|
| R1 | `DUPLICATE_SETTLEMENT` | The same `TransactionRef` appears on more than one bank line. The earliest line (lowest `SettlementId`) is reconciled normally; every further line gets this status. | Txn + bank line | The bank paid twice. PayFlow owes the excess back. |
| R2 | `MATCHED` | Reference found; currency equal; \|GrossAmount − Amount\| ≤ 0.01; \|CommissionAmount − expected commission\| ≤ 0.01 | Txn + bank line | Clean. Created as `Resolved` by the engine. |
| R3 | `AMOUNT_MISMATCH` | Reference found, but the gross amount, the commission or the currency differs beyond tolerance. `Detail` states which one, e.g. *"Commission 1.99% applied, contract 1.79%"*. | Txn + bank line | Short payment or commission overcharge. Raise it with the bank. |
| R4 | `MISSING_IN_BANK` | Approved transaction, settlement window has passed, no bank line with its reference | Txn only | We charged the cardholder but the merchant was not paid. Highest cash impact. |
| R5 | `MISSING_IN_SYSTEM` | Bank line whose reference does not exist in `Transactions`, or exists only as `Declined`. `Detail` says which. | Bank line only | Money moved for something we did not record. Possible integration fault or fraud. |
| R6 | `DUPLICATE_CHARGE` | Same `CardToken`, same merchant, same amount, both Approved, within **120 seconds**, with different references. The later transaction gets the status. | Txn only | Cardholder charged twice, typically a double-click or a terminal retry. Refund the customer. |

Approved transactions still **inside** the settlement window are *pending*, not exceptions. They get no log row until the window closes. This keeps normal timing differences (T+1) out of the exception queue.

### 5.3 Amount fields per status

| Status | `ExpectedAmount` | `ActualAmount` |
|---|---|---|
| `MATCHED`, `AMOUNT_MISMATCH` | Expected net (Amount − expected commission) | Bank `NetAmount` |
| `DUPLICATE_SETTLEMENT` | 0 | Bank `NetAmount` of the extra line |
| `MISSING_IN_BANK` | Expected net | NULL (treated as 0) |
| `MISSING_IN_SYSTEM` | NULL (treated as 0) | Bank `NetAmount` |
| `DUPLICATE_CHARGE` | 0 | Amount of the second charge |

Comparing on **net** means `DifferenceAmount` always equals the cash effect on the merchant's payout. A negative value means the merchant received less than expected.

### 5.4 Exception lifecycle

```
Open ──► Investigating ──► Resolved
  │             │
  └─────────────┴──────► WrittenOff   (accepted as a loss, e.g. amount below the cost of chasing it)
```

- Every status except `MATCHED` is created as `Open`.
- Moving to `Resolved` or `WrittenOff` requires `ResolutionNote`, `ResolvedBy` and `ResolvedAt`. The database enforces `ResolvedBy` and `ResolvedAt`; the application enforces `ResolutionNote`.
- Re-running reconciliation for a day must not duplicate rows or overwrite work already done. The engine replaces only that day's `Open` rows it created and leaves rows that operations have touched.

## 6. Fraud Rules

Each rule is a separate, explainable SQL query. A transaction can trigger several rules; the dashboard shows its **highest** score.

| Code | Rule | Threshold (v1) | Score | Why it matters |
|---|---|---|---|---|
| `CARD_TESTING` | A *qualifying attempt* is any attempt (Approved or Declined) in TRY with Amount < **10** made between **00:00 and 05:59**. An attempt is flagged when it is at least the **3rd** qualifying attempt on the same `CardToken` within the **30 minutes** up to and including it. | as stated | 80 | Fraudsters test stolen card numbers with tiny night-time charges before a large purchase. Flagging from the 3rd attempt is how a real-time rule would fire. |
| `IMPOSSIBLE_TRAVEL` | An Approved transaction is flagged when the same `CardToken` had an Approved transaction in a **different city** less than **60 minutes** earlier. The later transaction gets the alert. | as stated | 70 | A physical card cannot be in Istanbul and Izmir within the hour. The card is cloned or the details are stolen. |
| `AMOUNT_SPIKE` | Approved amount > **5 ×** the merchant's average Approved amount in the same currency over the 30 days before it (the transaction itself excluded), when that average is based on at least **30** transactions | as stated | 50 | Unusually large tickets are where stolen cards are monetised. The minimum sample avoids false alarms for new merchants. |

Thresholds are fixed in v1 and are documented here so that every alert can be explained to a merchant or an auditor. Making them configurable, and replacing `AMOUNT_SPIKE` with a Z-score, are post-v1 options.

## 7. Synthetic Data Plan (Phase 2)

`scripts/generate_data.py` (standard library only, seed 2026) writes `database/02_seed_data.sql`: 200 merchants, 49,541 transactions (1–30 November 2026) and 46,185 bank lines. The SQL file is generated, so it is not committed. Run the script to recreate it.

Every planted case is recorded in **`qa.PlantedCases`**, the answer key. It lives in a separate `qa` schema so test data never mixes with business tables. Its `ExpectedResult` column holds the `MatchStatus` or `RuleCode` the engine must produce.

| Planted case | Expected result | Count |
|---|---|---:|
| `COMMISSION_OVERCHARGE`: from the 15 Nov file onward the bank applies 1.99% to merchant M0080 instead of the contracted 1.79% | `AMOUNT_MISMATCH` | 935 |
| `GROSS_SHORT`: bank gross lower than our amount | `AMOUNT_MISMATCH` | 15 |
| `CURRENCY_MISMATCH`: EUR transaction reported as TRY | `AMOUNT_MISMATCH` | 3 |
| `MISSING_IN_BANK`: approved, window closed, no bank line | `MISSING_IN_BANK` | 25 |
| `UNKNOWN_REFERENCE`: bank line with a reference we never issued | `MISSING_IN_SYSTEM` | 8 |
| `DECLINED_BUT_SETTLED`: bank paid a transaction we declined | `MISSING_IN_SYSTEM` | 2 |
| `DUPLICATE_SETTLEMENT`: line repeated in a later file | `DUPLICATE_SETTLEMENT` | 10 |
| `DUPLICATE_CHARGE`: same charge repeated 5–90 s later | `DUPLICATE_CHARGE` | 12 |
| `CARD_TESTING`: 4 stolen cards, night bursts of 4–6 micro attempts (3rd attempt onward) | `CARD_TESTING` | 15 |
| `IMPOSSIBLE_TRAVEL`: second purchase in another city 15–50 min later | `IMPOSSIBLE_TRAVEL` | 6 |
| `AMOUNT_SPIKE`: 9–12 × the typical ticket at the 8 busiest merchants | `AMOUNT_SPIKE` | 8 |
| `LATE_WITHIN_GRACE` (negative test): line arrived one day late, inside the grace day | `MATCHED` | 20 |
| `PENDING_SETTLEMENT` (negative test): window still open on the reference date | `NO_LOG_ROW` | 1,767 |

The normal data is built so that no rule fires by accident: normal amounts are at least 20, normal cards only transact in their home city, and normal amounts are capped at 3 × the merchant's typical ticket. The script then re-implements the fraud rules and R6 in Python and stops with an error if any of them fires on a transaction that was not planted.

Phase 3 is tested by comparing the engine's output with `qa.PlantedCases`: every exception the engine raises must appear in the key, and every key row must be found.

## 8. Outputs (Phase 4)

- **End-of-day dashboard:** match rate (% of approved transactions `MATCHED`), open exceptions by status, net difference amount per currency, top merchants by exception value, fraud alerts by rule.
- **Exception Management:** filterable list of open items. Each row can be moved to Investigating / Resolved / WrittenOff with a mandatory note.

### 8.1 Implementation (Phase 4)

`PayFlowReconWeb` (ASP.NET Core MVC, .NET 8, EF Core 8, database-first) reads the reporting views in `database/06_app_objects.sql`. Its only writes are status changes.

| Requirement | How it is met |
|---|---|
| Match rate | Total `MATCHED` ÷ total judged (`MATCHED` + `AMOUNT_MISMATCH` + `MISSING_IN_BANK`), from `vw_DailyReconSummary`. It is not an average of the daily rates, which would give every day the same weight regardless of volume. |
| Cash impact | Each exception type shows both the net and the **absolute** difference. In a plain sum, over- and under-payments would cancel out. |
| Pending vs exception | The dashboard shows transactions still inside their window as "awaiting settlement", separately from exceptions (AC2). |
| Run the engine | A dashboard button runs both procedures with a parameterised `EXEC`. |
| Lifecycle rules (§5.4) | All in `Services/ExceptionWorkflow.cs`: allowed transitions, required analyst name and a note of at least 10 characters. Closed items are final. |
| Audit trail | New table `dbo.ReconciliationAudit` records one row per change (old → new status, note, who, when). It is written in the same transaction as the status change. |
| Concurrent edits | Compare-and-set: the `UPDATE` repeats the status the analyst saw. If someone changed the item meanwhile, nothing is saved. |
| Bulk change | All items matching the current filter can be moved at once, e.g. one merchant's commission errors after a single claim to the bank. The analyst confirms the count, and the change is refused if the count has changed since. |
| Fraud review | `/Fraud`: a queue with tabs per status and a rule filter. The detail screen shows the card's full transaction history. Decisions are `Open → Confirmed \| FalsePositive` and are final. `ReviewNote`, `ReviewedBy` and `ReviewedAt` on `FraudAlerts` are enforced by `CK_FraudAlerts_ReviewedHasAudit`. One decision can cover all open alerts on the card, with the same confirmed-count and compare-and-set protection. Re-running the fraud rules never changes a decision (tested in `05_engine_tests.sql`). |

Verified in the browser on the seed data:
- A bulk move of M0080's 935 items to Investigating.
- A single item through Open → Investigating → Resolved, with its audit trail shown.
- Three changes refused: a note that was too short, an illegal Open → Resolved move, and a save from a stale form.
- A re-run from the dashboard that kept all analyst work.
- Fraud review:
  - All 4 alerts on a card-testing card confirmed with one decision.
  - One impossible-travel alert marked as a false positive.
  - Two decisions refused: an invalid decision value, and a repeat from a stale form.

## 9. Acceptance Criteria

| # | Criterion |
|---|---|
| AC1 | Every planted case in §7 is detected with the expected status or rule, and the detected counts equal the planted counts. |
| AC2 | No transaction inside its settlement window appears as `MISSING_IN_BANK`. |
| AC3 | Running reconciliation twice for the same day creates no additional rows and does not change rows already in `Investigating`, `Resolved` or `WrittenOff`. |
| AC4 | For a day, the sum of `DifferenceAmount` over all statuses except `DUPLICATE_CHARGE` equals total bank net minus total expected net, per currency. (`DUPLICATE_CHARGE` is a cardholder-side amount, not a bank difference.) |
| AC5 | No table contains a full card number. |
| AC6 | An exception cannot be closed without a resolver and a timestamp (enforced by the database). |

### 9.1 Implementation and test results (Phase 3)

| Script | Contents |
|---|---|
| `database/03_recon_engine.sql` | `dbo.usp_RunReconciliation @ReferenceDate`: R1–R6 as set-based inserts into a findings table, then synced into `ReconciliationLogs`. It deletes stale rows that are still `Open` and inserts new findings; rows an analyst has touched are never changed. |
| `database/04_fraud_rules.sql` | `dbo.usp_RunFraudRules @ReferenceDate`: the three rules in §6. It inserts only alerts that do not exist yet. |
| `database/05_engine_tests.sql` | Clears the result tables, runs both procedures, and checks AC1–AC4 against `qa.PlantedCases` using `EXCEPT` in both directions. It also checks that every bank line has exactly one result. It raises an error if any test fails. |

Result on the seed data (reference date 2026-12-01): **all tests pass.**
- 1,010 of 1,010 planted reconciliation exceptions found, with no unplanted ones.
- 29 of 29 planted fraud alerts found, with no unplanted ones.
- None of the 1,767 pending transactions was flagged.
- A re-run adds no rows and keeps an `Investigating` row unchanged.
- The differences reconcile to the source tables in both TRY and EUR.

The full run takes under 20 seconds on SQL Server Express.

AC5 holds by design: the schema has no column that can hold a full card number. AC6 is enforced by `CK_ReconLogs_ClosedHasAudit` and was tested in Phase 1.

## 10. Open Questions

1. Should `AMOUNT_MISMATCH` within a small absolute amount (e.g. < 1 TRY) be auto-written-off? Not in v1; every item is reviewed.
2. Should a `DUPLICATE_CHARGE` also raise a fraud alert? v1 treats it as an operational error, not fraud.
3. How long should a `MISSING_IN_BANK` stay `Open` before escalation? To be defined with Finance.

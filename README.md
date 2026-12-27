# PayFlow Recon — Payment Reconciliation & Fraud Detection

PayFlow Recon compares a payment company's own card-transaction records with the bank's end-of-day settlement file. It classifies every difference, flags suspicious card activity with explainable rules, and gives the operations team a work queue to resolve each exception with a full audit trail.

> **Stack:** MS SQL Server · T-SQL stored procedures & views · ASP.NET Core MVC (.NET 8) · EF Core 8 · Chart.js · Power BI (DAX) · Python (synthetic data)
>
> **Docs:** [Functional Requirements (FRD)](docs/FRD.md) · [Power BI report](powerbi/PayFlowRecon.pbix)
>
> All data is synthetic. No real card numbers exist anywhere in the project.

![End-of-day dashboard: match rate, open exceptions by cash impact, daily match rate, merchants and fraud alerts](docs/screenshots/dashboard.png)

<details>
<summary><b>More screens</b>: exception queue, exception detail, fraud review</summary>

**Exception management.** Filterable queue with bulk status changes.
![Exception queue](docs/screenshots/exceptions.png)

**Exception detail.** Our record and the bank line side by side, the differing fields highlighted, with the audit trail.
![Exception detail](docs/screenshots/exception-detail.png)

**Fraud review.** The alert with the card's full activity: here a burst of tiny night-time attempts (card testing).
![Fraud detail](docs/screenshots/fraud-detail.png)
</details>

---

## 1. Business Problem

PayFlow Ödeme Hizmetleri A.Ş. (fictional) processes card payments for about 200 merchants. Every day the acquiring bank sends a settlement file that lists what it paid out, the commission it deducted and the value date of each payment. The operations team compared this file with PayFlow's records in Excel. The comparison took hours and missed small per-line differences, and nobody could later say who closed an item or why.

The questions the system answers:

| Question | Finding type | Who acts |
|---|---|---|
| Did the bank pay us for everything we processed, at the contracted commission? | Amount mismatch, missing in bank | Operations → claim from the bank |
| Did the bank pay anything we never processed, or pay something twice? | Missing in system, duplicate settlement | Operations → return / investigate |
| Was a cardholder charged twice? | Duplicate charge | Customer service → refund |
| Is a card being tested or used by a fraudster? | Card testing, impossible travel, amount spike | Risk team |

## 2. Architecture & Data Model

```mermaid
flowchart LR
    PY["generate_data.py<br/>(synthetic data + answer key)"] -->|02_seed_data.sql| DB[(PayFlowReconDB<br/>SQL Server)]
    DB --> R["usp_RunReconciliation<br/>rules R1–R6"]
    DB --> F["usp_RunFraudRules<br/>3 fraud rules"]
    R --> L[(ReconciliationLogs)]
    F --> A[(FraudAlerts)]
    L & A --> V["Reporting views<br/>vw_ReconExceptions, vw_DailyReconSummary, ..."]
    V --> WEB["ASP.NET Core MVC<br/>Dashboard + Exception management"]
    WEB -->|status changes| L
    WEB -->|every change| AU[(ReconciliationAudit)]
    T["05_engine_tests.sql"] -.compares with.-> QA[(qa.PlantedCases)]
```

| Table | Side | Purpose |
|---|---|---|
| `Merchants` | ours | Contract terms: commission rate, settlement delay (T+n) |
| `Transactions` | ours | Every authorisation: amount, currency, channel, BIN + last 4 + card token, city, IP |
| `BankSettlements` | bank (external) | Each line of the end-of-day file: gross, commission, net, value date |
| `ReconciliationLogs` | result | One row per finding, plus its resolution status |
| `ReconciliationAudit` | result | Every status change: who, when, from → to, note |
| `FraudAlerts` | result | One row per (transaction, rule) hit, with score |

Design decisions worth noting (details in [FRD §4.2](docs/FRD.md)):

- **No foreign keys from the bank file into our tables.** A bank line for a transaction we never recorded is a finding, not a load error.
- **`BankSettlements.TransactionRef` is not unique.** A duplicate settlement has to be loaded so that it can be detected.
- **Money is `DECIMAL`, never `FLOAT`.** Reconciliation compares amounts to the kuruş.
- **Card data:** BIN + last 4 for display, and a SHA-256 token to recognise "the same card" in fraud rules. The full card number is never generated or stored.
- **Business rules live in SQL.** CHECK constraints make impossible rows impossible, for example a `MATCHED` row without a bank line or a closed item without a resolver. The engine is set-based T-SQL. The web app reads views and only writes status changes.

## 3. Key Business Rules

### Reconciliation (`database/03_recon_engine.sql`)

| Rule | Status | Condition |
|---|---|---|
| R1 | `DUPLICATE_SETTLEMENT` | Second or later bank line for the same reference (`ROW_NUMBER() OVER (PARTITION BY TransactionRef ...)`) |
| R2 | `MATCHED` | Same reference, same currency, gross and commission both within 0.01 |
| R3 | `AMOUNT_MISMATCH` | Same reference, but gross, commission or currency differs |
| R4 | `MISSING_IN_BANK` | Approved, settlement window (T + delay + 1 grace day) closed, no bank line |
| R5 | `MISSING_IN_SYSTEM` | Bank line with no approved transaction behind it (unknown or declined) |
| R6 | `DUPLICATE_CHARGE` | Same card, merchant and amount charged again within 120 seconds |

Transactions still inside their settlement window are **pending**, not exceptions, so normal T+1 timing never floods the queue.

Re-running the engine is safe. It deletes stale findings that are still untouched and inserts new ones. It never changes an item an analyst has worked on.

### Fraud (`database/04_fraud_rules.sql`)

| Rule | Score | Condition |
|---|---|---|
| `CARD_TESTING` | 80 | 3rd or later attempt under 10 TRY between 00:00 and 05:59 on the same card within 30 minutes |
| `IMPOSSIBLE_TRAVEL` | 70 | Approved use in a different city less than 60 minutes after the previous one |
| `AMOUNT_SPIKE` | 50 | Amount > 5 × the merchant's 30-day average (at least 30 transactions in the baseline) |

### Exception workflow (`PayFlowReconWeb/Services/ExceptionWorkflow.cs`)

```
Open ──► Investigating ──► Resolved
  └──────────┴───────────► WrittenOff
```

### Fraud review (`PayFlowReconWeb/Services/FraudReview.cs`)

`Open ──► Confirmed | FalsePositive`. The decision is final and stored on the alert: who decided, when and why. A CHECK constraint makes a decision without these impossible. The detail screen shows the card's whole transaction history, because context usually decides an alert: a burst of tiny night-time attempts looks very different from a lone small charge. One decision can cover every open alert on the same card.

### Exception workflow, continued

Every change needs the analyst's name and a note. Each change writes an audit row in the same transaction. A compare-and-set update (`WHERE ResolutionStatus = <status the analyst saw>`) rejects changes from a stale browser tab. A bulk change works the same way, item by item: for example, it can close all of one merchant's commission errors after a single claim to the bank.

## 4. How the Engine Is Tested

The data generator **plants** every difference and fraud pattern and records it in `qa.PlantedCases`, an answer key with the result the engine must produce. `database/05_engine_tests.sql` runs the engine and compares its output with the key using `EXCEPT` in both directions:

- expected `EXCEPT` found → cases the engine **missed**
- found `EXCEPT` expected → alarms that were **never planted**

| Test | Result |
|---|---|
| Reconciliation exceptions match the answer key | 1,010 planted · 0 missed · 0 false positives |
| Fraud alerts match the answer key | 29 planted · 0 missed · 0 false positives |
| Pending transactions are not flagged | 1,767 pending · 0 flagged |
| Late lines inside the grace day are matched | 20 / 20 |
| Re-run is idempotent and keeps analysts' work (exceptions and fraud decisions) | pass |
| Log differences reconcile to the source tables (TRY, EUR) | pass |

The generator also re-implements the fraud rules in Python and refuses to write data in which a rule fires on anything that was not planted.

## 5. Key Findings (synthetic November 2026 data)

These figures were measured by the engine on the generated data set (49,541 transactions, 46,185 bank lines).

- **Match rate 97.88%** of 46,190 judged transactions. The daily rate falls from about 99.9% to about 96% from 14 November. That is the day the bank started applying **1.99% instead of the contracted 1.79%** to one merchant (M0080): 935 lines, **635.63 TRY** over-deducted. Each line is only 0.09–2.10 TRY, which is exactly the kind of difference a manual Excel check misses.
- **25 approved transactions never reached the bank file:** merchants are short **31,450.01 TRY**, the largest cash impact of any finding type.
- **Money the bank paid that PayFlow must return or explain:** **9,665.29 TRY** in duplicate settlements and **19,002.30 TRY** with no matching approved transaction (including two transactions PayFlow had declined).
- **12 cardholders were charged twice** (24,563.12 TRY to refund).
- **Fraud:** 4 cards hit by night-time card testing (15 alerts), 6 impossible-travel cases and 8 amount spikes. About **104,700 TRY** of approved transactions carry an open alert.

### Power BI report

![Power BI report: match rate by day, differences by merchant and type, fraud alerts by rule](docs/screenshots/powerbi.png)

[`powerbi/PayFlowRecon.pbix`](powerbi/PayFlowRecon.pbix) shows the November findings on one page, with a sector slicer. It opens without SQL Server and refreshes from the workbook in this repository ([`PayFlowRecon_PowerBI_Veri.xlsx`](powerbi/PayFlowRecon_PowerBI_Veri.xlsx)).

- **Two views of the same differences:** one merchant causes 935 of the 1,010 differences, but they are worth only 635.63 TRY. The 25 payments missing at the bank are worth 31,450.01 TRY. Counting items and adding up money give different priorities.
- **`Fark Tutari TL`** adds absolute differences in TRY, so that over- and underpayments don't cancel out. The three EUR differences are counted but not added.
- **Data:** the workbook was produced by applying the same rules in Python to the seed data. The number of findings per type and the amounts match the engine's results above.

## 6. How to Run

**Prerequisites:** SQL Server (Express is fine), .NET 8 runtime + SDK, Python 3.10+.

```powershell
# 1. Database and data (from the repository root)
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\01_create_tables.sql
python scripts\generate_data.py            # writes database\02_seed_data.sql (~16 MB)
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\02_seed_data.sql
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\03_recon_engine.sql
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\04_fraud_rules.sql
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\05_engine_tests.sql   # runs the engine + acceptance tests
sqlcmd -S .\SQLEXPRESS -E -C -b -f 65001 -i database\06_app_objects.sql

# 2. Web app
dotnet run --project PayFlowReconWeb --urls http://localhost:5090
```

If your SQL Server instance is not `.\SQLEXPRESS`, change `ConnectionStrings:DefaultConnection` in `PayFlowReconWeb/appsettings.json` and the `-S` argument above.

## 7. Project Structure

```
database/
  01_create_tables.sql     schema + integrity constraints
  02_seed_data.sql         generated (not committed)
  03_recon_engine.sql      usp_RunReconciliation (R1–R6)
  04_fraud_rules.sql       usp_RunFraudRules
  05_engine_tests.sql      acceptance tests against qa.PlantedCases
  06_app_objects.sql       audit table + reporting views for the web app
scripts/generate_data.py   synthetic data, planted cases, self-validation
PayFlowReconWeb/           ASP.NET Core MVC: dashboard, exception management, fraud review
powerbi/                   Power BI report and its data file
docs/FRD.md                functional requirements, rules, acceptance criteria
```

## 8. Limitations & Next Steps

- No authentication: the analyst types a name. A real deployment would use the signed-in user and roles, for example operations vs. risk.
- Confirmed fraud is recorded but not yet acted on automatically. A next step would be blocking the card token for new authorisations, or exporting confirmed cases for chargeback handling.
- Refunds, chargebacks and currency conversion are out of scope (FRD §2).
- Statistical anomaly detection (Z-score / Isolation Forest) could replace the fixed `AMOUNT_SPIKE` threshold.

"""
PayFlow Recon - synthetic data generator (Phase 2)

Output: ../database/02_seed_data.sql
  * 200 merchants, ~50,000 card transactions (1-30 Nov 2026)
  * the bank's end-of-day settlement lines for files dated up to 30 Nov 2026
  * qa.PlantedCases: the ANSWER KEY - every difference and fraud pattern that
    was deliberately planted, with the result the Phase 3 engine must produce

Why an answer key?
  A reconciliation engine is only trustworthy if we can prove it finds exactly
  what is there - no misses, no false alarms. Because we planted the cases, we
  know the right answer in advance. Phase 3 is tested by comparing the engine's
  output with qa.PlantedCases (FRD acceptance criterion AC1).

How "no false alarms" is guaranteed in the normal (non-planted) data:
  * CARD_TESTING      : normal amounts are never below 20, the rule needs < 10 TRY.
  * IMPOSSIBLE_TRAVEL : a normal card only ever transacts in its home city.
  * AMOUNT_SPIKE      : normal amounts are capped at 3x the merchant's typical
                        ticket, the rule needs > 5x the merchant's 30-day average.
  * DUPLICATE_CHARGE  : random amounts with kurus make an accidental repeat on
                        the same card + merchant within 2 minutes practically impossible.
  The validate() step at the end re-implements the rules in Python and stops
  with an error if any rule fires on something that was not planted.

Card data: no card numbers are generated. Each synthetic card has a BIN, last 4
digits and a SHA-256 token (FRD section 4.3).

Only the standard library is used. A fixed seed makes the output reproducible.
Run:  python generate_data.py
"""

import hashlib
import random
from bisect import bisect_left
from collections import Counter, defaultdict
from datetime import date, datetime, time, timedelta
from decimal import ROUND_HALF_UP, Decimal
from itertools import accumulate
from pathlib import Path

SEED = 2026
PERIOD_START = date(2026, 11, 1)
PERIOD_END = date(2026, 11, 30)
REFERENCE_DATE = date(2026, 12, 1)                 # fixed "today" used in every query
LAST_FILE_DATE = REFERENCE_DATE - timedelta(days=1)  # today's bank file has not arrived yet
GRACE_DAYS = 1

N_MERCHANTS = 200
N_CARDS = 12_000
N_NORMAL_TXNS = 49_500
DECLINE_RATE = 0.03

# Planted case counts (the answer key is built from what is actually planted)
N_MISSING_IN_BANK = 25
N_GROSS_SHORT = 15
N_CURRENCY_MISMATCH = 3
N_DUPLICATE_SETTLEMENT = 10
N_LATE_WITHIN_GRACE = 20
N_UNKNOWN_REFERENCE = 8
N_DECLINED_BUT_SETTLED = 2
N_DUPLICATE_CHARGE = 12
N_CARD_TESTING_CARDS = 4
N_IMPOSSIBLE_TRAVEL = 6
N_AMOUNT_SPIKE = 8
OVERCHARGE_FROM = date(2026, 11, 15)               # bank starts using the wrong rate on this file date
CONTRACT_RATE = Decimal("0.0179")
WRONG_RATE = Decimal("0.0199")

OUTPUT = Path(__file__).resolve().parent.parent / "database" / "02_seed_data.sql"

# (city, weight). Weight ~ share of merchants and cardholders.
CITIES = [("İstanbul", 30), ("Ankara", 14), ("İzmir", 12), ("Bursa", 8), ("Antalya", 8),
          ("Adana", 6), ("Konya", 6), ("Gaziantep", 5), ("Trabzon", 5), ("Eskişehir", 6)]
CITY_NAMES = [c for c, _ in CITIES]

# sector -> (typical ticket in TRY, channel mode, share of merchants, name noun)
SECTORS = {
    "Grocery":     (350,  "POS",        30, "Market"),
    "Restaurant":  (450,  "Both",       20, "Lokanta"),
    "Pharmacy":    (300,  "POS",        10, "Eczanesi"),
    "Fuel":        (1500, "POS",        10, "Akaryakıt"),
    "Apparel":     (1200, "Both",       12, "Giyim"),
    "Electronics": (6000, "Both",        8, "Elektronik"),
    "E-commerce":  (900,  "VirtualPOS",  6, "Online"),
    "Travel":      (4000, "VirtualPOS",  4, "Turizm"),
}
FX_TICKET = {"USD": 350, "EUR": 320}                 # typical ticket for foreign-currency travel merchants
NAME_PREFIXES = ["Yıldız", "Deniz", "Atlas", "Kuzey", "Ege", "Toros", "Lale", "Çınar", "Mavi",
                 "Güneş", "Poyraz", "Kardelen", "Akdeniz", "Zirve", "Pera", "Liman"]
COMMISSION_RATES = [Decimal("0.0149"), Decimal("0.0169"), Decimal("0.0179"),
                    Decimal("0.0199"), Decimal("0.0229")]
BINS = ["454360", "540061", "979204", "413226", "552879", "402940", "518896", "676123"]
HOUR_WEIGHTS = [2, 1, 1, 1, 1, 2, 4, 8, 12, 14, 15, 16, 17, 16, 15, 15, 16, 17, 18, 18, 16, 12, 8, 4]

rng = random.Random(SEED)


def money(x) -> Decimal:
    """Round half away from zero to 2 decimals - the same as T-SQL ROUND(x, 2)."""
    return Decimal(str(x)).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)


class Txn:
    __slots__ = ("id", "ref", "merchant", "dt", "amount", "currency", "channel",
                 "card", "city", "ip", "status")

    def __init__(self, merchant, dt, amount, channel, card, city, ip, status):
        self.id = self.ref = None
        self.merchant, self.dt, self.amount = merchant, dt, amount
        self.currency = merchant["currency"]
        self.channel, self.card, self.city, self.ip, self.status = channel, card, city, ip, status


class BankLine:
    __slots__ = ("id", "bank_ref", "file_date", "txn_ref", "merchant_code", "txn_date",
                 "gross", "commission", "net", "currency")

    def __init__(self, file_date, txn_ref, merchant_code, txn_date, gross, rate, currency):
        self.id = self.bank_ref = None
        self.file_date, self.txn_ref, self.merchant_code = file_date, txn_ref, merchant_code
        self.txn_date, self.gross, self.currency = txn_date, gross, currency
        self.commission = money(gross * rate)
        self.net = gross - self.commission


# ---------------------------------------------------------------------------
# 1. Merchants and cards
# ---------------------------------------------------------------------------
def build_merchants():
    sector_names = list(SECTORS)
    sector_w = [SECTORS[s][2] for s in sector_names]
    name_counter = Counter()
    merchants = []
    for i in range(1, N_MERCHANTS + 1):
        sector = rng.choices(sector_names, sector_w)[0]
        ticket, mode, _, noun = SECTORS[sector]
        currency = "TRY"
        if sector == "Travel" and rng.random() < 0.4:
            currency = rng.choice(["USD", "EUR"])
            ticket = FX_TICKET[currency]
        name = f"{rng.choice(NAME_PREFIXES)} {noun}"
        name_counter[name] += 1
        if name_counter[name] > 1:
            name = f"{name} {name_counter[name]}"
        merchants.append({
            "id": i, "code": f"M{i:04d}", "name": name, "sector": sector,
            "city": rng.choices(CITY_NAMES, [w for _, w in CITIES])[0],
            "rate": rng.choice(COMMISSION_RATES),
            "delay": 2 if rng.random() < 0.15 else 1,
            "created": PERIOD_START - timedelta(days=rng.randint(30, 1500)),
            "currency": currency, "ticket": ticket, "mode": mode,
            "volume": rng.lognormvariate(0, 1),       # relative popularity
        })
    # Every city needs physical POS merchants, otherwise its cardholders cannot shop in person.
    for city in CITY_NAMES:
        while sum(1 for m in merchants if m["city"] == city and m["mode"] != "VirtualPOS") < 3:
            donor = rng.choice([m for m in merchants if m["city"] == "İstanbul" and m["mode"] != "VirtualPOS"])
            donor["city"] = city
    return merchants


def build_cards(n, start_index=0):
    cards = []
    for i in range(start_index, start_index + n):
        cards.append({
            "token": hashlib.sha256(f"payflow-synthetic-card-{i}".encode()).hexdigest(),
            "bin": rng.choice(BINS), "last4": f"{rng.randint(0, 9999):04d}",
            "city": rng.choices(CITY_NAMES, [w for _, w in CITIES])[0],
            "weight": rng.expovariate(1.0),           # some cards are used much more than others
        })
    return cards


def random_ip(city):
    # Synthetic, city-dependent first octet so "IP geolocation" is consistent with City.
    return f"{80 + CITY_NAMES.index(city)}.{rng.randint(0, 255)}.{rng.randint(0, 255)}.{rng.randint(1, 254)}"


def normal_amount(merchant):
    x = merchant["ticket"] * rng.lognormvariate(-0.18, 0.6)   # mean ~ ticket
    return money(min(max(x, 20), 3 * merchant["ticket"]))


# ---------------------------------------------------------------------------
# 2. Normal transactions
# ---------------------------------------------------------------------------
def build_normal_transactions(merchants, cards):
    pos_by_city = defaultdict(list)
    virtual = []
    for m in merchants:
        if m["mode"] in ("POS", "Both"):
            pos_by_city[m["city"]].append(m)
        if m["mode"] in ("VirtualPOS", "Both"):
            virtual.append(m)
    pos_cum = {c: list(accumulate(m["volume"] for m in ms)) for c, ms in pos_by_city.items()}
    virtual_cum = list(accumulate(m["volume"] for m in virtual))

    days = [PERIOD_START + timedelta(days=d) for d in range((PERIOD_END - PERIOD_START).days + 1)]
    day_w = []
    for d in days:
        w = 1.15 if d.weekday() >= 5 else 1.0
        if d == date(2026, 11, 27):            # Black Friday
            w = 1.8
        day_w.append(w)

    card_idx = rng.choices(range(len(cards)), cum_weights=list(accumulate(c["weight"] for c in cards)),
                           k=N_NORMAL_TXNS)
    day_pick = rng.choices(days, day_w, k=N_NORMAL_TXNS)
    hour_pick = rng.choices(range(24), HOUR_WEIGHTS, k=N_NORMAL_TXNS)

    txns = []
    for k in range(N_NORMAL_TXNS):
        card = cards[card_idx[k]]
        home = card["city"]
        # A normal card is only ever used in its home city: in person at a local
        # merchant, or online from a home IP address (city = IP geolocation).
        if rng.random() < 0.75:
            m = rng.choices(pos_by_city[home], cum_weights=pos_cum[home])[0]
            channel, ip = "POS", None
        else:
            m = rng.choices(virtual, cum_weights=virtual_cum)[0]
            channel, ip = "VirtualPOS", random_ip(home)
        dt = datetime.combine(day_pick[k], time(hour_pick[k], rng.randint(0, 59), rng.randint(0, 59)))
        status = "Declined" if rng.random() < DECLINE_RATE else "Approved"
        txns.append(Txn(m, dt, normal_amount(m), channel, card, home, ip, status))
    return txns, pos_by_city, virtual


# ---------------------------------------------------------------------------
# 3. Planted fraud patterns and duplicate charges
# ---------------------------------------------------------------------------
def plant_fraud(txns, merchants, cards, pos_by_city, virtual, excluded_merchants):
    key = []                     # (case_type, expected_result, txn, bank_line, note)
    used_txns, used_cards = set(), set()
    by_card = defaultdict(list)
    for t in txns:
        by_card[id(t.card)].append(t)

    # --- CARD_TESTING: night-time micro attempts on fresh (stolen) cards ---
    stolen = build_cards(N_CARD_TESTING_CARDS, start_index=N_CARDS)
    targets = [m for m in virtual if m["currency"] == "TRY" and m["id"] not in excluded_merchants]
    for card in stolen:
        m = rng.choice(targets)
        day = PERIOD_START + timedelta(days=rng.randint(2, 27))
        dt = datetime.combine(day, time(rng.randint(1, 3), rng.randint(0, 59), rng.randint(0, 59)))
        ip = random_ip(card["city"])
        n_attempts = rng.randint(4, 6)
        for i in range(n_attempts):
            status = "Approved" if rng.random() < 0.25 else "Declined"
            amount = money(rng.uniform(1, 9.99))
            t = Txn(m, dt, amount, "VirtualPOS", card, card["city"], ip, status)
            txns.append(t)
            used_txns.add(id(t))
            # The rule fires from the 3rd qualifying attempt in 30 minutes (FRD section 6).
            if i >= 2:
                key.append(("CARD_TESTING", "CARD_TESTING", t, None,
                            f"Attempt {i + 1} of {n_attempts} in a night burst"))
            dt += timedelta(seconds=rng.randint(60, 300))
    cards.extend(stolen)

    # --- IMPOSSIBLE_TRAVEL: a second purchase in another city within the hour ---
    candidates = [c for c in cards[:N_CARDS] if len(by_card[id(c)]) >= 2]
    rng.shuffle(candidates)
    planted = 0
    for card in candidates:
        if planted == N_IMPOSSIBLE_TRAVEL:
            break
        own = sorted(by_card[id(card)], key=lambda t: t.dt)
        for anchor in own:
            if anchor.status != "Approved" or anchor.merchant["id"] in excluded_merchants:
                continue
            # Keep the scenario clean: no other use of this card within 3 hours.
            if any(o is not anchor and abs((o.dt - anchor.dt).total_seconds()) < 3 * 3600 for o in own):
                continue
            new_dt = anchor.dt + timedelta(minutes=rng.randint(15, 50))
            if new_dt.date() > PERIOD_END:
                continue
            other_city = rng.choice([c for c in CITY_NAMES if c != card["city"]])
            m = rng.choice([x for x in pos_by_city[other_city]
                            if x["currency"] == "TRY" and x["id"] not in excluded_merchants])
            t = Txn(m, new_dt, normal_amount(m), "POS", card, other_city, None, "Approved")
            txns.append(t)
            used_txns.update({id(t), id(anchor)})
            used_cards.add(id(card))
            gap = int((new_dt - anchor.dt).total_seconds() // 60)
            key.append(("IMPOSSIBLE_TRAVEL", "IMPOSSIBLE_TRAVEL", t, None,
                        f"{card['city']} -> {other_city} in {gap} min"))
            planted += 1
            break

    # --- AMOUNT_SPIKE: one very large ticket at each of the busiest merchants ---
    busiest = sorted((m for m in merchants if m["id"] not in excluded_merchants),
                     key=lambda m: m["volume"], reverse=True)[:N_AMOUNT_SPIKE]
    for m in busiest:
        pool = [t for t in txns if t.merchant is m and t.status == "Approved"
                and date(2026, 11, 12) <= t.dt.date() <= date(2026, 11, 29)
                and id(t) not in used_txns and id(t.card) not in used_cards]
        t = rng.choice(pool)
        t.amount = money(m["ticket"] * rng.uniform(9, 12))
        used_txns.add(id(t))
        used_cards.add(id(t.card))
        key.append(("AMOUNT_SPIKE", "AMOUNT_SPIKE", t, None,
                    f"~{t.amount / m['ticket']:.1f}x the merchant's typical ticket"))

    # --- DUPLICATE_CHARGE: the same charge repeated seconds later ---
    pool = [t for t in txns if t.status == "Approved" and t.merchant["id"] not in excluded_merchants
            and id(t) not in used_txns and id(t.card) not in used_cards]
    for first in rng.sample(pool, N_DUPLICATE_CHARGE):
        gap = rng.randint(5, 90)
        second = Txn(first.merchant, first.dt + timedelta(seconds=gap), first.amount, first.channel,
                     first.card, first.city, first.ip, "Approved")
        txns.append(second)
        used_txns.update({id(first), id(second)})
        used_cards.add(id(first.card))
        key.append(("DUPLICATE_CHARGE", "DUPLICATE_CHARGE", second, None,
                    f"Same card, merchant and amount {gap}s after the first charge"))
    return key, used_txns


# ---------------------------------------------------------------------------
# 4. Bank settlement file, with planted reconciliation differences
# ---------------------------------------------------------------------------
def build_bank_file(txns, merchants, overcharge_merchant, used_txns):
    key = []
    expected_file = lambda t: t.dt.date() + timedelta(days=t.merchant["delay"])

    # Pool for planted recon cases: approved, untouched by fraud planting, not the
    # overcharge merchant, and whose settlement window has CLOSED (so a missing
    # line really is an exception) with room for a later file (late / duplicate).
    pool = [t for t in txns if t.status == "Approved" and id(t) not in used_txns
            and t.merchant is not overcharge_merchant
            and expected_file(t) + timedelta(days=GRACE_DAYS) < REFERENCE_DATE]
    rng.shuffle(pool)
    fx = [t for t in pool if t.currency != "TRY"][:N_CURRENCY_MISMATCH]
    rest = [t for t in pool if t.currency == "TRY"]
    cut = iter(rest)
    take = lambda n: {id(next(cut)) for _ in range(n)}
    missing = take(N_MISSING_IN_BANK)
    gross_short = take(N_GROSS_SHORT)
    duplicate = take(N_DUPLICATE_SETTLEMENT)
    late = take(N_LATE_WITHIN_GRACE)
    currency_mismatch = {id(t) for t in fx}

    lines = []
    for t in txns:
        if t.status != "Approved":
            continue
        m = t.merchant
        file_date = expected_file(t)
        if id(t) in missing:
            key.append(("MISSING_IN_BANK", "MISSING_IN_BANK", t, None,
                        f"Expected in file {file_date:%Y-%m-%d}, never arrived"))
            continue
        if id(t) in late:
            file_date += timedelta(days=GRACE_DAYS)
        if file_date > LAST_FILE_DATE:
            # Still inside the settlement window: a timing difference, not an exception (FRD AC2).
            key.append(("PENDING_SETTLEMENT", "NO_LOG_ROW", t, None,
                        f"Expected in file {file_date:%Y-%m-%d}, after the reference date"))
            continue

        gross, rate, currency = t.amount, m["rate"], t.currency
        note = None
        if m is overcharge_merchant and file_date >= OVERCHARGE_FROM:
            rate = WRONG_RATE
            note = ("COMMISSION_OVERCHARGE", f"Bank applied {WRONG_RATE:.2%}, contract {CONTRACT_RATE:.2%}")
        if id(t) in gross_short:
            gross = t.amount - money(rng.uniform(1, min(50, float(t.amount) * 0.3)))
            note = ("GROSS_SHORT", f"Bank gross {gross} vs our amount {t.amount}")
        if id(t) in currency_mismatch:
            currency = "TRY"
            note = ("CURRENCY_MISMATCH", f"Bank reported TRY for a {t.currency} transaction")

        line = BankLine(file_date, t.ref, m["code"], t.dt.date(), gross, rate, currency)
        lines.append(line)
        if note:
            key.append((note[0], "AMOUNT_MISMATCH", t, line, note[1]))
        if id(t) in late:
            key.append(("LATE_WITHIN_GRACE", "MATCHED", t, line,
                        "Arrived one day late, still inside the grace period"))
        if id(t) in duplicate:
            copy_date = min(file_date + timedelta(days=rng.randint(1, 2)), LAST_FILE_DATE)
            copy = BankLine(copy_date, t.ref, m["code"], t.dt.date(), gross, rate, currency)
            lines.append(copy)
            key.append(("DUPLICATE_SETTLEMENT", "DUPLICATE_SETTLEMENT", t, copy,
                        f"Settled again in file {copy_date:%Y-%m-%d}"))

    # Bank lines for transactions we never approved.
    declined = [t for t in txns if t.status == "Declined" and id(t) not in used_txns
                and expected_file(t) <= LAST_FILE_DATE]
    for t in rng.sample(declined, N_DECLINED_BUT_SETTLED):
        line = BankLine(expected_file(t), t.ref, t.merchant["code"], t.dt.date(), t.amount,
                        t.merchant["rate"], t.currency)
        lines.append(line)
        key.append(("DECLINED_BUT_SETTLED", "MISSING_IN_SYSTEM", t, line,
                    "Bank paid out a transaction our system declined"))

    # Bank lines whose reference does not exist in our system at all.
    # Our refs are PF + yymmdd + a 7-digit daily sequence that never reaches 9,000,000.
    candidates = [m for m in merchants if m is not overcharge_merchant]
    for _ in range(N_UNKNOWN_REFERENCE):
        m = rng.choice(candidates)
        day = PERIOD_START + timedelta(days=rng.randint(0, 26))
        ref = f"PF{day:%y%m%d}9{rng.randint(0, 999_999):06d}"
        line = BankLine(day + timedelta(days=m["delay"]), ref, m["code"], day, normal_amount(m),
                        m["rate"], m["currency"])
        lines.append(line)
        key.append(("UNKNOWN_REFERENCE", "MISSING_IN_SYSTEM", None, line,
                    "Reference not found in our transactions"))
    return lines, key


# ---------------------------------------------------------------------------
# 5. Validation: re-implement the rules and prove only planted cases fire
# ---------------------------------------------------------------------------
def validate(txns, key):
    by_card = defaultdict(list)
    for t in txns:
        by_card[t.card["token"]].append(t)
    for lst in by_card.values():
        lst.sort(key=lambda t: t.dt)

    found = defaultdict(set)
    for lst in by_card.values():
        # CARD_TESTING: >= 3 qualifying attempts in the 30 minutes up to and including this one.
        q = [t for t in lst if t.currency == "TRY" and t.amount < 10 and t.dt.hour < 6]
        for i, t in enumerate(q):
            if sum(1 for u in q[:i + 1] if t.dt - u.dt <= timedelta(minutes=30)) >= 3:
                found["CARD_TESTING"].add(t.ref)
        # IMPOSSIBLE_TRAVEL: an earlier approved use in another city less than 60 minutes before.
        ok = [t for t in lst if t.status == "Approved"]
        for i, t in enumerate(ok):
            if any(u.city != t.city and timedelta(0) < t.dt - u.dt < timedelta(minutes=60) for u in ok[:i]):
                found["IMPOSSIBLE_TRAVEL"].add(t.ref)
        # DUPLICATE_CHARGE: same merchant + amount approved earlier, at most 120 s before.
        for i, t in enumerate(ok):
            if any(u.merchant is t.merchant and u.amount == t.amount
                   and timedelta(0) < t.dt - u.dt <= timedelta(seconds=120) for u in ok[:i]):
                found["DUPLICATE_CHARGE"].add(t.ref)

    # AMOUNT_SPIKE: > 5x the merchant's average approved amount (same currency) in the previous
    # 30 days, when that average is based on at least 30 transactions.
    by_merchant = defaultdict(list)
    for t in txns:
        if t.status == "Approved":
            by_merchant[(t.merchant["id"], t.currency)].append(t)
    for lst in by_merchant.values():
        lst.sort(key=lambda t: t.dt)
        times = [t.dt for t in lst]
        prefix = [Decimal(0)] + list(accumulate(t.amount for t in lst))
        for t in lst:
            lo, hi = bisect_left(times, t.dt - timedelta(days=30)), bisect_left(times, t.dt)
            n = hi - lo
            if n >= 30 and t.amount > 5 * (prefix[hi] - prefix[lo]) / n:
                found["AMOUNT_SPIKE"].add(t.ref)

    for rule in ("CARD_TESTING", "IMPOSSIBLE_TRAVEL", "AMOUNT_SPIKE", "DUPLICATE_CHARGE"):
        planted = {k[2].ref for k in key if k[1] == rule}
        if found[rule] != planted:
            raise SystemExit(f"{rule}: planted {len(planted)}, rule finds {len(found[rule])}. "
                             f"Missed: {sorted(planted - found[rule])[:5]} "
                             f"Unplanted: {sorted(found[rule] - planted)[:5]}")


# ---------------------------------------------------------------------------
# 6. SQL output
# ---------------------------------------------------------------------------
def sql_str(s):
    return "NULL" if s is None else "N'" + str(s).replace("'", "''") + "'"


def write_inserts(out, table, columns, rows, identity=False, chunk=1000):
    if identity:
        out.append(f"SET IDENTITY_INSERT {table} ON;")
    for i in range(0, len(rows), chunk):
        out.append(f"INSERT INTO {table} ({', '.join(columns)}) VALUES")
        out.append(",\n".join(rows[i:i + chunk]) + ";")
        out.append("GO")
    if identity:
        out.append(f"SET IDENTITY_INSERT {table} OFF;")


def main():
    merchants = build_merchants()
    # The merchant whose commission the bank will get wrong: a busy, plain grocery store.
    overcharge = max((m for m in merchants if m["sector"] == "Grocery"), key=lambda m: m["volume"])
    overcharge.update(rate=CONTRACT_RATE, delay=1)

    cards = build_cards(N_CARDS)
    txns, pos_by_city, virtual = build_normal_transactions(merchants, cards)
    fraud_key, used_txns = plant_fraud(txns, merchants, cards, pos_by_city, virtual, {overcharge["id"]})

    # Chronological ids and references, like a real system would assign them.
    txns.sort(key=lambda t: (t.dt, t.merchant["id"], t.card["token"]))
    daily_seq = Counter()
    for i, t in enumerate(txns, start=1):
        d = t.dt.date()
        daily_seq[d] += 1
        t.id, t.ref = i, f"PF{d:%y%m%d}{daily_seq[d]:07d}"

    lines, recon_key = build_bank_file(txns, merchants, overcharge, used_txns)
    lines.sort(key=lambda l: (l.file_date, l.txn_ref))
    file_seq = Counter()
    for i, l in enumerate(lines, start=1):
        file_seq[l.file_date] += 1
        l.id, l.bank_ref = i, f"BNK{l.file_date:%y%m%d}{file_seq[l.file_date]:06d}"

    key = fraud_key + recon_key
    validate(txns, key)

    # --- write the SQL file ---
    out = [
        "/* =====================================================================",
        "   PayFlow Recon - Phase 2: synthetic seed data",
        f"   GENERATED by scripts/generate_data.py (seed {SEED}). Do not edit by hand.",
        "   Run after 01_create_tables.sql. Re-running replaces all data.",
        "   ===================================================================== */",
        "USE PayFlowReconDB;", "GO",
        "SET NOCOUNT ON;", "SET ANSI_NULLS ON;", "SET QUOTED_IDENTIFIER ON;", "GO",
        "DELETE FROM dbo.FraudAlerts;", "DELETE FROM dbo.ReconciliationLogs;",
        "DELETE FROM dbo.BankSettlements;", "DELETE FROM dbo.Transactions;", "DELETE FROM dbo.Merchants;", "GO",
        "",
        "-- qa schema: test-only objects, kept apart from the business tables (dbo).",
        "IF SCHEMA_ID('qa') IS NULL EXEC('CREATE SCHEMA qa');", "GO",
        "DROP TABLE IF EXISTS qa.PlantedCases;",
        "CREATE TABLE qa.PlantedCases (",
        "    CaseId         INT IDENTITY(1,1) PRIMARY KEY,",
        "    CaseType       VARCHAR(30)   NOT NULL,  -- what was planted",
        "    ExpectedResult VARCHAR(30)   NOT NULL,  -- MatchStatus / RuleCode the engine must produce",
        "    TransactionRef VARCHAR(30)   NULL,",
        "    BankReference  VARCHAR(30)   NULL,",
        "    Note           NVARCHAR(200) NULL",
        ");", "GO",
    ]
    write_inserts(out, "dbo.Merchants",
                  ["MerchantId", "MerchantCode", "MerchantName", "Sector", "City", "CommissionRate",
                   "SettlementDelayDays", "IsActive", "CreatedDate"],
                  [f"({m['id']}, '{m['code']}', {sql_str(m['name'])}, '{m['sector']}', {sql_str(m['city'])}, "
                   f"{m['rate']}, {m['delay']}, 1, '{m['created']:%Y-%m-%d}')" for m in merchants],
                  identity=True)
    write_inserts(out, "dbo.Transactions",
                  ["TransactionId", "TransactionRef", "MerchantId", "TransactionDateTime", "Amount", "Currency",
                   "Channel", "CardBin", "CardLast4", "CardToken", "City", "IpAddress", "Status"],
                  [f"({t.id}, '{t.ref}', {t.merchant['id']}, '{t.dt:%Y-%m-%dT%H:%M:%S}', {t.amount}, "
                   f"'{t.currency}', '{t.channel}', '{t.card['bin']}', '{t.card['last4']}', '{t.card['token']}', "
                   f"{sql_str(t.city)}, {'NULL' if t.ip is None else repr(t.ip)}, '{t.status}')" for t in txns],
                  identity=True)
    write_inserts(out, "dbo.BankSettlements",
                  ["SettlementId", "SettlementFileDate", "BankReference", "TransactionRef", "MerchantCode",
                   "TransactionDate", "GrossAmount", "CommissionAmount", "NetAmount", "Currency", "ValueDate",
                   "LoadedAt"],
                  [f"({l.id}, '{l.file_date:%Y-%m-%d}', '{l.bank_ref}', '{l.txn_ref}', '{l.merchant_code}', "
                   f"'{l.txn_date:%Y-%m-%d}', {l.gross}, {l.commission}, {l.net}, '{l.currency}', "
                   f"'{l.file_date:%Y-%m-%d}', '{l.file_date:%Y-%m-%d}T06:00:00')" for l in lines],
                  identity=True)
    write_inserts(out, "qa.PlantedCases",
                  ["CaseType", "ExpectedResult", "TransactionRef", "BankReference", "Note"],
                  [f"('{ct}', '{er}', {sql_str(t.ref if t else (l.txn_ref if l else None))}, "
                   f"{sql_str(l.bank_ref if l else None)}, {sql_str(note)})"
                   for ct, er, t, l, note in key])
    OUTPUT.write_text("\n".join(out) + "\n", encoding="utf-8-sig")

    # --- summary ---
    print(f"Merchants: {len(merchants)}  Transactions: {len(txns)}  "
          f"(approved {sum(t.status == 'Approved' for t in txns)})  Bank lines: {len(lines)}")
    print(f"Overcharge merchant: {overcharge['code']} {overcharge['name']}")
    print("\nPlanted cases (answer key, qa.PlantedCases):")
    counts = Counter((ct, er) for ct, er, *_ in key)
    for (ct, er), n in sorted(counts.items(), key=lambda x: (x[0][1], x[0][0])):
        print(f"  {ct:<22} -> {er:<20} {n:>5}")
    print(f"\nValidation passed: fraud rules fire only on planted transactions.\nWrote {OUTPUT}")


if __name__ == "__main__":
    main()

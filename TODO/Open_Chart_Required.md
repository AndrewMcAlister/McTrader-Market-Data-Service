# Open — what the chart asks for and MMDS does not give

The front-end's list, kept in its own numbering (1–10). Annotated after the 2026-11-26 pass, with
§9 re-annotated after the 2026-11-27 attempt.

**Done** means shipped and pinned by a test: that endpoint or field behaves as described, on today's
build. **Declined** means it will not be built, with the reason stated so it is not re-litigated.
**Open** means owed, with what blocks it. **Diagnosed** means the cause is measured and the fix is
designed, but no code exists — nothing about it is available to build on yet.

Only **Done** means the chart can rely on it today. The other three mean code against the workaround
that section names, and re-read that section before assuming anything has changed.

---

### 1. 1-minute bars — **declined**

> Replay mode pins 1m; `/bars/intraday` has no 1m frame. I return an empty series with
> `meta.reason:"no_source"`.

5-minute is the floor of this service and that is final. Every frame is derived from one native 5m
tape, which is what makes a 4-hour bucket stable across requests and stops a response mixing a
native bar with an aggregate; a 1m frame would need its own table, its own retention, and would
multiply the storage cost of the tape by five for a replay feature.

The vendor *can* serve it — measured on 2026-11-26 with the demo token,
`GET /intraday/AAPL.US?interval=1m&from=<epoch>&to=<epoch>` answers 200 with real bars (`from`/`to`
must be epoch seconds; date strings give 422), depth 120 days. So this is a policy refusal, not a
missing source. `meta.reason:"no_source"` remains the correct answer for a 1m request.

### 2. Date-anchored intraday paging — **done**

> `/bars/intraday` takes only `limit` (newest N) with no `from`/`to`. Scroll-back dead-ends after
> ~4 empty windows.

`from` and `to` are accepted on `POST /bars/intraday`: `YYYY-MM-DD`, exchange-local, both
inclusive, and the window is always closed (`to` defaults to today at the exchange, `from` to the
start of the span an unbounded request would have read, capped so the inclusive span stays inside
the vendor's 600-day depth). The window bounds the SQL read, which is what makes scroll-back work
at all — unbounded, the store hands back the newest rows and every older request answers with bars
the caller already holds.

A window whose sessions have all closed is served from the tape once its exact pull is recorded,
however old it is, so paging back through a month costs what it cost the first time (catalogued as
G-22). A window reaching today still refreshes on the TTL.

The first cut of this shipped a real bug: completeness was tested as "`limit` buckets in the
tape", and a one-session 5m page holds 78 against a chart's 500, so a complete window never looked
complete — every scroll re-billed it, and a window that had never been pulled could be served
empty. `IntradayWindowPull` (2026-11-27) records the exact `(exchange, symbol, from, to)` of every
pull, zero-row holiday answers included, and the marker is what the settled-window test now reads.
Pinned by `a_complete_window_narrower_than_limit_is_not_re_billed` and
`an_empty_settled_window_is_remembered_too` in `tests/products.rs`.

**One reach limit:** the tape holds `MDS_INTRADAY_RETENTION_DAYS` (30). Paging past it still
answers correctly but nothing is kept between requests, so each scroll re-bills; no marker is
written for a window that begins at or before the retention edge. Documented in INTERFACE.md §4a.

**Bridge caveat:** OpenCharts' `server/candles.mjs` originally asked MMDS for an unbounded page and
then sliced it locally, so `from`/`to` never reached the service and the dead-end persisted from
the terminal even after it was fixed here. The bridge now derives the exchange-local session window
(`to` is the session holding `toMs - 1`, since `toMs` is exclusive), sends it on every paged
request, and keys its candle cache by that window, so a repeated page is served locally and the
adjacent page is a separate pull; `meta.tapeWindow` reports the dates MMDS was asked for. The
window is sized by the frame's bucket width rather than the chart's bar count — a 4-hour chart
reads 250 sessions, not 500 — because 500 four-hour buckets span 707 days and the derived `from`
would fall outside the vendor's depth. A caller that still slices after the fact will not see any
of this.

### 3. Real BBO — **open, no source**

> `/prices` always returns `bid:null, ask:null`. LONG P&L marks at bid and SHORT at ask, so my
> synthesized ±½-tick biases P&L by one tick.

Measured again 2026-11-26: `/real-time/AAPL.US` returns no bid or ask field at all on this
subscription. There is nothing to pass through. The `null` is honest and is documented as such at
INTERFACE.md §1. Closing this needs a quote-side entitlement from the vendor, which is a spend
decision rather than a coding one.

### 4. Per-instrument sessions/holidays — **open**

> The closed-market banner needs `tradingHours` + `sessionTimezone`; I synthesize 09:30–16:00 US /
> 10:00–16:00 AU. Half-days and holidays are unmodelled.

`sessionTimezone` is already derivable per exchange from `GET /market/exchanges`. What does not
exist anywhere in the repo is a holiday or half-day calendar — holidays are handled today by the
absence of rows, which tells a chart nothing before the fact. Building it means a source: EODHD has
no holiday endpoint on this subscription, so it would be a maintained table (`data/clock.json` is
the precedent for a file the service owns).

### 5. Symbol master / instrument listing — **open**

> No endpoint, hence the hardcoded 65 in `server/universe.json`.

Blocked on the same measurement as §3: `/exchanges-list/` and `/exchange-symbol-list/{code}` both
return 403 with the demo token. Verify against the real subscription before committing to an
endpoint — if it answers, this is a cheap read-through plus a cache; if it does not, the listing has
to come from `DailySnapshot`, which only holds symbols that have traded.

### 6. Quote clock is self-contradictory — **done**

> AAPL seen at `as_of 2026-11-25T23:11Z` with `age_seconds 8.7`; some ages negative (-0.367).

Two independent causes, both fixed:

- **The stamp was taken after the fetch.** A per-symbol quote row was written with its own clock
  read, taken *after* the vendor round trip, so the row's age was measured from a moment later than
  the one the response reported. One clock read per request now threads through the whole quote
  path. Reproduced by experiment before it was fixed, not inferred.
- **The vendor's clock runs slightly ahead.** `as_of` comes from EODHD and cannot be corrected.
  Both ages are therefore floored at `0.0` at the payload boundary — the stored timestamp is never
  floored, only the reported age.

`as_of` is still the vendor's untouched observation. `age_seconds` (our fetch) and
`as_of_age_seconds` (their exchange) are documented as measuring different events and are not
interchangeable.

### 7. Split buy/sell volume — **open, no source**

> TBV/BuySell/Basis indicators exist in the UI but rows carry a single `v`.

Volume arrives as one number from the vendor, at every granularity and on both the daily and the
intraday path. A split would have to be synthesized, which is a guess presented as an observation.

### 8. Adjusted vs unadjusted splice + corporate actions — **open**

> Daily is `adjusted:true`, intraday `adjusted:false` — they disagree across an adjustment.

Real, and deliberately recorded rather than hidden: the intraday writer stores `adjusted:false`
explicitly so a future adjusted source cannot silently mix two scales in one series. Fixing the
disagreement needs either an adjusted intraday feed or a corporate-actions endpoint to splice with;
neither is on this subscription.

### 9. EOD lag — **diagnosed, design settled, implementation not started**

> `latest_session 2026-11-25` while AAPL daily rows ended 11-24.

Reproduced against `Market_Data` on 2026-11-26, and it is **two** lags, not one:

| | value |
|---|---|
| `MAX(SnapshotDate)` across all exchanges | 2026-11-26 |
| — driven by | **one** AU row dated 26 Nov |
| AU's own max | 2026-11-26 |
| US's own max | 2026-11-25 |
| AAPL.US's own last row | **2026-11-24** |
| US rows on 2026-11-24 | 43,479 |
| US rows on 2026-11-25 | **145** |

So the top-level `latest_session` is wrong twice over: it names a market the caller is not trading,
and even per exchange it names a session holding 145 of ~43,500 symbols — a pull in progress.

**Where the 2026-11-27 resume attempt got to** (so nobody re-treads it, and so nobody mistakes the
table above for a current reading):

- **No code was written.** `src/` is untouched by this item — there is no half-finished change to
  inherit.
- **The design is settled, and settled offline.** `sql/001_schema.sql` pins
  `PK_DailySnapshot PRIMARY KEY CLUSTERED (SymbolCode, Exchange, SnapshotDate)` and states the grain
  as "one row per symbol per exchange per session". That means the field the chart needs — how many
  symbols actually have a bar on the newest date for *its* exchange — falls out of a plain `COUNT(*)`
  grouped by `(Exchange, SnapshotDate)`. It is reported as `latest_session_symbols`, and it is
  correct by schema, not by luck. `latest_session` per exchange rides along on the same read.
  Delivered in **one** statement that *replaces* the one `/stats` already runs, so it is not an extra
  round trip, and the four numbers cannot contradict each other the way two separate queries could if
  a pull landed between them.
- **Why it stopped:** the statement `/stats` runs today — `SELECT Exchange, COUNT(*) FROM
  dbo.DailySnapshot GROUP BY Exchange` — did not return in **ten minutes**, while the same instance
  answered a metadata query on the same connection in well under a second. That is a blocked table,
  not a slow plan. A timing number for new `/stats` SQL would be meaningless until the blocker is
  named, and `/stats` is what monitoring polls, so guessing was not acceptable either. See Loose-Ends:
  it now carries the diagnosis, the two cleanup items that attempt found first (including sessions
  this probing left behind on the server), and the shape of the query.
- **Consequence for the numbers in the table above:** they are the latest measured values and were
  taken on 2026-11-26. They may be stale; nothing was re-read on 2026-11-27. Treat the *shape* of the
  defect (cross-exchange max + thin latest session) as established, and the specific dates and counts
  as that day's snapshot.

The fix has precedent in this repo — G-21 already refuses to treat a thin session as complete — and
unlike `/bars/bulk`, `/stats` only has to *report* thinness rather than gate on it, so it needs no new
table and no vendor call. Until it ships, the guidance is unchanged and it is the one thing to code
against today: **do not anchor a chart on `latest_session`; anchor on the last bar the response
actually returned.** The chart's own complaint is exactly what that rule avoids.

### 10. Economic calendar — **open**

> `api.getEconomicCalendar()` hard-returns `[]`. Needs
> `{time,currency,impact,event,forecast,previous,actual,country}` — and the adapter contract has no
> channel for it at all.

Nothing exists on either side. Not started, and the largest item here: it needs a vendor call, a
new endpoint, a new cache, and a change to the adapter contract, so it is its own piece of work
rather than an addition to this slice.

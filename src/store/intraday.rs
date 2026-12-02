//! `IntradayBar5Min` reads and writes.
//!
//! The table holds the vendor's **native 5-minute rows only**. Every larger timeframe is
//! derived on read ([`crate::domain::intraday`]): storing the aggregates too would duplicate
//! derived state and let a 5m row and its 4H bucket disagree after a re-pull.
//!
//! Writes are a single `MERGE` over a parameter-bounded `VALUES` block, keyed
//! `(Exchange, SymbolCode, TsUtc)`, so a refetch of the same session updates in place rather
//! than duplicating. The read is a newest-N-then-ascending query, because the endpoint wants the
//! tail of the series in timestamp order — and when it names a window of sessions, that tail is
//! taken from inside the window rather than from the end of the tape.

use async_trait::async_trait;
use chrono::{NaiveDate, NaiveDateTime};

use super::connection::SqlServerStore;
use super::error::{SqlConnection, StoreError};
use super::keys::required_exchange_key;
use super::models::{IntradayBarWrite, StoredIntradayBar, UtcSpan};
use super::query::{
    boolean, decimal, execute, execute_once, integer, query_rows, required_integer, required_text,
    timestamp, BusyRetry, SqlParam,
};
use super::sql::{rows_per_statement, values_rows};

/// Parameters per staged row: the nine columns a writer states.
const INTRADAY_PARAMS_PER_ROW: usize = 9;

/// Rows removed by one prune statement.
///
/// A single `DELETE` of the whole backlog scans the tape and takes update/exclusive locks as
/// it goes, while requests `MERGE` into the recent end of the same table — which is how the
/// intraday endpoint deadlocked against itself. Small batches hold those locks briefly, and
/// the `TsUtc` index turns each batch into a range seek instead of a scan.
const PRUNE_BATCH_ROWS: usize = 5_000;

/// Batches one prune call may run. A larger backlog continues on the next pull rather than
/// keeping a request (and its pooled connection) busy cleaning up history.
const PRUNE_BATCHES_PER_CALL: usize = 20;

/// The source recorded on rows this endpoint writes.
pub const INTRADAY_SOURCE: &str = "eodhd";

/// One completed vendor pull for a paging window.
///
/// `rows` is how many native 5m bars the pull returned. Zero is a fact, not a miss: a closed
/// session with no bars (a holiday, or a symbol that did not trade) is answered and remembered.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IntradayWindowPull {
    pub rows: i64,
    pub pulled_at: NaiveDateTime,
}

/// Reads and writes the owned intraday tape.
#[async_trait]
pub trait IntradayRepository: Send + Sync {
    /// The newest `limit` native 5m rows for one series, oldest first.
    ///
    /// `span` bounds the search to one window of sessions before the newest-`limit` tail is
    /// taken. Without it the tail is the end of the tape, which is the wrong end for a caller
    /// paging backwards through history.
    async fn get_intraday_bars(
        &self,
        exchange: &str,
        symbol: &str,
        limit: i64,
        span: Option<UtcSpan>,
    ) -> Result<Vec<StoredIntradayBar>, StoreError>;

    async fn upsert_intraday(&self, rows: Vec<IntradayBarWrite>) -> Result<usize, StoreError>;

    /// Delete every row older than `before`, returning how many went.
    async fn prune_intraday(&self, before: NaiveDateTime) -> Result<usize, StoreError>;

    /// The completed pull for `(exchange, symbol, from, to)`, if one was recorded.
    ///
    /// The bar count alone cannot answer whether a window is cacheable: a window narrower than
    /// `limit` holds fewer buckets than were asked for even when the tape already has every bar
    /// it will ever have. This marker is the missing fact — "the vendor was asked for this exact
    /// window and answered".
    async fn intraday_window_pull(
        &self,
        exchange: &str,
        symbol: &str,
        from: NaiveDate,
        to: NaiveDate,
    ) -> Result<Option<IntradayWindowPull>, StoreError>;

    /// Record a completed vendor pull for `(exchange, symbol, from, to)`.
    ///
    /// Written after the bars are upserted. A pull that answered with no bars is recorded too:
    /// re-asking for a closed holiday window on every scroll would bill for the same emptiness.
    async fn record_intraday_window_pull(
        &self,
        exchange: &str,
        symbol: &str,
        from: NaiveDate,
        to: NaiveDate,
        rows: i64,
        provider: &str,
    ) -> Result<(), StoreError>;

    /// Delete pull markers whose window begins at or before `before`, returning how many went.
    ///
    /// Called with the tape's retention edge. A marker whose window starts before that edge can
    /// no longer be trusted: the rows the pull wrote may already have been pruned, so serving the
    /// remainder as a covered window would turn "history we own" into "history we lost".
    async fn prune_intraday_window_pulls(&self, before: NaiveDate) -> Result<usize, StoreError>;
}

/// The marker for one exact paging window. Exact match, not containment: a pull is evidence for
/// the window it was asked for, and a wider pull proves nothing about a narrower window the
/// vendor may not have had rows for.
const WINDOW_PULL_SQL: &str = "\
SELECT BarCount, PulledUtc FROM dbo.IntradayWindowPull \
 WHERE Exchange = @P1 AND SymbolCode = @P2 AND FromDate = @P3 AND ToDate = @P4";

/// Insert-or-update one marker. A re-pull of the same window updates the count it recorded.
const RECORD_WINDOW_PULL_SQL: &str = "\
MERGE dbo.IntradayWindowPull AS target \
USING (SELECT @P1 AS Exchange, @P2 AS SymbolCode, @P3 AS FromDate, @P4 AS ToDate) AS source \
    ON target.Exchange = source.Exchange AND target.SymbolCode = source.SymbolCode \
   AND target.FromDate = source.FromDate AND target.ToDate = source.ToDate \
WHEN MATCHED THEN UPDATE SET \
    BarCount = @P5, Provider = @P6, PulledUtc = SYSUTCDATETIME() \
WHEN NOT MATCHED THEN INSERT (Exchange, SymbolCode, FromDate, ToDate, BarCount, Provider) \
    VALUES (@P1, @P2, @P3, @P4, @P5, @P6);";

/// A marker is only sound while the window it covers is entirely inside the tape's retention.
/// `FromDate <= @P1` deliberately takes the boundary: a window that begins on the cutoff may
/// already have lost its first rows, and a refetch is the safe direction.
const PRUNE_WINDOW_PULLS_SQL: &str = "DELETE FROM dbo.IntradayWindowPull WHERE FromDate <= @P1";

#[async_trait]
impl IntradayRepository for SqlServerStore {
    async fn get_intraday_bars(
        &self,
        exchange: &str,
        symbol: &str,
        limit: i64,
        span: Option<UtcSpan>,
    ) -> Result<Vec<StoredIntradayBar>, StoreError> {
        let limit = limit.max(0);
        if limit == 0 {
            return Ok(Vec::new());
        }
        let exchange = required_exchange_key(Some(exchange))?;
        let mut client = self.connection().await?;
        let mut params = vec![
            SqlParam::text(&exchange),
            SqlParam::text(symbol.trim().to_uppercase()),
            SqlParam::integer(limit),
        ];
        if let Some(span) = span {
            params.push(SqlParam::timestamp(span.from));
            params.push(SqlParam::timestamp(span.to));
        }
        let rows = query_rows(&mut client, &intraday_read_sql(span.is_some()), &params).await?;
        rows.iter()
            .map(|row| {
                Ok(StoredIntradayBar {
                    symbol: required_text(row, 0, "SymbolCode")?.to_uppercase(),
                    exchange: required_text(row, 1, "Exchange")?,
                    ts_utc: timestamp(row, 2)?
                        .ok_or_else(|| StoreError::database("TsUtc was NULL"))?,
                    open: decimal(row, 3)?,
                    high: decimal(row, 4)?,
                    low: decimal(row, 5)?,
                    close: decimal(row, 6)?,
                    volume: integer(row, 7)?,
                    adjusted: boolean(row, 8)?.unwrap_or(false),
                    fetched_at: timestamp(row, 9)?,
                })
            })
            .collect()
    }

    async fn upsert_intraday(&self, rows: Vec<IntradayBarWrite>) -> Result<usize, StoreError> {
        if rows.is_empty() {
            return Ok(0);
        }
        let payload: Vec<Vec<SqlParam>> =
            rows.iter().map(intraday_params).collect::<Result<_, _>>()?;
        let attempted = payload.len();

        let mut client = self.connection().await?;
        // A 1205 can arrive from `BEGIN`, any chunk or `COMMIT`, and the server has already
        // rolled the failed attempt back whole. Only restarting the transaction is safe:
        // resending one statement inside it would run in autocommit, and the following
        // `COMMIT` would fail with 3903 after part of the tape had landed.
        let mut retry = BusyRetry::new();
        loop {
            match write_intraday_transaction(&mut client, &payload).await {
                Ok(()) => break,
                Err(failure) => {
                    if !retry.again(&failure).await {
                        return Err(failure);
                    }
                }
            }
        }
        Ok(attempted)
    }

    async fn prune_intraday(&self, before: NaiveDateTime) -> Result<usize, StoreError> {
        let mut client = self.connection().await?;
        let sql = prune_intraday_sql();
        let mut total = 0usize;
        for _ in 0..PRUNE_BATCHES_PER_CALL {
            let deleted = execute(&mut client, &sql, &[SqlParam::timestamp(before)]).await?;
            let deleted = usize::try_from(deleted).map_err(|_| {
                StoreError::database("the intraday prune reported a negative row count")
            })?;
            total += deleted;
            if deleted < PRUNE_BATCH_ROWS {
                break;
            }
        }
        Ok(total)
    }

    async fn intraday_window_pull(
        &self,
        exchange: &str,
        symbol: &str,
        from: NaiveDate,
        to: NaiveDate,
    ) -> Result<Option<IntradayWindowPull>, StoreError> {
        let exchange = required_exchange_key(Some(exchange))?;
        let mut client = self.connection().await?;
        let rows = query_rows(
            &mut client,
            WINDOW_PULL_SQL,
            &[
                SqlParam::text(&exchange),
                SqlParam::text(symbol.trim().to_uppercase()),
                SqlParam::date(from),
                SqlParam::date(to),
            ],
        )
        .await?;
        match rows.first() {
            Some(row) => Ok(Some(IntradayWindowPull {
                rows: required_integer(row, 0, "BarCount")?,
                pulled_at: timestamp(row, 1)?
                    .ok_or_else(|| StoreError::database("PulledUtc was NULL"))?,
            })),
            None => Ok(None),
        }
    }

    async fn record_intraday_window_pull(
        &self,
        exchange: &str,
        symbol: &str,
        from: NaiveDate,
        to: NaiveDate,
        rows: i64,
        provider: &str,
    ) -> Result<(), StoreError> {
        let exchange = required_exchange_key(Some(exchange))?;
        let mut client = self.connection().await?;
        execute(
            &mut client,
            RECORD_WINDOW_PULL_SQL,
            &[
                SqlParam::text(&exchange),
                SqlParam::text(symbol.trim().to_uppercase()),
                SqlParam::date(from),
                SqlParam::date(to),
                SqlParam::integer(rows),
                SqlParam::text(provider),
            ],
        )
        .await?;
        Ok(())
    }

    async fn prune_intraday_window_pulls(&self, before: NaiveDate) -> Result<usize, StoreError> {
        let mut client = self.connection().await?;
        let deleted = execute(
            &mut client,
            PRUNE_WINDOW_PULLS_SQL,
            &[SqlParam::date(before)],
        )
        .await?;
        usize::try_from(deleted).map_err(|_| {
            StoreError::database("the intraday window-pull prune reported a negative row count")
        })
    }
}

/// Write every parameter-bounded block in one transaction, or leave the tape untouched.
///
/// Called only through [`BusyRetry`], which restarts it from `BEGIN` after a lock race. The
/// statements use [`execute_once`] because a retry *inside* the transaction would run outside
/// it: a deadlock victim's transaction is rolled back before 1205 reaches the client.
async fn write_intraday_transaction(
    client: &mut SqlConnection,
    payload: &[Vec<SqlParam>],
) -> Result<(), StoreError> {
    client.begin_transaction().await?;
    let outcome: Result<(), StoreError> = async {
        for chunk in payload.chunks(rows_per_statement(INTRADAY_PARAMS_PER_ROW)) {
            let sql = merge_intraday_sql(chunk.len());
            let params: Vec<SqlParam> = chunk.iter().flatten().cloned().collect();
            execute_once(client, &sql, &params).await?;
        }
        client.commit_transaction().await?;
        Ok(())
    }
    .await;
    if outcome.is_err() {
        // A deadlock victim is already rolled back; a lock timeout may still hold the
        // transaction open, and the retry has to begin a fresh one on this connection.
        let _ = client.rollback_transaction().await;
    }
    outcome
}

/// One bounded prune statement.
///
/// `TOP` takes a literal: SQL Server wants a constant in that position, and keeping the batch
/// size in [`PRUNE_BATCH_ROWS`] means the test can check the two agree.
fn prune_intraday_sql() -> String {
    format!("DELETE TOP ({PRUNE_BATCH_ROWS}) FROM dbo.IntradayBar5Min WHERE TsUtc < @P1")
}

/// The tail of one series, ascending. `rn` is chosen descending so the newest rows survive the
/// bound; the outer sort restores chronological order for the reader.
///
/// `span` narrows the read to one window of sessions. Without it the answer is the newest `limit`
/// rows the tape holds, which is what a request for "the latest" wants — but it is not what a
/// chart paging backwards wants, because the rows it is looking for are never the newest ones.
/// The bound is half-open, `[from, to)`, so the caller's last session is included by ending the
/// span at the midnight after it.
fn intraday_read_sql(spanned: bool) -> String {
    let bounds = if spanned {
        " AND TsUtc >= @P4 AND TsUtc < @P5"
    } else {
        ""
    };
    // One template for both shapes, so the column list cannot drift between them.
    format!(
        "SELECT SymbolCode, Exchange, TsUtc, [Open], [High], [Low], [Close], Volume, \
         Adjusted, FetchedUtc \
          FROM ( \
              SELECT SymbolCode, Exchange, TsUtc, [Open], [High], [Low], [Close], Volume, \
                     Adjusted, FetchedUtc, \
                     ROW_NUMBER() OVER (ORDER BY TsUtc DESC) AS rn \
                FROM dbo.IntradayBar5Min \
               WHERE Exchange = @P1 AND SymbolCode = @P2{bounds} \
          ) ranked \
         WHERE rn <= @P3 \
         ORDER BY TsUtc"
    )
}

/// One row's nine parameters, in the column order [`merge_intraday_sql`] states.
fn intraday_params(row: &IntradayBarWrite) -> Result<Vec<SqlParam>, StoreError> {
    let exchange = required_exchange_key(row.exchange.as_deref())?;
    Ok(vec![
        SqlParam::text(&row.symbol),
        SqlParam::text(exchange),
        SqlParam::timestamp(row.ts_utc),
        SqlParam::float(row.open),
        SqlParam::float(row.high),
        SqlParam::float(row.low),
        SqlParam::float(row.close),
        SqlParam::integer(row.volume),
        SqlParam::bit(row.adjusted),
    ])
}

/// A `MERGE` for one parameter-bounded block of native rows.
fn merge_intraday_sql(rows: usize) -> String {
    format!(
        "MERGE dbo.IntradayBar5Min AS target \
         USING (VALUES {}) AS source \
             (SymbolCode, Exchange, TsUtc, [Open], [High], [Low], [Close], Volume, Adjusted) \
             ON target.Exchange = source.Exchange \
            AND target.SymbolCode = source.SymbolCode \
            AND target.TsUtc = source.TsUtc \
         WHEN MATCHED THEN UPDATE SET \
             [Open] = source.[Open], [High] = source.[High], [Low] = source.[Low], \
             [Close] = source.[Close], Volume = source.Volume, Adjusted = source.Adjusted, \
             FetchedUtc = SYSUTCDATETIME() \
         WHEN NOT MATCHED THEN INSERT \
             (SymbolCode, Exchange, TsUtc, [Open], [High], [Low], [Close], Volume, Adjusted, \
              FetchedUtc) \
         VALUES \
             (source.SymbolCode, source.Exchange, source.TsUtc, source.[Open], source.[High], \
              source.[Low], source.[Close], source.Volume, source.Adjusted, SYSUTCDATETIME());",
        values_rows(rows, INTRADAY_PARAMS_PER_ROW)
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::NaiveDate;

    fn write(exchange: Option<&str>) -> IntradayBarWrite {
        IntradayBarWrite {
            symbol: "AAPL".into(),
            exchange: exchange.map(str::to_string),
            ts_utc: NaiveDate::from_ymd_opt(2026, 11, 12)
                .unwrap()
                .and_hms_opt(14, 30, 0)
                .unwrap(),
            open: 231.4,
            high: 233.1,
            low: 230.9,
            close: 232.7,
            volume: 1_200_300,
            adjusted: false,
        }
    }

    #[test]
    fn the_merge_keys_on_exchange_symbol_and_instant() {
        let sql = merge_intraday_sql(2);
        assert!(sql.contains("MERGE dbo.IntradayBar5Min AS target"));
        assert!(sql.contains("target.Exchange = source.Exchange"));
        assert!(sql.contains("target.SymbolCode = source.SymbolCode"));
        assert!(sql.contains("target.TsUtc = source.TsUtc"));
        assert!(sql.contains("FetchedUtc = SYSUTCDATETIME()"));
        assert_eq!(sql.matches("@P").count(), 18);
    }

    #[test]
    fn a_merge_block_stays_under_the_parameter_ceiling() {
        let rows = rows_per_statement(INTRADAY_PARAMS_PER_ROW);
        assert_eq!(rows, 222);
        assert_eq!(merge_intraday_sql(rows).matches("@P").count(), rows * 9);
    }

    #[test]
    fn intraday_parameters_follow_the_column_order() {
        let params = intraday_params(&write(Some("us"))).unwrap();
        assert_eq!(params.len(), INTRADAY_PARAMS_PER_ROW);
        assert_eq!(params[0], SqlParam::text("AAPL"));
        assert_eq!(params[1], SqlParam::text("US"));
        assert_eq!(params[8], SqlParam::bit(false));
    }

    #[test]
    fn a_row_without_an_exchange_is_refused_before_connecting() {
        assert!(matches!(
            intraday_params(&write(None)).unwrap_err(),
            StoreError::Invalid(_)
        ));
    }

    #[test]
    fn the_prune_deletes_bounded_batches_by_instant() {
        // The retention index on TsUtc is what makes each batch a seek; the bound is what keeps
        // one statement from scanning (and locking) the whole tape while MERGEs are writing.
        let sql = prune_intraday_sql();
        assert!(sql.starts_with("DELETE TOP ("));
        assert!(sql.contains(&format!("TOP ({PRUNE_BATCH_ROWS})")));
        assert!(sql.contains("WHERE TsUtc < @P1"));
        assert_eq!(sql.matches("@P").count(), 1);
        // Not the unbounded delete this replaced: a whole-tape DELETE is what deadlocked.
        assert!(!sql.contains("DELETE FROM"));
    }

    #[test]
    fn the_read_takes_the_newest_rows_and_returns_them_ascending() {
        let sql = intraday_read_sql(false);
        assert!(sql.contains("ORDER BY TsUtc DESC"));
        assert!(sql.contains("WHERE rn <= @P3"));
        assert!(sql.trim_end().ends_with("ORDER BY TsUtc"));
        // Unbounded means exactly that: no date predicate, so the tail is the end of the tape.
        assert!(!sql.contains("TsUtc >="));
    }

    #[test]
    fn a_bounded_read_narrows_the_tape_before_it_takes_the_tail() {
        let sql = intraday_read_sql(true);
        // Half-open, so the caller's last session is inside by ending at the midnight after it.
        assert!(sql.contains("AND TsUtc >= @P4 AND TsUtc < @P5"));
        // The bound goes inside the ranked block, not outside it: applied after `rn` it would
        // filter the newest rows of the whole tape instead of finding the window's own tail.
        let bounds = sql.find("TsUtc >= @P4").expect("the window bounds");
        let ranked = sql.find(") ranked").expect("the ranked block");
        assert!(bounds < ranked, "{sql}");
        // Same columns and same tail rule as the unbounded read, so the two cannot drift.
        assert!(sql.contains("WHERE rn <= @P3"));
        assert!(sql.trim_end().ends_with("ORDER BY TsUtc"));
    }

    #[test]
    fn a_window_pull_is_exact_and_carries_its_completion_time() {
        assert!(WINDOW_PULL_SQL.contains("Exchange = @P1"));
        assert!(WINDOW_PULL_SQL.contains("SymbolCode = @P2"));
        assert!(WINDOW_PULL_SQL.contains("FromDate = @P3"));
        assert!(WINDOW_PULL_SQL.contains("ToDate = @P4"));
        assert!(WINDOW_PULL_SQL.contains("BarCount"));
        assert!(WINDOW_PULL_SQL.contains("PulledUtc"));
        // No `<=`/`BETWEEN`: a pull is evidence for the window it was asked for, not for a
        // narrower one inside it.
        assert!(!WINDOW_PULL_SQL.contains("<="));
        assert!(!WINDOW_PULL_SQL.contains("BETWEEN"));
    }

    #[test]
    fn a_window_pull_is_upserted_on_the_same_four_part_key() {
        assert!(RECORD_WINDOW_PULL_SQL.contains("MERGE dbo.IntradayWindowPull AS target"));
        for key in ["Exchange", "SymbolCode", "FromDate", "ToDate"] {
            assert!(
                RECORD_WINDOW_PULL_SQL.contains(&format!("target.{key} = source.{key}")),
                "{key}"
            );
        }
        assert!(RECORD_WINDOW_PULL_SQL.contains("BarCount = @P5"));
        assert!(RECORD_WINDOW_PULL_SQL.contains("PulledUtc = SYSUTCDATETIME()"));
        // Six parameters, each used by both the UPDATE and the INSERT branch of the
        // MERGE; a seventh would be a parameter the call does not bind.
        for n in 1..=6 {
            assert!(RECORD_WINDOW_PULL_SQL.contains(&format!("@P{n}")), "@P{n}");
        }
        assert!(!RECORD_WINDOW_PULL_SQL.contains("@P7"));
    }

    #[test]
    fn windows_that_begin_at_or_before_the_retention_edge_are_pruned() {
        assert_eq!(
            PRUNE_WINDOW_PULLS_SQL,
            "DELETE FROM dbo.IntradayWindowPull WHERE FromDate <= @P1"
        );
    }
}

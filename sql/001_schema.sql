/* McTrader_Market_Data_Service — operational tables.
 *
 * Target database is `Back_Test` today, to be renamed `Market_Data` — that rename is the
 * point: this database stops being only a backtest warehouse and becomes the market data
 * source of record, so its operational tables belong here rather than beside it.
 *
 * Consequence for this file: nothing in it names a database. It is run against whichever
 * database MDS_DATABASE points at, so the rename is a connection-string change and not a
 * migration. See README §"The Back_Test -> Market_Data rename".
 *
 * Three tables, as specified: SymbolPriceCache, DailySnapshot, IndicatorCache. Two more arrived
 * with the EODHD egress routes (2026-11-12): IntradayBar5Min and BulkSnapshotPull. A sixth,
 * IntradayWindowPull (2026-11-27), records which intraday paging windows a vendor pull covered.
 *
 * Idempotent: safe to re-run. Everything uses CREATE ... IF NOT EXISTS style
 * guards because the daily job calls ensure_schema() on every start.
 *
 * WHY THESE SHAPES
 *
 * SymbolPriceCache holds the latest known price per symbol, keyed (symbol, exchange).
 * The exchange is in the key because AAPL.US and AAPL.AU are different instruments and
 * a bare-symbol key would let one overwrite the other.
 *
 * It carries PreviousClose and ChangePct beyond the five columns originally specified,
 * because the morning scan's whole question is "how far has this moved since the close",
 * and computing that from a stored price alone would need a second table. Storing the
 * provider's own previousClose beside the price keeps the pair atomic: they were
 * observed together and must not be joined from different sessions.
 *
 * Bid/Ask are kept from the original spec and will be NULL: EODHD's /real-time/ payload
 * carries open/high/low/close/previousClose/volume but no quote side. The columns cost
 * nothing and document that the absence is a vendor fact, not an omission.
 *
 * DailySnapshot is the daily bar series, one row per symbol per exchange per session. It is
 * keyed (SymbolCode, Exchange, SnapshotDate) in that order so "the last N sessions for one
 * symbol on one exchange" is a clustered seek -- the exact access path an ATR read needs. The
 * exchange is in the key because a bare ticker is not unique: the same code can be an ASX
 * listing and a US one, and a symbol-only key lets one exchange's row overwrite the other's
 * without a word.
 *
 * The exchange has no default, on any of the three tables. A row filed under the wrong exchange
 * is indistinguishable from a right one, so the database does not invent one: every writer
 * must state it, and a write that does not is refused rather than filed as US.
 *
 * IsAdjusted exists because the warehouse already carries both conventions and documents
 * the trap: Bar5Min is NOT split-adjusted while BarHourly is, and a split shows as a
 * jump (JDZG, 2026-03-23: $0.0928 against $20.925 the same day). An ATR mixing the two
 * is silently wrong, so every row states which it is.
 *
 * IndicatorCache is the precomputed ATR, so no trader recalculates it at 10:30. It holds
 * five periods: 14, 20 and 50 as specified, plus 22 and 26 because those are the two the
 * existing books actually read -- 22 is McTrader's Chandelier window and its preferred
 * stop ATR, and 26 is PortfolioAdvisor's MACD-V period. Atr20 and Atr50 are currently read
 * by nothing; they are here because they were asked for and cost a few microseconds.
 *
 * ReferencePrice and SessionsUsed travel with the values because percent is derived from
 * them: storing Atr22Pct as well would let it drift out of step with the price it was
 * measured against.
 */

SET NOCOUNT ON;

/* ------------------------------------------------------------------ */
/* 1. SymbolPriceCache — latest known price per instrument              */
/* ------------------------------------------------------------------ */
IF OBJECT_ID('dbo.SymbolPriceCache', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SymbolPriceCache (
        SymbolCode     varchar(24)   NOT NULL,
        Exchange       varchar(8)    NOT NULL,
        Price          decimal(18,6) NOT NULL,
        Bid            decimal(18,6) NULL,
        Ask            decimal(18,6) NULL,
        PreviousClose  decimal(18,6) NULL,
        ChangePct      decimal(10,4) NULL,
        Volume         bigint        NULL,
        AsOfUtc        datetime2     NULL,
        LastUpdatedUtc datetime2     NOT NULL,
        Source         varchar(16)   NOT NULL,
        CONSTRAINT PK_SymbolPriceCache PRIMARY KEY CLUSTERED (SymbolCode, Exchange)
    );

    /* The scan asks "everything I priced in the last five minutes"; without this the
       answer is a full scan of a table that grows to the whole US market. */
    CREATE NONCLUSTERED INDEX IX_SymbolPriceCache_Updated
        ON dbo.SymbolPriceCache (LastUpdatedUtc) INCLUDE (Price, PreviousClose);
END
GO

/* Volume arrived with todays-big-movers (2026-11-01): the providers were already
   returning it and the cache was throwing it away, so a mover could be ranked by
   percent and not by how much was actually traded. Guarded, so an existing database
   gains the column on the next start and a fresh one gets it from the CREATE above. */
IF COL_LENGTH('dbo.SymbolPriceCache', 'Volume') IS NULL
    ALTER TABLE dbo.SymbolPriceCache ADD Volume bigint NULL;
GO

/* The price cache's market column was called Venue while the two bar tables called the same
   thing Exchange. The API now says exchange everywhere, so the cache follows. sp_rename keeps
   the rows, the data and the clustered key; the guard lets a fresh database -- created with
   Exchange above -- skip it, and the COL_LENGTH check makes a re-run safe. The index on
   (SymbolCode, Exchange) tracks the column rename, so nothing else has to be rebuilt. */
IF COL_LENGTH('dbo.SymbolPriceCache', 'Venue') IS NOT NULL
   AND COL_LENGTH('dbo.SymbolPriceCache', 'Exchange') IS NULL
BEGIN
    EXEC sp_rename 'dbo.SymbolPriceCache.Venue', 'Exchange', 'COLUMN';
END
GO

/* ------------------------------------------------------------------ */
/* 2. DailySnapshot — the daily bar series, one row per symbol-exchange-session */
/* ------------------------------------------------------------------ */
IF OBJECT_ID('dbo.DailySnapshot', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.DailySnapshot (
        SymbolCode   varchar(24)   NOT NULL,
        Exchange     varchar(8)    NOT NULL,
        SnapshotDate date          NOT NULL,
        [Open]       decimal(18,6) NOT NULL,
        [High]       decimal(18,6) NOT NULL,
        [Low]        decimal(18,6) NOT NULL,
        [Close]      decimal(18,6) NOT NULL,
        [RawClose]   decimal(18,6) NULL,
        Volume       bigint        NOT NULL CONSTRAINT DF_DailySnapshot_Volume DEFAULT (0),
        Source       varchar(16)   NOT NULL CONSTRAINT DF_DailySnapshot_Source DEFAULT ('eod-bulk'),
        IsAdjusted   bit           NOT NULL CONSTRAINT DF_DailySnapshot_IsAdjusted DEFAULT (1),
        LoadedUtc    datetime2     NOT NULL CONSTRAINT DF_DailySnapshot_LoadedUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_DailySnapshot PRIMARY KEY CLUSTERED (SymbolCode, Exchange, SnapshotDate)
    );

    /* A dated whole-market read (the backfill, and the "who moved today" query) scans by
       date rather than by symbol. */
    CREATE NONCLUSTERED INDEX IX_DailySnapshot_Date
        ON dbo.DailySnapshot (SnapshotDate) INCLUDE ([Close], [High], [Low]);
END
GO

/* ------------------------------------------------------------------ */
/* 3. IndicatorCache — the precomputed ATR                            */
/* ------------------------------------------------------------------ */
IF OBJECT_ID('dbo.IndicatorCache', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.IndicatorCache (
        SymbolCode     varchar(24)   NOT NULL,
        Exchange       varchar(8)    NOT NULL,
        Atr14          decimal(18,6) NULL,
        Atr20          decimal(18,6) NULL,
        Atr22          decimal(18,6) NULL,
        Atr26          decimal(18,6) NULL,
        Atr50          decimal(18,6) NULL,
        ReferencePrice decimal(18,6) NULL,
        SessionsUsed   int           NULL,
        AsOfSession    date          NULL,
        Method         varchar(12)   NOT NULL CONSTRAINT DF_IndicatorCache_Method DEFAULT ('tr'),
        Smoothing      varchar(12)   NOT NULL CONSTRAINT DF_IndicatorCache_Smoothing DEFAULT ('simple'),
        UpdatedUtc     datetime2     NOT NULL CONSTRAINT DF_IndicatorCache_UpdatedUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_IndicatorCache PRIMARY KEY CLUSTERED (SymbolCode, Exchange)
    );
END
GO

/* ------------------------------------------------------------------ */
/* 4. Self-documentation, following this database's own convention     */
/* ------------------------------------------------------------------ */
/* Every other table in Back_Test carries a TableDoc row and ColumnDoc rows for the
   columns that are not self-explanatory. A new table without them is the one thing
   that would look out of place here. */

IF NOT EXISTS (SELECT 1 FROM dbo.TableDoc WHERE TableName = 'SymbolPriceCache')
    INSERT INTO dbo.TableDoc (TableName, Grain, Purpose, RowCountNote, DataSource)
    VALUES ('SymbolPriceCache',
            'one row per symbol per exchange',
            'LATEST KNOWN PRICE, written by D:\McTrader_Market_Data_Service. Operational, not historical: a row is overwritten in place when the price is refreshed, so this table holds one price per instrument and no history. Read it when you want the current price; never join it to a past session, because the row carries no record of what it said yesterday. Source=''eodhd''; LastUpdatedUtc is when this service fetched it, AsOfUtc is when the vendor observed it and can be older.',
            'grows to the priced universe (~2.8k rows)', 'measured');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.TableDoc WHERE TableName = 'DailySnapshot')
    INSERT INTO dbo.TableDoc (TableName, Grain, Purpose, RowCountNote, DataSource)
    VALUES ('DailySnapshot',
            'one row per symbol per exchange per session',
            'Daily OHLCV, appended once per session by D:\McTrader_Market_Data_Service from EODHD /eod-bulk-last-day. Close is adjusted_close where the vendor supplies it (IsAdjusted=1), matching BarHourly''s convention and never mixed with Bar5Min, which is unadjusted. RawClose is the unadjusted close and may be NULL where it is not known (the BarHourly seed). This is the series ATR is computed from; IndicatorCache holds the result.',
            'universe x sessions', 'measured');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.TableDoc WHERE TableName = 'IndicatorCache')
    INSERT INTO dbo.TableDoc (TableName, Grain, Purpose, RowCountNote, DataSource)
    VALUES ('IndicatorCache',
            'one row per symbol per exchange',
            'PRECOMPUTED ATR, so no trader recalculates it at entry time. Method ''tr'' is gap-inclusive true range max(H-L, |H-prevClose|, |L-prevClose|); ''high_low'' is H-L only, which is NOT what any McTrader/PaperTrader implementation uses and narrows a stop. Smoothing ''simple'' is the mean of the last N true ranges (what the two stop books use); ''wilder'' is Wilder''s recursion. Percent is derived: Atr / ReferencePrice * 100.',
            'one row per symbol with enough history', 'derived');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IndicatorCache' AND ColumnName = 'Method')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IndicatorCache', 'Method', 'varchar(12)', 'enum', 
            'tr = gap-inclusive true range; high_low = H-L only.',
            'The two differ by a median 4.3% and up to 25.8% on gappy names, so a stored ATR without this is not reproducible.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IndicatorCache' AND ColumnName = 'Smoothing')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IndicatorCache', 'Smoothing', 'varchar(12)', 'enum',
            'simple = mean of the last N true ranges; wilder = Wilder recursion.',
            'simple is what PaperTrader and Mini-McTrader use for their stops. wilder is what technical_utils.wilder_atr_series and RegimeService use. Median difference 3.2%.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IndicatorCache' AND ColumnName = 'ReferencePrice')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IndicatorCache', 'ReferencePrice', 'decimal(18,6)', 'price',
            'The close the ATR was measured against.',
            'Percent is derived from this, not stored: Atr / ReferencePrice * 100. Storing the percent as well would let it drift out of step with the price.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IndicatorCache' AND ColumnName = 'Atr22')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IndicatorCache', 'Atr22', 'decimal(18,6)', 'price',
            'ATR over 22 sessions.',
            'The period McTrader actually consumes: Chandelier window, and the preferred stop ATR in PositionGuards.resolve_atr_percent. Atr20 and Atr50 are carried because they were asked for but are read by nothing.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IndicatorCache' AND ColumnName = 'Atr26')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IndicatorCache', 'Atr26', 'decimal(18,6)', 'price',
            'ATR over 26 sessions.',
            'PortfolioAdvisor''s MACD-V divisor. Deliberately 26 and not 14: indicators.py records that the conventional 14 is the obvious mistake there because the ATR should match the MACD slow EMA.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'DailySnapshot' AND ColumnName = 'IsAdjusted')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('DailySnapshot', 'IsAdjusted', 'bit', 'flag',
            '1 = Close is split-adjusted (EODHD adjusted_close); 0 = Close is the raw close.',
            'Never mix 1 and 0 rows in one ATR: a split reads as a catastrophic move. Matches BarHourly (adjusted), not Bar5Min (unadjusted). RawClose is independent of this flag and is always the traded close.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'DailySnapshot' AND ColumnName = 'RawClose')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('DailySnapshot', 'RawClose', 'decimal(18,6)', 'price',
            'The unadjusted close the market actually traded.',
            'Close answers "what is the adjusted series"; RawClose answers "what price printed", and candle bodies, structure and orders read the second. NULL means not known: the free BarHourly seed is split-adjusted only, and rows written before 2026-11-02 are filled by the service''s first on-demand re-pull for a symbol. Never treat NULL as zero or as Close without saying so at the call site.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'SymbolPriceCache' AND ColumnName = 'PreviousClose')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('SymbolPriceCache', 'PreviousClose', 'decimal(18,6)', 'price',
            'The vendor''s own previous close, stored with the price.',
            'Stored beside the price rather than joined from DailySnapshot so the pair is atomic: they were observed together. The morning scan''s question is ChangePct, and computing it from a price and a separately-fetched close is how two tapes get mixed.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'SymbolPriceCache' AND ColumnName = 'AsOfUtc')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('SymbolPriceCache', 'AsOfUtc', 'datetime2', 'UTC instant',
            'When the vendor observed the price.',
            'Not when this service fetched it -- that is LastUpdatedUtc. EODHD''s US real-time stamp was measured running well behind the fetch, so the two ages answer different questions and both are stored.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'SymbolPriceCache' AND ColumnName = 'Bid')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('SymbolPriceCache', 'Bid', 'decimal(18,6)', 'price',
            'Always NULL on this vendor.',
            'EODHD''s /real-time/ payload carries open/high/low/close/previousClose/volume but no quote side. The column exists so the absence is a recorded vendor fact rather than a missing feature.');
GO


/* ------------------------------------------------------------------ */
/* View: SymbolPriceCache in local time                                */
/* ------------------------------------------------------------------ */
/* The two timestamp columns record when the *vendor* observed the price and when this service fetched
 * it. Those are instants, and UTC is the honest frame for an instant -- which is why the caches stayed
 * UTC when the logging and usage tables moved to local time. What was missing was a way to read them
 * without doing the arithmetic by hand, and a view is the right size for that: no storage, cannot go
 * stale, and the stored values are untouched.
 *
 * The conversion labels the naive datetime2 as UTC and then converts it to the zone, applying the DST
 * rules in force on THAT ROW's date:
 *
 *     CAST((x AT TIME ZONE 'UTC') AT TIME ZONE 'AUS Eastern Standard Time' AS datetime2(7))
 *
 * A single SYSDATETIMEOFFSET() offset would be wrong for every row written in the other half of the
 * year. datetime2(7) rather than (3) so the conversion is exact and can be checked with an equality.
 *
 * The zone is hard-coded because SQL Server has no portable "this machine's Windows zone" function.
 * If this instance moves timezone, this view has to move with it.
 */
CREATE OR ALTER VIEW dbo.SymbolPriceCacheLocal
AS
SELECT
    SymbolCode,
    Exchange,
    Price,
    Bid,
    Ask,
    PreviousClose,
    ChangePct,
    -- The stored instants, unchanged and still named for what they are.
    AsOfUtc,
    LastUpdatedUtc,
    -- The same instants as this site's wall clock. The names deliberately drop the "Utc" suffix:
    -- a column called AsOfUtc holding Sydney time is how a reader gets misled.
    CAST((AsOfUtc AT TIME ZONE 'UTC') AT TIME ZONE 'AUS Eastern Standard Time' AS datetime2(7))
        AS AsOfLocal,
    CAST((LastUpdatedUtc AT TIME ZONE 'UTC') AT TIME ZONE 'AUS Eastern Standard Time' AS datetime2(7))
        AS LastUpdatedLocal,
    -- For one hour a year local time is ambiguous; this says which side of the change a row is on.
    DATEPART(TZOFFSET, (LastUpdatedUtc AT TIME ZONE 'UTC') AT TIME ZONE 'AUS Eastern Standard Time')
        AS LastUpdatedOffsetMinutes,
    Source
FROM dbo.SymbolPriceCache
GO

/* ------------------------------------------------------------------ */
/* 5. Exchange on the bar tables (2026-11-01)                          */
/* ------------------------------------------------------------------ */
/* A bare ticker is not unique: the same code can be an ASX listing and a US one, and with
   a symbol-only key the two overwrite each other -- the US pull silently replacing the AU
   row for the same date. Both bar tables are keyed with the exchange from here on, and every
   writer states it: a write that omits the exchange is refused rather than filed as US,
   because "unknown" and "US" are not the same claim.

   Guarded twice over: the column is added only when absent, and the primary key is rebuilt
   only when it does not already include Exchange. The backfill runs in the same batch as the
   key rebuild, so it happens once rather than on every start. It moves a row only when the
   price cache knows that symbol as AU and knows it as nothing else -- a symbol known on both
   exchanges is left as US rather than guessed at. On the live database it found 18,363 rows
   that had been AU all along and were indistinguishable from US ones. */

IF COL_LENGTH('dbo.DailySnapshot', 'Exchange') IS NULL
    ALTER TABLE dbo.DailySnapshot ADD Exchange varchar(8) NOT NULL
        CONSTRAINT DF_DailySnapshot_Exchange DEFAULT ('US');
GO

IF (SELECT COUNT(*) FROM sys.index_columns ic
      JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
     WHERE i.name = 'PK_DailySnapshot' AND ic.is_included_column = 0) = 2
BEGIN
    ALTER TABLE dbo.DailySnapshot DROP CONSTRAINT PK_DailySnapshot;
    ALTER TABLE dbo.DailySnapshot ADD CONSTRAINT PK_DailySnapshot
        PRIMARY KEY CLUSTERED (SymbolCode, Exchange, SnapshotDate);

    UPDATE d
       SET Exchange = 'AU'
      FROM dbo.DailySnapshot d
     WHERE EXISTS (SELECT 1 FROM dbo.SymbolPriceCache p
                    WHERE p.SymbolCode = d.SymbolCode AND p.Exchange = 'AU')
       AND NOT EXISTS (SELECT 1 FROM dbo.SymbolPriceCache p
                        WHERE p.SymbolCode = d.SymbolCode AND p.Exchange = 'US');
END
GO

IF COL_LENGTH('dbo.IndicatorCache', 'Exchange') IS NULL
    ALTER TABLE dbo.IndicatorCache ADD Exchange varchar(8) NOT NULL
        CONSTRAINT DF_IndicatorCache_Exchange DEFAULT ('US');
GO

IF (SELECT COUNT(*) FROM sys.index_columns ic
      JOIN sys.indexes i ON i.object_id = ic.object_id AND i.index_id = ic.index_id
     WHERE i.name = 'PK_IndicatorCache' AND ic.is_included_column = 0) = 1
BEGIN
    ALTER TABLE dbo.IndicatorCache DROP CONSTRAINT PK_IndicatorCache;
    ALTER TABLE dbo.IndicatorCache ADD CONSTRAINT PK_IndicatorCache
        PRIMARY KEY CLUSTERED (SymbolCode, Exchange);
END
GO

/* The column is added with a temporary default because SQL Server needs one to fill the
   rows that already exist. It does not stay. A default turns "this writer forgot the exchange"
   into "this row is US" -- a claim the writer never made, and the exact silent mislabel the
   key exists to prevent. After this, a write without an exchange fails instead. */

IF EXISTS (SELECT 1 FROM sys.default_constraints
            WHERE name = 'DF_DailySnapshot_Exchange'
              AND parent_object_id = OBJECT_ID('dbo.DailySnapshot'))
    ALTER TABLE dbo.DailySnapshot DROP CONSTRAINT DF_DailySnapshot_Exchange;
GO

IF EXISTS (SELECT 1 FROM sys.default_constraints
            WHERE name = 'DF_IndicatorCache_Exchange'
              AND parent_object_id = OBJECT_ID('dbo.IndicatorCache'))
    ALTER TABLE dbo.IndicatorCache DROP CONSTRAINT DF_IndicatorCache_Exchange;
GO

/* This block looks for the old name on purpose: sp_rename renames a column, not the default
   bound to it, so a database that predates the rename still carries
   DF_SymbolPriceCache_Venue. Looking for the new name would leave that default in place. */
IF EXISTS (SELECT 1 FROM sys.default_constraints
            WHERE name = 'DF_SymbolPriceCache_Venue'
              AND parent_object_id = OBJECT_ID('dbo.SymbolPriceCache'))
    ALTER TABLE dbo.SymbolPriceCache DROP CONSTRAINT DF_SymbolPriceCache_Venue;
GO

/* The documentation follows the change. A grain that changed has to say so, or the next
   reader trusts a sentence that is no longer true -- and the doc rows are written after the
   migration, so they cannot describe a column that is not there. */

UPDATE dbo.TableDoc SET Grain = 'one row per symbol per exchange per session'
 WHERE TableName = 'DailySnapshot' AND Grain = 'one row per symbol per session';
GO

UPDATE dbo.TableDoc SET Grain = 'one row per symbol per exchange'
 WHERE TableName = 'IndicatorCache' AND Grain = 'one row per symbol';
GO

/* These three rows were written while the cache column was still called Venue. The rename
   did not change the grain, so only the wording has to follow; WITHOUT this an existing
   database keeps describing a column that no longer exists. */
UPDATE dbo.TableDoc SET Grain = 'one row per symbol per exchange'
 WHERE TableName = 'SymbolPriceCache' AND Grain = 'one row per symbol per venue';
GO

UPDATE dbo.TableDoc SET Grain = 'one row per symbol per exchange per session'
 WHERE TableName = 'DailySnapshot' AND Grain = 'one row per symbol per venue per session';
GO

UPDATE dbo.TableDoc SET Grain = 'one row per symbol per exchange'
 WHERE TableName = 'IndicatorCache' AND Grain = 'one row per symbol per venue';
GO

/* ------------------------------------------------------------------ */
/* 6. RawClose on DailySnapshot (2026-11-02)                          */
/* ------------------------------------------------------------------ */
/* Close stores EODHD's adjusted_close while Open/High/Low stay raw, so a candle body read
   from Close is on a different scale from its own wicks. RawClose carries the traded close
   beside it. Existing rows are left NULL and are filled by the service's first on-demand
   re-pull for a symbol (the /bars cache-hit rule refuses a window that is not raw-complete);
   a whole-market re-pull would cost 100 units per session for a column only requested
   symbols need.

   Nullable on purpose: Back_Test.BarHourly is split-adjusted only, so seed rows have no raw
   close to copy, and NULL says "not known" rather than inventing one. The MERGE preserves a
   known RawClose when a raw-less source rewrites the row. */

IF COL_LENGTH('dbo.DailySnapshot', 'RawClose') IS NULL
    ALTER TABLE dbo.DailySnapshot ADD [RawClose] decimal(18,6) NULL;
GO

UPDATE dbo.TableDoc
   SET Purpose = 'Daily OHLCV, appended once per session by D:\McTrader_Market_Data_Service from EODHD /eod-bulk-last-day. Close is adjusted_close where the vendor supplies it (IsAdjusted=1), matching BarHourly''s convention and never mixed with Bar5Min, which is unadjusted. RawClose is the unadjusted close and may be NULL where it is not known (the BarHourly seed). This is the series ATR is computed from; IndicatorCache holds the result.'
 WHERE TableName = 'DailySnapshot'
   AND Purpose NOT LIKE '%RawClose%';
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'DailySnapshot' AND ColumnName = 'Exchange')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('DailySnapshot', 'Exchange', 'varchar(8)', 'exchange code',
            'Which listing the bar belongs to: US, AU, ... (the vendor''s exchange code).',
            'Part of the clustered key, because a bare ticker is not unique: the same code can be an ASX listing and a US one, and without the exchange one pull overwrites the other. Rows written before 2026-11-01 were backfilled from the price cache, so a row dated before then can only be trusted for its exchange when the symbol was known on one exchange.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IndicatorCache' AND ColumnName = 'Exchange')
BEGIN
    /* Every ATR in the cache predates the exchange key: it was computed under a symbol-only
       key, so it is either labelled with the wrong exchange or has both exchanges' bars mixed
       into one number. A derived value whose series is unknown is not worth keeping -- it
       rebuilds from the daily refresh, or from /atr on demand. The ColumnDoc row below is
       written in the same batch, so it is what marks this cleanup as done. */
    DELETE FROM dbo.IndicatorCache;

    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IndicatorCache', 'Exchange', 'varchar(8)', 'exchange code',
            'The exchange whose daily series the ATR was measured on.',
            'Part of the primary key. An ATR is a property of one exchange''s series: mixing an ASX bar into a US series reads the currency difference as a move, and a symbol-only key would serve whichever row the database returned first.');
END
GO

/* The ASX bulk pull gets its own tariff row.

   dbo.EODHDUsage is keyed by RequestType, and refresh.is_fresh("AU") reads the row named
   /eod-bulk-last-day/AU. Before this row existed the client filed every bulk pull as /US,
   so an AU refresh never looked fresh and every restart re-spent 100 units.

   The price is carried from the same endpoint measured flat at 100 across US 50,234, LSE
   7,082 and AS 527 rows -- a 95x spread in row count, all +100, so it is per call rather
   than per row. AU itself was not in that run, so Is_Estimated is 1 until one AU pull is
   reconciled against the vendor's free /user counter, at which point it flips to 0.

   The INSERT is dynamic because dbo.RequestTypes is an estate table this script does not
   create: naming it in the batch itself would fail to compile on a database without it,
   where the service otherwise runs (recording the call at cost 0, with a warning). */

IF OBJECT_ID('dbo.RequestTypes', 'U') IS NOT NULL
    EXEC sp_executesql N'
        IF NOT EXISTS (SELECT 1 FROM dbo.RequestTypes WHERE RequestType = N''/eod-bulk-last-day/AU'')
            INSERT INTO dbo.RequestTypes
                (RequestType, Endpoint, CostBasis, CostEach, MeasuredAt, Evidence, Note, Is_Estimated)
            VALUES
                (N''/eod-bulk-last-day/AU'', N''/eod-bulk-last-day/{market}'', N''flat'', 100,
                 ''2026-10-17'',
                 N''Carried from the same endpoint measured flat at 100 across US 50,234, LSE 7,082 and AS 527 rows; an AU pull itself was not in that run.'',
                 N''Separate from /eod-bulk-last-day/US so EODHDUsage names the market that was pulled and refresh.is_fresh(AU) reads the AU row rather than the US one.'',
                 1);';
GO

/* ------------------------------------------------------------------ */
/* 7. IntradayBar5Min — the owned 5-minute tape (2026-11-12)           */
/* ------------------------------------------------------------------ */
/* The vendor's native intraday interval is 5m. Every larger timeframe the intraday endpoint
   serves is derived on read, so this table holds one row per 5m bar and nothing derived:
   storing the 4H buckets beside their own inputs would let the two disagree after a re-pull.

   Owned rather than read from dbo.Bar5Min. The estate tape is unadjusted, US-only, its newest
   row is 2026-10-30, and its provenance per symbol is not knowable from the table -- serving it
   would make a days-old bar indistinguishable from a fresh one. A table written only by the
   endpoint has one writer, one meaning and one TTL.

   Adjusted is stored, not assumed, so a future adjusted source cannot silently mix scales
   inside one series. The table is pruned by MDS_INTRADAY_RETENTION_DAYS (default 30): at
   200 symbols x 78 bars x 60 sessions it is ~936,000 rows, which must not grow unbounded. */

IF OBJECT_ID('dbo.IntradayBar5Min', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.IntradayBar5Min (
        Exchange    varchar(8)    NOT NULL,
        SymbolCode  varchar(24)   NOT NULL,
        TsUtc       datetime2(0)  NOT NULL,
        [Open]      decimal(18,6) NOT NULL,
        [High]      decimal(18,6) NOT NULL,
        [Low]       decimal(18,6) NOT NULL,
        [Close]     decimal(18,6) NOT NULL,
        Volume      bigint        NOT NULL CONSTRAINT DF_IntradayBar5Min_Volume DEFAULT (0),
        Adjusted    bit           NOT NULL CONSTRAINT DF_IntradayBar5Min_Adjusted DEFAULT (0),
        FetchedUtc  datetime2     NOT NULL CONSTRAINT DF_IntradayBar5Min_FetchedUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_IntradayBar5Min PRIMARY KEY CLUSTERED (Exchange, SymbolCode, TsUtc)
    );

    CREATE NONCLUSTERED INDEX IX_IntradayBar5Min_Symbol
        ON dbo.IntradayBar5Min (SymbolCode, Exchange, TsUtc DESC);
END
GO

/* The retention prune deletes by TsUtc alone, and TsUtc is not a leading column of the
   primary key or of IX_IntradayBar5Min_Symbol. Without this index every prune scans the
   whole tape, taking update locks across rows a concurrent MERGE is writing -- which is how
   /bars/intraday deadlocked against itself. The guard is deliberately outside the CREATE
   TABLE block above: ensure_schema runs this script on every start, so a database created
   before this index existed gains it on the next boot. */
IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
     WHERE object_id = OBJECT_ID('dbo.IntradayBar5Min')
       AND name = 'IX_IntradayBar5Min_TsUtc'
)
    CREATE NONCLUSTERED INDEX IX_IntradayBar5Min_TsUtc
        ON dbo.IntradayBar5Min (TsUtc);
GO

IF NOT EXISTS (SELECT 1 FROM dbo.TableDoc WHERE TableName = 'IntradayBar5Min')
    INSERT INTO dbo.TableDoc (TableName, Grain, Purpose, RowCountNote, DataSource)
    VALUES ('IntradayBar5Min',
            'one row per symbol per exchange per 5-minute bar',
            'The owned 5-MINUTE INTRADAY TAPE, written by D:\McTrader_Market_Data_Service from EODHD /intraday?interval=5m. Native 5m rows only: 15m, 30m, 1h and 4h bars are derived on read from this series, never stored, so a derived bar can never disagree with the bars it came from. NOT split-adjusted: the vendor intraday tape is unadjusted, which is why Adjusted is stored rather than assumed. Deliberately separate from dbo.Bar5Min, which is the estate tape (unadjusted, US-only, last written 2026-10-30).',
            '~200 symbols x 78 bars x 60 sessions; pruned to MDS_INTRADAY_RETENTION_DAYS (default 30)',
            'measured');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IntradayBar5Min' AND ColumnName = 'TsUtc')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IntradayBar5Min', 'TsUtc', 'datetime2(0)', 'UTC instant',
            'The 5-minute bar''s opening instant.',
            'Part of the clustered key. A bucket keeps its first bar''s instant, so a 4H bar is dated by the bar that opened it, in exchange-local time at the API. Stored as naive UTC; the endpoint converts to the exchange zone for the response''s `d`.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IntradayBar5Min' AND ColumnName = 'Adjusted')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IntradayBar5Min', 'Adjusted', 'bit', 'flag',
            '0 = the close is the traded price; 1 = split-adjusted.',
            'EODHD''s intraday tape is unadjusted, so every row this service writes is 0 and the API reports adjusted:false for the whole series. Never mix 0 and 1 rows in one series: a split reads as a catastrophic move.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IntradayBar5Min' AND ColumnName = 'FetchedUtc')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IntradayBar5Min', 'FetchedUtc', 'datetime2', 'UTC instant',
            'When this service fetched the bar from the vendor.',
            'The freshness the intraday endpoint''s TTL (MDS_INTRADAY_TTL_SECONDS, default 300) reads. A re-fetch of the same bar updates it in place; TsUtc is the bar''s own time and does not move.');
GO

/* ------------------------------------------------------------------ */
/* 8. BulkSnapshotPull — the completeness marker (2026-11-12)          */
/* ------------------------------------------------------------------ */
/* A row in DailySnapshot says "this symbol traded that day". It does not say "this market was
   fully pulled that day", and the difference is load-bearing: the latest session can hold 1,881
   rows against the ~27,714 codes a completed pull writes, and a partial set silently changes
   every derived return that reads it. This table is the completeness fact, written after a pull
   returns and only when the pull is whole.

   Deliberately separate from DailySnapshot rather than a flag on it: the fact is per market and
   per session, not per symbol.

   The column is Market, not Exchange, because the bulk pull is keyed by the vendor's market
   parameter and the endpoint's response uses the same word.

   [RowCount] is bracketed because ROWCOUNT is a T-SQL keyword: unbracketed, the CREATE fails to
   parse and -- because the whole script runs in one transaction -- that failure rolls back both
   new tables. Same convention as [Open], [High], [Low] and [Close] above. */

IF OBJECT_ID('dbo.BulkSnapshotPull', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.BulkSnapshotPull (
        Market       varchar(8)  NOT NULL,
        SessionDate  date        NOT NULL,
        [RowCount]   int         NOT NULL,
        Provider     varchar(16) NOT NULL,
        CompletedUtc datetime2   NOT NULL CONSTRAINT DF_BulkSnapshotPull_CompletedUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_BulkSnapshotPull PRIMARY KEY CLUSTERED (Market, SessionDate)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM dbo.TableDoc WHERE TableName = 'BulkSnapshotPull')
    INSERT INTO dbo.TableDoc (TableName, Grain, Purpose, RowCountNote, DataSource)
    VALUES ('BulkSnapshotPull',
            'one row per market per completed session pull',
            'THE COMPLETENESS MARKER for a whole-market daily pull, written by D:\McTrader_Market_Data_Service POST /bars/bulk. A row says the market''s whole session was pulled, which is a different claim from a DailySnapshot row (that one only says a symbol traded). POST /bars/bulk serves a cached session only when this table records the pull as complete; a pull materially below the previous completed session''s row count is upserted but unmarked, and its key is returned in the response''s partial list. A crash between the upsert and this marker leaves the session unmarked, which is the safe direction: a refetch, not a wrong answer.',
            'one row per market per session pulled on demand',
            'measured');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'BulkSnapshotPull' AND ColumnName = 'RowCount')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('BulkSnapshotPull', 'RowCount', 'int', 'rows',
            'How many codes the completed pull wrote for this market and session.',
            'The baseline the next pull''s completeness check compares against. A pull whose count is far below it is a partial write, not a quiet market. The live gap that justifies this column: 1,881 rows in DailySnapshot against ~27,714 in a completed pull.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'BulkSnapshotPull' AND ColumnName = 'Market')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('BulkSnapshotPull', 'Market', 'varchar(8)', 'market code',
            'The vendor market parameter that was pulled: US or AU.',
            'Called Market rather than Exchange because that is the parameter /eod-bulk-last-day takes and the word POST /bars/bulk answers with. Part of the clustered key: one completeness fact per market per session.');
GO

/* ------------------------------------------------------------------ */
/* 9. IntradayWindowPull — the intraday paging marker (2026-11-27)     */
/* ------------------------------------------------------------------ */
/* A window narrower than `limit` cannot be proved complete by its bar count: the tape holding
   fewer buckets than were asked for is equally consistent with "this window holds that many"
   and "this window was never fetched". That ambiguity made the settled-window exemption serve an
   empty answer for a window nobody had pulled. This table is the missing fact: the vendor was
   asked for exactly [FromDate, ToDate] for this series and answered BarCount native 5m rows.

   Zero is recorded on purpose. A closed holiday window that answered with no bars is a fact
   about the window; without the row, every scroll past it would re-ask the vendor and re-bill
   for the same emptiness.

   Exact match, not containment: a pull is evidence for the window it was asked for. A wider pull
   is not evidence for a narrower one, because the vendor may have had no rows for the narrower
   window at the time it answered.

   FromDate is the pruning key. The tape is pruned at MDS_INTRADAY_RETENTION_DAYS, and a marker
   whose window begins at or before that edge can no longer be trusted -- the rows it attests may
   already be gone. Deleting it forces a refetch, which is the safe direction. */

IF OBJECT_ID('dbo.IntradayWindowPull', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.IntradayWindowPull (
        Exchange   varchar(8)  NOT NULL,
        SymbolCode varchar(24) NOT NULL,
        FromDate   date        NOT NULL,
        ToDate     date        NOT NULL,
        BarCount   int         NOT NULL,
        Provider   varchar(16) NOT NULL,
        PulledUtc  datetime2   NOT NULL CONSTRAINT DF_IntradayWindowPull_PulledUtc DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_IntradayWindowPull PRIMARY KEY CLUSTERED
            (Exchange, SymbolCode, FromDate, ToDate)
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM dbo.TableDoc WHERE TableName = 'IntradayWindowPull')
    INSERT INTO dbo.TableDoc (TableName, Grain, Purpose, RowCountNote, DataSource)
    VALUES ('IntradayWindowPull',
            'one row per symbol per exchange per completed intraday window pull',
            'THE COMPLETENESS MARKER for one intraday paging window, written by D:\McTrader_Market_Data_Service POST /bars/intraday after a vendor pull. A row says the vendor was asked for exactly [FromDate, ToDate] and answered BarCount native 5-minute rows. The endpoint serves a settled window from the tape only when this row exists: a window narrower than `limit` holds fewer buckets than were asked for even after a complete pull, so bar count alone cannot distinguish it from a window never fetched. Zero is recorded for a closed window that answered with no bars. Exact match, never containment. Pruned with the tape at MDS_INTRADAY_RETENTION_DAYS.',
            'one row per (symbol, exchange, window) pulled; bounded by distinct scroll windows, not by bars',
            'measured');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IntradayWindowPull' AND ColumnName = 'BarCount')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IntradayWindowPull', 'BarCount', 'int', 'native 5m rows',
            'How many native 5-minute rows the vendor returned for this exact window.',
            'Zero is a fact, not a miss: a holiday or a non-trading symbol is remembered so the window is not re-billed on every scroll. The count is not compared with `limit` -- a one-session window can hold fewer buckets than the caller asked for and still be complete.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IntradayWindowPull' AND ColumnName = 'FromDate')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IntradayWindowPull', 'FromDate', 'date', 'exchange-local session date',
            'The oldest session date of the window the pull was asked for, inclusive.',
            'Part of the clustered key and the pruning key. Markers whose FromDate is at or before the tape''s retention edge are deleted with the tape: the rows the pull wrote may already have been pruned, so the marker would vouch for history the service no longer owns.');
GO

IF NOT EXISTS (SELECT 1 FROM dbo.ColumnDoc WHERE TableName = 'IntradayWindowPull' AND ColumnName = 'PulledUtc')
    INSERT INTO dbo.ColumnDoc (TableName, ColumnName, DataType, Unit, Meaning, Notes)
    VALUES ('IntradayWindowPull', 'PulledUtc', 'datetime2', 'UTC instant',
            'When the pull completed, from the database''s clock.',
            'A re-pull of the same window updates the count and this instant in place. The settled-window exemption ignores it; a live window uses it only as the same TTL the tape uses.');
GO

/* The screener's tariff row.

   POST /screener and each uncached POST /profile symbol bill 5 flat. The figure is measured:
   README.md records a live ledger row of 108 screener calls costing 540 units, and the usage
   fixture already prices the row (src/usage.rs). Is_Estimated is 0 for that reason.

   Guarded like the AU bulk block: an existing row is left alone, because dbo.RequestTypes is
   the authority and a re-measured price is a row update, not a release. The INSERT is dynamic
   for the same reason as that block -- naming the table in the batch would fail on a database
   that does not have it, where the service still runs and records the call at cost 0. */

IF OBJECT_ID('dbo.RequestTypes', 'U') IS NOT NULL
    EXEC sp_executesql N'
        IF NOT EXISTS (SELECT 1 FROM dbo.RequestTypes WHERE RequestType = N''/screener'')
            INSERT INTO dbo.RequestTypes
                (RequestType, Endpoint, CostBasis, CostEach, MeasuredAt, Evidence, Note, Is_Estimated)
            VALUES
                (N''/screener'', N''/screener'', N''flat'', 5,
                 ''2026-11-12'',
                 N''Measured: the estate ledger shows 108 screener calls costing 540 units (5 each), and the /profile fan-out is one pinned screener call per uncached symbol.'',
                 N''Flat 5 per call, whatever the row count and whatever the limit. POST /screener bills once per request; POST /profile bills once per uncached symbol.'',
                 0);';
GO

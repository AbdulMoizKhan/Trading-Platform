-- Trading-Platform · PSX spot-market database
-- Schema v1: instrument master
--
-- first_seen / last_seen exist for a specific reason: PSX's symbol list changes
-- as companies list, delist, and get suspended. Screening or backtesting against
-- only *today's* list selects survivors. Snapshotting the list and tracking when
-- each symbol was present is what makes a point-in-time universe possible later.

CREATE TABLE IF NOT EXISTS instrument (
    symbol       text        PRIMARY KEY,
    name         text        NOT NULL,
    sector_name  text,
    is_etf       boolean     NOT NULL DEFAULT false,
    is_debt      boolean     NOT NULL DEFAULT false,
    is_equity    boolean     GENERATED ALWAYS AS (NOT is_etf AND NOT is_debt) STORED,
    first_seen   date        NOT NULL DEFAULT CURRENT_DATE,
    last_seen    date        NOT NULL DEFAULT CURRENT_DATE
);

CREATE INDEX IF NOT EXISTS instrument_equity_idx ON instrument (is_equity) WHERE is_equity;
CREATE INDEX IF NOT EXISTS instrument_sector_idx ON instrument (sector_name);

COMMENT ON TABLE  instrument            IS 'PSX instrument master, sourced from dps.psx.com.pk/symbols';
COMMENT ON COLUMN instrument.is_equity  IS 'Derived: neither debt nor ETF. The modelling universe.';
COMMENT ON COLUMN instrument.first_seen IS 'First date this symbol appeared in a /symbols snapshot';
COMMENT ON COLUMN instrument.last_seen  IS 'Most recent snapshot containing it; staleness implies delisting';

-- Idempotent upsert target for repeated snapshots.
CREATE TABLE IF NOT EXISTS instrument_load (
    symbol text, name text, sector_name text, is_etf boolean, is_debt boolean
);

-- ---------------------------------------------------------------------------
-- Schema v2: daily bars
--
-- PSX's /timeseries/eod feed returns [ts, close, volume, open] — there is NO
-- high or low. That is a property of the source, not an omission here; high/low
-- exist only in the live /market-watch snapshot, so they can be captured going
-- forward but not backfilled.
--
-- session_date is the PSX trading session (Asia/Karachi). Rows exist only for
-- real sessions, so the table itself is the trading calendar — never reindex
-- this to business-day frequency.

CREATE TABLE IF NOT EXISTS daily_bar (
    symbol        text             NOT NULL REFERENCES instrument (symbol),
    session_date  date             NOT NULL,
    open          double precision,
    close         double precision NOT NULL,
    volume        bigint           NOT NULL,
    PRIMARY KEY (symbol, session_date)
);

CREATE INDEX IF NOT EXISTS daily_bar_date_idx ON daily_bar (session_date);

COMMENT ON TABLE  daily_bar        IS 'Daily EOD bars from dps.psx.com.pk/timeseries/eod — close/open/volume only, no high/low';
COMMENT ON COLUMN daily_bar.open   IS 'Nullable: confirmed to equal the session first trade price, but not guaranteed present for every row';

CREATE TABLE IF NOT EXISTS daily_bar_load (
    symbol text, session_date date, open double precision,
    close double precision, volume bigint
);

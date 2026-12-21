#!/usr/bin/env bash
# Load staged EOD CSVs into daily_bar. Idempotent — re-running is a no-op for
# rows already present, so a partial fetch can be loaded and topped up later.
#
# Requires: setup.sh to have run first (instrument must exist; daily_bar has an
# FK to it, which is what stops a typo'd symbol from silently creating a ghost
# series).
set -euo pipefail

PGPORT="${PGPORT:-5433}"
DB="${DB:-trading_platform}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAGE="${STAGE:-$HERE/staging/eod}"
COMBINED="$HERE/staging/_all_bars.csv"

export PGPORT

if ! psql -d "$DB" -tAc "select 1" >/dev/null 2>&1; then
  echo "ERROR: cannot connect to database '$DB' on port $PGPORT." >&2
  echo "Run setup.sh first." >&2
  exit 1
fi

n_files=$(find "$STAGE" -maxdepth 1 -name '*.csv' | wc -l)
if [ "$n_files" -eq 0 ]; then
  echo "ERROR: no staged CSVs in $STAGE — run fetch_eod.py first." >&2
  exit 1
fi
echo "combining $n_files staged files..."
find "$STAGE" -maxdepth 1 -name '*.csv' -print0 | xargs -0 cat > "$COMBINED"
n_rows=$(wc -l < "$COMBINED")
echo "combined $n_rows rows -> $COMBINED"

psql -d "$DB" -v ON_ERROR_STOP=1 <<PSQL
TRUNCATE daily_bar_load;
\copy daily_bar_load (symbol, session_date, open, close, volume) FROM '$COMBINED' WITH (FORMAT csv, NULL '')

-- Only rows whose symbol is in the instrument master; report the rest rather
-- than letting the FK abort the whole load.
CREATE TEMP TABLE orphan AS
SELECT DISTINCT l.symbol FROM daily_bar_load l
LEFT JOIN instrument i USING (symbol) WHERE i.symbol IS NULL;

INSERT INTO daily_bar (symbol, session_date, open, close, volume)
SELECT l.symbol, l.session_date, l.open, l.close, l.volume
FROM daily_bar_load l JOIN instrument i USING (symbol)
ON CONFLICT (symbol, session_date) DO UPDATE
  SET open = excluded.open, close = excluded.close, volume = excluded.volume;

\echo '--- symbols in staging but not in instrument master (skipped) ---'
SELECT count(*) AS orphan_symbols FROM orphan;
SELECT symbol FROM orphan ORDER BY 1 LIMIT 10;

TRUNCATE daily_bar_load;
PSQL

echo "--- loaded ---"
psql -d "$DB" -c "
SELECT count(*)                        AS bars,
       count(DISTINCT symbol)          AS symbols,
       count(DISTINCT session_date)     AS sessions,
       min(session_date)               AS first_session,
       max(session_date)               AS last_session,
       count(*) FILTER (WHERE open IS NULL) AS missing_open,
       count(*) FILTER (WHERE volume = 0)   AS zero_volume_bars
FROM daily_bar;"

echo "--- sessions per calendar year (the real trading calendar) ---"
psql -d "$DB" -c "
SELECT extract(year FROM session_date)::int AS yr, count(DISTINCT session_date) AS sessions
FROM daily_bar GROUP BY 1 ORDER BY 1;"

rm -f "$COMBINED"

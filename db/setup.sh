#!/usr/bin/env bash
# Trading-Platform · create the local Postgres DB and load the instrument master.
# Idempotent: safe to re-run. Re-running refreshes last_seen for symbols still
# listed, which is how delistings become detectable over time.
set -euo pipefail

PGPORT="${PGPORT:-5433}"          # this machine's cluster runs on 5433, not 5432
DB="${DB:-trading_platform}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

export PGPORT

if ! psql -d postgres -tAc "select 1" >/dev/null 2>&1; then
  echo "ERROR: cannot connect to Postgres on port $PGPORT as $(whoami)." >&2
  echo "Create a role first:  sudo -u postgres psql -p $PGPORT -c \"CREATE ROLE $(whoami) LOGIN CREATEDB;\"" >&2
  exit 1
fi

if psql -d postgres -tAc "select 1 from pg_database where datname='$DB'" | grep -q 1; then
  echo "database $DB already exists"
else
  createdb "$DB"
  echo "created database $DB"
fi

psql -d "$DB" -v ON_ERROR_STOP=1 -f "$HERE/schema.sql" >/dev/null
echo "schema applied"

psql -d "$DB" -v ON_ERROR_STOP=1 <<PSQL
TRUNCATE instrument_load;
\copy instrument_load (symbol, name, sector_name, is_etf, is_debt) FROM '$HERE/instruments.csv' WITH (FORMAT csv, HEADER true, NULL '')
INSERT INTO instrument (symbol, name, sector_name, is_etf, is_debt)
SELECT symbol, name, nullif(sector_name, ''), is_etf, is_debt FROM instrument_load
ON CONFLICT (symbol) DO UPDATE
  SET name        = excluded.name,
      sector_name = excluded.sector_name,
      is_etf      = excluded.is_etf,
      is_debt     = excluded.is_debt,
      last_seen   = CURRENT_DATE;
TRUNCATE instrument_load;
PSQL
echo "instruments loaded"

psql -d "$DB" -c "
SELECT count(*) AS total,
       count(*) FILTER (WHERE is_equity) AS equities,
       count(*) FILTER (WHERE is_debt)   AS debt,
       count(*) FILTER (WHERE is_etf)    AS etf,
       count(DISTINCT sector_name)       AS sectors
FROM instrument;"

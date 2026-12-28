#!/usr/bin/env bash
# Always use a disposable Unix-socket-only cluster, never the application database.
set -euo pipefail
cd "$(dirname "$0")/../../Neton/neton-application-module-finance"
work=$(mktemp -d /tmp/neton-finance-contract.XXXXXXXX)
export PGHOST="$work" PGUSER="$(whoami)" PGDATABASE=postgres PGPORT=5432
unset PGSERVICE PGHOSTADDR PGOPTIONS
cleanup() {
  if [[ -f "$work/db/postmaster.pid" ]]; then pg_ctl -D "$work/db" -m fast -w stop || return 1; fi
  rm -rf "$work"
}
trap cleanup EXIT
initdb -D "$work/db" --no-locale -E UTF8 --auth-local=trust --auth-host=reject >/dev/null
pg_ctl -D "$work/db" -o "-k $work -c listen_addresses=''" -l "$work/postgres.log" -w start
sql() { psql -Xq -v ON_ERROR_STOP=1 "$@"; }
sql -f tests/payment_menus.sql
createdb wallet_fixture
sql -d wallet_fixture -f tests/wallet_records.sql
sql -f ../neton-application-module-system/sql/postgresql/V001__schema.sql
sql -f ../neton-application-module-system/sql/postgresql/V002__data.sql
for file in sql/postgresql/V*.sql; do
  sql -f "$file"
  case "${file##*/}" in
    V008*) sql -f tests/order_reconciliation.sql ;;
    V009*) sql -f tests/daily_bills.sql ;;
  esac
done
sql -f tests/order_reconciliation.sql
sql -f tests/daily_bills.sql
sql <<'SQL'
DO $$
BEGIN
  IF (SELECT count(DISTINCT m.permission) FROM system_menus m
      JOIN system_role_menus rm ON rm.menu_id=m.id JOIN system_roles r ON r.id=rm.role_id
      WHERE m.status=1 AND r.code='super_admin' AND m.permission IN
      ('pay:refund:create','pay:refund:sync','pay:refund:review')) <> 3
    THEN RAISE EXCEPTION 'Missing Finance refund permission'; END IF;
END $$;
SQL
echo 'Finance migration, reconciliation, bills and permissions passed'

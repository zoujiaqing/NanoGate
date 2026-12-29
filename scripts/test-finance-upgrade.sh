#!/usr/bin/env bash
# Run the old and new PostgreSQL executables against an isolated local cluster.
set -euo pipefail
old=${1:?path to the V035 executable}
new=${2:?path to the Finance executable}
[[ $old = /* && $new = /* && -x $old && -x $new ]] || exit 2
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d /tmp/neton-finance.XXXXXXXX)
cd "$work"
cleanup() {
    if [[ -f pg/postmaster.pid ]]; then pg_ctl -D pg -m fast -w stop || return 1; fi
    rm -rf "$work"
}
trap cleanup EXIT
export PGUSER="$(whoami)" PGHOST=127.0.0.1 PGDATABASE=postgres
export PGPORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
export PGPASSWORD="$(python3 -c 'import secrets;print(secrets.token_hex(20))')"
printf '%s\n' "$PGPASSWORD" > password
initdb -D pg --no-locale -E UTF8 --auth-host=scram-sha-256 --auth-local=trust --pwfile=password >/dev/null
pg_ctl -D pg -l postgres.log -o "-h 127.0.0.1 -k $work -p $PGPORT" -w start
cp -R "$root/netonapi-backend/application/config" .
export NETON_DATABASE__DEFAULT__URI="postgresql://$PGUSER:$PGPASSWORD@$PGHOST:$PGPORT/postgres"
cat >config/database.conf <<EOF
[default]
driver = "POSTGRESQL"
uri = "$NETON_DATABASE__DEFAULT__URI"
[migration]
history_table = "neton_schema_history"
EOF
sql(){ psql -XAtq -v ON_ERROR_STOP=1 "$@"; }
migrate(){ env -i PATH="$PATH" HOME="$HOME" NETON_ENV=test NETON_DATABASE__DEFAULT__URI="$NETON_DATABASE__DEFAULT__URI" "$1" migrate "$2"; }
migrate "$old" up
test "$(sql -c 'SELECT count(*) FROM neton_schema_history WHERE success')" = 57
sql <<'SQL'
INSERT INTO pay_consumption_accounts(user_id,balance,reserved_balance) VALUES (910101,50000,1418);
INSERT INTO pay_consumption_transactions(user_id,type,amount,balance_after,ref) VALUES (910101,'manual_credit',50000,50000,'upgrade-check');
SQL
identity=$(sql -c "SELECT 'pay_consumption_accounts'::regclass::oid,'pay_consumption_transactions'::regclass::oid,'pay_refunds'::regclass::oid")
migrate "$new" up
migrate "$new" up
migrate "$new" verify
test "$(sql -c 'SELECT count(*) FROM neton_schema_history WHERE success')" = 73
test "$(sql -c "SELECT count(*) FROM neton_schema_history WHERE module_id='payment' AND success")" = 13
test "$(sql -c "SELECT 'finance_consumption_accounts'::regclass::oid,'finance_consumption_transactions'::regclass::oid,'finance_refunds'::regclass::oid")" = "$identity"
test "$(sql -c "SELECT balance,reserved_balance,amount,balance_after FROM finance_consumption_accounts JOIN finance_consumption_transactions USING(user_id) WHERE ref='upgrade-check'")" = '50000|1418|50000|50000'
test "$(sql -c "SELECT count(*) FROM system_menus WHERE component='pay/consumption-balance/index' AND status=1")" = 1
# Retain only in this disposable cluster so the read-only audit can verify the postings.
sed 's/^ROLLBACK;$/COMMIT;/' "$root/harness/split-refund.sql" | sql
sql -c "UPDATE finance_orders SET status=2,channel_code='fixture' WHERE id=-86"
audit(){ sql -v start_ms=0 -v end_ms=9000000000000 -f "$root/scripts/settlement-audit.sql" | grep '^refund|fixture|'; }
test "$(audit)" = 'refund|fixture|3|3|0'
sql -c "UPDATE finance_consumption_transactions SET amount=amount+1 WHERE ref='refund:gateway:quota:-86:-862'"
test "$(audit)" = 'refund|fixture|3|3|1'
echo "Finance upgrade verified"

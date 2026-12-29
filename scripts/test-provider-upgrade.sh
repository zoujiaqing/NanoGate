#!/usr/bin/env bash
# Run the old and new PostgreSQL executables against an isolated local cluster.
set -euo pipefail
old=${1:?path to the V037–V040 executable}
new=${2:?path to the V041 / Finance V013 executable}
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
prior=$(sql -c 'SELECT count(*) FROM neton_schema_history WHERE success')
[[ "$prior" == 62 || "$prior" == 63 || "$prior" == 64 || "$prior" == 65 || "$prior" == 72 ]]
sql <<'SQL'
INSERT INTO gateway_media_rates(model,unit,sizes,updated_by,updated_at) VALUES ('prior-rate','SECOND','{"1280x720":2}',1,0);
INSERT INTO gateway_settlements(settlement_id,user_id,token_id,request_model,endpoint,status,reserved_amount)
VALUES ('prior-job',910101,1,'video','/v1/videos','UPSTREAM_STARTED',1418);
INSERT INTO gateway_video_jobs(sid,remote_id,protocol,channel_key_id,origin_hash,state,next_poll,updated_at)
VALUES ('prior-job','old-id','openai',1,'origin','in_progress',100,10);
INSERT INTO gateway_channels(name,type,base_url,models,capabilities) VALUES ('prior','openai_compatible','https://example.invalid','a,b','chat,images');
INSERT INTO finance_consumption_accounts(user_id,balance,reserved_balance) VALUES (910101,50000,1418);
INSERT INTO finance_consumption_transactions(user_id,type,amount,balance_after,ref) VALUES (910101,'manual_credit',50000,50000,'upgrade-check');
SQL
identity=$(sql -c "SELECT 'finance_consumption_accounts'::regclass::oid,'finance_consumption_transactions'::regclass::oid,'finance_refunds'::regclass::oid")
migrate "$new" up
migrate "$new" up
migrate "$new" verify
test "$(sql -c 'SELECT count(*) FROM neton_schema_history WHERE success')" = 73
test "$(sql -c "SELECT count(*) FROM neton_schema_history WHERE module_id='payment' AND success")" = 13
test "$(sql -c "SELECT 'finance_consumption_accounts'::regclass::oid,'finance_consumption_transactions'::regclass::oid,'finance_refunds'::regclass::oid")" = "$identity"
test "$(sql -c "SELECT balance,reserved_balance,amount,balance_after FROM finance_consumption_accounts JOIN finance_consumption_transactions USING(user_id) WHERE ref='upgrade-check'")" = '50000|1418|50000|50000'
test "$(sql -c "SELECT models,capabilities FROM gateway_channels WHERE name='prior'")" = 'a,b|chat,images'
test "$(sql -c "UPDATE gateway_channels SET capabilities=repeat('chat@model,',20)||'compact@a' WHERE name='prior' RETURNING length(capabilities)")" = 229
test "$(sql -c "SELECT remote_id,state,reserved_amount,image_result IS NULL,result_expires_at IS NULL FROM gateway_video_jobs JOIN gateway_settlements ON sid=settlement_id WHERE sid='prior-job'")" = 'old-id|in_progress|1418|t|t'
test "$(sql -c "SELECT unit,sizes,kling_specs FROM gateway_media_rates WHERE model='prior-rate'")" = 'SECOND|{"1280x720":2}|[]'
echo "V041 verified from $prior migrations, original Finance rows, table identity, in-flight video job and channel settings preserved"

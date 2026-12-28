#!/usr/bin/env bash
# Run in the prepared NewGate tree. Uses only a fresh PostgreSQL cluster and the harness Redis.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /tmp/neton-regression.XXXXXXXX)
cleanup_cluster() {
    if [[ -f "$work/pg/postmaster.pid" ]]; then
        pg_ctl -D "$work/pg" -m fast -w stop || return 1
    fi
    rm -rf "$work"
}
trap cleanup_cluster EXIT
export PGUSER="$(whoami)" PGHOST=127.0.0.1
export PGPORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
export PGPASS="$(python3 -c 'import secrets;print(secrets.token_hex(20))')"
printf '%s\n' "$PGPASS" > "$work/password"
initdb -D "$work/pg" --no-locale -E UTF8 --auth-host=scram-sha-256 --auth-local=trust --pwfile="$work/password" >/dev/null
pg_ctl -D "$work/pg" -l "$work/postgres.log" -o "-h 127.0.0.1 -k $work -p $PGPORT" -w start
export EVENT_DB_URI="postgresql://$PGUSER:$PGPASS@$PGHOST:$PGPORT/postgres"
( cd netonapi-backend && ./gradlew "$@" -Pneton.database.driver=postgres macosArm64Test :application:linkDebugExecutableMacosArm64 :module-infra:postgresContractTest )
python3 harness/test_release.py
python3 harness/test_legacy_billing.py
bash scripts/test-finance-contract.sh
for product in netonapi-frontend netonapi-client; do
    ( cd "$product" && pnpm install --frozen-lockfile && pnpm typecheck && pnpm build )
done
NETONAPI_SKIP_LINK=1 NETONAPI_ADMIN_REVIEW_E2E=1 bash harness/run.sh
( cd netonapi-client && pnpm test && pnpm e2e )

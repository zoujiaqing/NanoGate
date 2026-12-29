#!/usr/bin/env bash
# NetonAPI 可靠性 harness：本机共享 PostgreSQL 上的「隔离测试数据库」+ 假上游 + 真实网关，逐场景自动断言。
# 一条命令：./harness/run.sh   失败即 exit 1，日志留 harness/logs/。
# 注意：这是「每次隔离一个临时 database」，不是「每次拉起隔离 PostgreSQL 实例」；库位置由
#   PGUSER/PGPASS/PGHOST/PGPORT 指定（默认本机 5432），其余端口是写死的：应用 8800、
#   fake 9920–9991、隔离 Redis 6399。CI 跑的是同一个脚本（postgres 用 service 容器，见
#   netonapi-backend/.github/workflows/backend-ci.yml）：一次性 runner 上写死端口不会撞，但本机并行跑
#   多份 harness 会（动态端口仍在 SPEC.md 末「待办」段）。
#   Redis 是「每次拉起一个独立实例」：开发机上 6379 往往有别的项目在用，绝不能往里写 harness 的键。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
BACKEND_DIR="$ROOT/netonapi-backend"
# 构建目标可覆盖：本机默认 macosArm64，CI（Linux）传 NETONAPI_TARGET=linuxX64
TARGET="${NETONAPI_TARGET:-macosArm64}"
# 构建类型可覆盖：本机默认 debug（链接快）；CI（Linux）传 NETONAPI_BUILD_TYPE=release，测的就是上线的那种产物
# （Linux 上 debug 链接走 Kotlin/Native 编译器缓存，会把 cryptography-kotlin 预编译的 OpenSSL 与 openssl-kotlin 的重复链入）
BUILD_TYPE="${NETONAPI_BUILD_TYPE:-debug}"
case "$BUILD_TYPE" in debug) BT=Debug ;; release) BT=Release ;; *) echo "NETONAPI_BUILD_TYPE 只能是 debug 或 release" >&2; exit 2 ;; esac
LINK_TASK="${NETONAPI_LINK_TASK:-:application:link${BT}Executable$(echo "${TARGET:0:1}" | tr '[:lower:]' '[:upper:]')${TARGET:1}}"
APP="$BACKEND_DIR/application/build/bin/$TARGET/${BUILD_TYPE}Executable/application.kexe"
LOGS="$HERE/logs"; mkdir -p "$LOGS"
DB="netonapi_harness_$$"
TOKEN_PLAINTEXT="sk-harness-token-000000000000000000000000000000000000"
TOKEN_HASH="$(python3 -c "import hashlib;print(hashlib.sha256('$TOKEN_PLAINTEXT'.encode()).hexdigest())")"
PORT="${NETONAPI_HARNESS_PORT:-8800}"
AUTH="Authorization: Bearer $TOKEN_PLAINTEXT"; CT="Content-Type: application/json"; U="http://localhost:$PORT"
PGUSER="${PGUSER:-$(whoami)}"; PGPASS="${PGPASS:-privchat}"; PGHOST="${PGHOST:-localhost}"; PGPORT="${PGPORT:-5432}"
# PGPORT 必须一起 export：createdb/dropdb/psql 与应用的 DSN 都靠它找库。写死 5432 等于假定
# 目标库一定在默认端口上（CI 的 postgres 服务容器、或本机跑在非默认端口的集群都不成立）。
export PGPASSWORD="$PGPASS" PGHOST PGPORT
# 管理员 MFA 的 TOTP 密钥加密主密钥（module-system，base64 解码后 32 字节）。固定测试值；
# 不设时「要求 MFA」的管理员根本登不进来（MFA_NOT_CONFIGURED）。
export NETON_MFA_MASTER_KEY="${NETON_MFA_MASTER_KEY:-AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=}"
# 查价缓存（PriceBook）：harness 大量场景直接改库后立刻转发，缓存设 0 = 每次读库；S93 单独用长 TTL 验缓存失效
export NETONAPI_PRICEBOOK_TTL_MILLIS="${NETONAPI_PRICEBOOK_TTL_MILLIS:-0}"
# JWT 签名密钥：仓库配置里只有占位值，应用检测到占位或短于 32 字符的密钥会拒绝启动（system 的
# requireUsableJwtSecret）。harness 用一个只在本脚本里出现的测试值。
export NETON_SECURITY__JWT__SECRETKEY="${NETON_SECURITY__JWT__SECRETKEY:-harness-only-jwt-secret-not-for-production-000}"
# 假上游都在 127.0.0.1 的各个端口上：渠道流量走受控出站客户端，默认只连公网 80/443，所以 harness 按运维方式
# 放行这一个字面量（application.conf [egress] allowed_hosts，任意端口）。别的回环写法（localhost、[::1]、127.0.0.2）
# 与云元数据仍被拒，S25b 就靠这一点验证请求时强制；它的假上游端口 9976 额外放进 allowed_ports，
# 让 localhost:9976 走到地址判定（而不是先因端口被拒）。
export NETON_EGRESS__ALLOWED_HOSTS="127.0.0.1"
export NETON_EGRESS__ALLOWED_PORTS="80,443,9976"
PASS=0; FAIL=0; PIDS=()

# 清理：只终结本次 run 创建的进程（PIDS），逐个等待退出后再 drop 明确库名；不 pkill 全机同名进程。
cleanup() {
  # PIDS 里记的是包着应用的子 shell（boot_app 的 `( cd … && "$APP" ) &`）：只杀子 shell 会把应用
  # 留成孤儿、一直占着 $PORT，下一次 harness 启动即失败。与 stop_app 一样先收它的子进程。
  for p in "${PIDS[@]:-}"; do [ -n "$p" ] && { pkill -P "$p" 2>/dev/null; kill "$p" 2>/dev/null; }; done
  for p in "${PIDS[@]:-}"; do [ -n "$p" ] && wait "$p" 2>/dev/null; done
  # 明确库名 + --force（断开残留连接）；失败输出警告而非静默吞掉。
  if ! dropdb --if-exists --force -U "$PGUSER" "$DB" 2>/tmp/harness-drop-$$.err; then
    echo "  ⚠️  cleanup: dropdb '$DB' 失败：$(cat /tmp/harness-drop-$$.err 2>/dev/null)" >&2
  fi
  rm -f /tmp/harness-drop-$$.err
  # 确认库已不存在
  if [ "$(psql -U "$PGUSER" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$DB'" 2>/dev/null)" = "1" ]; then
    echo "  ⚠️  cleanup: 数据库 '$DB' 仍存在，请手动 dropdb '$DB'" >&2
  fi
}
trap cleanup EXIT INT TERM

pass() { echo "  ✅ $1"; PASS=$((PASS+1)); }
fail() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }
# 等某条计数查询达到期望值（非流式先响应后计费：客户端拿到 200 时结算还在 NonCancellable 里写库）。
# 有界轮询代替裸 sleep：到点仍不等就原值返回，交给调用方断言——多写一条同样会被 = 抓住。
wait_rows() { local sql=$1 want=$2 tries=${3:-25} v; for _ in $(seq 1 "$tries"); do v=$(q "$sql"); [ "$v" = "$want" ] && break; sleep 0.2; done; echo "$v"; }
q() { PGOPTIONS="${PGOPTIONS:-} -c netonapi.harness_seed_discounts=on" psql -U "$PGUSER" -d "$DB" -tAc "$1" 2>/dev/null; }
# Redis 断言助手：只碰本次拉起的隔离实例的隔离 db。键名带 keyPrefix（配置里可变），
# 故一律用 *ngrl:* 通配匹配，不把前缀写死在断言里。
rc() { redis-cli -p "$REDIS_PORT" -n "$REDIS_DB" "$@" 2>/dev/null; }
rksum() { local k v s=0; for k in $(rc --scan --pattern "$1"); do v=$(rc get "$k"); s=$((s + ${v:-0})); done; echo "$s"; }
rkdel() { local k; for k in $(rc --scan --pattern "$1"); do rc del "$k" >/dev/null; done; }
seed_reset() { q "TRUNCATE gateway_meter_decisions,gateway_meter_evidence,gateway_channels,gateway_channel_keys,gateway_channel_model_costs,gateway_channel_model_discounts,gateway_model_prices,gateway_usage_logs,finance_consumption_transactions,gateway_video_jobs,gateway_media_rates,gateway_settlements RESTART IDENTITY;
  UPDATE finance_consumption_accounts SET balance=100000000, reserved_balance=0, version=version WHERE user_id=1;
  UPDATE gateway_tokens SET quota_used=0, quota_reserved=0, quota_budget=NULL WHERE key_hash='$TOKEN_HASH';" >/dev/null; }

# fake 是后台拉起的，bind 需要时间；以前每个调用点靠 `sleep 1` 等它，机器一忙就踩空。
# 踩空的症状会漂到断言里、指向错误的原因：实测 S8 的上游没起来 → relay 失败 → 没有 consume
# 台账 → ref 为空 → 那条手插的 ref='' 既不撞唯一约束、又数出 cnt=1、余额也不动，看起来跟
# 「幂等约束失效」一模一样。所以在这里等端口真能连上（最多 5s）；25 个调用点的 sleep 一律
# 保留不动，只会更稳。探测用 bash 内建的 /dev/tcp 而不是 nc：本脚本本来就依赖 bash
# （数组、$(seq)），不该为此再引入一个 CI 上未必存在的外部命令。
fake() {
  MODE="$1" PORT="$2" python3 "$HERE/fakes.py" >/dev/null 2>&1 & PIDS+=($!)
  local i
  for i in $(seq 1 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/$2") >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  echo "⚠️  上游 fake :$2 起不来（5s 内端口没开）—— 这条场景的断言会指向错误的原因" >&2
}

echo "═══ NetonAPI 可靠性 harness (DB=$DB) ═══"

# ── 前置：编译 + 隔离库 + 迁移 + 基础令牌/账户 ──
echo "[build] linking app…"
# sqlx4k driver 编译期单选（一个 K/N 可执行文件只能链一个），选哪个由 gradle property
# neton.database.driver 决定，默认 postgres。这里**显式**传而不吃默认值：下面写的
# database.conf 是 POSTGRESQL，两者必须一致，而「默认值」是会被别处改写的 ——
# neton-database 的 build 目录被所有把 Neton/neton 当 composite build 的项目共享，
# 而 privchat-application/settings.gradle.kts 会给测试调用注入 =sqlite。up-to-date 状态是按
# 各自 root build 的历史算的，于是本项目这边判 compileKotlinMacosArm64 UP-TO-DATE、
# 拿别人留下的 sqlite klib 去链接（或者 link 自己也判 UP-TO-DATE，直接复用那个已经链错的
# kexe —— 实测两种都发生过）。产物一跑就死在 NETON-DB-VARIANT mismatch。
DB_VARIANT=postgres
# 默认用 Maven Central 上的框架发布版；联调框架源码时设
# NETON_BUILD_FLAGS_EXTRA="-Pnetonapi.frameworkSource=true -Pnetonstream.local.openssl=true"
read -r -a NETON_BUILD_FLAGS <<< "${NETON_BUILD_FLAGS_EXTRA:-}"
link_app() { ( cd "$BACKEND_DIR" && ./gradlew "$LINK_TASK" -q -Pneton.database.driver="$DB_VARIANT" ${NETON_BUILD_FLAGS[@]+"${NETON_BUILD_FLAGS[@]}"} ); }
# NETONAPI_SKIP_LINK=1：产物已由外部构建好（例如多个项目共用框架 composite build、需经构建锁串行时），跳过这一步。
if [ "${NETONAPI_SKIP_LINK:-0}" = "1" ]; then
  [ -x "$APP" ] || { echo "NETONAPI_SKIP_LINK=1 但 $APP 不存在"; exit 1; }
else
  link_app || { echo "build failed"; exit 1; }
fi
createdb -U "$PGUSER" "$DB" || { echo "createdb failed"; exit 1; }
# 隔离 workdir：config/ 指向隔离库；app 与 migrate 都从此目录启动（config 相对 CWD 解析）
# 只保留最近 2 次运行的 work 目录，避免长期跑 harness 占满磁盘
ls -dt "$LOGS"/work-* 2>/dev/null | tail -n +3 | xargs rm -rf 2>/dev/null
WORK="$LOGS/work-$$"; mkdir -p "$WORK/config" "$WORK/logs"
cp "$BACKEND_DIR/application/config/"*.conf "$WORK/config/"
# 端口可由 NETONAPI_HARNESS_PORT 覆盖：本机跑着演示实例时不用停它
sed -i.bak "s/^port = .*/port = $PORT/" "$WORK/config/application.conf" && rm -f "$WORK/config/application.conf.bak"
# 没有短信/邮件通道时，验证码服务默认直接报错（不再假装发送成功）；harness 打开 simulate：
# 码只写进隔离 Redis 不发送，场景从 Redis 读码（键见 sms_code_of）。
python3 -I - "$WORK/config/application.conf" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
h='[security.verification]\n'
s=s.replace(h, h+'simulate = true\n', 1) if h in s else s+'\n'+h+'simulate = true\n'
open(p,'w').write(s)
PYEOF
# simulate 只在显式声明的 dev/local/test 环境放行（system 的 requireSimulationAllowed，否则启动即 fail-fast）。
export NETON_ENV=test
# 仅允许本次隔离回归使用沙箱，具体场景仍由 payment.mock.enabled 控制。
export NETON_PAYMENT_ALLOW_MOCK=true
cat > "$WORK/config/database.conf" <<EOF
[default]
driver = "POSTGRESQL"
uri = "postgresql://$PGUSER:$PGPASS@$PGHOST:$PGPORT/$DB"
debug = false
[migration]
history_table = "neton_schema_history"
EOF
# ── 隔离 Redis：限流计数是 S24 的断言对象，必须落在本 harness 独占的实例里 ──
# 不隔离的后果很实际：开发机 6379 的 db0 里混着别的项目的键（谁也不敢 flush），
# 而 harness 的 rpm/tpm 计数会被上一轮残留污染，断言变成看运气。
# 关持久化（--save '' --appendonly no）+ 数据目录放在 work 里，进程记进 PIDS 由 cleanup 收尾。
# 没装 redis-server 不让整个 harness 失败：网关会退化成进程内计数（单实例语义不变），
# 只有真正依赖 Redis 的 S24 显式跳过。
REDIS_PORT="${NETONAPI_REDIS_PORT:-6399}"; REDIS_DB=15; REDIS_OK=0
mkdir -p "$WORK/redis"
cat > "$WORK/config/redis.conf" <<EOF
host = "127.0.0.1"
port = $REDIS_PORT
database = $REDIS_DB
keyPrefix = "ngharness"
debug = false
EOF
if command -v redis-server >/dev/null 2>&1; then
  redis-server --port "$REDIS_PORT" --save '' --appendonly no --dir "$WORK/redis" >"$LOGS/redis.log" 2>&1 & PIDS+=($!)
  for i in $(seq 1 40); do redis-cli -p "$REDIS_PORT" ping 2>/dev/null | grep -q PONG && { REDIS_OK=1; break; }; sleep 0.25; done
  [ "$REDIS_OK" = "1" ] || echo "  ⚠️  redis-server 10s 内未就绪（端口 $REDIS_PORT 被占？见 $LOGS/redis.log）；限流退化为进程内计数，S24 跳过" >&2
else
  echo "  ⚠️  未安装 redis-server（brew install redis）：限流退化为进程内计数，S24 跳过" >&2
fi
# 升级演练只使用本次新建的测试库。指定同平台旧二进制时先建立旧版 schema。
if [ -n "${NETONAPI_MIGRATE_FROM:-}" ]; then
  [[ "$NETONAPI_MIGRATE_FROM" = /* && -x "$NETONAPI_MIGRATE_FROM" ]] || { echo "NETONAPI_MIGRATE_FROM 需要可执行文件绝对路径"; exit 2; }
  ( cd "$WORK" && "$NETONAPI_MIGRATE_FROM" migrate up >"$LOGS/migrate-from.log" 2>&1 ) || { echo "旧版建库失败"; exit 1; }
fi
if ! ( cd "$WORK" && "$APP" migrate up >"$LOGS/migrate.log" 2>&1 ); then
  # NETON-DB-VARIANT mismatch 不是 database.conf 写错，而是链进二进制的 sqlx4k variant 不对，
  # 成因见上面 link_app 的注释。两种形状都实测过：link 重跑了、但吃到别人留下的 klib（04:59）；
  # 以及 link 自己判 UP-TO-DATE、直接复用那个已经链错的 kexe（05:08）。
  # 自愈一次：--rerun-tasks 把整条链（含框架的 neton-database）在同一次调用里重编重链。
  # 只 clean + 重链不够：那样 compileKotlinMacosArm64 仍按本项目的历史判 UP-TO-DATE，
  # klib 还是别人留下的那份 sqlite。但这也不是万无一失：重编与重链之间有一分钟量级的窗口，
  # 兄弟项目正好在这时写入的话，本次 link 又会吃到 sqlite（实测 2026-09-08 05:04：
  # --rerun-tasks -Ppostgres 跑完，kexe 仍是 sqlite variant）。所以下面还留了「自愈后仍不匹配」
  # 那条分支 —— 那种情况只能等对方的构建跑完再重跑。
  if grep -q 'NETON-DB-VARIANT' "$LOGS/migrate.log"; then
    echo "  ⚠️  链进二进制的 sqlx4k variant 不是 ${DB_VARIANT}（多半是共享 Neton/neton 的兄弟项目刚用" >&2
    echo "     -Pneton.database.driver=sqlite 跑过测试）：--rerun-tasks 重编重链一次…" >&2
    ( cd "$BACKEND_DIR" && ./gradlew "$LINK_TASK" -q --rerun-tasks -Pneton.database.driver="$DB_VARIANT" ${NETON_BUILD_FLAGS[@]+"${NETON_BUILD_FLAGS[@]}"} ) \
      || { echo "rebuild failed"; exit 1; }
    if ! ( cd "$WORK" && "$APP" migrate up >"$LOGS/migrate.log" 2>&1 ); then
      echo "  ⚠️  自愈后仍不匹配：有别的构建正在并发改写那份共享 klib，等它跑完再重跑 harness" >&2
      echo "migrate failed, see $LOGS/migrate.log"; tail -3 "$LOGS/migrate.log"; exit 1
    fi
  else
    echo "migrate failed, see $LOGS/migrate.log"; tail -3 "$LOGS/migrate.log"; exit 1
  fi
fi
if [ -n "${NETONAPI_MIGRATE_FROM:-}" ]; then
  ( cd "$WORK" && "$APP" migrate up >"$LOGS/migrate-repeat.log" 2>&1 ) &&
    ! grep -q '^APPLIED ' "$LOGS/migrate-repeat.log" || { echo "重复迁移有误"; exit 1; }
fi
psql -U "$PGUSER" -d "$DB" -Xq -v ON_ERROR_STOP=1 -f "$HERE/split-refund.sql" || exit 1
# 旧场景用 SQL 造已启用的测试渠道。只在本脚本的 SQL 会话内把夹具成本写入模型倍率表。
psql -U "$PGUSER" -d "$DB" -Xq -v ON_ERROR_STOP=1 <<'SQL' || exit 1
CREATE FUNCTION seed_harness_channel_discounts() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF current_setting('netonapi.harness_seed_discounts', true) = 'on' THEN
        INSERT INTO gateway_channel_model_discounts (channel_id, model, discount)
        SELECT DISTINCT NEW.id, COALESCE(NULLIF(btrim(mapping.value), ''), model.name), NEW.cost_discount
          FROM (
              SELECT btrim(name) AS name FROM regexp_split_to_table(NEW.models, ',') AS name
          ) model
          LEFT JOIN LATERAL jsonb_each_text(CASE WHEN NEW.model_mapping IS JSON OBJECT
                                               THEN NEW.model_mapping::jsonb ELSE '{}'::jsonb END) mapping
            ON mapping.key = model.name
         WHERE model.name <> ''
        ON CONFLICT (channel_id, model) DO UPDATE SET discount = EXCLUDED.discount;
    END IF;
    RETURN NEW;
END
$$;
CREATE TRIGGER seed_harness_channel_discounts
AFTER INSERT OR UPDATE OF models, model_mapping, cost_discount ON gateway_channels
FOR EACH ROW EXECUTE FUNCTION seed_harness_channel_discounts();
SQL
# 基础令牌 + 账户（harness 直插 gateway 令牌）。
# ⚠️ account_users **没有迁移种子**：admin/admin123 那个用户来自 module-infra 的 system_users，
# account 侧的 id=1 是 S26 自己 INSERT 出来的。这一行原本写的是「账号 id=1 由迁移种子
# 提供」，全仓 SQL 里根本没有那条 INSERT —— 它把一次「能不能开户」的排查带偏了很久。
# 顺带记下相关事实：account_users_id_seq 由迁移 setval 到 GREATEST(MAX(id),10000)，所以 S26 显式
# 插的 id=1 与 sms-login 自动注册取到的号（10000 起）不会撞。
q "INSERT INTO finance_consumption_accounts (user_id,balance,version,created_at,updated_at) VALUES (1,100000000,0,0,0) ON CONFLICT (user_id) DO UPDATE SET balance=100000000;
   INSERT INTO gateway_tokens (user_id,name,key_hash,key_display,status,deleted,created_at,updated_at) VALUES (1,'harness','$TOKEN_HASH','sk-harn****0000',1,0,0,0) ON CONFLICT (key_hash) DO NOTHING;" >/dev/null

# 网关启动/停止：boot_app 可带 env 覆盖（S22 验证全局加价率与毛利下限），故 APP_PID 单独记录以便中途重启。
APP_PID=""
boot_app() {
  ( cd "$WORK" && env "$@" "$APP" >"$LOGS/app.log" 2>&1 ) & APP_PID=$!; PIDS+=($!)
  ready=0; for i in $(seq 1 40); do curl -s --max-time 2 -o /dev/null "$U/" && { ready=1; break; }; sleep 0.5; done
  [ "$ready" = "1" ] || { echo "gateway 未就绪（20s 超时），见 $LOGS/app.log"; exit 1; }
}
stop_app() {
  [ -n "$APP_PID" ] || return 0
  pkill -P "$APP_PID" 2>/dev/null; kill "$APP_PID" 2>/dev/null; wait "$APP_PID" 2>/dev/null
  # 端口必须真的空出来，否则新实例 bind 失败（表现为「未就绪」，误判成代码问题）
  # 不用 lsof/ss 探端口：前者 GitHub 的 ubuntu runner 不一定装（缺了就静默「立刻返回端口已空」），
  # 后者 macOS 没有。bash 内建的 /dev/tcp 两端都可用；连不上（ECONNREFUSED）即为端口已释放。
  for i in $(seq 1 20); do (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null || return 0; sleep 0.5; done
  echo "  ⚠️  端口 $PORT 仍被占用，重启网关可能失败" >&2
}
# 环境变量前缀已统一为 NETONAPI_：环境里还留着 NEWGATE_* 时必须拒绝启动（列出要改的名字），
# 不能带着被忽略的配置跑起来。守卫在 main 最前面，所以这里直接跑二进制、看退出码即可，不会去占端口。
legacy_out=$( cd "$WORK" && env NEWGATE_LEGACY_PROBE=1 "$APP" 2>&1 ); legacy_rc=$?
echo "[boot] starting gateway…"
boot_app

CID() { q "SELECT id FROM gateway_channels WHERE name='$1'"; }

# ══ S0 旧环境变量前缀：NEWGATE_* 一律拒绝启动 ══
echo "[S0] 旧环境变量前缀"
[ "$legacy_rc" = "78" ] && grep -q 'NEWGATE_LEGACY_PROBE → NETONAPI_LEGACY_PROBE' <<< "$legacy_out" \
  && pass "环境里有 NEWGATE_* 时拒绝启动（退出码 78），并提示改成 NETONAPI_*" \
  || fail "旧前缀守卫: 退出码=${legacy_rc}(期望78) 输出=$(echo "$legacy_out" | tail -c 200)"

# ══ S1 并发账务四项不变量 ══
echo "[S1] 并发结算四项不变量"
seed_reset; fake ok 9990; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-ok','openai_compatible','http://127.0.0.1:9990','default','m-ok',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-ok'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-ok','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
seq 1 20 | xargs -P 20 -I{} curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-ok","messages":[]}'
# 非流式请求先响应再结算（V004 的设计），固定 sleep 在机器忙时会读到中间态：
# 实测出现过 charged=120000 / debit=127500 / balanceΔ=142500 / quotaUsed=150000 这种四项各停在
# 不同笔数上的画面 —— 看起来像账务不一致，其实只是还没落完。等 20 行日志到位再读。
n1=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE user_id=1" 20 50)
sc=$(q "SELECT COALESCE(SUM(charged),0) FROM gateway_usage_logs WHERE user_id=1")
sd=$(q "SELECT -COALESCE(SUM(amount),0) FROM finance_consumption_transactions WHERE user_id=1 AND type='consume'")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
tu=$(q "SELECT quota_used FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
[ "$sc" = "150000" ] && [ "$sc" = "$sd" ] && [ "$sc" = "$bd" ] && [ "$sc" = "$tu" ] \
  && pass "20 并发 → charged=$sc == debit=$sd == balanceΔ=$bd == quotaUsed=$tu" \
  || fail "四项不等: charged=$sc debit=$sd balanceΔ=$bd quotaUsed=${tu}（日志行数=${n1}，期望 20）"

# ══ S2 dead→live 首字节前重试 ══
echo "[S2] dead→live 故障转移"
seed_reset
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('dead','openai_compatible','http://127.0.0.1:9970','default','m-fo',9,1,1,3000,3000,'1.0',0,0,0),
   ('live','openai_compatible','http://127.0.0.1:9990','default','m-fo',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES
   ((SELECT id FROM gateway_channels WHERE name='dead'),'k',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='live'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-fo','1','1','0','0',5000,'manual',0,0,0);" >/dev/null
n=$(curl -sN --max-time 15 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-fo","stream":true,"messages":[]}' | grep -c "^data:")
[ "$n" -ge 3 ] && pass "流式 dead→live 重试成功（$n data 行）" || fail "流式重试失败（$n data 行）"
# 这条请求的结算在响应结束后才异步落账；不等它，S3 的 seed_reset 会把它的扣款留给下一个场景的余额断言（偶发 +1500）
wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-fo'" 1 >/dev/null

hidden41=$(curl -fsSN --max-time 15 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-fo","stream":true,"stream_options":{"include_usage":false},"messages":[]}')
linked41=$(wait_rows "SELECT count(*) FROM gateway_meter_evidence e JOIN gateway_usage_logs l ON l.id=e.log_id JOIN gateway_settlements s ON s.settlement_id=e.sid WHERE e.usage_received AND e.terminal_received AND e.upstream_bytes>e.downstream_bytes AND l.charged=s.charged AND s.charged>0" 1 50)
[[ "$hidden41" == *'[DONE]'* && "$hidden41" != *'"usage"'* && "$linked41" == 1 ]] && pass "隐藏 usage 仍采集并关联结算" || fail "V041 流式计量或可见性异常"

# ══ S3 非零断连真实扣款 + producer 无残留 ══
echo "[S3] 非零断连计费 + producer 无残留"
seed_reset; fake bigstream 9960; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('big','openai_compatible','http://127.0.0.1:9960','default','m-pr',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='big'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-pr','0','0','0','0',5000,5000,'manual',0,0,0);" >/dev/null
curl -sN --max-time 1 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-pr","stream":true,"messages":[]}' >/dev/null 2>&1
# 等结算落库再核对（固定 sleep 3 在机器忙时会读到空行，偶发误报）
wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-pr'" 1 50 >/dev/null
lc=$(q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-pr' ORDER BY id DESC LIMIT 1")
ta=$(q "SELECT -amount FROM finance_consumption_transactions WHERE ref LIKE 'settlement:%' ORDER BY id DESC LIMIT 1")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
tu=$(q "SELECT quota_used FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
[ "$lc" = "5000" ] && [ "$ta" = "5000" ] && [ "$bd" = "5000" ] && [ "$tu" = "5000" ] \
  && pass "断连真实扣款四项一致 charged=$lc == debit=$ta == balanceΔ=$bd == quotaUsed=$tu" \
  || fail "断连扣款不一致: charged=$lc debit=$ta balanceΔ=$bd quotaUsed=$tu"
# producer 无残留（强断言）：断连后网关应拆掉到上游的连接 → bigstream fake 在途计数归零。
# 泄漏的 producer 协程会继续读上游，使 handler 不退出、在途停在 >0。
inf=-1; for i in $(seq 1 30); do
  inf=$(curl -s --max-time 2 "http://127.0.0.1:9960/inflight" | python3 -c "import sys,json;print(json.load(sys.stdin).get('inflight',-1))" 2>/dev/null)
  [ "$inf" = "0" ] && break; sleep 0.5
done
[ "$inf" = "0" ] && pass "断连后上游在途归零（producer 已拆除，无残留）" || fail "producer 残留：上游 fake 在途=$inf"
[ "$(q "SELECT stream FROM gateway_settlements WHERE request_model='m-pr'")" = 1 ] &&
  [ "$(q "SELECT stream FROM gateway_usage_logs WHERE request_model='m-pr'")" = 1 ] &&
  pass "客户端断连：结算和用量日志均保留 stream=1" || fail "断连流式标记丢失"
# 复核：断连后服务端仍能立即服务新请求
fake ok 9991; sleep 1
q "UPDATE gateway_channels SET base_url='http://127.0.0.1:9991' WHERE name='big'; UPDATE gateway_model_prices SET per_request_price=NULL, input_price='1', output_price='1' WHERE model='m-pr';" >/dev/null
code=$(timeout 8 curl -s --max-time 8 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-pr","messages":[]}')
[ "$code" = "200" ] && pass "断连后服务端立即响应新请求（无 producer 挂起）" || fail "断连后服务端异常/挂起 code=$code"

[ "$(q "SELECT count(*) FROM gateway_settlements WHERE request_model='m-pr' AND stream=0 AND status='FINALIZED'")" = 1 ] &&
  pass "非流式请求保持 stream=0" || fail "非流式标记错误"

# ══ S4 401/403 禁用 Key；429 不禁用 ══
echo "[S4] 401/403 禁用 / 429 不禁用"
seed_reset; fake err403 9950; fake err429 9940; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('c403','openai_compatible','http://127.0.0.1:9950','default','m-403',1,1,1,3000,3000,'1.0',0,0,0),
   ('c429','openai_compatible','http://127.0.0.1:9940','default','m-429',1,1,1,3000,3000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES
   ((SELECT id FROM gateway_channels WHERE name='c403'),'k',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='c429'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-403','1','1','0','0',5000,'manual',0,0,0),('m-429','1','1','0','0',5000,'manual',0,0,0);" >/dev/null
for i in 1 2 3 4 5; do curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-403","messages":[]}'; done
s403=$(q "SELECT status FROM gateway_channel_keys WHERE channel_id=$(CID c403)")
[ "$s403" = "2" ] && pass "403 连续失败 → Key 自动禁用(status=2)" || fail "403 未禁用 Key(status=$s403)"
# 上游明确拒绝（4xx）= 没产生用量：预留必须当场释放，不能挂在 UPSTREAM_STARTED 等 TTL 转人工、锁着用户的余额
open403=$(wait_rows "SELECT COUNT(*) FROM gateway_settlements WHERE request_model='m-403' AND status<>'RELEASED'" 0)
rel403=$(q "SELECT COUNT(*) FROM gateway_settlements WHERE request_model='m-403' AND status='RELEASED'")
[ "$open403" = "0" ] && [ "${rel403:-0}" -ge 1 ] && pass "上游 4xx 的请求当场释放预留（${rel403} 单全部 RELEASED）" \
  || fail "上游 4xx 预留未释放: 未释放=${open403}(期望0) 已释放=${rel403} $(q "SELECT status||':'||count(*) FROM gateway_settlements WHERE request_model='m-403' GROUP BY status" | tr '\n' ' ')"
for i in 1 2 3 4 5 6 7; do curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-429","messages":[]}'; done
s429=$(q "SELECT status FROM gateway_channel_keys WHERE channel_id=$(CID c429)")
[ "$s429" = "1" ] && pass "429 限流 → Key 保持可用(status=1)" || fail "429 误禁用 Key(status=$s429)"

# ══ S5 revive 保留手动禁用 ══
echo "[S5] revive 保留手动禁用"
seed_reset; fake err500 9930; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('rv','openai_compatible','http://127.0.0.1:9930','default','m-rv',1,1,1,3000,3000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES
   ((SELECT id FROM gateway_channels WHERE name='rv'),'auto',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='rv'),'manual',0,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-rv','1','1','0','0',5000,'manual',0,0,0);" >/dev/null
for i in 1 2 3 4 5; do curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-rv","messages":[]}'; done
JWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/gateway/channel/revive/$(CID rv)" -H "Authorization: Bearer $JWT"
sa=$(q "SELECT status FROM gateway_channel_keys WHERE channel_id=$(CID rv) AND api_key='auto'")
sm=$(q "SELECT status FROM gateway_channel_keys WHERE channel_id=$(CID rv) AND api_key='manual'")
[ "$sa" = "1" ] && [ "$sm" = "0" ] && pass "revive: auto 复位(1)、manual 保留(0)" || fail "revive 语义错: auto=$sa manual=$sm"

# ══ S6 token 中途删除 → 账户级三项一致 + warn ══
echo "[S6] token 中途删除"
seed_reset; fake bigstream 9920; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('td','openai_compatible','http://127.0.0.1:9920','default','m-td',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='td'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-td','0','0','0','0',5000,5000,'manual',0,0,0);" >/dev/null
b0=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
( curl -sN --max-time 2 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-td","stream":true,"messages":[]}' >/dev/null 2>&1 ) & CURL_PID=$!
sleep 0.6; q "DELETE FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'" >/dev/null; wait "$CURL_PID"; sleep 2
lc=$(q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-td' ORDER BY id DESC LIMIT 1")
bd=$(q "SELECT $b0-balance FROM finance_consumption_accounts WHERE user_id=1")
warn=$(grep -c "token deleted mid-request" "$WORK/logs/all.log")
[ -n "$lc" ] && [ "$lc" = "$bd" ] && [ "$warn" -ge 1 ] && pass "token 删后账户三项一致 charged=$lc balanceΔ=$bd + warn" || fail "token 删账务错: charged=$lc balanceΔ=$bd warn=$warn"
q "INSERT INTO gateway_tokens (user_id,name,key_hash,key_display,status,deleted,created_at,updated_at) VALUES (1,'harness','$TOKEN_HASH','sk-harn****0000',1,0,0,0) ON CONFLICT DO NOTHING" >/dev/null

# ══ S7 首建账户并发（唯一键竞态）══
# 删除账户制造"首建"：20 并发同一 user 首请求各自触发 account() 首建（RelayEngine 余额预检路径）。
# 修复前两个并发首建会各自 INSERT 撞 unique user_id 抛异常 → 500；
# 修复（ON CONFLICT DO NOTHING + 重读）后：账户表恰好 1 行、无 500 崩溃。
# 注：裸首建 balance=0，被 balance<=0 预检拒为 429（正确的后付费语义，需先授信）；计费四项不变量已由 S1 覆盖。
echo "[S7] 首建账户并发"
seed_reset; fake ok 9910; sleep 1
q "DELETE FROM finance_consumption_accounts WHERE user_id=1;
   INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-new','openai_compatible','http://127.0.0.1:9910','default','m-new',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-new'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-new','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
codes=$(seq 1 20 | xargs -P 20 -I{} curl -s --max-time 15 -o /dev/null -w "%{http_code}\n" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-new","messages":[]}')
rows=$(q "SELECT COUNT(*) FROM finance_consumption_accounts WHERE user_id=1")
n500=$(printf '%s\n' "$codes" | grep -c '^500')
nresp=$(printf '%s\n' "$codes" | grep -cE '^[0-9]{3}')
[ "$rows" = "1" ] && [ "$n500" = "0" ] && [ "$nresp" = "20" ] \
  && pass "并发首建账户唯一(rows=1)、无唯一键崩溃(500=0)、20 请求全部干净响应" \
  || fail "首建并发错: accountRows=${rows} http500=${n500} 响应数=${nresp} codes=$(printf '%s' "$codes" | tr '\n' ' ')"

# ══ S8 结算幂等（ref 唯一约束防重复扣费）══
echo "[S8] 结算幂等唯一约束"
seed_reset; fake ok 9900; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-idem','openai_compatible','http://127.0.0.1:9900','default','m-idem',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-idem'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-idem','1','1','0','0',5000,'manual',0,0,0);" >/dev/null
h8=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-idem","messages":[]}'); sleep 1
ref=$(q "SELECT ref FROM finance_consumption_transactions WHERE type='consume' ORDER BY id DESC LIMIT 1")
b1=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
if [ "$h8" != "200" ] || [ -z "$ref" ]; then
  # 前置不成立就**别**去断言幂等：请求没成功就不会有 consume 台账，ref 为空会让下面那条手插的
  # ref='' 既不撞唯一约束、又数出 cnt=1、余额也不动 —— 症状跟「约束失效」完全一样。
  # 这条场景真这么误报过一次（真因是上游 fake 没起来），所以把前置单独判掉、只报一条准的。
  fail "S8 前置没成立：relay HTTP=$h8(期望200)、consume ref='${ref:-空}' —— 请求没成功，幂等约束与结算终态这次都没被测到（不是约束失效）"
else
  # 重放：手动以同一 ref 再插一条台账 → 唯一约束应拒绝（模拟重试/outbox 重放不重复扣）
  duperr=$(psql -U "$PGUSER" -d "$DB" -tAc "INSERT INTO finance_consumption_transactions (user_id,type,amount,balance_after,ref,created_at) VALUES (1,'consume',-9999,0,'$ref',0)" 2>&1)
  cnt=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='$ref'")
  b2=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
  { grep -qiE "duplicate|unique|uk_gateway_quota_tx_ref" <<< "$duperr"; } && rejected=1 || rejected=0
  [ "$rejected" = "1" ] && [ "$cnt" = "1" ] && [ "$b1" = "$b2" ] \
    && pass "重复 ref 被唯一约束拒绝(ref=$ref)、台账唯一(cnt=1)、余额不变" \
    || fail "幂等约束失效: ref=$ref rejected=$rejected cnt=$cnt bal=${b1}->${b2}"
  # settlement 终态：FINALIZED + 预留归零（V004-durable-settlement-design 的核心不变量）
  st=$(q "SELECT status FROM gateway_settlements ORDER BY id DESC LIMIT 1")
  rb=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
  qr=$(q "SELECT quota_reserved FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
  [ "$st" = "FINALIZED" ] && [ "$rb" = "0" ] && [ "$qr" = "0" ] \
    && pass "settlement 终态 FINALIZED、预留归零(account=$rb token=$qr)" \
    || fail "settlement 终态错: status=$st reservedBalance=$rb quotaReserved=$qr"
fi

# ══ S9 上游 midstream abort（真实 partial 语义）══
# 上游发 2 块后关连接、未发 [DONE] → 网关须判 PARTIAL：partial 日志、per-request 价四项账务一致、Key 计失败、
# 不伪造 [DONE]、上游在途归零、请求有限时间结束。
echo "[S9] 上游 midstream abort"
seed_reset; fake midabort 9901; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-mid','openai_compatible','http://127.0.0.1:9901','default','m-mid',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-mid'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-mid','0','0','0','0',3000,5000,'manual',0,0,0);" >/dev/null
t0=$(date +%s); resp=$(curl -sN --max-time 10 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-mid","stream":true,"messages":[]}' 2>/dev/null); t1=$(date +%s)
sleep 2
mchunks=$(printf '%s\n' "$resp" | grep -c "^data:")
fakedone=$(printf '%s\n' "$resp" | grep -c "\[DONE\]")
st=$(q "SELECT status FROM gateway_usage_logs WHERE request_model='m-mid' ORDER BY id DESC LIMIT 1")
lc=$(q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-mid' ORDER BY id DESC LIMIT 1")
ta=$(q "SELECT -amount FROM finance_consumption_transactions WHERE ref LIKE 'settlement:%' ORDER BY id DESC LIMIT 1")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
tu=$(q "SELECT quota_used FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
fc=$(q "SELECT fail_count FROM gateway_channel_keys WHERE channel_id=$(CID c-mid)")
inflight=$(curl -s --max-time 2 "http://127.0.0.1:9901/inflight" | python3 -c "import sys,json;print(json.load(sys.stdin).get('inflight',-1))" 2>/dev/null)
dur=$((t1 - t0))
[ "$mchunks" -ge 1 ] && [ "$fakedone" = "0" ] && [ "$st" = "partial" ] \
  && [ "$lc" = "3000" ] && [ "$lc" = "$ta" ] && [ "$lc" = "$bd" ] && [ "$lc" = "$tu" ] \
  && [ "$fc" -ge 1 ] && [ "$inflight" = "0" ] && [ "$dur" -le 10 ] \
  && pass "midstream partial: 收 ${mchunks} 块无伪造[DONE]、status=partial、四项=${lc} 一致、Key失败=${fc}、在途=0、${dur}s 结束" \
  || fail "midstream partial 异常: chunks=$mchunks 伪DONE=$fakedone status=$st charged=$lc ta=$ta bd=$bd tu=$tu keyFail=$fc inflight=$inflight dur=${dur}s"
# token 计费无 usage 时直接进入复核，跳过正常的 FINALIZE_PENDING 写入。
q "UPDATE gateway_model_prices SET per_request_price=NULL, input_price='1', output_price='1' WHERE model='m-mid'" >/dev/null
curl -sN --max-time 10 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-mid","stream":true,"messages":[]}' >/dev/null
[ "$(wait_rows "SELECT count(*) FROM gateway_settlements WHERE request_model='m-mid' AND status='MANUAL_REVIEW' AND stream=1 AND charged=0" 1 50)" = 1 ] &&
  [ "$(q "SELECT count(*) FROM gateway_usage_logs WHERE request_model='m-mid' AND stream=1 AND status='partial'")" = 1 ] &&
  pass "无用量截断进入复核时保留 stream=1，不重复计费" || fail "截断标记/复核异常 $(q "SELECT status,stream,charged FROM gateway_settlements WHERE request_model='m-mid'")"


# ══ S10 429 → 渠道 cooldown 退避并排除 ══
echo "[S10] 429 渠道 cooldown"
seed_reset; fake err429 9903; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,cooldown_until,deleted,created_at,updated_at) VALUES ('c-cd','openai_compatible','http://127.0.0.1:9903','default','m-cd',1,1,1,3000,3000,'1.0',0,0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-cd'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-cd','1','1','0','0',5000,'manual',0,0,0);" >/dev/null
# 首请求：唯一渠道返回 429 → 无其它候选 → 503，但记录 cooldown
curl -s --max-time 10 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-cd","messages":[]}'; sleep 1
cd=$(q "SELECT cooldown_until FROM gateway_channels WHERE name='c-cd'")
# 冷却期内二次请求：该渠道被排除 → 候选为空 → 503 no_available_channel（且 Key 未被永久禁用）
code2=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-cd","messages":[]}')
kstatus=$(q "SELECT status FROM gateway_channel_keys WHERE channel_id=$(CID c-cd)")
[ -n "$cd" ] && [ "$cd" -gt 0 ] && [ "$code2" = "503" ] && [ "$kstatus" = "1" ] \
  && pass "429 → 渠道 cooldown(until=$cd)、冷却期内被排除(503)、Key 未永久禁用(status=1)" \
  || fail "429 cooldown 异常: until=$cd 二次码=$code2 keyStatus=$kstatus"

# ══ S11 worker 恢复：FINALIZE_PENDING 重放（C3）══
echo "[S11] worker 重放 FINALIZE_PENDING"
seed_reset; fake ok 9890; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-wk','openai_compatible','http://127.0.0.1:9890','default','m-wk',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-wk'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-wk','0','0','0','0',7000,5000,'manual',0,0,0);" >/dev/null
# 模拟「usage 已落库但 finalize 未完成」：把已 FINALIZED 的记录退回 FINALIZE_PENDING 并撤销其账务效果
curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-wk","messages":[]}'; sleep 1
sid=$(q "SELECT settlement_id FROM gateway_settlements ORDER BY id DESC LIMIT 1")
q "DELETE FROM gateway_meter_decisions; DELETE FROM gateway_meter_evidence; DELETE FROM gateway_usage_logs; DELETE FROM finance_consumption_transactions;
   UPDATE finance_consumption_accounts SET balance=100000000, reserved_balance=7000 WHERE user_id=1;
   UPDATE gateway_tokens SET quota_used=0, quota_reserved=7000 WHERE key_hash='$TOKEN_HASH';
   UPDATE gateway_settlements SET status='FINALIZE_PENDING', lease_owner=NULL, lease_until=0, next_retry_at=0, attempts=0 WHERE settlement_id='$sid';" >/dev/null
JWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
tick=$(curl -s --max-time 15 -X POST "$U/admin/gateway/settlement/tick" -H "Authorization: Bearer $JWT" -H "$CT" -d '{}')
st=$(q "SELECT status FROM gateway_settlements WHERE settlement_id='$sid'")
lc=$(q "SELECT COALESCE(SUM(charged),0) FROM gateway_usage_logs")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
rb=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
qr=$(q "SELECT quota_reserved FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
[ "$st" = "FINALIZED" ] && [ "$lc" = "7000" ] && [ "$bd" = "7000" ] && [ "$rb" = "0" ] && [ "$qr" = "0" ] \
  && pass "worker 重放 FINALIZE_PENDING → FINALIZED、补记 charged=${lc}、扣款=${bd}、预留归零" \
  || fail "worker 重放失败: status=$st charged=$lc balanceΔ=$bd reserved=$rb/$qr tick=$tick"
# 再 tick 一次必须幂等（不重复扣费）
curl -s --max-time 15 -o /dev/null -X POST "$U/admin/gateway/settlement/tick" -H "Authorization: Bearer $JWT" -H "$CT" -d '{}'
bd2=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
[ "$bd2" = "7000" ] && pass "worker 重复 tick 幂等（扣款仍=${bd2}）" || fail "worker 重复 tick 重复扣费: $bd -> $bd2"

# ══ S12 worker TTL：RESERVED 自动释放 / UPSTREAM_STARTED 转人工（C1、C2）══
echo "[S12] worker TTL 恢复"
seed_reset
q "INSERT INTO gateway_settlements (settlement_id,user_id,token_id,request_model,endpoint,status,reserved_amount,pricing_snapshot,created_at,updated_at)
   VALUES ('ttlreserved00000000000000000000',1,(SELECT id FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'),'m-x','/v1/chat/completions','RESERVED',4000,'{}',0,0),
          ('ttlstarted000000000000000000000',1,(SELECT id FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'),'m-x','/v1/chat/completions','UPSTREAM_STARTED',6000,'{}',(extract(epoch FROM now())*1000)::bigint-2400000,0);
   UPDATE finance_consumption_accounts SET reserved_balance=10000 WHERE user_id=1;
   UPDATE gateway_tokens SET quota_reserved=10000 WHERE key_hash='$TOKEN_HASH';" >/dev/null
curl -s --max-time 15 -o /dev/null -X POST "$U/admin/gateway/settlement/tick" -H "Authorization: Bearer $JWT" -H "$CT" -d '{}'
s1=$(q "SELECT status FROM gateway_settlements WHERE settlement_id='ttlreserved00000000000000000000'")
s2=$(q "SELECT status FROM gateway_settlements WHERE settlement_id='ttlstarted000000000000000000000'")
ra=$(q "SELECT retry_action FROM gateway_settlements WHERE settlement_id='ttlstarted000000000000000000000'")
rb=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
bal=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
# RESERVED 释放 4000 → 剩 6000 仍被 UPSTREAM_STARTED 持有（不自动退款）；余额未被扣
[ "$s1" = "RELEASED" ] && [ "$s2" = "MANUAL_REVIEW" ] && [ "$ra" = "FINALIZE" ] && [ "$rb" = "6000" ] && [ "$bal" = "100000000" ] \
  && pass "TTL：RESERVED→RELEASED(释放4000)、UPSTREAM_STARTED→MANUAL_REVIEW(保留6000不退款)、余额未动" \
  || fail "TTL 恢复错: reserved=$s1 started=$s2 action=$ra 剩余预留=$rb 余额=$bal"

# ══ S13 速率限制 RPM ══
echo "[S13] 速率限制 RPM"
seed_reset; fake ok 9880; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-rl','openai_compatible','http://127.0.0.1:9880','default','m-rl',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-rl'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-rl','0','0','0','0',100,5000,'manual',0,0,0);
   UPDATE gateway_tokens SET rpm_limit=3 WHERE key_hash='${TOKEN_HASH}';" >/dev/null
# RPM 按自然分钟计数（RateLimiter.windowOf = now / 60000）：5 发若跨过整分钟，计数归零、5 发全 200。
# 过了本分钟第 45 秒就等到下一分钟开头再发，免得场景偶发失败。
while [ "$((10#$(date +%S)))" -gt 45 ]; do sleep 1; done
codes=""
for i in 1 2 3 4 5; do
  c=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-rl","messages":[]}')
  codes="$codes $c"
done
n200=$(echo "$codes" | grep -o "200" | wc -l | tr -d ' ')
n429=$(echo "$codes" | grep -o "429" | wc -l | tr -d ' ')
lg=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs" 3)
q "UPDATE gateway_tokens SET rpm_limit=NULL WHERE key_hash='${TOKEN_HASH}';" >/dev/null
[ "$n200" = "3" ] && [ "$n429" = "2" ] && [ "$lg" = "3" ] \
  && pass "RPM=3：前 3 个 200、后 2 个 429、仅 3 条计费（被限流的不调上游）" \
  || fail "RPM 限流错: codes=${codes} 200=${n200} 429=${n429} 计费条数=${lg}"

# ══ S14 令牌 IP 白名单：X-Forwarded-For 信任边界 ══
# 白名单只能建立在**传输层对端**之上：XFF 由客户端自由填写，无条件采信最左项等于
# 「一个请求头就能把自己伪装成白名单里的 IP」——那比没有白名单更糟（它给运营者虚假的安全感）。
#  - A 段（默认：未配可信代理）→ 转发头一律忽略，伪造 XFF 必须被拒；
#  - B 段（NETON_ROUTING__RATELIMIT__TRUSTED_PROXIES=127.0.0.1,::1，即 curl 的对端）→ 才采信 XFF，且从**右**往左剥链：
#    客户端自己塞在链首的白名单 IP 不算数（真实部署里反代会把客户端真实 IP 追加到链尾，
#    剥链必须停在第一个不可信地址）。
echo "[S14] IP 白名单 + XFF 信任边界"
seed_reset
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-ip','openai_compatible','http://127.0.0.1:9880','default','m-ip',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-ip'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-ip','0','0','0','0',100,5000,'manual',0,0,0);
   UPDATE gateway_tokens SET allowed_ips='203.0.113.7' WHERE key_hash='${TOKEN_HASH}';" >/dev/null
spoof=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -H "X-Forwarded-For: 203.0.113.7" -d '{"model":"m-ip","messages":[]}')
plain=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-ip","messages":[]}')
lg=$(q "SELECT COUNT(*) FROM gateway_usage_logs")
[ "$spoof" = "403" ] && [ "$plain" = "403" ] && [ "$lg" = "0" ] \
  && pass "未配可信代理：伪造 XFF=203.0.113.7（名单内）被拒 ${spoof}、无转发头也被拒 ${plain}、零计费" \
  || fail "XFF 信任边界失效: 伪造名单内IP=${spoof}(期望403) 无头=${plain}(期望403) 计费=${lg}(期望0)"
stop_app; boot_app NETON_ROUTING__RATELIMIT__TRUSTED_PROXIES=127.0.0.1,::1
allow=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -H "X-Forwarded-For: 203.0.113.7" -d '{"model":"m-ip","messages":[]}')
deny=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -H "X-Forwarded-For: 198.51.100.9" -d '{"model":"m-ip","messages":[]}')
# 链首伪造：客户端先写一个名单内 IP，反代再追加它自己的真实地址 → 剥链应停在后者
prepend=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -H "X-Forwarded-For: 203.0.113.7, 198.51.100.9" -d '{"model":"m-ip","messages":[]}')
sleep 1   # 非流式先响应后计费（延迟优先，资金已由预留担保），等账落库再断言
lg=$(q "SELECT COUNT(*) FROM gateway_usage_logs")
q "UPDATE gateway_tokens SET allowed_ips='' WHERE key_hash='${TOKEN_HASH}';" >/dev/null
[ "$allow" = "200" ] && [ "$deny" = "403" ] && [ "$prepend" = "403" ] && [ "$lg" = "1" ] \
  && pass "可信代理剥链：真客户端 203.0.113.7 → ${allow}、名单外 → ${deny}、名单内IP塞链首仍 → ${prepend}、仅 ${lg} 条计费" \
  || fail "可信代理剥链错: 名单内=${allow}(期望200) 名单外=${deny}(期望403) 链首伪造=${prepend}(期望403) 计费=${lg}(期望1)"

# ══ S15 /v1/models 真数据 + 原生认证载体 ══
echo "[S15] /v1/models 与原生认证"
seed_reset
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('c-m1','openai_compatible','http://127.0.0.1:9880','default','gpt-4o,gpt-4o-mini,junk-up',1,1,1,30000,90000,'1.0',0,0,0),
   ('c-m2','anthropic','http://127.0.0.1:9880','vip','claude-3-5-sonnet',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES
   ((SELECT id FROM gateway_channels WHERE name='c-m1'),'k',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='c-m2'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,listed,deleted,created_at,updated_at) VALUES
   ('gpt-4o','2.5','10','0','0',5000,'manual',1,0,0,0),('gpt-4o-mini','1','1','0','0',5000,'manual',1,0,0,0),('claude-3-5-sonnet','3','15','0','0',5000,'manual',1,0,0,0),('junk-up','1','1','0','0',5000,'import',0,0,0,0);" >/dev/null
models=$(curl -s --max-time 10 "$U/v1/models" -H "$AUTH")
hasJunk=$(grep -c 'junk-up' <<< "$models")
has4o=$(echo "$models" | grep -c '"gpt-4o"')
hasMini=$(echo "$models" | grep -c '"gpt-4o-mini"')
hasVip=$(echo "$models" | grep -c 'claude-3-5-sonnet')
# 令牌白名单收窄后应只剩一个
q "UPDATE gateway_tokens SET allowed_models='gpt-4o' WHERE key_hash='${TOKEN_HASH}';" >/dev/null
narrowed=$(curl -s --max-time 10 "$U/v1/models" -H "$AUTH" | grep -c '"gpt-4o-mini"')
q "UPDATE gateway_tokens SET allowed_models='' WHERE key_hash='${TOKEN_HASH}';" >/dev/null
[ "$has4o" = "1" ] && [ "$hasMini" = "1" ] && [ "$hasVip" = "0" ] && [ "$narrowed" = "0" ] && [ "$hasJunk" = "0" ] \
  && pass "/v1/models 返回可用模型、排除非本组(vip)与未上架(价格库)的、遵守令牌白名单" \
  || fail "/v1/models 错: gpt-4o=${has4o} mini=${hasMini} vip泄漏=${hasVip} 白名单后mini=${narrowed} 未上架=${hasJunk} body=${models}"
# 三家原生认证载体都应能通过
ck=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/v1/models" -H "x-api-key: ${TOKEN_PLAINTEXT}")
gk=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/v1/models" -H "x-goog-api-key: ${TOKEN_PLAINTEXT}")
bad=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/v1/models" -H "x-api-key: sk-wrong-key")
[ "$ck" = "200" ] && [ "$gk" = "200" ] && [ "$bad" != "200" ] \
  && pass "原生认证载体：x-api-key=200、x-goog-api-key=200、错误 key 被拒(${bad})" \
  || fail "原生认证错: x-api-key=${ck} x-goog-api-key=${gk} 错误key=${bad}"
# Gemini 的 ?key= 查询参数（Google 文档里的 curl 写法）；错误 key 同样被拒
qk=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/v1/models?alt=sse&key=${TOKEN_PLAINTEXT}")
qbad=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/v1/models?key=sk-wrong-key")
[ "$qk" = "200" ] && [ "$qbad" = "401" ] \
  && pass "?key= 查询参数认证：正确 key=200、错误 key=401" \
  || fail "?key= 认证错: 正确=${qk} 错误=${qbad}"
# 认证失败按入站协议回官方错误结构（SDK 读 error.message / error.type），不是框架信封
oe=$(curl -s --max-time 10 -X POST "$U/v1/chat/completions" -H "Authorization: Bearer sk-wrong-key" -H "Content-Type: application/json" -d '{}')
ae=$(curl -s --max-time 10 -X POST "$U/v1/messages" -H "Content-Type: application/json" -d '{}')
ge=$(curl -s --max-time 10 -X POST "$U/v1beta/models/gemini-2.5-flash:generateContent?key=sk-wrong-key" -H "Content-Type: application/json" -d '{}')
echo "$oe" | grep -q '"code":"invalid_api_key"' && echo "$oe" | grep -q '"message":"invalid API key"' \
  && echo "$ae" | grep -q '"type":"authentication_error"' && echo "$ae" | grep -q '"message":"missing API key"' \
  && echo "$ge" | grep -q '"status":"UNAUTHENTICATED"' && ! echo "$oe$ae$ge" | grep -q AUTH_REQUIRED \
  && pass "认证失败按协议回错误结构：OpenAI invalid_api_key、Anthropic authentication_error、Gemini UNAUTHENTICATED" \
  || fail "认证失败错误结构不对: openai=${oe} anthropic=${ae} gemini=${ge}"

# ══ S16 用户端 app 路由组：自助令牌 / 用量 / 模型广场 / 越权防护 ══
echo "[S16] 用户端 app API"
seed_reset
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-app','openai_compatible','http://127.0.0.1:9880','default','m-app',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-app'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-app','0','0','0','0',100,5000,'manual',0,0,0);" >/dev/null
# 模型广场：未登录可访问（@AllowAnonymous）
anon=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/app/gateway/model/list")
anonBody=$(curl -s --max-time 10 "$U/app/gateway/model/list")
hasModel=$(echo "$anonBody" | grep -c "m-app")
# 用户端需要会员登录态；无凭据时受保护端点必须拒绝
noauth=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/app/gateway/usage/balance")
[ "$anon" = "200" ] && [ "$hasModel" -ge 1 ] && [ "$noauth" != "200" ] \
  && pass "模型广场未登录可读(200/含模型)、受保护端点未登录被拒(${noauth})" \
  || fail "app 路由组错: 广场=${anon} 含模型=${hasModel} 未登录余额=${noauth}"
# 未定价模型不得出现在广场（网关会拒绝它，列出来是误导）
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-np','openai_compatible','http://127.0.0.1:9880','default','m-unpriced',1,1,1,30000,90000,'1.0',0,0,0);" >/dev/null
unpriced=$(curl -s --max-time 10 "$U/app/gateway/model/list" | grep -c "m-unpriced")
[ "$unpriced" = "0" ] && pass "未定价模型不出现在模型广场" || fail "未定价模型泄漏到广场(${unpriced})"

# ══ S17 在途改价按预留快照计价（V004-durable-settlement-design §7.1）══
# 慢上游 2s 才响应：在「已预留、未结算」窗口把模型价涨 10 倍、分组倍率改 2。
# 若 bill() 重查价表会扣 (25×1000+100×500)×2=150000；快照语义必须仍是 7500。
echo "[S17] 在途改价按快照计价"
seed_reset; fake slowok 9905; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-snap','openai_compatible','http://127.0.0.1:9905','default','m-snap',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-snap'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-snap','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
( curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-snap","messages":[]}' >/tmp/s17-code.$$ ) & CURL_PID=$!
sleep 1   # 上游 2s 慢响应，此刻请求必然在途（已预留、未结算）
q "UPDATE gateway_model_prices SET input_price='25', output_price='100' WHERE model='m-snap';
   UPDATE gateway_groups SET ratio='2.0' WHERE code='default';" >/dev/null
wait "$CURL_PID"; sleep 1
code=$(cat /tmp/s17-code.$$ 2>/dev/null); rm -f /tmp/s17-code.$$
lc=$(q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-snap' ORDER BY id DESC LIMIT 1")
ta=$(q "SELECT -amount FROM finance_consumption_transactions WHERE ref LIKE 'settlement:%' ORDER BY id DESC LIMIT 1")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
tu=$(q "SELECT quota_used FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
q "UPDATE gateway_groups SET ratio='1.0' WHERE code='default';" >/dev/null   # 还原倍率，不污染后续场景/库状态
# 这里按 code 而不是 name 找组：V002 之后 name 只是显示名（S27 就会改它），
# 用 name 定位等于把「改显示名不影响计价」这条不变量在 harness 自己这里破掉。
[ "$code" = "200" ] && [ "$lc" = "7500" ] && [ "$lc" = "$ta" ] && [ "$lc" = "$bd" ] && [ "$lc" = "$tu" ] \
  && pass "在途改价/改倍率仍按预留快照计费 charged=${lc}（重查价表会扣 150000）、四项一致" \
  || fail "在途改价计费错: code=$code charged=${lc} debit=${ta} balanceΔ=${bd} quotaUsed=${tu}（期望 7500）"

# S18 渠道折扣损坏必须在发往上游之前拒绝，不占用资金。
echo "[S18] 非法采购折扣阻断"
seed_reset; fake ok 9906; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-crp','openai_compatible','http://127.0.0.1:9906','default','m-crp',1,1,1,30000,90000,'{corrupted',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-crp'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-crp','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
code=$(curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-crp","messages":[]}')
sleep 1   # 非流式先响应后计费，等结算落库
st=$(q "SELECT status FROM gateway_settlements WHERE request_model='m-crp' ORDER BY id DESC LIMIT 1")
ra=$(q "SELECT retry_action FROM gateway_settlements WHERE request_model='m-crp' ORDER BY id DESC LIMIT 1")
rb=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
qr=$(q "SELECT quota_reserved FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
nlog=$(q "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-crp'")
ntx=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='consume'")
[ "$code" = "503" ] && [ "$st" = "RELEASED" ] && [ "$rb/$qr/$bd/$nlog/$ntx" = "0/0/0/0/0" ] \
  && pass "非法采购折扣在上游调用前拒绝，双预留、扣款、日志及流水均为零" \
  || fail "非法采购折扣: code=$code status=$st reserved=$rb/$qr delta=$bd logs=$nlog consume=$ntx"

# ══ S19 坏价入口 fail-fast：绝不带病进 reserve（双轨计价）══
# cache_read_price 坏值在入口解析售价轨时就被拒：500 model_pricing_invalid、零 settlement、零预留。
# 若放行，坏价会随快照进入结算，届时只能猜价或转人工——账务事故必须挡在门口。
# 500 而非 400：请求本身没问题，是运营侧定价数据坏了，归成客户端错误会掩盖事故。
echo "[S19] 坏价入口 fail-fast"
seed_reset
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-bad','openai_compatible','http://127.0.0.1:9906','default','m-bad',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-bad'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-bad','2.5','10','{corrupted','0',5000,'manual',0,0,0);" >/dev/null
code=$(curl -s --max-time 20 -o /tmp/s19-body.$$ -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-bad","messages":[]}')
body=$(cat /tmp/s19-body.$$ 2>/dev/null); rm -f /tmp/s19-body.$$
ns=$(q "SELECT COUNT(*) FROM gateway_settlements")
rb=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
qr=$(q "SELECT quota_reserved FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
nlog=$(q "SELECT COUNT(*) FROM gateway_usage_logs")
ec=$(echo "$body" | grep -c "model_pricing_invalid")
alert=$(grep -c "model pricing invalid" "$WORK/logs/all.log" 2>/dev/null)
[ "$code" = "500" ] && [ "${ec:-0}" -ge 1 ] && [ "$ns" = "0" ] && [ "${rb:-0}" = "0" ] && [ "${qr:-0}" = "0" ] \
  && [ "$bd" = "0" ] && [ "$nlog" = "0" ] && [ "${alert:-0}" -ge 1 ] \
  && pass "坏价入口拒绝：500/model_pricing_invalid、零 settlement(${ns})、零预留(${rb}/${qr})、未扣款(${bd})、告警=${alert}" \
  || fail "坏价未入口 fail-fast: code=${code} body=${body} settlements=${ns} 预留=${rb}/${qr} balanceΔ=${bd} logs=${nlog} alert=${alert}"

# ══ S20 双轨计价：收入按售价轨（saleOverride）、成本按官方价 × 渠道折扣 ══
# 官方 2.5/10、售价覆盖 5/20、渠道折扣 0.8：charged 必须是 15000（售价轨）、cost 必须是 6000
# （官方轨 7500 × 0.8）；预留也按售价轨；广场展示售价而非官方成本价；毛利为正 → 无倒挂告警。
echo "[S20] 双轨计价（售价/成本分离）"
seed_reset
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-sale','openai_compatible','http://127.0.0.1:9906','default','m-sale',1,1,1,30000,90000,'0.8',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-sale'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,sale_override,source,deleted,created_at,updated_at) VALUES ('m-sale','2.5','10','0','0',5000,'{\"input\":\"5\",\"output\":\"20\"}','manual',0,0,0);" >/dev/null
BODY='{"model":"m-sale","messages":[]}'
# 预期预留：输入上界（请求体字节数）× 售价 5 + 输出上限 5000 × 售价 20，向上取整
exp_res=$(BODY="$BODY" python3 -c 'import os;b=len(os.environ["BODY"].encode());tc=lambda t,p:(t*p+999999)//1000000;print(tc(b,5000000)+tc(5000,20000000))')
code=$(curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d "$BODY")
sleep 1
sc=$(q "SELECT charged FROM gateway_settlements WHERE request_model='m-sale' ORDER BY id DESC LIMIT 1")
sco=$(q "SELECT cost FROM gateway_settlements WHERE request_model='m-sale' ORDER BY id DESC LIMIT 1")
rs=$(q "SELECT reserved_amount FROM gateway_settlements WHERE request_model='m-sale' ORDER BY id DESC LIMIT 1")
lc=$(q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-sale' ORDER BY id DESC LIMIT 1")
lco=$(q "SELECT cost FROM gateway_usage_logs WHERE request_model='m-sale' ORDER BY id DESC LIMIT 1")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
tu=$(q "SELECT quota_used FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
cat5=$(curl -s --max-time 10 "$U/app/gateway/model/list" | grep -c '"inputPrice":"5"')
inv=$(grep -c "margin inversion" "$WORK/logs/all.log" 2>/dev/null)
[ "$code" = "200" ] && [ "$sc" = "15000" ] && [ "$lc" = "15000" ] && [ "$sco" = "6000" ] && [ "$lco" = "6000" ] \
  && [ "$bd" = "15000" ] && [ "$tu" = "15000" ] && [ "$rs" = "$exp_res" ] && [ "${cat5:-0}" -ge 1 ] && [ "${inv:-0}" = "0" ] \
  && pass "双轨：收入=${sc}（售价 5/20）、成本=${sco}（官方 7500 × 0.8）、预留=${rs}、余额Δ=${bd}、广场展售价、无毛利倒挂" \
  || fail "双轨计价错: code=$code charged=${sc}/${lc} cost=${sco}/${lco} 预留=${rs}(期望${exp_res}) balanceΔ=${bd} quotaUsed=${tu} 广场售价=${cat5} inversion=${inv}"

# ══ S21 发布闸门：售价低于官方成本 → 拒绝发布（毛利底线）══
echo "[S21] 毛利闸门（发布期）"
seed_reset
JWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
low=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/price/create" -H "Authorization: Bearer $JWT" -H "$CT" -d '{"model":"m-gate","inputPrice":"2.5","outputPrice":"10","cacheReadPrice":"0","cacheWritePrice":"0","saleOverride":"{\"input\":\"1\"}"}')
nlow=$(q "SELECT COUNT(*) FROM gateway_model_prices WHERE model='m-gate'")
hi=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/price/create" -H "Authorization: Bearer $JWT" -H "$CT" -d '{"model":"m-gate","inputPrice":"2.5","outputPrice":"10","cacheReadPrice":"0","cacheWritePrice":"0","saleOverride":"{\"input\":\"5\",\"output\":\"20\"}"}')
nhi=$(q "SELECT COUNT(*) FROM gateway_model_prices WHERE model='m-gate'")
[ "$low" = "400" ] && [ "$nlow" = "0" ] && [ "$hi" = "200" ] && [ "$nhi" = "1" ] \
  && pass "毛利闸门：售价低于官方成本被拒(400/未落库)、合法售价通过(200/落库=${nhi})" \
  || fail "毛利闸门错: 低价=${low}(落库${nlow}) 合法=${hi}(落库${nhi})"

# ══ S22 全局加价率 + 毛利下限（env 运营开关）══
# 重启网关带 NETONAPI_SALE_MARKUP=2.0 / NETONAPI_MIN_MARGIN=1.5：
#  - 无 saleOverride 的模型售价 = 官方价 × 2 → 收入翻倍（官方 2.5/10 → 售价 5/20 → charged 15000），
#    而成本仍按官方价轨（7500）——加价率只动收入轨，不污染成本核算；
#  - 发布底线抬到官方 × 1.5（官方 2.5 → 售价底线 3.75）。
echo "[S22] 全局加价率 / 毛利下限"
stop_app; boot_app NETONAPI_SALE_MARKUP=2.0 NETONAPI_MIN_MARGIN=1.5
seed_reset
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-mk','openai_compatible','http://127.0.0.1:9906','default','m-mk',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-mk'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-mk','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
BODY='{"model":"m-mk","messages":[]}'
exp_res=$(BODY="$BODY" python3 -c 'import os;b=len(os.environ["BODY"].encode());tc=lambda t,p:(t*p+999999)//1000000;print(tc(b,5000000)+tc(5000,20000000))')
code=$(curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d "$BODY")
sleep 1
sc=$(q "SELECT charged FROM gateway_settlements WHERE request_model='m-mk' ORDER BY id DESC LIMIT 1")
sco=$(q "SELECT cost FROM gateway_settlements WHERE request_model='m-mk' ORDER BY id DESC LIMIT 1")
rs=$(q "SELECT reserved_amount FROM gateway_settlements WHERE request_model='m-mk' ORDER BY id DESC LIMIT 1")
bd=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
[ "$code" = "200" ] && [ "$sc" = "15000" ] && [ "$sco" = "7500" ] && [ "$bd" = "15000" ] && [ "$rs" = "$exp_res" ] \
  && pass "加价率 2.0：收入=${sc}（官方×2）、成本=${sco}（官方轨不变）、预留=${rs}、余额Δ=${bd}" \
  || fail "加价率未生效: code=$code charged=${sc}(期望15000) cost=${sco}(期望7500) 预留=${rs}(期望${exp_res}) balanceΔ=${bd}"
JWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
low=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/price/create" -H "Authorization: Bearer $JWT" -H "$CT" -d '{"model":"m-gate2","inputPrice":"2.5","outputPrice":"10","cacheReadPrice":"0","cacheWritePrice":"0","saleOverride":"{\"input\":\"3\"}"}')
nlow=$(q "SELECT COUNT(*) FROM gateway_model_prices WHERE model='m-gate2'")
hi=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/price/create" -H "Authorization: Bearer $JWT" -H "$CT" -d '{"model":"m-gate2","inputPrice":"2.5","outputPrice":"10","cacheReadPrice":"0","cacheWritePrice":"0","saleOverride":"{\"input\":\"4\"}"}')
nhi=$(q "SELECT COUNT(*) FROM gateway_model_prices WHERE model='m-gate2'")
[ "$low" = "400" ] && [ "$nlow" = "0" ] && [ "$hi" = "200" ] && [ "$nhi" = "1" ] \
  && pass "毛利下限 1.5：售价 3（<2.5×1.5=3.75）被拒(400)、售价 4 通过(200/落库=${nhi})" \
  || fail "毛利下限错: 售价3=${low}(落库${nlow}) 售价4=${hi}(落库${nhi})"

# ══ S23 端点能力路由：embeddings 只落到声明了该能力的渠道 ══
# capabilities 列在 sql/*/V001__baseline.sql 的「原 V007__channel_capabilities」段 ——
# 迁移已合并成单 baseline（ff36f49），别再按 V007 去找文件。
# 此前 /v1/embeddings 只要模型名命中就路由：打到只会 chat 的上游必然 404，而钱已预留、日志已脏、重试还撞三遍同一堵墙。
#  - m-emb 同时挂在 chat-only 与 chat,embeddings 两个渠道 → 必须选中后者（用 usage_logs.channel_id 举证）；
#    embeddings 响应只有 prompt_tokens → charged 只按 7 个输入 token，不得凭空补出输出费用；
#  - m-chatonly 只挂在 chat-only 渠道 → /v1/embeddings 直接 404 model_not_found，零 settlement、零预留
#    （不是 503：配置不变就永远不会可用，503 只会让客户端按退避策略一直撞墙）；
#  - 同一渠道的 /v1/chat/completions 照常可用 → 能力过滤不误伤对话。
echo "[S23] 端点能力路由（embeddings）"
stop_app; boot_app
seed_reset
fake embok 9971; fake ok 9972; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,capabilities,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('c-chatonly','openai_compatible','http://127.0.0.1:9972','default','m-emb,m-chatonly','chat',1,1,1,30000,90000,'1.0',0,0,0),
   ('c-emb','openai_compatible','http://127.0.0.1:9971','default','m-emb','chat,embeddings',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES
   ((SELECT id FROM gateway_channels WHERE name='c-chatonly'),'k',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='c-emb'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES
   ('m-emb','1','1','0','0',5000,'manual',0,0,0),('m-chatonly','1','1','0','0',5000,'manual',0,0,0);" >/dev/null
code=$(curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/v1/embeddings" -H "$AUTH" -H "$CT" -d '{"model":"m-emb","input":"hello"}')
sleep 1
ch=$(q "SELECT c.name FROM gateway_usage_logs l JOIN gateway_channels c ON c.id=l.channel_id WHERE l.request_model='m-emb' ORDER BY l.id DESC LIMIT 1")
pt=$(q "SELECT prompt_tokens FROM gateway_usage_logs WHERE request_model='m-emb' ORDER BY id DESC LIMIT 1")
ct=$(q "SELECT completion_tokens FROM gateway_usage_logs WHERE request_model='m-emb' ORDER BY id DESC LIMIT 1")
lg=$(q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-emb' ORDER BY id DESC LIMIT 1")
code2=$(curl -s --max-time 20 -o /tmp/s23-body.$$ -w "%{http_code}" -X POST "$U/v1/embeddings" -H "$AUTH" -H "$CT" -d '{"model":"m-chatonly","input":"hello"}')
b2=$(cat /tmp/s23-body.$$ 2>/dev/null); rm -f /tmp/s23-body.$$
nf=$(echo "$b2" | grep -c "model_not_found")
ns=$(q "SELECT COUNT(*) FROM gateway_settlements WHERE request_model='m-chatonly'")
rb=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
[ "$code" = "200" ] && [ "$ch" = "c-emb" ] && [ "$pt" = "7" ] && [ "${ct:-0}" = "0" ] && [ "$lg" = "7" ] \
  && [ "$code2" = "404" ] && [ "${nf:-0}" -ge 1 ] && [ "$ns" = "0" ] && [ "${rb:-0}" = "0" ] \
  && pass "能力路由：embeddings 落到 ${ch}（charged=${lg}/prompt=${pt}/completion=${ct}）、chat-only 模型 404 model_not_found 且零 settlement(${ns})/零预留(${rb})" \
  || fail "能力路由错: emb=${code}(渠道=${ch} charged=${lg} tokens=${pt}/${ct}) 无能力=${code2}(${b2}) settlements=${ns} 预留=${rb}"
code3=$(curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-chatonly","messages":[]}')
sleep 1
ch3=$(q "SELECT c.name FROM gateway_usage_logs l JOIN gateway_channels c ON c.id=l.channel_id WHERE l.request_model='m-chatonly' ORDER BY l.id DESC LIMIT 1")
lg3=$(q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-chatonly' ORDER BY id DESC LIMIT 1")
[ "$code3" = "200" ] && [ "$ch3" = "c-chatonly" ] && [ "$lg3" = "1500" ] \
  && pass "能力过滤不误伤对话：chat/completions 仍走 ${ch3}（charged=${lg3}）" \
  || fail "chat 路由被误伤: code=${code3} 渠道=${ch3} charged=${lg3}(期望1500)"

# ══ S24 原子限流计数：Redis 里的账必须与 ledger 完全一致 ══
# 计数器曾是 get + set 读-改-写：并发下两个请求读到同一旧值、各自 +N 再写回，增量被吞掉。
# TPM 少记的每个 token 都是真金白银的成本敞口，所以这里不只看「有没有限流」（S13 已看），
# 而是把 Redis 里的计数与账本对账：
#  - 20 并发 → RPM 必须精确等于 20（读-改-写会少计）、TPM 必须等于 SUM(prompt+completion)；
#  - 窗口键必须带 TTL（incr 与 expire 分两条命令时，进程在中间崩溃会留下永不过期的死键）；
#  - 并发占用归还后键必须被删干净：多归还一次不得变成负数（负数 = 白送并发额度）。
echo "[S24] Redis 原子限流计数"
if [ "$REDIS_OK" != "1" ]; then
  echo "  ⏭️  跳过：没有隔离 redis-server（限流已退化为进程内计数，单实例语义不变、多实例不共享）"
else
  seed_reset; fake ok 9974; sleep 1
  q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-atom','openai_compatible','http://127.0.0.1:9974','default','m-atom',1,1,1,30000,90000,'1.0',0,0,0);
     INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-atom'),'k',1,0,0,0,0);
     INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-atom','2.5','10','0','0',5000,'manual',0,0,0);
     UPDATE gateway_tokens SET rpm_limit=1000, tpm_limit=NULL, concurrency_limit=NULL WHERE key_hash='${TOKEN_HASH}';" >/dev/null
  TID=$(q "SELECT id FROM gateway_tokens WHERE key_hash='${TOKEN_HASH}'")
  sleep 2   # 等前序场景的在途结算落定，否则它们的 recordTokens 会混进本轮计数
  rkdel "*ngrl:rpm:${TID}:*"; rkdel "*ngrl:tpm:${TID}:*"; rkdel "*ngrl:cc:${TID}"
  seq 1 20 | xargs -P 20 -I{} curl -s --max-time 20 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-atom","messages":[]}'
  # 非流式：先响应后结算，recordTokens 发生在结算之后。等结算行与 TPM 落定再对账（机器忙时固定 sleep 不够）
  n=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE user_id=1" 20 75)
  dbt=$(q "SELECT COALESCE(SUM(prompt_tokens+completion_tokens),0) FROM gateway_usage_logs WHERE user_id=1")
  rpm=$(rksum "*ngrl:rpm:${TID}:*")   # 跳分钟窗口也要算全，否则边界上会假失败
  for _ in $(seq 1 25); do tpm=$(rksum "*ngrl:tpm:${TID}:*"); [ "$tpm" = "$dbt" ] && break; sleep 0.2; done
  ttl=$(rc ttl "$(rc --scan --pattern "*ngrl:rpm:${TID}:*" | head -1)")
  [ "$n" = "20" ] && [ "$rpm" = "20" ] && [ "$tpm" = "$dbt" ] && [ "$dbt" != "0" ] && [ "${ttl:-0}" -gt 0 ] && [ "${ttl:-0}" -le 120 ] \
    && pass "20 并发：RPM=${rpm}（精确 20，无丢增量）、TPM=${tpm} == 账本 token 总数 ${dbt}、窗口键 TTL=${ttl}s" \
    || fail "原子计数错: 计费=${n}(期望20) RPM=${rpm}(期望20) TPM=${tpm}(期望${dbt}) TTL=${ttl}(期望1..120)"
  q "UPDATE gateway_tokens SET concurrency_limit=3 WHERE key_hash='${TOKEN_HASH}';" >/dev/null
  rkdel "*ngrl:cc:${TID}"
  codes=$(seq 1 12 | xargs -P 12 -I{} curl -s --max-time 20 -o /dev/null -w "%{http_code}\n" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-atom","messages":[]}')
  nok=$(echo "$codes" | grep -c "^200$"); n429=$(echo "$codes" | grep -c "^429$")
  led=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE user_id=1" "$((20 + nok))" 75)
  ccn=$(rc --scan --pattern "*ngrl:cc:${TID}" | grep -c ngrl)
  q "UPDATE gateway_tokens SET rpm_limit=NULL, concurrency_limit=NULL WHERE key_hash='${TOKEN_HASH}';" >/dev/null
  # 429 的具体个数取决于调度时序（假上游太快时可能一个也不限），故只断言可对账的部分
  [ $((nok + n429)) -eq 12 ] && [ "$ccn" = "0" ] && [ "$led" = "$((20 + nok))" ] \
    && pass "并发额度生命周期：12 并发下 200=${nok}/429=${n429}、结束后并发键已删（无泄漏、无负数）、计费条数与 200 数对账" \
    || fail "并发计数错: 200=${nok} 429=${n429}(合计应12) 残留并发键=${ccn}(期望0) 计费=${led}(期望$((20 + nok)))"
fi

# ══ S25 渠道写入的 SSRF 校验（管理员 API 全链路）══
# NetGuard 的字面量/域名解析边界已在单测里穷举（含真 getaddrinfo 的 smoke）；这里验的是**接线**：
# 控制器确实调了校验、新增的 Logger 构造注入没有破 DI（KSP 注入少一个绑定只有真跑才暴露）。
# 域名 → DNS 复查这一层无法在 harness 里确定性触发（本机 DNS 可能是 fake-IP 模式，对任何
# 名字都返回 198.18.0.0/15），所以公网域名用例只区分「放行」与「因解析失败而 fail-closed」，
# 后者是 DNS 不可用时的预期行为，不计失败。
echo "[S25] 渠道 SSRF 校验（admin API）"
JWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
mkch() { curl -s --max-time 10 -o "/tmp/s25-$2-$$" -w "%{http_code}" -X POST "$U/admin/gateway/channel/create" \
  -H "Authorization: Bearer $JWT" -H "$CT" -d "{\"name\":\"s25-$2\",\"type\":\"openai_compatible\",\"baseUrl\":\"$1\",\"costSource\":\"official\",\"costDiscount\":\"1\"}"; }
meta=$(mkch "http://169.254.169.254/latest/meta-data" meta)
loop=$(mkch "http://[::1]:9974/v1" loop)
port=$(mkch "http://8.8.8.8:8080/v1" port); portbody=$(cat "/tmp/s25-port-$$" 2>/dev/null)
pub=$(mkch "http://8.8.8.8/v1" pub)
nbad=$(q "SELECT COUNT(*) FROM gateway_channels WHERE name IN ('s25-meta','s25-loop','s25-port')")
npub=$(q "SELECT COUNT(*) FROM gateway_channels WHERE name='s25-pub'")
[ "$meta" = "400" ] && [ "$loop" = "400" ] && [ "$port" = "400" ] && grep -q UPSTREAM_URL_PORT_FORBIDDEN <<< "$portbody" \
  && [ "$nbad" = "0" ] && [ "$pub" = "200" ] && [ "$npub" = "1" ] \
  && pass "SSRF：云元数据 169.254.169.254、[::1]、非放行端口 8080 被拒(400/未落库)、公网字面量正常创建(200/落库=${npub})" \
  || fail "SSRF 校验错: 元数据=${meta}(期望400) ipv6回环=${loop}(期望400) 端口=${port}(期望400 PORT_FORBIDDEN) 未落库=${nbad}(期望0) 公网=${pub}(期望200/落库${npub})"
dom=$(mkch "https://api.openai.com/v1" dom); reason=$(cat "/tmp/s25-dom-$$" 2>/dev/null)
rm -f "/tmp/s25-"*"-$$"
if [ "$dom" = "200" ]; then
  pass "域名渠道经 DNS 复查后放行（api.openai.com）"
elif grep -q "UPSTREAM_URL_UNRESOLVABLE" <<< "$reason"; then
  echo "  ⚠️  本机解析不出 api.openai.com → 按 fail-closed 拒绝（DNS 不可用时的预期行为，不计失败）" >&2
elif grep -q "UPSTREAM_URL_PRIVATE_ADDRESS" <<< "$reason" && dscacheutil -q host -a name api.openai.com 2>/dev/null | grep -Eq 'ip_address: 198\.(18|19)\.'; then
  echo "  ⚠️  本机 DNS 是 fake-IP 模式（api.openai.com → 198.18.0.0/15）→ 按非公网地址拒绝（预期行为，不计失败）" >&2
else
  fail "域名渠道被意外拒绝: ${dom} ${reason}"
fi
# 管理台新建表单提交的就是这一整包（含 status 与 keys 数组）：后端对未知字段直接 400，
# 漏收一个字段 = 管理台建不了任何渠道。status=0 落库为禁用，keys 两把都入库
ui25=$(curl -s --max-time 10 -o "/tmp/s25-ui-$$" -w "%{http_code}" -X POST "$U/admin/gateway/channel/create" -H "Authorization: Bearer $JWT" -H "$CT" \
  -d '{"name":"s25-ui","type":"openai_compatible","baseUrl":"http://8.8.8.8/v1","keys":["sk-s25-ui-000000001","sk-s25-ui-000000002"],"groups":"default","models":"","capabilities":"chat","modelMapping":"","paramOverride":"","priority":0,"weight":1,"costSource":"official","costDiscount":"1.0","upstreamPricingFormat":"","upstreamPricingUrl":"","upstreamGroupRatio":"1","upstreamCreditRate":"1","proxyUrl":"","apiVersion":"","providerConfig":"","status":0,"remark":""}')
uibody=$(cat "/tmp/s25-ui-$$" 2>/dev/null); rm -f "/tmp/s25-ui-$$"
uist=$(q "SELECT status FROM gateway_channels WHERE name='s25-ui'")
uikeys=$(q "SELECT COUNT(*) FROM gateway_channel_keys k JOIN gateway_channels c ON c.id=k.channel_id WHERE c.name='s25-ui'")
[ "$ui25" = "200" ] && [ "$uist" = "0" ] && [ "$uikeys" = "2" ] \
  && pass "管理台新建表单整包可落库：status=0 建成禁用、两把初始 Key 入库" \
  || fail "管理台新建渠道: http=${ui25} 状态=${uist}(期望0) Key=${uikeys}(期望2) ${uibody}"

# ══ S25b 请求时强制（写库绕过写入时校验的渠道）══
# 写入时校验只是快速反馈；真正的强制点是请求时的受控出站客户端。这里直接往库里插指向回环别名与云元数据的渠道
# （管理 API 会拒，DB 直写不会），验证：转发 503（localhost 别名若被放行就会打到同一个假上游而成功）、Key 不计失败、
# 探测结果带机器码；
# 同一个假上游经运维放行的 127.0.0.1 照常可用（自托管内网上游的正路）。
echo "[S25b] 渠道请求时出站校验"
seed_reset; fake ok 9976; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('s25b-alias','openai_compatible','http://localhost:9976','default','m-ssrf',1,1,1,3000,3000,'1.0',0,0,0),
   ('s25b-meta','openai_compatible','http://169.254.169.254','default','m-ssrf',1,1,1,3000,3000,'1.0',0,0,0),
   ('s25b-ok','openai_compatible','http://127.0.0.1:9976','default','m-ok25',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at)
     SELECT id,'k',1,0,0,0,0 FROM gateway_channels WHERE name LIKE 's25b-%';
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES
   ('m-ssrf','1','1','0','0',5000,'manual',0,0,0),('m-ok25','1','1','0','0',5000,'manual',0,0,0);" >/dev/null
blocked=$(curl -s --max-time 15 -o /tmp/s25b-$$ -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-ssrf","messages":[]}')
bbody=$(cat /tmp/s25b-$$ 2>/dev/null); rm -f /tmp/s25b-$$
okc=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-ok25","messages":[]}')
kf=$(q "SELECT COALESCE(SUM(fail_count),0) FROM gateway_channel_keys k JOIN gateway_channels c ON c.id=k.channel_id WHERE c.name IN ('s25b-alias','s25b-meta')")
probe=$(curl -s --max-time 15 -X POST "$U/admin/gateway/channel/probe/$(CID s25b-meta)" -H "Authorization: Bearer $JWT" -H "$CT" -d '{}')
palias=$(curl -s --max-time 15 -X POST "$U/admin/gateway/channel/probe/$(CID s25b-alias)" -H "Authorization: Bearer $JWT" -H "$CT" -d '{}')
refused=$(grep -c "relay target refused" "$WORK/logs/all.log")
# 拦截原因（UPSTREAM_URL_PRIVATE_ADDRESS）是我们自己渠道的配置问题：只进日志，回给调用方的只有 no_available_channel
logcode=$(grep "relay target refused" "$WORK/logs/all.log" | grep -c "UPSTREAM_URL_PRIVATE_ADDRESS")
[ "$blocked" = "503" ] && grep -q "no_available_channel" <<< "$bbody" && ! grep -q "UPSTREAM_URL" <<< "$bbody" && [ "${logcode:-0}" -ge 1 ] && [ "$okc" = "200" ] && [ "$kf" = "0" ] \
  && grep -q '"errorCode":"UPSTREAM_URL_PRIVATE_ADDRESS"' <<< "$probe" && grep -q '"errorCode":"UPSTREAM_URL_PRIVATE_ADDRESS"' <<< "$palias" \
  && [ "$refused" -ge 2 ] \
  && pass "请求时拒绝 localhost 别名与 169.254.169.254（503、Key 不计失败、探测 errorCode=UPSTREAM_URL_PRIVATE_ADDRESS）；放行的 127.0.0.1 照常 200" \
  || fail "请求时出站校验错: 拦截=${blocked}(期望503，body 只有 no_available_channel、不含内部拦截码；日志里的拦截码 ${logcode} 条) body=${bbody:0:200} 放行=${okc}(期望200) Key失败=${kf}(期望0) 探测=${probe:0:200} 别名探测=${palias:0:200} 日志拒绝条数=${refused}"
# 运营在管理台建渠道的真实写法：Base URL 照 OpenAI SDK 带 /v1、代理等可选项留空（表单提交 ""）。
# 曾经 ""代理被当成非法代理地址、/v1 又被拼成 /v1/v1，这样的渠道拉模型与转发全部失败（2026-10-27 线上）
GJ25=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
cv1=$(curl -s --max-time 10 -X POST "$U/admin/gateway/channel/create" -H "Authorization: Bearer $GJ25" -H "$CT" \
  -d '{"name":"s25-v1","type":"openai_compatible","baseUrl":"http://127.0.0.1:9976/v1","keys":["k-v1"],"groups":"default","models":"","capabilities":"chat","modelMapping":"","paramOverride":"","priority":0,"weight":1,"costSource":"official","costDiscount":"1.0","upstreamPricingFormat":"","upstreamPricingUrl":"","upstreamGroupRatio":"1","upstreamCreditRate":"1","proxyUrl":"","apiVersion":"","providerConfig":"","status":1,"remark":""}' \
  | python3 -c "import sys,json;print(json.load(sys.stdin).get('data') or '')" 2>/dev/null)
q "INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-v1','1','1','0','0',100,'manual',0,0,0);" >/dev/null
pv1=$(q "SELECT COALESCE(proxy_url,'<null>') FROM gateway_channels WHERE name='s25-v1'")
mv1=$(curl -s --max-time 15 -X POST "$U/admin/gateway/channel/models/$cv1" -H "Authorization: Bearer $GJ25" -H "$CT" | python3 -c "import sys,json;d=json.load(sys.stdin)['data'];print(d['ok'],d.get('error') or '')" 2>/dev/null)
mc25=$(curl -s --max-time 10 "$U/admin/gateway/channel/model-config/$cv1" -H "Authorization: Bearer $GJ25")
new25=$(printf '%s' "$mc25" | python3 -c 'import json,sys; rows=json.load(sys.stdin)["data"]; print(any(r["model"] == "m-list-a" and not r["enabled"] and not r.get("costDiscount") for r in rows))')
setmodel25() {
  curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/channel/model-config" \
    -H "Authorization: Bearer $GJ25" -H "$CT" -d "{\"channelId\":$cv1,\"model\":\"m-v1\",\"costDiscount\":\"$1\",\"enabled\":true}"
}
missing25=$(setmodel25 "")
enabled25=$(setmodel25 "1")
[ "$new25" = "True" ] && [ "$missing25" = "400" ] && [ "$enabled25" = "200" ] \
  && pass "拉取模型默认停用且无倍率，配置倍率后才可启用" \
  || fail "模型启用闸门: 默认=${new25} 缺倍率=${missing25} 配置=${enabled25}"
rv1=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-v1","messages":[]}')
[ -n "$cv1" ] && [ "$pv1" = "<null>" ] && [ "$rv1" = "200" ] && [ "${mv1%% *}" = "True" ] \
  && pass "管理台写法的渠道（Base URL 带 /v1、代理留空）：代理存为空、转发 200、拉模型成功" \
  || fail "管理台写法的渠道: id=${cv1} 代理=${pv1}(期望<null>) 转发=${rv1}(期望200) 拉模型='${mv1}'"

# ══ 模型目录：对外提供哪些模型只由目录（价格行 listed）决定；上游只是线路（docs/model-catalog-design.md）══
hasm() { curl -s --max-time 10 "$U/app/gateway/model/list" | python3 -c "import sys,json;print(any(m['model']=='$1' for m in json.load(sys.stdin)['data']))" 2>/dev/null; }
hasv() { curl -s --max-time 10 "$U/v1/models" -H "$AUTH" | python3 -c "import sys,json;print(any(m['id']=='$1' for m in json.load(sys.stdin)['data']))" 2>/dev/null; }
callm() { curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d "{\"model\":\"$1\",\"messages\":[]}"; }
pid1=$(q "SELECT id FROM gateway_model_prices WHERE model='m-v1'")
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/gateway/price/listed?id=$pid1&listed=0" -H "Authorization: Bearer $GJ25"
d1="$(hasm m-v1)/$(hasv m-v1)/$(callm m-v1)"
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/gateway/price/listed?id=$pid1&listed=1" -H "Authorization: Bearer $GJ25"
u1="$(hasm m-v1)/$(hasv m-v1)/$(callm m-v1)"
[ "$d1" = "False/False/404" ] && [ "$u1" = "True/True/200" ] \
  && pass "模型目录：下架 → 模型列表与 /v1/models 都不列、调用 404；上架 → 都可见、调用 200" \
  || fail "上架 / 下架: 下架='${d1}'(期望 False/False/404) 上架='${u1}'(期望 True/True/200)"
# 服务上游：给对外模型 m-cat 勾选这条渠道、映射到上游名 m-v1；渠道上原有的 m-v1 不受影响
q "INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-cat','1','1','0','0',100,'manual',0,0,0);" >/dev/null
pre=$(callm m-cat)
rt=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/channel/model-routes" -H "Authorization: Bearer $GJ25" -H "$CT" -d "{\"model\":\"m-cat\",\"routes\":[{\"channelId\":$cv1,\"upstreamModel\":\"m-v1\"}]}")
row=$(q "SELECT models||' '||COALESCE(model_mapping,'') FROM gateway_channels WHERE id=$cv1")
post=$(callm m-cat)
srv=$(curl -s --max-time 10 "$U/admin/gateway/channel/model-routes?model=m-cat" -H "Authorization: Bearer $GJ25" | python3 -c "import sys,json;r=[x for x in json.load(sys.stdin)['data'] if x['channelId']==$cv1][0];print(r['serving'],r['upstreamModel'])" 2>/dev/null)
[ "$pre" = "404" ] && [ "$rt" = "200" ] && [ "$row" = 'm-v1,m-cat {"m-cat":"m-v1"}' ] && [ "$post" = "200" ] && [ "$srv" = "True m-v1" ] \
  && pass "服务上游：勾选渠道并映射上游名 → 渠道服务清单与映射写好（${row}），调用 200；勾选前没有上游 404" \
  || fail "服务上游: 勾选前=${pre}(期望404) 保存=${rt} 渠道='${row}' 调用=${post}(期望200) 查询='${srv}'(期望 True m-v1)"
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/gateway/channel/model-routes" -H "Authorization: Bearer $GJ25" -H "$CT" -d '{"model":"m-cat","routes":[]}'
row2=$(q "SELECT models||' '||COALESCE(model_mapping,'<null>') FROM gateway_channels WHERE id=$cv1")
[ "$row2" = "m-v1 <null>" ] && [ "$(callm m-cat)" = "404" ] && pass "取消服务上游：只拿掉该模型与它的映射，渠道上的 m-v1 照旧" || fail "取消服务上游: 渠道='${row2}'(期望 'm-v1 <null>')"
# 拉取模型只记「支持的模型」，不进服务清单
curl -s --max-time 15 -o /dev/null -X POST "$U/admin/gateway/channel/models/$cv1" -H "Authorization: Bearer $GJ25" -H "$CT"
sup=$(q "SELECT (supported_models<>'')::text||' '||models FROM gateway_channels WHERE id=$cv1")
[ "$sup" = "true m-v1" ] && pass "拉取模型只写支持列表，服务清单不变" || fail "拉取模型: '${sup}'(期望 'true m-v1')"
# 价源导入新建的价格只进价格库（下架）
imp=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/price/import" -H "Authorization: Bearer $GJ25" -H "$CT" -d '{"items":[{"model":"m-imported","inputPrice":"1","outputPrice":"1"}],"overwrite":true}')
ls1=$(q "SELECT listed FROM gateway_model_prices WHERE model='m-imported'")
[ "$imp" = "200" ] && [ "$ls1" = "0" ] && pass "价源导入新建的价格默认下架（只进价格库）" || fail "导入上架状态: HTTP=${imp} listed=${ls1}(期望0)"

# ════════════════════════════════════════════════════════════════════
# S26–S34：计费组身份（gateway V002）与充值闭环（gateway V003）
#
# 这一批盯的都是**不报错的错账**：静默回落 default、按显示名路由、改名改掉计价、
# 悬空引用、重复入账、付了钱没额度。它们共同点是代码里没有任何一处会抛异常 ——
# 只会安静地少收钱或多发额度，所以只能靠断言账面数字来抓。
#
# 分组用的模型价 2.5/10 + fake 的 usage（1000 in / 500 out）→ 成本 7500 μUSD，
# 乘上组倍率就是该收的数：ratio 1.0 → 7500、2.0 → 15000、5.0 → 37500。
# 与 S1/S17 同一套数，不引入新的计价假设。
# ════════════════════════════════════════════════════════════════════
# 注册一个真会员，回显 "<userId> <accessToken>"（失败回显 "0 <原因>"，从不回显空串）。
#
# 为什么走 sms-login 而不是 /auth/register：register 要求 USERNAME_PASSWORD ∈
# authPolicy.registerModes，而 NetonAPI 没 bind MemberAuthPolicy，默认策略只含 PHONE_SMS，
# 用户名注册会被 REGISTER_MODE_DISABLED 拒。sms-login 对不存在的手机号**自动注册**
# （MemberAuthLogic.smsLogin → registerNewUser），且注册路径直接收 inviteCode ——
# 一次调用就能走到 dispatchInviteReward，不必先注册再补绑（那是另一条代码路径）。
#
# 没有短信通道也走得通：上面给隔离配置打开了 security.verification.simulate，码只存不发，
# 这里直接从隔离实例把码读出来。
#
# 验证码键（system 的 VerificationCodeService）：<keyPrefix>:vc:<身份域>:<用途>:sms:[@<发起人>:]<号码>，
# 换绑手机的码绑定了发起人。按号码结尾通配，不把用途与发起人写死。要求 sms 前有两段（身份域、用途），
# 否则会命中同样以号码结尾的发送冷却键 vc:cooldown:sms:<号码>（值是 1）；:fails 计错键不以号码结尾。
sms_code_of() { rc get "$(rc --scan --pattern "*vc:*:*:sms:*$1" | head -1)"; }

sms_register() {
  local mobile="$1" invite="${2:-}" code body resp out
  # send-sms-code 与 sms-login 各限 5 次/60s/IP，而隔离 Redis 跨 app 重启存活 ——
  # 本批要注册 6 个用户，不清计数必然撞 429（表现成「注册失败」，会被误判成代码问题）。
  # 键名实测是 <keyPrefix>:ratelimit:<controller.method>:IP:<ip>:<window>；这里原先写的是
  # `*ngrl:*`，一个键都匹配不上 —— 清计数其实一直没发生，全靠 60s 窗口自然过期，机器一忙就漏。
  rkdel "*ratelimit:*"
  curl -s --max-time 10 -o /dev/null -X POST "$U/app/auth/send-sms-code" -H "$CT" \
    -d "{\"mobile\":\"$mobile\",\"scene\":1}"
  # 键名带 keyPrefix（ngharness），一律通配匹配，不把前缀写死（与 rksum/rkdel 同一约定）。
  code=$(sms_code_of "$mobile")
  if [ -z "$code" ]; then echo "0 NO_SMS_CODE_IN_REDIS"; return 0; fi
  if [ -n "$invite" ]; then
    body="{\"device\":{\"deviceId\":\"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f\",\"platform\":\"web\"},\"mobile\":\"$mobile\",\"smsCode\":\"$code\",\"inviteCode\":\"$invite\"}"
  else
    body="{\"device\":{\"deviceId\":\"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f\",\"platform\":\"web\"},\"mobile\":\"$mobile\",\"smsCode\":\"$code\"}"
  fi
  resp=$(curl -s --max-time 15 -X POST "$U/app/auth/sms-login" -H "$CT" -d "$body")
  out=$(printf '%s' "$resp" | python3 -c "import sys,json;d=(json.load(sys.stdin).get('data') or {});print(d.get('userId') or 0, d.get('accessToken') or '')" 2>/dev/null)
  if [ -z "$out" ]; then
    echo "0 BAD_RESPONSE:$(printf '%s' "$resp" | tr -d '\n' | head -c 160)"
  else
    echo "$out"
  fi
}

GB=/tmp/s26-body-$$
GJWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
# 令牌按身份域隔离（neton-docs spec application/identity-realm）：/admin 只认管理员令牌，/app 只认
# 账号令牌，gateway 组走 sk- 令牌。以前这里拿管理员令牌直接调 /app，靠的是管理员 id 与用户 id
# 碰巧都是 1 —— 那正是评审 R01 的越权漏洞，现在一律 401。
# 「用户 1」改成一个真实账号，与网关账户 user_id=1 的账面断言对齐。账号 id 序列默认从 10000 起，
# 这个一次性库里还没有任何账号：临时把序列拨回 1，注册仍走完整的正常路径，注册完立即恢复原值 ——
# 否则后面注册的用户会拿到 2、3…，撞上场景里直插的小 id 账号（S48 的 id=2 等）。
# 令牌跨应用重启有效（会话状态在库与隔离 Redis 里），后面重启后不必重取。
[ "$(q "SELECT count(*) FROM account_users")" = "0" ] || { echo "注册用户 1 之前库里已有账号，无法保证 id=1"; exit 1; }
SEQ0=$(q "SELECT last_value || ',' || is_called FROM account_users_id_seq")
q "SELECT setval('account_users_id_seq', 1, false)" >/dev/null
read -r U1ID UJWT <<<"$(sms_register '+8613900000001')"
q "SELECT setval('account_users_id_seq', ${SEQ0%,*}, '${SEQ0#*,}')" >/dev/null
[ "$U1ID" = "1" ] || { echo "用户 1 注册失败或 id 不是 1（得到 ${U1ID} ${UJWT}）：/app 场景无法与 user_id=1 的账面对齐"; exit 1; }
GID() { q "SELECT id FROM gateway_groups WHERE code='$1'"; }
relay26() { curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-grp","messages":[]}'; }
charged26() { q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-grp' ORDER BY id DESC LIMIT 1"; }

echo "[S26] 计费组解析：缺组/缺映射一律拒绝，不静默回落 default"
seed_reset; fake ok 9931; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-grp','openai_compatible','http://127.0.0.1:9931','default,vip26','m-grp',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-grp'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-grp','2.5','10','0','0',5000,'manual',0,0,0);
   INSERT INTO gateway_groups (code,name,ratio,description,deleted,created_at,updated_at) VALUES ('vip26','VIP 26','2.0',NULL,0,0,0),('del26','待删组','1.0',NULL,0,0,0);
   INSERT INTO member_groups (id,name,status,created_at,updated_at) VALUES (9926,'未映射会员组',1,0,0);
   INSERT INTO account_users (id,nickname,status) VALUES (1,'harness',1) ON CONFLICT (id) DO NOTHING;
   INSERT INTO member_profiles (user_id,group_id) VALUES (1,9926) ON CONFLICT (user_id) DO UPDATE SET group_id=EXCLUDED.group_id;" >/dev/null
VIP26=$(GID vip26)

# (a) 令牌覆盖指向不存在的 code。修复前这里是 `?: "default"`：请求照常放行、按 default 计价，
#     而运营以为自己给这个令牌配了 vip 价 —— 差额不会出现在任何日志里。
q "UPDATE gateway_tokens SET group_override='ghost26', group_assigned=1 WHERE key_hash='$TOKEN_HASH'" >/dev/null
ca=$(relay26); sleep 1
na=$(q "SELECT COUNT(*) FROM gateway_settlements")
da=$(q "SELECT 100000000-balance FROM finance_consumption_accounts WHERE user_id=1")
[ "$ca" = "500" ] && grep -q 'billing_group_config_broken' "$GB" && [ "$na" = "0" ] && [ "$da" = "0" ] \
  && pass "令牌覆盖指向不存在的组 → 500 billing_group_config_broken、零 settlement(${na})、未扣款(${da})" \
  || fail "缺目标组未拒绝: code=${ca}(期望500) body=$(head -c 160 "$GB") settlement=${na} balanceΔ=${da}"

# (b) default 组本身缺失：最后一级也不能回落，只能拒绝
q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH';
   UPDATE gateway_groups SET deleted=1 WHERE code='default';" >/dev/null
cb=$(relay26); sleep 1
nb=$(q "SELECT COUNT(*) FROM gateway_settlements")
q "UPDATE gateway_groups SET deleted=0 WHERE code='default';" >/dev/null
[ "$cb" = "500" ] && grep -q 'billing_group_config_broken' "$GB" && [ "$nb" = "0" ] \
  && pass "default 组缺失 → 500 billing_group_config_broken、零 settlement(${nb})（不凭空按 1.0 计）" \
  || fail "缺 default 组未拒绝: code=${cb}(期望500) body=$(head -c 160 "$GB") settlement=${nb}"

# (c) 会员组无映射，但开关**关着** → 会员组整个不参与解析，照走 default。
#     这条是 (d) 的对照：没有它，「开关真的门控」只是代码里的一行 if，没人验过。
cc=$(relay26); sleep 1
sc26=$(charged26)
[ "$cc" = "200" ] && [ "$sc26" = "7500" ] \
  && pass "开关关闭时会员组不参与解析：200、按 default 组计价 charged=${sc26}" \
  || fail "开关未门控: code=${cc} charged=${sc26}(期望7500，即 default 组 ratio 1.0)"

echo "[S27] 计费组：改显示名不动路由与计价，code 不可变"
q "UPDATE gateway_tokens SET group_override='vip26', group_assigned=1 WHERE key_hash='$TOKEN_HASH'" >/dev/null
c0=$(relay26); sleep 1; s0=$(charged26)
ren=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/group/update" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"id\":$VIP26,\"name\":\"贵宾二十六\",\"ratio\":\"2.0\"}")
newname=$(q "SELECT name FROM gateway_groups WHERE id=$VIP26")
c1=$(relay26); sleep 1; s1=$(charged26)
# 改 code 必须被拒而不是静默忽略：忽略了调用方会以为改成功，而路由与计价仍按旧 code 走
imm=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/group/update" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"id\":$VIP26,\"code\":\"hacked26\",\"name\":\"贵宾二十六\",\"ratio\":\"2.0\"}")
codeNow=$(q "SELECT code FROM gateway_groups WHERE id=$VIP26")
[ "$c0" = "200" ] && [ "$s0" = "15000" ] && [ "$ren" = "200" ] && [ "$newname" = "贵宾二十六" ] \
  && [ "$c1" = "200" ] && [ "$s1" = "15000" ] \
  && pass "改显示名（${newname}）后仍按 code=vip26 路由、按 ratio 2.0 计价：改名前=${s0} 改名后=${s1}" \
  || fail "改名影响了计价: 前=${c0}/${s0} 改名HTTP=${ren} 现名=${newname} 后=${c1}/${s1}(期望均为200/15000)"
# 409 而不是「非 200」：改 code 走的是 conflict()，落 500 就说明它又变回了未分类异常
# （框架会把 message 换成 "Internal Server Error"，管理端拿不到原因）。
[ "$imm" = "409" ] && [ "$codeNow" = "vip26" ] \
  && pass "code 不可变：带不同 code 的更新被拒(409)、库里仍是 ${codeNow}" \
  || fail "code 被改掉了: HTTP=${imm}(期望409) 现值=${codeNow}(期望 vip26)"
# 创建守卫同样要给干净的 4xx：重复 code 是 409，含逗号是 400（逗号会污染 channel.groups 的 CSV，
# 让 'vip,26' 在路由眼里变成两个组）。两者落 500 的话管理端只看到一句 Internal Server Error。
dup=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/group/create" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"code":"vip26","name":"撞车","ratio":"1.0"}')
badcode=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/group/create" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"code":"vip,26","name":"带逗号","ratio":"1.0"}')
ndup=$(q "SELECT COUNT(*) FROM gateway_groups WHERE code IN ('vip26','vip,26')")
[ "$dup" = "409" ] && [ "$badcode" = "400" ] && [ "$ndup" = "1" ] \
  && pass "创建守卫给干净的 4xx：重复 code=${dup}、含逗号=${badcode}、库里仍只有 1 行 vip26" \
  || fail "创建守卫响应码不对: 重复=${dup}(期望409) 含逗号=${badcode}(期望400) 行数=${ndup}(期望1)"

echo "[S28] 被引用的组禁删（令牌覆盖 / 渠道 CSV）"
DEL26=$(GID del26)
d0=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X DELETE "$U/admin/gateway/group/delete/$DEL26" -H "Authorization: Bearer $GJWT")
gone=$(q "SELECT deleted FROM gateway_groups WHERE id=$DEL26")
[ "$d0" = "200" ] && [ "$gone" = "1" ] \
  && pass "无引用的组可删（HTTP=${d0}、deleted=${gone}）" \
  || fail "无引用组删不掉: HTTP=${d0} deleted=${gone}"
# 两类引用必须**分别**被证明。GroupController.delete 的检查顺序是 令牌覆盖 → 渠道 CSV，
# 先命中的先返回，所以只要令牌覆盖还在，「测渠道」那一发拿到的其实是令牌那条原因 ——
# 409 是对的，原因却不是。于是每一发只留一类引用，并断言 409 的 message **点名**是哪一类。
q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH'" >/dev/null

# (2) 只剩令牌覆盖
q "UPDATE gateway_tokens SET group_override='vip26', group_assigned=1 WHERE key_hash='$TOKEN_HASH'" >/dev/null
d2=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X DELETE "$U/admin/gateway/group/delete/$VIP26" -H "Authorization: Bearer $GJWT")
m2=$(head -c 300 "$GB" 2>/dev/null)
a2=$(q "SELECT deleted FROM gateway_groups WHERE id=$VIP26")
q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH'" >/dev/null

# (3) 只剩渠道 CSV（c-grp 的 groups 一直是 'default,vip26'）
d3=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X DELETE "$U/admin/gateway/group/delete/$VIP26" -H "Authorization: Bearer $GJWT")
m3=$(head -c 300 "$GB" 2>/dev/null)
a3=$(q "SELECT deleted FROM gateway_groups WHERE id=$VIP26")
p2=$(printf '%s' "$m2" | grep -c '"message":"GROUP_IN_USE_BY_TOKEN"')
p3=$(printf '%s' "$m3" | grep -c '"message":"GROUP_IN_USE_BY_CHANNEL"')
[ "$d2" = "409" ] && [ "$a2" = "0" ] && [ "$p2" = "1" ] \
  && [ "$d3" = "409" ] && [ "$a3" = "0" ] && [ "$p3" = "1" ] \
  && pass "两类引用分别被证明（各 409、组仍在 deleted=0、message 各点名一类）：令牌覆盖 点名=${p2}、渠道 CSV 点名=${p3}" \
  || fail "删除保护没分开证明: 令牌=${d2}(期望409)/deleted=${a2}/点名=${p2}(期望1) 渠道=${d3}(期望409)/deleted=${a3}/点名=${p3}(期望1) m2=${m2:0:110} m3=${m3:0:110}"

echo "[S29] 用户不能自行提组"
# 用户建 Key 时可以选分组（group），但只能在对他开放的范围里选（default + 用户可选 + 单独开通的）；
# 运营指定用的 groupOverride / groupAssigned 不在自助 DTO 里。
# 这里不断言注入请求的响应码：@Body 目前用默认 Json 解码（ignoreUnknownKeys=false），所以多塞
# 一个键会被直接 400；但那是框架的解码宽严，不是本场景要守的东西 —— 哪天有人为兼容客户端
# 放宽了它，提组依然必须失败。所以只断言不变量：无论注入请求结局如何，自助路径写不进
# group_override；并额外走一遍干净请求，证明接口本身是通的（否则「零泄漏」只是接口坏掉的副作用）。
inj=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/token/create" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"name":"s29inj","groupOverride":"vip26"}')
# 按名字收窄：S28 为了测删除保护，用 SQL 给 harness 令牌写过 group_override
leak=$(q "SELECT COUNT(*) FROM gateway_tokens WHERE name LIKE 's29%' AND group_override IS NOT NULL")
mytok=$(curl -s --max-time 10 -X POST "$U/app/gateway/token/create" -H "Authorization: Bearer $UJWT" -H "$CT" \
  -d '{"name":"s29ok"}')
TID=$(echo "$mytok" | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('id',''))" 2>/dev/null)
go=$(q "SELECT COALESCE(group_override,'<null>') FROM gateway_tokens WHERE id=$TID")
[ "$leak" = "0" ] && [ -n "$TID" ] && [ "$go" = "<null>" ] \
  && pass "自助建 Key 提不了组：注入请求 HTTP=${inj} 且零泄漏行，干净请求建出令牌 ${TID} 的 group_override=${go}" \
  || fail "用户能自行提组: 泄漏行=${leak}(期望0) 干净建Key id=${TID} group_override=${go}(期望 <null>) 注入HTTP=${inj} body=$(head -c 200 "$GB")"
# 选一个不对他开放的分组（vip26 不是「用户可选」、也没单独开通给他）→ 400 TOKEN_GROUP_NOT_ALLOWED，一行不写
sel=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/token/create" -H "Authorization: Bearer $UJWT" -H "$CT" \
  -d '{"name":"s29sel","group":"vip26"}')
selrows=$(q "SELECT COUNT(*) FROM gateway_tokens WHERE name='s29sel'")
[ "$sel" = "400" ] && grep -q TOKEN_GROUP_NOT_ALLOWED "$GB" && [ "$selrows" = "0" ] \
  && pass "自助建 Key 选不对自己开放的分组：HTTP=${sel} TOKEN_GROUP_NOT_ALLOWED、零写入" \
  || fail "用户选到了不对他开放的分组: HTTP=${sel}(期望400) 行数=${selrows}(期望0) body=$(head -c 200 "$GB")"
# 组管理只在 admin 组：app 组没有这条路由，且 admin 路由不带凭据必须拒
ratioBefore=$(q "SELECT ratio FROM gateway_groups WHERE id=$VIP26")
appgrp=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/gateway/group/update" -H "Authorization: Bearer $UJWT" -H "$CT" -d "{\"id\":$VIP26,\"name\":\"x\",\"ratio\":\"0.1\"}")
noauth=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/group/update" -H "$CT" -d "{\"id\":$VIP26,\"name\":\"x\",\"ratio\":\"0.1\"}")
ratioNow=$(q "SELECT ratio FROM gateway_groups WHERE id=$VIP26")
# 倍率跟攻击前读到的值比，不硬编码 "2.0"：建组时过了 PricingCalc.normalize，它会剥掉尾随零，
# 库里存的是 "2"。写期望字面量会把「规范化行为」误报成「倍率被改了」。
[ "$appgrp" = "404" ] && [ "$noauth" = "401" ] && [ "$ratioNow" = "$ratioBefore" ] \
  && pass "提组入口只在管理端：/app 无此路由(${appgrp})、/admin 无凭据被拒(${noauth})、倍率未动(${ratioBefore}->${ratioNow})" \
  || fail "提组入口有洞: /app/gateway/group/update=${appgrp}(期望404) /admin 无凭据=${noauth}(期望401) ratio=${ratioBefore}->${ratioNow}(期望不变)"


echo "[S30] 充值入口：汇率没配就拒绝（在线充值未开通），不静默按 1:1 发额度"
# 此时是清洁启动（S23 起就没带 env），NETONAPI_QUOTA_PER_PRICE_UNIT 未设。
# 静默 1:1 的后果是「充 100 得 100 μUSD」—— 数字太小看不出问题，而换成 1:1000 的部署
# 就是白送一千倍额度，且台账上一切正常。所以必须拒绝，而且原因要能查到。
# 框架对未分类异常一律回 500 + "Internal Server Error"（message 不进信封，见
# BufferedHttpDispatcher 的兜底分支），真实原因异步落 infra_api_error_logs（infra 的
# DbErrorLogWriter）—— 这里连它一起断言：光拒绝不够，运维得能查出是哪个环变量没配。
nrc0=$(q "SELECT COUNT(*) FROM gateway_quota_recharges")
ntx0=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref LIKE 'gateway:quota:%'")
# 余额用「请求前后不变」而不是绝对值：走到这里 S26(c)/S27 已经真扣过费（共 37500），
# 写 100000000 等于把前面场景的花费误报成「充值入口漏了额度」。
balBefore=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
r1=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"sandbox_alipay"}')
nrc1=$(q "SELECT COUNT(*) FROM gateway_quota_recharges")
ntx1=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref LIKE 'gateway:quota:%'")
bal0=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
# 没配汇率 = 在线充值未开通：503 + RECHARGE_UNAVAILABLE（控制台据此提示联系客户经理），不是 500
[ "$r1" = "503" ] && grep -q 'RECHARGE_UNAVAILABLE' "$GB" && [ "$nrc1" = "$nrc0" ] && [ "$ntx1" = "$ntx0" ] && [ "$bal0" = "$balBefore" ] \
  && pass "汇率未配 → 503 RECHARGE_UNAVAILABLE、零意图单(${nrc1})、零发放(${ntx1})、余额未动(${balBefore}->${bal0})" \
  || fail "缺汇率没有干净拒绝: HTTP=${r1}(期望503) 意图单=${nrc0}->${nrc1} 台账=${ntx0}->${ntx1} 余额=${balBefore}->${bal0}(期望不变) body=$(head -c 160 "$GB")"
# 运维查得到原因：后端日志点名缺的环境变量；充值页读的开通状态也是「未开通」
op30=$(curl -s --max-time 10 "$U/app/gateway/recharge/options" -H "Authorization: Bearer $UJWT" | python3 -c "import sys,json;d=json.load(sys.stdin)['data'];print(d['online'],d['quotaPerPriceUnit'])" 2>/dev/null)
grep -q 'recharge rejected: online top-up is not configured (set NETONAPI_QUOTA_PER_PRICE_UNIT)' "$WORK/logs/all.log" && [ "$op30" = "False None" ] \
  && pass "拒绝原因可查（日志点名 NETONAPI_QUOTA_PER_PRICE_UNIT），充值开通状态 online=false" \
  || fail "拒绝原因 / 开通状态: 日志$(grep -c 'online top-up is not configured' "$WORK/logs/all.log")条 options='${op30}'(期望 False None)"
# channelCode 必填：payment 没有「默认渠道」这回事（PayOrderLogic.resolveRoute 收到 null 直接判不可用），
# 留空只会在下单那步才 400，白白在钱据表里留一张开完就关的单 —— 对账时那是纯噪声。
r2=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100}')
nrc2=$(q "SELECT COUNT(*) FROM gateway_quota_recharges")
[ "$r2" = "400" ] && [ "$nrc2" = "$nrc0" ] \
  && pass "缺 channelCode → 400 且不留意图单(${nrc2})，校验在建单之前" \
  || fail "缺 channelCode 处理不对: HTTP=${r2}(期望400) 意图单=${nrc0}->${nrc2}(期望不变)"

# ══ 以下场景跑在带 env 的这次启动上：S31–S35 需要会员组计费与充值汇率，故重启带 env；
# 其后的兑换码场景（S36+）复用同一次启动与同一个 admin JWT。
# 重启后重取 JWT（与 :582 / :617 / :700 同一惯例）。后面没有场景了，所以末尾不需要
# 再还原成清洁启动：cleanup 会杀掉进程并 drop 整个库，没有东西会被污染。
stop_app; boot_app NETONAPI_MEMBER_GROUP_BILLING=true NETONAPI_QUOTA_PER_PRICE_UNIT=1000
GJWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
op31=$(curl -s --max-time 10 "$U/app/gateway/recharge/options" -H "Authorization: Bearer $UJWT" | python3 -c "import sys,json;d=json.load(sys.stdin)['data'];print(d['online'],d['quotaPerPriceUnit'],'mock' in d)" 2>/dev/null)
# 模拟充值已整体删除：options 里不再有 mock 字段，用户侧接口也不存在（凭空发额度只能由运营在管理台手动充值）
mk31=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/app/gateway/recharge/mock" -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"amount":1000000}')
[ "$op31" = "True 1000 False" ] && [ "$mk31" = "404" ] && pass "配了汇率：充值开通状态 online=true、汇率 1000；模拟充值接口不存在(${mk31})" || fail "充值开通状态: '${op31}'(期望 True 1000 False) 模拟充值=${mk31}(期望404)"

echo "[S31] 在途改 Key 的分组：按下单时冻结的快照计价"
# 计价只看 Key 绑定的分组（BillingGroupResolver.resolve(token)），每次解析都活读 DB。
# 所以本场景真的能测到东西：如果结算重查组，中途把 Key 换到 ratio 5.0 的组就会把 15000 变成 37500。
# Key 先绑 vip26 且是**用户自选**（group_assigned=0）：vip26 不对所有人开放，用户能选它全靠会员组 9926 的映射
# —— 顺带证明「会员组映射 = 可选范围」这条在开关打开时真的生效。在途换组用运营指定（hot31 不对他开放）。
# S17 测的是「在途改模型价/改 default 组倍率」，这里测的是「在途换掉 Key 的分组」—— 另一条路径。
seed_reset; fake slowok 9932; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-snap31','openai_compatible','http://127.0.0.1:9932','default,vip26,hot31','m-snap31',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-snap31'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-snap31','2.5','10','0','0',5000,'manual',0,0,0);
   INSERT INTO member_groups (id,name,status,created_at,updated_at) VALUES (9927,'热点会员组',1,0,0) ON CONFLICT (id) DO NOTHING;
   UPDATE member_profiles SET group_id=9926 WHERE user_id=1;
   UPDATE gateway_tokens SET group_override='vip26', group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null
# 组与映射走管理端 API 建（而不是直插 SQL）：顺便让 requireMappingFree 与会员组列真的跑一遍
hot=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/group/create" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"code":"hot31","name":"热点三十一","ratio":"5.0","memberGroupId":9927}')
mp=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/group/update" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"id\":$VIP26,\"name\":\"贵宾二十六\",\"ratio\":\"2.0\",\"memberGroupId\":9926}")
if [ "$hot" != "200" ] || [ "$mp" != "200" ]; then
  fail "S31 前置失败：建 hot31=${hot} 映射 vip26->9926=${mp} body=$(head -c 200 "$GB")"
else
  relay31() { curl -s --max-time 25 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-snap31","messages":[]}'; }
  charged31() { q "SELECT charged FROM gateway_usage_logs WHERE request_model='m-snap31' ORDER BY id DESC LIMIT 1"; }
  # 对照一：映射生效时按 vip26 的 ratio 2.0 收 15000（不是 default 的 7500，也不是 hot31 的 37500）
  c0=$(relay31); sleep 1; s0=$(charged31)
  # 在途改组：上游 2s 慢响应，sleep 1 后请求必然已预留、未结算
  ( relay31 >/tmp/s31-code-$$ ) & CURL31=$!
  sleep 1
  q "UPDATE gateway_tokens SET group_override='hot31', group_assigned=1 WHERE key_hash='$TOKEN_HASH'" >/dev/null
  wait "$CURL31"; sleep 1
  ci=$(cat /tmp/s31-code-$$ 2>/dev/null); rm -f /tmp/s31-code-$$
  si=$(charged31)
  # 对照二：变更生效后的**新**请求按 hot31 的 5.0 收 37500。这一发是关键：
  # 没它就无法区分「快照真的冻结了」与「换组根本没生效」（后者也会停在 15000）。
  c2=$(relay31); sleep 1; s2=$(charged31)
  q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH'" >/dev/null   # 还原，不污染后续场景
  [ "$c0" = "200" ] && [ "$s0" = "15000" ] && [ "$ci" = "200" ] && [ "$si" = "15000" ] && [ "$c2" = "200" ] && [ "$s2" = "37500" ] \
    && pass "在途改 Key 的分组不改本次计价：改前=${s0}（会员组映射放行的自选 vip26，2.0）在途=${si}（仍按 2.0）改后新请求=${s2}（按 hot31 的 5.0）" \
    || fail "在途改组影响了计价: 改前=${c0}/${s0}(期望200/15000) 在途=${ci}/${si}(期望200/15000) 改后=${c2}/${s2}(期望200/37500)"
fi

echo "[S32] 充值闭环：下单 → 回调 → 入账，并发/重投只入一次"
# 测试环境已显式允许模拟支付，此处再开 payment.mock.enabled；payment V002 已种子 sandbox_alipay 渠道。
# value_type 列不填：它只是后台渲染控件的冗余元数据（权威在代码里的 SettingDefinition），
# currentValue() 只读 value。
seed_reset
q "INSERT INTO system_settings (category,setting_key,value,name,created_at,updated_at)
     VALUES ('payment','payment.mock.enabled','true','模拟支付模式',0,0)
     ON CONFLICT (setting_key) DO UPDATE SET value='true';
   DELETE FROM gateway_quota_recharges;" >/dev/null
rc32=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"sandbox_alipay"}')
jdata() { python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('$1',''))" < "$GB" 2>/dev/null; }
RID=$(jdata rechargeId); MOID=$(jdata merchantOrderId); AMT=$(jdata amountMicro)
poid=$(q "SELECT COALESCE(pay_order_id,0) FROM gateway_quota_recharges WHERE id=${RID:-0}")
[ "$rc32" = "200" ] && [ "$AMT" = "100000" ] && [ "$MOID" = "gateway:quota:$RID" ] && [ "$poid" != "0" ] \
  && pass "下单：price=100 × 汇率1000 → amountMicro=${AMT}、merchantOrderId=${MOID}、pay_order_id 已回填(${poid})" \
  || fail "下单不对: HTTP=${rc32} amountMicro=${AMT}(期望100000) merchantOrderId=${MOID} pay_order_id=${poid} body=$(head -c 200 "$GB")"
# 5 路并发回调：真实渠道会重试，运维也会手工补单。三层幂等里这里靠的是
# payment 的 status 早退与 markPaid 的乐观锁占位；极端竞态下还有 ref 唯一约束兜底。
# 必须 wait 到具体 PID：裸 wait 会等上 fake 服务器与网关（它们是同一 shell 的后台子进程）。
CODES=/tmp/s32-codes-$$; : > "$CODES"; CB=""
for i in 1 2 3 4 5; do
  curl -s --max-time 15 -o /dev/null -w "%{http_code}\n" -X POST "$U/app/pay/channel-notify/sandbox_alipay/mock-success" \
    -H "$CT" -d "{\"merchantOrderId\":\"$MOID\"}" >> "$CODES" & CB="$CB $!"
done
wait $CB; sleep 1
ok32=$(grep -c '^200$' "$CODES"); rm -f "$CODES"
bal32=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
ntx32=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='$MOID'")
ps32=$(q "SELECT pay_status FROM gateway_quota_recharges WHERE id=$RID")
pos32=$(q "SELECT status FROM finance_orders WHERE merchant_order_id='$MOID'")
[ "$bal32" = "100100000" ] && [ "$ntx32" = "1" ] && [ "$ps32" = "1" ] && [ "$pos32" = "1" ] \
  && pass "5 路并发回调（${ok32}/5 返回200）只入账一次：余额 100000000→${bal32}(+100000)、台账 ${ntx32} 条、充值单与支付单均已支付" \
  || fail "并发回调没幂等: 余额=${bal32}(期望100100000) 台账=${ntx32}(期望1) pay_status=${ps32}(期望1) finance_orders.status=${pos32}(期望1) 200数=${ok32}"
# 串行重投：此时支付单已 SUCCESS，updateSuccess 在 publish 之前就早退了，根本不会二次发事件
curl -s --max-time 15 -o /dev/null -X POST "$U/app/pay/channel-notify/sandbox_alipay/mock-success" -H "$CT" -d "{\"merchantOrderId\":\"$MOID\"}"
sleep 1
bal32b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
ntx32b=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='$MOID'")
[ "$bal32b" = "$bal32" ] && [ "$ntx32b" = "1" ] \
  && pass "串行重投不再入账：余额仍 ${bal32b}、台账仍 ${ntx32b} 条" \
  || fail "重投又入账了: 余额 ${bal32}→${bal32b} 台账 ${ntx32}→${ntx32b}"

# 后台「同步支付状态」：向支付平台查单，平台确认已付才入账；没有无凭证的「标记已支付」。
# 已支付的单 → ALREADY_FINAL；新开一笔待支付单走沙箱 → 沙箱没有支付凭证 → WAITING，订单与余额都不动；无凭据 → 401。
# GJWT 由 S30 重启后重新登录取得。
PO32=$(q "SELECT id FROM finance_orders WHERE merchant_order_id='$MOID'")
sy1=$(curl -s --max-time 15 -X POST "$U/admin/pay/order/sync/$PO32" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{}' | python3 -c "import sys,json;print(json.load(sys.stdin)['data']['status'])" 2>/dev/null)
curl -s --max-time 15 -o "$GB" -X POST "$U/app/gateway/recharge" -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"sandbox_alipay"}'
MOID2=$(jdata merchantOrderId); PO32B=$(q "SELECT id FROM finance_orders WHERE merchant_order_id='$MOID2'")
sy2=$(curl -s --max-time 15 -X POST "$U/admin/pay/order/sync/$PO32B" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{}' | python3 -c "import sys,json;print(json.load(sys.stdin)['data']['status'])" 2>/dev/null)
st32b=$(q "SELECT status FROM finance_orders WHERE id=$PO32B"); bal32c=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
sy3=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/admin/pay/order/sync/$PO32B" -H "$CT" -d '{}')
[ "$sy1" = "ALREADY_FINAL" ] && [ "$sy2" = "WAITING" ] && [ "$st32b" = "0" ] && [ "$bal32c" = "$bal32" ] && [ "$sy3" = "401" ] \
  && pass "同步支付状态：已支付单=${sy1}；沙箱待支付单=${sy2}（尚无收款凭证，订单仍待支付、余额不动）；无凭据=${sy3}" \
  || fail "同步支付状态不对: 已支付单=${sy1}(期望ALREADY_FINAL) 沙箱单=${sy2}(期望WAITING) 订单状态=${st32b}(期望0) 余额 ${bal32}→${bal32c} 无凭据=${sy3}(期望401)"

echo "[S33] 入账失败可恢复：整笔回滚，不留「付了钱没额度」也不留「已支付但台账没记」"
rc33=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"sandbox_alipay"}')
RID2=$(jdata rechargeId); MOID2="gateway:quota:$RID2"
# 伪装成「已退款」：markPaid 见到不可入账的状态会抛（已关闭仍可入账：过期临界点付款的钱要认），异常沿 SYNC 监听者传回 payment 的
# updateSuccess 事务 → 整笔回滚。这正是想要的：宁可支付单停在未支付（可重投），
# 也不要它变成已支付而额度没发 —— 后者没人会再去看，钱就静静消失了。
q "UPDATE gateway_quota_recharges SET pay_status=3 WHERE id=$RID2" >/dev/null
cb33=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/app/pay/channel-notify/sandbox_alipay/mock-success" -H "$CT" -d "{\"merchantOrderId\":\"$MOID2\"}")
sleep 1
pos33=$(q "SELECT status FROM finance_orders WHERE merchant_order_id='$MOID2'")
ntx33=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='$MOID2'")
bal33=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
[ "$cb33" != "200" ] && [ "$pos33" = "0" ] && [ "$ntx33" = "0" ] && [ "$bal33" = "$bal32" ] \
  && pass "入账失败 → 整笔回滚：回调 HTTP=${cb33}、支付单仍待支付(status=${pos33})、台账 ${ntx33} 条、余额未动(${bal33})" \
  || fail "入账失败没有整笔回滚: HTTP=${cb33} finance_orders.status=${pos33}(期望0) 台账=${ntx33}(期望0) 余额=${bal33}(期望${bal32})"
# 修好原因后重投即可到账：失败必须是**可恢复**的，而不是一次失败就把这笔钱永久卡住
q "UPDATE gateway_quota_recharges SET pay_status=0 WHERE id=$RID2" >/dev/null
cb33b=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/app/pay/channel-notify/sandbox_alipay/mock-success" -H "$CT" -d "{\"merchantOrderId\":\"$MOID2\"}")
sleep 1
pos33b=$(q "SELECT status FROM finance_orders WHERE merchant_order_id='$MOID2'")
ntx33b=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='$MOID2'")
bal33b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
ps33b=$(q "SELECT pay_status FROM gateway_quota_recharges WHERE id=$RID2")
[ "$cb33b" = "200" ] && [ "$pos33b" = "1" ] && [ "$ntx33b" = "1" ] && [ "$bal33b" = "100200000" ] && [ "$ps33b" = "1" ] \
  && pass "重投即恢复：支付单转已支付、台账 1 条、余额 ${bal33}→${bal33b}(+100000)" \
  || fail "重投没恢复: HTTP=${cb33b} finance_orders.status=${pos33b}(期望1) 台账=${ntx33b}(期望1) 余额=${bal33b}(期望100200000) pay_status=${ps33b}(期望1)"

echo "[S86] 充值金额边界、回调金额核对、退款扣回额度"
# 三处钱的口子，各一条断言：
#   ① 下单金额有上下限（gateway.recharge.min_price / max_price，单位分）—— 1 分钱订单只会刷手续费
#   ② 回调带来的实付金额必须等于订单金额 —— 否则改一下回调里的金额就能 1 分钱买 100 元额度
#   ③ 退款按比例扣回已发放的额度，台账留一条 refund —— 否则「先充值、用掉、再退款」白拿额度
lo86=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":99,"channelCode":"sandbox_alipay"}')
klo86=no; grep -q 'RECHARGE_PRICE_TOO_LOW' "$GB" && klo86=yes
hi86=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":1000001,"channelCode":"sandbox_alipay"}')
khi86=no; grep -q 'RECHARGE_PRICE_TOO_HIGH' "$GB" && khi86=yes
[ "$lo86" = "400" ] && [ "$klo86" = "yes" ] && [ "$hi86" = "400" ] && [ "$khi86" = "yes" ] \
  && pass "充值金额边界：99 分 → TOO_LOW、1000001 分 → TOO_HIGH" \
  || fail "充值金额边界: 低=${lo86}(期望400,点名=${klo86}) 高=${hi86}(期望400,点名=${khi86})"

c86=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":200,"channelCode":"sandbox_alipay"}')
RID86=$(jdata rechargeId); MOID86="gateway:quota:$RID86"
bal86a=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
curl -s --max-time 15 -o /dev/null -X POST "$U/app/pay/channel-notify/sandbox_alipay/mock-success" -H "$CT" \
  -d "{\"merchantOrderId\":\"$MOID86\",\"amount\":\"1\"}"
sleep 1
pos86=$(q "SELECT status FROM finance_orders WHERE merchant_order_id='$MOID86'")
ntx86=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='$MOID86'")
curl -s --max-time 15 -o /dev/null -X POST "$U/app/pay/channel-notify/sandbox_alipay/mock-success" -H "$CT" \
  -d "{\"merchantOrderId\":\"$MOID86\",\"amount\":\"200\"}"
sleep 1
pos86b=$(q "SELECT status FROM finance_orders WHERE merchant_order_id='$MOID86'")
bal86b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
[ "$c86" = "200" ] && [ "$pos86" = "0" ] && [ "$ntx86" = "0" ] && [ "$pos86b" = "1" ] && [ "$bal86b" = "$((bal86a+200000))" ] \
  && pass "回调金额核对：实付 1 分 ≠ 订单 200 分 → 不入账；实付相符 → 入账 +200000" \
  || fail "回调金额核对: 下单=${c86} 不符后支付单=${pos86}(期望0) 台账=${ntx86}(期望0) 相符后=${pos86b}(期望1) 余额=${bal86a}→${bal86b}(期望+200000)"

[ -n "$GJWT" ] || GJWT=$(admin_jwt)
rf86=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/admin/pay/refund/create" \
  -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"merchantOrderId\":\"$MOID86\",\"merchantRefundId\":\"s86-refund-$RID86\",\"refundAmount\":100}")
# 申请只生成沙箱凭证，查单确认后才允许扣回。重复查单必须幂等。
refund_sync86() {
  local id
  id=$(q "SELECT id FROM finance_refunds WHERE merchant_refund_id='$1'")
  [[ "$id" =~ ^[0-9]+$ ]] || return 1
  curl -fsS --max-time 20 -X POST "$U/admin/pay/refund/sync/$id" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{}' |
    python3 -c 'import sys,json; r=json.load(sys.stdin);sys.exit(0 if r["code"]==0 and r["data"]["status"]==2 else 1)'
}
pending86=$(q "SELECT f.status||':'||a.balance||':'||(SELECT count(*) FROM finance_consumption_transactions WHERE ref='refund:$MOID86') FROM finance_refunds f JOIN finance_consumption_accounts a ON a.user_id=1 WHERE f.merchant_refund_id='s86-refund-$RID86'")
[ "$pending86" = "1:$bal86b:0" ] && pass "退款受理待确认，无扣款无流水" || fail "退款待确认 $pending86"
refund_sync86 "s86-refund-$RID86" || fail "首笔退款查单"
bal86c=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
ps86=$(q "SELECT pay_status FROM gateway_quota_recharges WHERE id=$RID86")
rtx86=$(q "SELECT type||':'||amount FROM finance_consumption_transactions WHERE ref='refund:$MOID86'")
pos86c=$(q "SELECT status FROM finance_orders WHERE merchant_order_id='$MOID86'")
[ "$rf86" = "200" ] && [ "$bal86c" = "$((bal86b-100000))" ] && [ "$ps86" = "1" ] && [ "$pos86c" = "1" ] && [ "$rtx86" = "refund:-100000" ] \
  && pass "部分退款扣回 100000，支付单与充值单尚未全退，台账 ${rtx86}" \
  || fail "退款扣回: HTTP=${rf86} 余额=${bal86b}→${bal86c} 充值单=${ps86} 台账='${rtx86}' 支付单=${pos86c} body=$(head -c 200 "$GB")"
# 同号重投、第二次退款及全退事件不得重复扣款。
for suffix86 in "" "-rest" "-rest"; do
  curl -fsS --max-time 15 -o "$GB" -X POST "$U/admin/pay/refund/create" \
    -H "Authorization: Bearer $GJWT" -H "$CT" \
    -d "{\"merchantOrderId\":\"$MOID86\",\"merchantRefundId\":\"s86-refund-$RID86$suffix86\",\"refundAmount\":100}" || fail "退款重投失败 $suffix86"
  refund_sync86 "s86-refund-$RID86$suffix86" || fail "退款确认及重查 $suffix86"
done
end86=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
state86=$(q "SELECT r.pay_status||':'||o.status FROM gateway_quota_recharges r JOIN finance_orders o ON r.pay_order_id=o.id WHERE r.id=$RID86")
rows86=$(q "SELECT count(*)||':'||sum(amount) FROM finance_consumption_transactions WHERE type='refund' AND (ref='refund:$MOID86' OR ref LIKE 'refund:$MOID86:%')")
[ "$end86" = "$bal86a" ] && [ "$state86" = "3:2" ] && [ "$rows86" = "2:-200000" ] \
  && pass "两次退款及重投，累计扣回 200000，余额恢复，支付单与充值单均全退" \
  || fail "分次退款不一致 余额=$end86 期望=$bal86a 状态=$state86 台账=$rows86"

echo "[S34] 钱包充值不增网关额度（两个账本不共用余额）"
# 同一笔支付不能既进钱包又进网关额度：那样一次付款发放两份价值。
# 分流靠 merchant_order_id 前缀，两个监听者各认各的：网关那个对 `wallet:recharge:` 直接 return，
# 钱包那个对 `gateway:quota:` 也一样 —— 任何一方误认都会在账面上多出一份钱。
nrc34=$(q "SELECT COUNT(*) FROM gateway_quota_recharges")
gbal34=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
w1=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/pay/wallet-recharge/create" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"totalPrice":200,"payPrice":200,"bonusPrice":0}')
WRID=$(python3 -c "import sys,json;print(json.load(sys.stdin).get('data',''))" < "$GB" 2>/dev/null)
w2=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/app/pay/wallet-recharge/submit?rechargeId=$WRID&channelCode=sandbox_alipay" \
  -H "Authorization: Bearer $UJWT")
w3=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/app/pay/channel-notify/sandbox_alipay/mock-success" \
  -H "$CT" -d "{\"merchantOrderId\":\"wallet:recharge:$WRID\"}")
sleep 1
wps=$(q "SELECT pay_status FROM finance_wallet_recharges WHERE id=${WRID:-0}")
wbal=$(q "SELECT COALESCE(balance,-1) FROM finance_wallets WHERE user_id=1")
nrc34b=$(q "SELECT COUNT(*) FROM gateway_quota_recharges")
gbal34b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
ngtx=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='wallet:recharge:$WRID'")
[ "$w1" = "200" ] && [ "$w2" = "200" ] && [ "$w3" = "200" ] && [ "$wps" = "1" ] && [ "$wbal" = "200" ] \
  && [ "$nrc34b" = "$nrc34" ] && [ "$gbal34b" = "$gbal34" ] && [ "$ngtx" = "0" ] \
  && pass "钱包充值 200 只进钱包（finance_wallets.balance=${wbal}）：网关充值单 ${nrc34}→${nrc34b}、网关余额仍 ${gbal34b}、台账无以 wallet: 为 ref 的记录" \
  || fail "两个账本串了: 建单=${w1} 发起=${w2} 回调=${w3} 钱包pay_status=${wps}(期望1) 钱包余额=${wbal}(期望200) 网关充值单=${nrc34}->${nrc34b} 网关余额=${gbal34}->${gbal34b} wallet前缀台账=${ngtx}(期望0)"

echo "[S35] Key 自选的分组不再对用户开放 → 403，且 5xx/4xx 的日志级别分得开"
# Key 绑着用户自选的 vip26（group_assigned=0），而 vip26 不对所有人开放、只经会员组 9926 的映射开给他。
# 把他挪到没映射的会员组 9999 = 收回了这个分组：这把 Key 必须立即 403，而不是继续按 vip26 的价计费。
# 这是运营决策，不是故障 —— 配置不变就永远 403，回 5xx 客户端会一直重试撞墙，
# 与 RelayEngine 里 no_candidate 非 retryable 走 404 是同一条标准（见 GroupReject 的 KDoc）。
# 拒绝走 respondError、不抛异常，所以框架那条「5xx → 落 infra_api_error_logs」的路径不可达，
# 日志级别就是运营唯一的告警面 —— 于是级别本身要锁：5xx 类必须 ERROR，403 必须留 WARN。
# 注意：error.log 收的是 WARN+（不是只有 ERROR），所以断言读级别字段，不读文件归属。
#
# 模型名在这里是**无关变量**：S32 的 seed_reset 已 TRUNCATE 掉渠道与价格，此刻没有任何可用模型。
# 这不是疏漏 —— resolve 在 RelayEngine 里排在选渠道之前（:97 vs :125），拒绝必然先发生。但只有
# 403 一条断言的话，「403 只是环境反正跑不通的副产品」这个可能排除不掉（S29 犯过同类错）。
# 所以补一个对照组：把映射还原后同一发请求必须**换个失败原因**，证明解析这一层已经放行、
# 403 确实由 group_id=9999 造成（收回了可选范围），而不是普遍坏掉。对照组的期望值是 **503 no_available_channel**
# 而不是 404：渠道表为空时 noCandidateReason 第一层就返回 NO_CHANNEL_ENABLED，而它的
# retryable=true（渠道全下线是运维态、可能自行恢复，与「模型根本没配」不同）。
q "UPDATE member_profiles SET group_id=9999 WHERE user_id=1;
   UPDATE gateway_tokens SET group_override='vip26', group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null
na=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" \
  -H "$AUTH" -H "$CT" -d '{"model":"m-snap31","messages":[]}')
nabody=$(grep -c "billing_group_not_allowed" "$GB")
q "UPDATE member_profiles SET group_id=9926 WHERE user_id=1" >/dev/null
ctl=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" \
  -H "$AUTH" -H "$CT" -d '{"model":"m-snap31","messages":[]}')
ctlbody=$(grep -c "no_available_channel" "$GB")
q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH'" >/dev/null
sleep 1   # 日志异步落盘，与 S30 等错误日志同理
loglvl() { grep "reason=$1" "$WORK/logs/all.log" 2>/dev/null | tail -1 | grep -oE " (ERROR|WARN|INFO) " | tr -d ' '; }
nalvl=$(loglvl NOT_ALLOWED)
cblvl=$(loglvl CONFIG_BROKEN)
cbn=$(grep -c "reason=CONFIG_BROKEN" "$WORK/logs/all.log" 2>/dev/null)
[ "$na" = "403" ] && [ "$nabody" = "1" ] && [ "$ctl" = "503" ] && [ "$ctlbody" = "1" ] \
  && [ "$nalvl" = "WARN" ] && [ "$cblvl" = "ERROR" ] && [ "${cbn:-0}" -ge 2 ] \
  && pass "Key 自选的分组被收回（会员组挪到未映射组）→ 403 billing_group_not_allowed（对照：会员组还原后同一发变 503 no_available_channel，已走到选渠道阶段，证明拒绝出自分组复核）；告警级别分得开：NOT_ALLOWED=${nalvl}、CONFIG_BROKEN=${cblvl}(${cbn} 行)" \
  || fail "收回分组后的处置不对: HTTP=${na}(期望403) body命中=${nabody}(期望1) 对照组=${ctl}(期望503)/${ctlbody}(期望1) NOT_ALLOWED级别=${nalvl}(期望WARN) CONFIG_BROKEN级别=${cblvl}(期望ERROR，${cbn:-0}行)"

echo "[S36] 兑换码：生成 → 兑换 → 入账，重复兑换只入一次"
# 台账的 type='redeem' 与「ref = 兑换码」从 V001 起就预留着，此前没有任何代码会产生这种记录。
# 这里锁的不变量是「一码一次」：断言的不只是响应码，而是**拒绝 + 余额不变 + 台账仍一条**
# 三件事同时成立（与 S26 锁静默回落、S32 锁并发回调同一套路数）—— 只看状态码的话，
# 重复入账照样能返回 409。
gen36=$(curl -s --max-time 20 -X POST "$U/admin/gateway/redemption/generate" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"quotaMicro":50000,"count":3,"note":"S36 活动码"}')
batch36=$(printf '%s' "$gen36" | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('batchId',''))" 2>/dev/null)
c36=$(printf '%s' "$gen36" | python3 -c "import sys,json;print(' '.join((json.load(sys.stdin).get('data') or {}).get('codes',[])))" 2>/dev/null)
c1=$(echo "$c36" | cut -d' ' -f1)
# DB 存无分隔大写裸码、返回给运营的是分组展示形态，两边靠 normalize 对齐。这两条断的是设计本身：
# 只按字面量比对的话，运营发出去的码用户照着输入却兑不了，而后台看那张码明明还是未用。
raw36=$(q "SELECT code FROM gateway_redemption_codes WHERE batch_id='$batch36' ORDER BY id LIMIT 1")
c1bare=$(printf '%s' "$c1" | tr -d '-' | tr 'a-z' 'A-Z')
bal36=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
red36() { curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/redeem" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d "$1"; }
d1=$(red36 "{\"code\":\"$c1\"}"); sleep 1
bal36a=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
tx1=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='redeem' AND ref='redeem:$raw36'")
st1=$(q "SELECT status FROM gateway_redemption_codes WHERE code='$raw36'")
uu1=$(q "SELECT COALESCE(used_user_id,0) FROM gateway_redemption_codes WHERE code='$raw36'")
d2=$(red36 "{\"code\":\"$c1\"}"); sleep 1
bal36b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
tx2=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='redeem' AND ref='redeem:$raw36'")
[ -n "$batch36" ] && [ "$c1bare" = "$raw36" ] && [ "$c1bare" != "$c1" ] \
  && [ "$d1" = "200" ] && [ "$bal36a" = "$((bal36+50000))" ] && [ "$tx1" = "1" ] && [ "$st1" = "1" ] && [ "$uu1" = "1" ] \
  && [ "$d2" = "409" ] && [ "$bal36b" = "$bal36a" ] && [ "$tx2" = "1" ] \
  && pass "兑换码入账：展示形态 ${c1} 归一后对上裸码 ${raw36}；首发 200 余额 ${bal36}→${bal36a}(+50000)、台账 ${tx1} 条、码已用且记了 used_user_id=${uu1}；重复兑换 409 且余额仍 ${bal36b}、台账仍 ${tx2} 条" \
  || fail "兑换码入账不对: batch=${batch36} 展示码=${c1} 裸码=${raw36} 归一=${c1bare} 首发=${d1}(期望200) 余额=${bal36}->${bal36a}->${bal36b}(期望+50000后不变) 台账=${tx1}/${tx2}(期望1/1) 码状态=${st1}(期望1) used_user_id=${uu1}(期望1) 重兑=${d2}(期望409)"

echo "[S37] 5 路并发兑同一张码：只有一发成功，账只入一次"
# 这是兑换码唯一的真风险：两个人（或同一个人开两个窗口）同时兑同一张码。
# 三层幂等在这里靠的是 ② 乐观锁占位（UPDATE ... WHERE status=未用，只有一个请求拿到 1 行）；
# 极端竞态下还有 ③ 台账 ref 唯一约束兜底 —— 撞约束会让整个事务回滚、码状态退回未用，
# 所以失败形态只能是「没兑上」，不会是「码没了钱也没到」。
# 与 S32 同理：必须 wait 到具体 PID，裸 wait 会等上 fake 服务器与网关。
gen37=$(curl -s --max-time 20 -X POST "$U/admin/gateway/redemption/generate" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"quotaMicro":30000,"count":1}')
c37=$(printf '%s' "$gen37" | python3 -c "import sys,json;print(((json.load(sys.stdin).get('data') or {}).get('codes') or [''])[0])" 2>/dev/null)
raw37=$(printf '%s' "$c37" | tr -d '-' | tr 'a-z' 'A-Z')
bal37=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
RC=/tmp/s37-codes-$$; : > "$RC"; RB=""
for i in 1 2 3 4 5; do
  curl -s --max-time 20 -o /dev/null -w "%{http_code}\n" -X POST "$U/app/gateway/redeem" \
    -H "Authorization: Bearer $UJWT" -H "$CT" -d "{\"code\":\"$c37\"}" >> "$RC" & RB="$RB $!"
done
wait $RB; sleep 1
ok37=$(grep -c '^200$' "$RC"); rm -f "$RC"
bal37a=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
tx37=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='redeem' AND ref='redeem:$raw37'")
st37=$(q "SELECT status FROM gateway_redemption_codes WHERE code='$raw37'")
[ "$ok37" = "1" ] && [ "$tx37" = "1" ] && [ "$bal37a" = "$((bal37+30000))" ] && [ "$st37" = "1" ] \
  && pass "5 路并发兑同一张码（${ok37}/5 返回200）只入账一次：余额 ${bal37}→${bal37a}(+30000)、台账 ${tx37} 条、码状态已用" \
  || fail "并发兑换没幂等: 200数=${ok37}(期望1) 台账=${tx37}(期望1) 余额=${bal37}->${bal37a}(期望+30000) 码状态=${st37}(期望1)"

echo "[S38] 兑换码止损：作废/过期码兑不动，已用码不能作废，整批作废只动未用的"
# 作废是运营的止损手段（码外泄、活动取消）。这里锁三件事：
#  ① 作废与过期的码兑不动，且**余额与台账都不动** —— 只断 4xx 的话，「拒了但钱也发了」照样过；
#  ② 已用的码不能作废：那是历史事实，改它等于篡改账务（要收回额度得另记一条调整台账）；
#  ③ 整批作废只影响未用的 —— 一刀切会把已核销的记录改脏，按批统计的核销额也就不可信了。
gen38=$(curl -s --max-time 20 -X POST "$U/admin/gateway/redemption/generate" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"quotaMicro":20000,"count":3,"note":"S38"}')
batch38=$(printf '%s' "$gen38" | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('batchId',''))" 2>/dev/null)
c38=$(printf '%s' "$gen38" | python3 -c "import sys,json;print(' '.join((json.load(sys.stdin).get('data') or {}).get('codes',[])))" 2>/dev/null)
a1=$(echo "$c38" | cut -d' ' -f1); a2=$(echo "$c38" | cut -d' ' -f2); a3=$(echo "$c38" | cut -d' ' -f3)
b1=$(printf '%s' "$a1" | tr -d '-' | tr 'a-z' 'A-Z'); b2=$(printf '%s' "$a2" | tr -d '-' | tr 'a-z' 'A-Z'); b3=$(printf '%s' "$a3" | tr -d '-' | tr 'a-z' 'A-Z')
id2=$(q "SELECT id FROM gateway_redemption_codes WHERE code='$b2'")
red38() { curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/redeem" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d "$1"; }
adm38() { curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/redemption/$1" \
  -H "Authorization: Bearer $GJWT" -H "$CT" ${2:+-d "$2"}; }
# 出生即过期的码不允许造：它能创建成功就是一行永远兑不了的死数据，而运营看不出来
exp38=$(curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/redemption/generate" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"quotaMicro":20000,"count":1,"expiresAt":1000}')
bal38=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
u1=$(red38 "{\"code\":\"$a1\"}"); sleep 1
bal38a=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
dis2=$(adm38 "disable/$id2")
u2=$(red38 "{\"code\":\"$a2\"}"); sleep 1
disUsed=$(adm38 "disable/$(q "SELECT id FROM gateway_redemption_codes WHERE code='$b1'")")
bal38b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
# 台账按这三张码的 ref 精确点名（不是按面额筛）：断的是「本批三张码里，只有首发那张产生过钱」。
# 这一条是 409 那几发的**钱侧**证据 —— 余额不变只说明当下没动，台账不多才说明拒得干净。
tx38=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='redeem' AND ref IN ('redeem:$b1','redeem:$b2','redeem:$b3')")
# 过期只能靠 SQL 造：API 拒绝生成已过期的码（上面已断），而“时间流逝”无法等
q "UPDATE gateway_redemption_codes SET expires_at=1000 WHERE code='$b3'" >/dev/null
st38=$(curl -s --max-time 20 -X GET "$U/admin/gateway/redemption/stats/$batch38" -H "Authorization: Bearer $GJWT")
expn=$(printf '%s' "$st38" | python3 -c "import sys,json;d=(json.load(sys.stdin).get('data') or {});print(f\"{d.get('total')}/{d.get('used')}/{d.get('disabled')}/{d.get('expired')}/{d.get('unused')}\")" 2>/dev/null)
u3=$(red38 "{\"code\":\"$a3\"}"); sleep 1
bal38c=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
db38=$(adm38 "disable-batch" "{\"batchId\":\"$batch38\"}")
dbn=$(grep -o '"disabled":[0-9]*' "$GB" | cut -d: -f2 | head -1)
fin=$(q "SELECT string_agg(status::text,',' ORDER BY id) FROM gateway_redemption_codes WHERE batch_id='$batch38'")
[ "$exp38" = "400" ] && [ "$u1" = "200" ] && [ "$bal38a" = "$((bal38+20000))" ] && [ "$dis2" = "200" ] \
  && [ "$u2" = "409" ] && [ "$disUsed" = "409" ] && [ "$u3" = "409" ] \
  && [ "$bal38b" = "$bal38a" ] && [ "$bal38c" = "$bal38a" ] && [ "$tx38" = "1" ] && [ "$expn" = "3/1/1/1/0" ] \
  && [ "$dbn" = "1" ] && [ "$fin" = "1,2,2" ] \
  && pass "止损边界：过期码不允许生成(${exp38})；首发入账 ${bal38}→${bal38a}(+20000)；作废码兑=${u2}、过期码兑=${u3}、作废已用码=${disUsed} 均 409 且余额始终 ${bal38c}、本批台账只 ${tx38} 条；批次统计 total/used/disabled/expired/unused=${expn}；整批作废只动了 ${dbn} 张未用的，最终状态=${fin}（已用那张没被改脏）" \
  || fail "止损边界不对: 过期码生成=${exp38}(期望400) 首发=${u1}(期望200) 余额=${bal38}->${bal38a}->${bal38b}->${bal38c}(期望+20000后全不变) 本批台账=${tx38}(期望1) 作废=${dis2}(期望200) 兑作废码=${u2}(期望409) 作废已用码=${disUsed}(期望409) 兑过期码=${u3}(期望409) 统计=${expn}(期望3/1/1/1/0) 整批作废=${db38}/disabled=${dbn}(期望1) 最终状态=${fin}(期望1,2,2)"

echo "[S39] 兑换码权限边界：用户不能造码，app 组不暴露管理路由，塞面额不生效"
# 兑换码是能直接变成钱的凭据，所以「谁能生成」就是钱的安全边界。
#  ① 网关令牌（sk-）调管理端生成 → 必须拒；
#  ② app 路由组下不存在生成/作废路由 → 404，而不是 403（403 等于向用户承认这个路由存在）；
#  ③ 兑换请求里塞 quotaMicro：@Body 用默认 Json 解码（ignoreUnknownKeys=false），多一个键会 400，
#     但那是框架的解码宽严、不是这里要守的东西（S29 犯过把框架行为当业务断言的错）。
#     所以只断不变量：无论注入请求结局如何，入账的面额只能是生成时定的那个。
genSk=$(curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/redemption/generate" \
  -H "$AUTH" -H "$CT" -d '{"quotaMicro":50000,"count":1}')
appGen=$(curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/app/gateway/redemption/generate" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"quotaMicro":50000,"count":1}')
appDis=$(curl -s --max-time 20 -o /dev/null -w "%{http_code}" -X POST "$U/app/gateway/redemption/disable/1" \
  -H "Authorization: Bearer $UJWT" -H "$CT")
gen39=$(curl -s --max-time 20 -X POST "$U/admin/gateway/redemption/generate" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"quotaMicro":10000,"count":1,"note":"S39 内部备注"}')
c39=$(printf '%s' "$gen39" | python3 -c "import sys,json;print(((json.load(sys.stdin).get('data') or {}).get('codes') or [''])[0])" 2>/dev/null)
raw39=$(printf '%s' "$c39" | tr -d '-' | tr 'a-z' 'A-Z')
n39a=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='redeem'")
inj39=$(curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/redeem" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d "{\"code\":\"$c39\",\"quotaMicro\":99999999}")
sleep 1
n39b=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='redeem'")
# 面额按**这张码的 ref** 取，不是全表 MAX：S36/S37/S38 各留了不同面额的台账，
# MAX 会读到 S36 的 50000 —— 那等于拿别人的数在比，「注入的面额没生效」这条断言恒真。
amt39=$(q "SELECT COALESCE(MAX(amount),0) FROM finance_consumption_transactions WHERE type='redeem' AND ref='redeem:$raw39'")
# 运营备注不得进用户侧响应（note 里写着活动名/客户名，泄露给用户是信息外流）
leak39=$(grep -c "S39 内部备注" "$GB")
# 两种世界都得对：注入被拒（400）则台账不得多一条、且这张码名下零台账；
# 注入被接受（200）则入账必为生成时定的 10000。
if [ "$inj39" = "200" ]; then amtok=$([ "$amt39" = "10000" ] && echo yes || echo no)
else amtok=$([ "$n39b" = "$n39a" ] && [ "$amt39" = "0" ] && echo yes || echo no); fi
[ "$genSk" != "200" ] && [ "$appGen" = "404" ] && [ "$appDis" = "404" ] \
  && [ "$amtok" = "yes" ] && [ "$leak39" = "0" ] \
  && pass "权限与注入边界：网关令牌造码=${genSk}（非200）；app 组下生成=${appGen}、作废=${appDis} 均 404（路由不存在，不是403）；塞面额兑换=${inj39}，该码名下台账面额=${amt39}（全局台账 ${n39a}→${n39b} 条），客户端定的 99999999 没生效；运营备注未泄露(${leak39})" \
  || fail "权限边界不对: 网关令牌造码=${genSk}(期望非200) app组生成=${appGen}(期望404) app组作废=${appDis}(期望404) 注入兑换=${inj39} 台账=${n39a}->${n39b} 该码面额=${amt39}(amtok=${amtok}) 备注泄露=${leak39}(期望0)"

echo "[S40] 下单失败 → 意图单必须被关掉，且真实原因不被清理动作盖掉"
# QuotaRechargeLogic.close 的 SQL 里有 :waiting，而参数表里一度没有它 —— sqlx4k 抛
# NamedParameterValueNotSupplied，于是 catch 块里的清理动作自己炸了：真实原因（渠道不可用）
# 被一条 sqlx4k 内部错误盖掉，意图单停在待支付，正是那行注释说要消除的对账噪声。
# 这条路径此前**完全没被覆盖**：S30 的 r1 在建单前就抛（汇率未配）、r2 在 controller 校验就拒
# （缺 channelCode），两条都到不了 close。一个因为没测试而藏住的 bug，修好后就得有测试。
#
# 用未知渠道触发：payment 的 submit 在 resolveRoute 失败时抛 BadRequestException(→400)，
# 且抛在 PayOrderTable.insert 之前，所以支付单侧不留痕 —— 干净的「下单失败」。
nrc40a=$(q "SELECT COUNT(*) FROM gateway_quota_recharges")
npo40a=$(q "SELECT COUNT(*) FROM finance_orders")
bal40=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
bad40=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"no_such_channel_40"}')
sleep 1
nrc40b=$(q "SELECT COUNT(*) FROM gateway_quota_recharges")
rid40=$(q "SELECT COALESCE(MAX(id),0) FROM gateway_quota_recharges")
ps40=$(q "SELECT pay_status FROM gateway_quota_recharges WHERE id=$rid40")
poid40=$(q "SELECT COALESCE(pay_order_id,-1) FROM gateway_quota_recharges WHERE id=$rid40")
npo40b=$(q "SELECT COUNT(*) FROM finance_orders")
ntx40=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='gateway:quota:$rid40'")
bal40b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
# 全轮日志扫描：命名参数漏绑这类 bug 在编译期与启动期都不报错，只在执行到那一行时 500。
# 这一条同时守住 close 与 S38 的 disable-batch（两者都犯过）。
npe40=$(grep -c "NamedParameterValueNotSupplied" "$WORK/logs/all.log" 2>/dev/null)
[ "$bad40" = "400" ] && [ "$nrc40b" = "$((nrc40a+1))" ] && [ "$ps40" = "2" ] && [ "$poid40" = "-1" ] \
  && [ "$npo40b" = "$npo40a" ] && [ "$ntx40" = "0" ] && [ "$bal40b" = "$bal40" ] && [ "${npe40:-0}" = "0" ] \
  && pass "下单失败干净收尾：HTTP=${bad40}（payment 报「不可用的支付通道」）；意图单建了又关了（${nrc40a}→${nrc40b} 行，id=${rid40} pay_status=${ps40}、pay_order_id 未回填）；支付单 ${npo40a}→${npo40b}、台账 ${ntx40} 条、余额 ${bal40}→${bal40b} 均未动；全轮日志无命名参数漏绑(${npe40})" \
  || fail "下单失败没收干净: HTTP=${bad40}(期望400) 意图单=${nrc40a}->${nrc40b}(期望+1) id=${rid40} pay_status=${ps40}(期望2=已关，0=停在待支付就是 close 又抛了) pay_order_id=${poid40}(期望-1=NULL) 支付单=${npo40a}->${npo40b}(期望不变) 台账=${ntx40}(期望0) 余额=${bal40}->${bal40b}(期望不变) 命名参数漏绑=${npe40}(期望0) body=$(head -c 200 "$GB")"

echo "[S41] 台账时间戳：每一行钱都得知道自己是什么时候发生的"
# QuotaLogic.debitInTx 走 ref 幂等路径时，先插一行哨兵占住 uk_gateway_quota_tx_ref，那条手写
# SQL 把 created_at 写成了字面量 0，随后的 UPDATE 只回填 balance_after —— 于是**所有**带 ref
# 的台账（结算 settlement:*、充值 gateway:quota:*、兑换 redeem:*）时间戳都停在 epoch 0。
# 后果不只是显示成 1970：V001 建 idx_gateway_quota_tx_user(user_id, created_at) 就是为了按时间
# 查流水，全表同一个值等于这个索引白建，「这个客户上个月花了多少」在台账上无法回答，而台账是
# 钱的唯一审计来源。走非 ref 路径的行（管理端手工 grant 不填 ref）时间反而是对的 —— 同一张表里
# 两种行混着，按 created_at 排序会把手工调整整堆排到一端，对账时看不出真实先后。
#
# 断言做成**全局不变量**而不是挑一行：哨兵插入是所有 ref 路径共用的那一条 SQL，挑一行只能证明
# 我挑的那条路径，扫全表才证明这条 SQL 本身。
#
# 非空前提只拿 recharge 与 redeem 两类，**不含 settlement**：S32 开头的 seed_reset 会 TRUNCATE
# finance_consumption_transactions，而结算台账只由 S28 之前的中继场景产生 —— 到本场景时它们已被清掉。
# 写 nset>0 会因为 harness 的结构而假红，与本 bug 无关；哨兵 SQL 是同一条，证一类即证全部。
ntx41=$(q "SELECT COUNT(*) FROM finance_consumption_transactions")
nzero41=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE created_at IS NULL OR created_at <= 0")
nrc41=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref LIKE 'gateway:quota:%'")
nred41=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref LIKE 'redeem:%'")
min41=$(q "SELECT COALESCE(MIN(created_at),0) FROM finance_consumption_transactions")
max41=$(q "SELECT COALESCE(MAX(created_at),0) FROM finance_consumption_transactions")
nowms41=$(python3 -c 'import time;print(int(time.time()*1000))')
# 时间窗既要「不是 0」也要「单位对」：写成秒的话约 1.7e9，比 nowms 小三个数量级，会被下界抓住。
# 上界留 10 分钟余量给本机与容器的时钟差；下界留 1 小时覆盖整轮 harness 的耗时。
lo41=$((nowms41 - 3600000)); hi41=$((nowms41 + 600000))
[ "$ntx41" -gt 0 ] && [ "$nrc41" -gt 0 ] && [ "$nred41" -gt 0 ] \
  && [ "$nzero41" = "0" ] && [ "$min41" -ge "$lo41" ] && [ "$max41" -le "$hi41" ] \
  && pass "台账时间戳全部真实：共 ${ntx41} 行（充值 ${nrc41} / 兑换 ${nred41}），created_at 为空或 <=0 的 ${nzero41} 行；区间 ${min41}..${max41} 落在本轮窗口内（单位是毫秒）" \
  || fail "台账时间戳不对: 共 ${ntx41} 行(期望>0，否则本场景恒真) 充值=${nrc41}(期望>0) 兑换=${nred41}(期望>0) created_at空或<=0=${nzero41}(期望0) 区间=${min41}..${max41} 期望落在 ${lo41}..${hi41} 内(now=${nowms41}；0=哨兵SQL没填时间，1.7e9量级=单位写成了秒)"

# ════════════════════════════════════════════════════════════════════
# S42–S45 邀请达成 → 网关额度
#
# 这一批盯的是一条**早就写好、却从没被装配过**的发钱链路。member 侧的扩展点
# （port/MemberInviteRewardPort.kt：事件 / 监听者 / 注册表）一直都在，MemberInviteLogic 也一直在
# dispatch —— 但全仓没有任何一处 bind 过那个注册表，getOrNull 恒 null，于是邀请被如实记录、
# 邀请人的累计数也在维护，一份奖励都发不出去，而且**没有一行日志说明这件事**（契约把「未装配」
# 当合法配置，是有意沉默的）。对网关这种额度就是钱的东西，「拉人双方得额度」是最便宜的获客通道，
# 而 member 侧的机器全都写好且测过了，缺的只是一个桥和一次 bind。
#
# 四个场景各钉一件事：
#   S42 未配置额度 = 一分不发（且必须证明链路**真的装配了**，否则「零台账」是假绿）
#   S43 配置后两个角色各恰好一条台账、余额按配置动
#   S44 重放同一条记录不产生第二条（幂等靠台账 ref 唯一约束，不是靠没人重放）
#   S45 配置非法必须**响**，且不连累另一个角色
#
# 断言一律落在台账行数与余额上，不只落 HTTP 状态：这条链路的失败形态是「200 但没发钱」，
# 只看状态码的话它永远是绿的。
# ════════════════════════════════════════════════════════════════════

# 管理端 JWT。重启后旧 token 其实仍然有效（无状态签名、密钥来自配置），但重新登一次能消掉
# 「401 是因为 token 失效还是因为权限不够」这一整类歧义 —— 下面 S44 正好要断言 401。
admin_jwt() {
  curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" \
    -d '{"username":"admin","password":"admin123"}' \
    | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null
}


# 取某个用户的专属邀请码（服务端不存在则生成）。
invite_code_of() {
  curl -s --max-time 10 "$U/app/member/invite-code/mine" -H "Authorization: Bearer $1" \
    | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('code') or '')" 2>/dev/null
}

echo "[S42] 邀请奖励未配置额度：链路已装配，但一分不发"
# 这个场景真正的难点是：额度为 0 时，「装配了但不发」与「压根没装配」的**账面结果完全一样**
# （零台账、零额度账户）—— 后者正是修复前的状态。只看台账就是恒绿的假守卫。
#
# 两道断言各堵一半，缺一不可：
#  - attach 日志证明桥被构造并挂上了 ctx，且生效额度确实是 0；
#  - **skip 日志才证明 member 拿到了注册表并真的回调了监听者**。少了它，只删 bind、留着 attach
#    的变异照样绿：attach 是 onStart 里无条件跑的，它根本不知道注册表有没有 bind 进 member。
# all.log 跨重启累积，故 attach 取最后一条 = 当前这次 boot 的配置；skip 用前后计数差归因。
atk42=$(grep "invite reward attached" "$WORK/logs/all.log" 2>/dev/null | tail -1)
atok42=no; grep -q "inviter=0 invitee=0" <<< "$atk42" && atok42=yes
skip42a=$(grep -c "invite reward skipped" "$WORK/logs/all.log" 2>/dev/null)
read -r a42 ta42 <<<"$(sms_register '+8615000042001')"
c42=$(invite_code_of "$ta42")
read -r b42 tb42 <<<"$(sms_register '+8615000042002' "$c42")"
sleep 1
# 子查询包一层再 COALESCE：不包的话无命中行时 psql 返回**空串**而不是 0，下面的数值比较会炸。
rid42=$(q "SELECT COALESCE((SELECT id FROM member_invite_records WHERE invitee_user_id=$b42),0)")
inv42=$(q "SELECT COALESCE((SELECT inviter_user_id FROM member_invite_records WHERE id=$rid42),0)")
nled42=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref LIKE 'invite:%'")
nacc42=$(q "SELECT COUNT(*) FROM finance_consumption_accounts WHERE user_id IN ($a42,$b42)")
skip42b=$(grep -c "invite reward skipped" "$WORK/logs/all.log" 2>/dev/null)
# 恰好 +2：两个角色各被评估一次。断「>0」不够 —— 那只证明至少一个角色走到了，
# 另一个角色的回调丢了（比如 grantRole 写成了 early return 整个事件）就看不出来。
dskip42=$((skip42b - skip42a))
[ "$atok42" = "yes" ] && [ -n "$c42" ] && [ "$rid42" -gt 0 ] && [ "$inv42" = "$a42" ] \
  && [ "$nled42" = "0" ] && [ "$nacc42" = "0" ] && [ "$dskip42" = "2" ] \
  && pass "未配置额度 → 一分不发，且证明是「评估过而不发」而非「没装配」：邀请链路跑通（记录 ${rid42}，邀请人 ${inv42}=注册出的 ${a42}，码 ${c42}），invite:* 台账 ${nled42} 条、两人额度账户 ${nacc42} 个；attach 日志确认额度为 0，监听者回调日志恰好 +${dskip42}（两个角色各一次 → 注册表确实 bind 进了 member）" \
  || fail "默认不发奖不成立: attach日志=${atok42}(期望yes，内容 '${atk42:0:120}') 监听者回调增量=${dskip42}(期望2；0=注册表没bind进member或dispatch没跑) 邀请码=${c42:-<空>} 记录id=${rid42}(期望>0) 邀请人=${inv42}(期望=${a42}) invite台账=${nled42}(期望0) 额度账户=${nacc42}(期望0) 注册回显 a=${a42} b=${b42}"

echo "[S43] 配置额度后：两个角色各恰好一条台账，余额按配置动"
# 保留上一次 boot 的两个计费 env：本批不再中继，但少传一个就等于顺手改了全局计价，
# 万一后面还要加场景就会踩到一个谁也说不清的差异。
stop_app; boot_app NETONAPI_MEMBER_GROUP_BILLING=true NETONAPI_QUOTA_PER_PRICE_UNIT=1000 \
  NETONAPI_INVITE_REWARD_INVITER=50000 NETONAPI_INVITE_REWARD_INVITEE=20000
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
atk43=$(grep "invite reward attached" "$WORK/logs/all.log" 2>/dev/null | tail -1)
atok43=no; grep -q "inviter=50000 invitee=20000" <<< "$atk43" && atok43=yes
read -r a43 ta43 <<<"$(sms_register '+8615000043001')"
c43=$(invite_code_of "$ta43")
read -r b43 tb43 <<<"$(sms_register '+8615000043002' "$c43")"
sleep 1
rid43=$(q "SELECT COALESCE((SELECT id FROM member_invite_records WHERE invitee_user_id=$b43),0)")
# 一条 SQL 里把「角色 / 类型 / 面额 / 归属 / 时间戳」全钉住：少钉一项就等于允许一种错账。
# created_at>0 与 S41 是同一件事 —— 发奖走的正是那条 ref 哨兵 SQL。
ni43=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='invite:$rid43:inviter' AND type='invite' AND amount=50000 AND user_id=$a43 AND created_at>0")
ne43=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='invite:$rid43:invitee' AND type='invite' AND amount=20000 AND user_id=$b43 AND created_at>0")
# 总数必须是 2：只数「各自那一条」的话，同一角色被发两次是看不出来的。
tot43=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref LIKE 'invite:%'")
ba43=$(q "SELECT COALESCE((SELECT balance FROM finance_consumption_accounts WHERE user_id=$a43),-1)")
bb43=$(q "SELECT COALESCE((SELECT balance FROM finance_consumption_accounts WHERE user_id=$b43),-1)")
[ "$atok43" = "yes" ] && [ "$rid43" -gt 0 ] && [ "$ni43" = "1" ] && [ "$ne43" = "1" ] && [ "$tot43" = "2" ] \
  && [ "$ba43" = "50000" ] && [ "$bb43" = "20000" ] \
  && pass "配置后双角色各一条台账：记录 ${rid43} → inviter(${a43}) 50000 ×${ni43}、invitee(${b43}) 20000 ×${ne43}，invite:* 共 ${tot43} 条，余额 ${ba43}/${bb43}（两人都是从 0 起，所以余额就等于奖励额）" \
  || fail "奖励入账不对: attach=${atok43}(期望yes，'${atk43:0:120}') 记录id=${rid43}(期望>0) inviter行=${ni43}(期望1) invitee行=${ne43}(期望1) invite台账总数=${tot43}(期望2) 余额 inviter=${ba43}(期望50000) invitee=${bb43}(期望20000) 注册回显 a=${a43} b=${b43}"

echo "[S44] 重放同一条邀请记录：不产生第二条台账"
# 幂等不能靠「没人会重放」——契约明说奖励失败不回滚、监听者可能再被触发，所以补发入口是必须有的，
# 而补发入口存在就必然带来「补发会不会二次入账」这个问题。这里直接重放一次已经发成功的记录。
# V031 后支付模块使用 ON CONFLICT，直接记录写入尝试，避免依赖已移除的旧网关日志。
psql -U "$PGUSER" -d "$DB" -Xq -v ON_ERROR_STOP=1 <<'SQL' || exit 1
CREATE TABLE harness_invite_attempts(ref TEXT);
CREATE FUNCTION harness_invite_insert() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.ref LIKE 'invite:%' THEN INSERT INTO harness_invite_attempts VALUES(NEW.ref); END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER harness_invite_attempt BEFORE INSERT ON finance_consumption_transactions
    FOR EACH ROW EXECUTE FUNCTION harness_invite_insert();
SQL
rr44=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X POST \
  "$U/admin/member/invite-code/retry-invite-reward/$rid43" -H "Authorization: Bearer $GJWT")
# 记录不存在必须报错而不是 200：dispatchInviteReward 对缺失记录是 `?: return`（正常链路不该因为
# 一条脏记录影响注册），但运维手工补发时拿到 200 却什么都没发生，比拿到 400 糟得多。
ghost44=$(curl -s --max-time 10 -o /tmp/ng-ghost44-$$.json -w "%{http_code}" -X POST \
  "$U/admin/member/invite-code/retry-invite-reward/99999999" -H "Authorization: Bearer $GJWT")
grep -q '"message":"INVITE_RECORD_NOT_FOUND"' /tmp/ng-ghost44-$$.json || ghost44="${ghost44}/$(head -c 120 /tmp/ng-ghost44-$$.json)"
rm -f /tmp/ng-ghost44-$$.json
noauth44=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST \
  "$U/admin/member/invite-code/retry-invite-reward/$rid43")
sleep 1
tot44=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref LIKE 'invite:%'")
ba44=$(q "SELECT COALESCE((SELECT balance FROM finance_consumption_accounts WHERE user_id=$a43),-1)")
bb44=$(q "SELECT COALESCE((SELECT balance FROM finance_consumption_accounts WHERE user_id=$b43),-1)")
dskip44=$(q "SELECT count(DISTINCT ref) FROM harness_invite_attempts WHERE ref IN ('invite:$rid43:inviter','invite:$rid43:invitee')")
q "DROP TRIGGER harness_invite_attempt ON finance_consumption_transactions; DROP FUNCTION harness_invite_insert(); DROP TABLE harness_invite_attempts" >/dev/null
[ "$rr44" = "200" ] && [ "$ghost44" = "404" ] && [ "$noauth44" = "401" ] \
  && [ "$tot44" = "2" ] && [ "$ba44" = "50000" ] && [ "$bb44" = "20000" ] && [ "$dskip44" = "2" ] \
  && pass "重放幂等：retry-invite-reward(${rid43}) → ${rr44}，台账仍 ${tot44} 条、余额仍 ${ba44}/${bb44}，命中既有流水的 ref 数为 ${dskip44}（两个 ref 各挡一次，证明重放真走到了发钱那步）；不存在的记录 → ${ghost44}、无凭据 → ${noauth44}" \
  || fail "重放不幂等或补偿端点不对: 重放=${rr44}(期望200) 不存在记录=${ghost44}(期望404 INVITE_RECORD_NOT_FOUND) 无凭据=${noauth44}(期望401) invite台账=${tot44}(期望2) 余额=${ba44}/${bb44}(期望50000/20000) 重放 ref 数=${dskip44}(期望2) body=$(head -c 160 "$GB")"

echo "[S45] 额度配置非法：该角色不发奖但必须响，且不连累另一个角色"
# `1e3` 是个很可能的笔误（想写 1000）。把它静默读成「不奖励」的后果是：运营以为活动已上线、
# 客服按活动口径答复用户，而账上什么都没有 —— 那比不发奖励糟得多。所以非法必须与 0 严格区分。
stop_app; boot_app NETONAPI_MEMBER_GROUP_BILLING=true NETONAPI_QUOTA_PER_PRICE_UNIT=1000 \
  NETONAPI_INVITE_REWARD_INVITER=1e3 NETONAPI_INVITE_REWARD_INVITEE=20000
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
atk45=$(grep "invite reward attached" "$WORK/logs/all.log" 2>/dev/null | tail -1)
atok45=no; grep -q "inviter=INVALID invitee=20000" <<< "$atk45" && atok45=yes
mis45a=$(grep -c "invite reward MISCONFIGURED role=inviter" "$WORK/logs/all.log" 2>/dev/null)
read -r a45 ta45 <<<"$(sms_register '+8615000045001')"
c45=$(invite_code_of "$ta45")
read -r b45 tb45 <<<"$(sms_register '+8615000045002' "$c45")"
sleep 1
rid45=$(q "SELECT COALESCE((SELECT id FROM member_invite_records WHERE invitee_user_id=$b45),0)")
# 显式断言邀请人就是 a45。今天它必然成立（invite_code_of 拿 a45 自己的 token 调 /mine，
# 服务端按认证主体解析，结构上不可能返回别人的码），但下面两条断言（邀请人台账 0 条、
# 邀请人额度账户 0 个）在「a45 压根没参与这次邀请」的世界里**同样为真** —— 那就是空断言，
# 而 pass 文案还写着「邀请人(a45)」。S42 已经断了这一条，S45 不断就等于把结论押在 helper 的
# 实现细节上：哪天 /mine 改成能代查，这个场景会绿着失去意义。
inv45=$(q "SELECT COALESCE((SELECT inviter_user_id FROM member_invite_records WHERE id=$rid45),0)")
ni45=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='invite:$rid45:inviter'")
ne45=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='invite:$rid45:invitee' AND type='invite' AND amount=20000 AND user_id=$b45 AND created_at>0")
bb45=$(q "SELECT COALESCE((SELECT balance FROM finance_consumption_accounts WHERE user_id=$b45),-1)")
nacc45=$(q "SELECT COUNT(*) FROM finance_consumption_accounts WHERE user_id=$a45")
mis45b=$(grep -c "invite reward MISCONFIGURED role=inviter" "$WORK/logs/all.log" 2>/dev/null)
dmis45=$((mis45b - mis45a))
[ "$atok45" = "yes" ] && [ "$rid45" -gt 0 ] && [ "$inv45" = "$a45" ] && [ "$ni45" = "0" ] && [ "$nacc45" = "0" ] && [ "$dmis45" = "1" ] \
  && [ "$ne45" = "1" ] && [ "$bb45" = "20000" ] \
  && pass "配置非法响而不发：attach 报 inviter=INVALID，邀请人(${inv45}=注册出的 ${a45}) 台账 ${ni45} 条、额度账户 ${nacc45} 个、MISCONFIGURED 日志 +${dmis45}；同一条记录的被邀请人(${b45}) 照拿 20000（余额 ${bb45}）—— 一个角色配错不连累另一个" \
  || fail "非法配置处理不对: attach=${atok45}(期望yes，'${atk45:0:120}') 记录id=${rid45}(期望>0) 邀请人=${inv45}(期望=${a45}) inviter台账=${ni45}(期望0) inviter额度账户=${nacc45}(期望0) MISCONFIGURED增量=${dmis45}(期望1) invitee行=${ne45}(期望1) invitee余额=${bb45}(期望20000) 注册回显 a=${a45} b=${b45}"

echo "[S46] 兑换码管理端要授权，不只是认证：零角色的管理端账号必须被挡，且被挡时一行也不写"
# 为什么这条要紧：@Permission 缺失时框架**完全不做授权检查** —— SecurityPreHandle 第 5 步的条件是
# `route.permission != null`，而 admin 路由组只保证「你是某个管理端账号」。造码就是造钱，
# 「一个只有客服权限的账号能造码」等于把印钞机挂在最弱的那把钥匙后面。授权层此前零覆盖：
# S39 断的是网关令牌 401（认证层）与 app 组 404（路由层），都不是「管理端账号但权限不够」。
#
# 主体怎么造：system_users 插一行、**不插 system_user_roles** —— resolvePermissions 对没有任何
# 角色的用户直接返回 emptySet()（PermissionLogic:37）。于是这个账号能登录（认证过）、token 里
# 零权限（授权必拒），403 只可能来自授权这一层，归因是干净的。
# 哈希用 INSERT ... SELECT 从 admin 那行复制：它含 `$`（pbkdf2-sha256$210000$…），经 shell 双引号
# 插值会被当成变量展开吃掉，于是密码悄悄变了、登录失败，场景会红在「登录」而不是测到授权。
#
# 末尾那一发 admin 对照是必需的：少了它，403 可能来自任何原因（路由坏了、body 不合法），
# 而这个场景会绿着放行一个已经谁都用不了的接口。另一半保险在 S36–S39：它们全程用 admin 造码，
# 补注解若把 super_admin 的 `*:*:*` 通配也挡住，那四个场景会一起红。
q "INSERT INTO system_users (id, username, password_hash, nickname, status, created_at, updated_at) SELECT 946, 'cs_s46', password_hash, 'S46 客服', 1, 0, 0 FROM system_users WHERE id=1 ON CONFLICT (id) DO NOTHING" >/dev/null
csjwt=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" \
  -d '{"username":"cs_s46","password":"admin123"}' \
  | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
csok46=no; [ -n "$csjwt" ] && csok46=yes
csrole46=$(q "SELECT COUNT(*) FROM system_user_roles WHERE user_id=946")
ngen46a=$(q "SELECT COUNT(*) FROM gateway_redemption_codes")
cs46() { curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U$1" \
  -H "Authorization: Bearer $csjwt" -H "$CT" -d "$2"; }
p1=$(cs46 "/admin/gateway/redemption/generate" '{"quotaMicro":50000,"count":3,"note":"S46 越权尝试"}')
p2=$(cs46 "/admin/gateway/redemption/disable-batch" '{"batchId":"rc-0000000000000000"}')
p3=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" \
  "$U/admin/gateway/redemption/page?pageNo=1&pageSize=10" -H "Authorization: Bearer $csjwt")
sleep 1
ngen46b=$(q "SELECT COUNT(*) FROM gateway_redemption_codes")
# 对照：同一个接口、换成 super_admin，必须 200 且真的多出一行。
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
ok46=$(curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/redemption/generate" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"quotaMicro":1000,"count":1,"note":"S46 对照"}')
sleep 1
ngen46c=$(q "SELECT COUNT(*) FROM gateway_redemption_codes")
[ "$csok46" = "yes" ] && [ "$csrole46" = "0" ] && [ "$p1" = "403" ] && [ "$p2" = "403" ] && [ "$p3" = "403" ] \
  && [ "$ngen46b" = "$ngen46a" ] && [ "$ok46" = "200" ] && [ "$ngen46c" = "$((ngen46a+1))" ] \
  && pass "授权与认证分得开：零角色账号登录成功（认证过了，角色数 ${csrole46}）但造码=${p1}、整批作废=${p2}、列表=${p3} 全 403，且码表 ${ngen46a}→${ngen46b} 一行没多；同一接口换 super_admin → ${ok46} 且 ${ngen46b}→${ngen46c}（+1，注解没把通配挡住）" \
  || fail "授权边界不对: cs登录=${csok46}(期望yes) 角色数=${csrole46}(期望0) 造码=${p1}(期望403) 整批作废=${p2}(期望403) 列表=${p3}(期望403) 越权后码数=${ngen46b}(期望=${ngen46a}) admin对照=${ok46}(期望200) 对照后码数=${ngen46c}(期望=$((ngen46a+1))) body=$(head -c 160 "$GB" 2>/dev/null)"

echo "[S47] 授权巡检：钱相关的管理端动作一律要权限，且拒绝理由必须点名那条权限"
# S46 盯的是兑换码。这一条把同一个零权限主体（沿用 S46 造的 cs_s46，同一轮里 token 仍有效）
# 打到另外三个能动钱的管理端动作上，跨模块盯着“授权注解被摘”这一类回归：
#   直接发额度 gateway:quota:grant / 发起退款 pay:refund:create / 新建计价组 gateway:group:create
# 它们今天都带着 @Permission，所以这一轮应该是绿的 —— 价值在以后：谁把注解摘掉了这里就红。
# 一次性的人工扫描拦不住下一次（本次就是扫出来的），巡检才能。
#
# 拒绝理由必须**点名权限串**（框架把 `Permission denied: <permission>` 写进信封）：
# 403 本身只说明「被拒了」，点名才说明是这一条 @Permission 在起作用 ——
# 否则路由写错打到别处的 403 与权限生效长得一模一样。
# 副作用不变量与状态码一起断言：“403 但已经写进去了”比 200 更糟。
bal47a=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
nled47a=$(q "SELECT COUNT(*) FROM finance_consumption_transactions")
ngrp47a=$(q "SELECT COUNT(*) FROM gateway_groups")
h1=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/quota/grant" \
  -H "Authorization: Bearer $csjwt" -H "$CT" -d '{"userId":1,"amount":100000,"ref":"s47-probe"}')
b1=$(head -c 200 "$GB" 2>/dev/null | tr -d '\n')
h2=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/admin/pay/refund/create" \
  -H "Authorization: Bearer $csjwt" -H "$CT" \
  -d '{"merchantOrderId":"s47-nope","merchantRefundId":"s47-ref","refundAmount":100}')
b2=$(head -c 200 "$GB" 2>/dev/null | tr -d '\n')
h3=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/group/create" \
  -H "Authorization: Bearer $csjwt" -H "$CT" -d '{"code":"s47probe","name":"S47","ratio":"1.0"}')
b3=$(head -c 200 "$GB" 2>/dev/null | tr -d '\n')
sleep 1
bal47b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
nled47b=$(q "SELECT COUNT(*) FROM finance_consumption_transactions")
ngrp47b=$(q "SELECT COUNT(*) FROM gateway_groups")
k1=no; grep -q '"message":"PERMISSION_DENIED"' <<< "$b1" && k1=yes
k2=no; grep -q '"message":"PERMISSION_DENIED"' <<< "$b2" && k2=yes
k3=no; grep -q '"message":"PERMISSION_DENIED"' <<< "$b3" && k3=yes
[ "$h1" = "403" ] && [ "$h2" = "403" ] && [ "$h3" = "403" ] \
  && [ "$k1" = "yes" ] && [ "$k2" = "yes" ] && [ "$k3" = "yes" ] \
  && [ "$bal47b" = "$bal47a" ] && [ "$nled47b" = "$nled47a" ] && [ "$ngrp47b" = "$ngrp47a" ] \
  && pass "钱端点全在授权后面（零权限主体，拒绝理由各点名一条权限）：发额度=${h1}、退款=${h2}、建组=${h3} 全 403；余额 ${bal47a}→${bal47b}、台账 ${nled47a}→${nled47b} 条、计价组 ${ngrp47a}→${ngrp47b} 个均未动" \
  || fail "授权巡检不过: 发额度=${h1}(期望403，点名=${k1}) 退款=${h2}(期望403，点名=${k2}) 建组=${h3}(期望403，点名=${k3}) 余额=${bal47a}→${bal47b}(期望不变) 台账=${nled47a}→${nled47b}(期望不变) 组=${ngrp47a}→${ngrp47b}(期望不变) bodies='${b1:0:80}'|'${b2:0:80}'|'${b3:0:80}'"

rm -f "$GB"

echo "[S48] 用户专属分组已下线（V028）；「协议定价」列表按用户列出约定价"
# 给单个用户调价只剩「协议定价」（用户 × 模型的定价规则）；专线 / 特价分组由运营指定到 Key 上。
# 这里钉住两件事：旧的表 / 接口 / 菜单都不在了（不会有第二个入口悄悄改价），新列表只按用户聚合。
stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
tbl48=$(q "SELECT to_regclass('public.gateway_group_overrides') IS NULL")
ep48=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/admin/gateway/group-override/list" -H "Authorization: Bearer $GJWT")
mn48=$(q "SELECT COUNT(*) FROM system_menus WHERE component='gateway/group-override/index' OR permission LIKE 'gateway:group-override:%' OR permission LIKE 'gateway:group_override:%'")
[ "$tbl48" = "t" ] && [ "$ep48" = "404" ] && [ "$mn48" = "0" ] \
  && pass "专属分组已下线：表不存在、接口 404、菜单与按钮权限 0 行" \
  || fail "专属分组没下干净: 表已删=${tbl48}(期望t) 接口=${ep48}(期望404) 菜单=${mn48}(期望0)"
q "DELETE FROM gateway_price_rules WHERE subject_id IN ('90481','90482','vip-s48');
   INSERT INTO gateway_price_rules (subject_type,subject_id,model,mode,discount,created_at,updated_at) VALUES
     ('USER','90481','m-a','OFFICIAL_DISCOUNT','0.7',0,1000), ('USER','90481','m-b','PLATFORM',NULL,0,3000),
     ('USER','90482','m-a','OFFICIAL_DISCOUNT','0.9',0,2000), ('GROUP','vip-s48','m-a','OFFICIAL_DISCOUNT','0.8',0,9000);" >/dev/null
u48=$(curl -s --max-time 10 "$U/admin/gateway/price-rule/users" -H "Authorization: Bearer $GJWT")
v48=$(printf '%s' "$u48" | python3 -c "
import sys,json
d=[r for r in json.load(sys.stdin).get('data') or [] if r['userId'] in (90481,90482)]
print(';'.join(f\"{r['userId']}:{r['models']}:{r['updatedAt']}\" for r in d))" 2>/dev/null)
grp48=$(printf '%s' "$u48" | grep -c 'vip-s48')
q "DELETE FROM gateway_price_rules WHERE subject_id IN ('90481','90482','vip-s48')" >/dev/null
# 用户价目表（管理端）：default 始终在（他随时能建不绑分组的 Key），他的 Key 所在分组各一张，带 Key 数
pb48a=$(curl -s --max-time 10 "$U/admin/gateway/price-rule/pricebook?userId=90481" -H "Authorization: Bearer $GJWT" \
  | python3 -c "import sys,json;print(','.join(f\"{g['groupCode']}:{g['keys']}\" for g in json.load(sys.stdin)['data']))" 2>/dev/null)
pb48b=$(curl -s --max-time 10 "$U/admin/gateway/price-rule/pricebook?userId=1" -H "Authorization: Bearer $GJWT" \
  | python3 -c "import sys,json;print(','.join(f\"{g['groupCode']}:{g['keys']}\" for g in json.load(sys.stdin)['data']))" 2>/dev/null)
k48=$(q "SELECT COUNT(*) FROM gateway_tokens WHERE user_id=1 AND deleted=0 AND COALESCE(group_override,'')=''")
[ "$pb48a" = "default:0" ] && [ "${pb48b%%,*}" = "default:${k48}" ] \
  && pass "用户价目表：没有 Key 的用户也有 default（${pb48a}），有 Key 的带 Key 数（${pb48b}）" \
  || fail "用户价目表分组不对: 无 Key 用户=${pb48a}(期望 default:0) 用户1=${pb48b}(期望以 default:${k48} 开头)"
[ "$v48" = "90481:2:3000;90482:1:2000" ] && [ "$grp48" = "0" ] \
  && pass "协议定价列表：按用户聚合约定了几个模型、最近修改在前（${v48}），分组规则不混进来" \
  || fail "协议定价列表不对: 得到=${v48}(期望 90481:2:3000;90482:1:2000) 分组规则泄漏=${grp48} body=${u48:0:200}"

# ══ S49 权限 → 菜单 → 页面 的接线完整性（常驻哨兵）══
# 前面 48 个场景断言的都是「跑起来的行为」，这一条断言的是「能不能被委派」。
# rbac-spec §1.4 冻结了权限只能经 菜单 → 角色 → 用户 继承，禁止 User→Permission 与
# Role→Permission 直连。所以一个 @Permission 串如果没有 system_menus 行，它就无法被授予任何
# 角色 —— 只有 super_admin 的 *:*:* 通配能过。**这个洞不会让任何一条行为断言变红**：
# 接口照样 200，因为跑 harness 用的就是超级管理员。它只能靠「数注解、数种子」看见。
# 三道：① 每个 @Permission 都有菜单种子 ② 每个二级菜单的 component 都有前端页面
# ③ 根目录与二级菜单都 status=1（前端 buildRouteMap/buildNav 对 status!==1 直接 continue，
#    而列默认值是 0 —— 漏写这一位，菜单既不进侧栏也不进路由表，且不报任何错；
#    根目录被跳时整棵子树跟着不可达）。
echo "[S49] 权限→菜单→页面 接线完整性"
NETON="$BACKEND_DIR/../../Neton"
GWSRC="$BACKEND_DIR/module-gateway/src/commonMain/kotlin"
GWMANIFEST="$ROOT/netonapi-frontend/packages/front-gateway/src/manifest.ts"
A1=/tmp/s49-annot-$$; A2=/tmp/s49-seeded-$$; A3=/tmp/s49-comp-$$; A4=/tmp/s49-keys-$$
if [ -d "$GWSRC" ]; then
  # 注解集只取字面量形式。已核实本模块 44 处 @Permission 全是字面量、无 @Permission(CONST)
  # 写法，也无全限定名 —— 后者（@neton.core.annotations.Permission）曾在 payment 骗过一次扫描，
  # 把本来有保护的退款端点报成了授权洞。将来换了写法，这里的数字会当场对不上。
  grep -rhoE '@Permission\("[^"]+"\)' "$GWSRC" | sed 's/@Permission("//;s/")//' | sort -u > "$A1"
  q "SELECT permission FROM system_menus WHERE permission LIKE 'gateway:%' ORDER BY 1" | sort -u > "$A2"
  na=$(wc -l < "$A1" | tr -d ' '); ns=$(wc -l < "$A2" | tr -d ' ')
  miss=$(comm -23 "$A1" "$A2" | tr '\n' ' '); nmiss=$(comm -23 "$A1" "$A2" | wc -l | tr -d ' ')
  orph=$(comm -13 "$A1" "$A2" | tr '\n' ' '); norph=$(comm -13 "$A1" "$A2" | wc -l | tr -d ' ')
  # 只卡「有注解无种子」这个方向（它造成真实伤害：权限委派不出去）。
  # 反方向（有种子无注解）只是一个点了没对应接口的死按钮，不造成越权，所以只报数不判红 ——
  # 拿它判红会卡住「先播菜单、后接接口」这种合理的施工顺序。
  [ "$nmiss" = "0" ] \
    && pass "每个 @Permission 都有菜单种子（注解 ${na} 个唯一串 vs 种子 ${ns} 行，缺口 0）；反向孤儿种子 ${norph} 个 ${orph}——不判红，但应该是 0" \
    || fail "有注解无菜单种子 ${nmiss} 个（按 rbac-spec §1.4 这些权限无法被授予任何角色，只有 super_admin 能用）: ${miss} | 注解=${na} 种子=${ns}"
else
  echo "  ⚠️  跳过注解↔种子比对：$GWSRC 不存在" >&2
fi
if [ -f "$GWMANIFEST" ]; then
  # component 是承重字段：前端 catch-all 拿它去 pageRegistry 取 loader（而 pageRegistry 由
  # manifest 的 page key 生成）。对不上就是悬空引用，点进去只得到「页面未安装」。
  q "SELECT component FROM system_menus WHERE component LIKE 'gateway/%' ORDER BY 1" | sort -u > "$A3"
  grep -oE 'key: "[^"]+"' "$GWMANIFEST" | sed 's/key: "//;s/"//' | sort -u > "$A4"
  dang=$(comm -23 "$A3" "$A4" | tr '\n' ' '); ndang=$(comm -23 "$A3" "$A4" | wc -l | tr -d ' ')
  ncomp=$(wc -l < "$A3" | tr -d ' '); nkey=$(wc -l < "$A4" | tr -d ' ')
  [ "$ndang" = "0" ] \
    && pass "每个菜单 component 都有前端页面（菜单 ${ncomp} 个 component vs manifest ${nkey} 个 key，悬空 0）" \
    || fail "菜单引用了不存在的页面 ${ndang} 个（点进去只会得到「页面未安装」）: ${dang} | 菜单 component=${ncomp} manifest key=${nkey}"
else
  # CI 只 checkout 后端模块（见 backend-ci.yml），前端仓不在 —— 这道比对在那里无从执行。
  echo "  ⚠️  跳过 component↔manifest 比对：$GWMANIFEST 不存在（CI 不 checkout 前端仓）" >&2
fi
bad49=$(q "SELECT COUNT(*) FROM system_menus WHERE status <> 1 AND (component LIKE 'gateway/%' OR (type = 1 AND path = '/gateway'))")
n49=$(q "SELECT COUNT(*) FROM system_menus WHERE component LIKE 'gateway/%'")
[ "$bad49" = "0" ] && [ "$n49" -ge 8 ] \
  && pass "gateway 菜单全部 status=1（${n49} 个二级菜单均可路由，根目录也未被停用）" \
  || fail "菜单不可达: status<>1 的 gateway 菜单=${bad49}(期望0) 二级菜单总数=${n49}(期望>=8：V001 的 5 个 + V005 的 3 个)"
rm -f "$A1" "$A2" "$A3" "$A4"

# ══ S50 兑换码列表脱敏：能看列表 ≠ 能兑换 ══
# 码在库里是明文（model/RedemptionCode.kt 记着理由：运营要能把码导出发给客户）。但 /page 是
# 给「盘点与审计」用的，不是给「取码」用的 —— 完整码只在 /generate 那一刻下发一次。
# 脱敏之前 /page 返回的就是完整码，于是 gateway:redemption:list 这条**本来是要给只读审计
# 角色**的权限，实际含义变成「把库里所有未使用的码兑进自己账户」。码体 99 bit 的熵在这条
# 通路上完全不起作用：熵防的是「猜」，而列表直接把答案念出来了。
# 所以头号断言不是字符串比对，而是**拿 /page 返回的串真去兑一次**：脱敏被摘掉，这一发就会
# 200 并且真入账 —— 字符串断言只能证明「看起来脱敏了」，这一条证明「兑不动」。
echo "[S50] 兑换码列表脱敏：能看列表不等于能兑换"
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
gen50=$(curl -s --max-time 20 -X POST "$U/admin/gateway/redemption/generate" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"quotaMicro":70000,"count":3,"note":"S50 脱敏"}')
batch50=$(printf '%s' "$gen50" | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('batchId',''))" 2>/dev/null)
# A：/generate 必须给完整码。脱敏脱到这里就是把功能脱没了 —— 运营只有这一次机会导出。
gok=0; gtot=0
for c in $(printf '%s' "$gen50" | python3 -c "import sys,json;print(' '.join((json.load(sys.stdin).get('data') or {}).get('codes',[])))" 2>/dev/null); do
  gtot=$((gtot+1)); b=$(printf '%s' "$c" | tr -d '-' | tr 'a-z' 'A-Z')
  [ "${#b}" = "20" ] && [ "$(q "SELECT COUNT(*) FROM gateway_redemption_codes WHERE code='$b'")" = "1" ] && gok=$((gok+1))
done
[ -n "$batch50" ] && [ "$gtot" = "3" ] && [ "$gok" = "3" ] \
  && pass "/generate 下发完整码（${gok}/${gtot} 都是 20 字符裸码且库里查得到），批次 ${batch50}" \
  || fail "/generate 没给完整码: batch=${batch50} 返回=${gtot}(期望3) 完整且入库=${gok}(期望3)"
# B：/page 不得泄露。裸形态与展示形态都查，因为泄露哪一种都能兑。
pg50=$(curl -s --max-time 20 "$U/admin/gateway/redemption/page?pageNo=1&pageSize=50&batchId=$batch50" -H "Authorization: Bearer $GJWT")
P50=/tmp/s50-page-$$
printf '%s' "$pg50" | python3 -c "
import sys,json
for r in ((json.load(sys.stdin).get('data') or {}).get('list') or []): print(r.get('id'), r.get('code'))
" > "$P50" 2>/dev/null
fmt50() { printf '%s' "$1" | sed -E 's/^(.{5})(.{5})(.{5})(.{5})$/\1-\2-\3-\4/'; }
leak=0
while read -r b; do
  [ -n "$b" ] || continue
  f=$(fmt50 "$b")
  case "$pg50" in *"$b"*) leak=$((leak+1));; esac
  case "$pg50" in *"$f"*) leak=$((leak+1));; esac
done < <(q "SELECT code FROM gateway_redemption_codes WHERE batch_id='$batch50' ORDER BY id")
nostar=0; misplaced=0; nrows=0
while read -r rid rcode; do
  [ -n "$rid" ] || continue
  nrows=$((nrows+1))
  case "$rcode" in *"*"*) ;; *) nostar=$((nostar+1));; esac
  # 首尾两组必须与库里**同一 id** 的码一致：全掩的话客服对不上号，等于把功能删了。
  # 按 id 对而不是按顺序对：/page 是 id 倒序、/generate 是插入顺序，两边第一行不是同一张码。
  db=$(q "SELECT code FROM gateway_redemption_codes WHERE id=$rid")
  [ "$(printf '%s' "$rcode" | cut -c1-5)" = "$(printf '%s' "$db" | cut -c1-5)" ] || misplaced=$((misplaced+1))
  [ "$(printf '%s' "$rcode" | rev | cut -c1-5 | rev)" = "$(printf '%s' "$db" | rev | cut -c1-5 | rev)" ] || misplaced=$((misplaced+1))
done < "$P50"
[ "$nrows" = "3" ] && [ "$leak" = "0" ] && [ "$nostar" = "0" ] && [ "$misplaced" = "0" ] \
  && pass "/page 不泄露完整码（${nrows} 行；本批 3 张码的裸形态与展示形态在响应体里各 0 次命中、每行都带掩码、首尾两组仍与库里同 id 的码对得上）" \
  || fail "/page 泄露或脱敏过头: 行数=${nrows}(期望3) 泄露命中=${leak}(期望0) 无掩码行=${nostar}(期望0) 首尾对不上=${misplaced}(期望0)"
# C：拿 /page 给的串真去兑 —— 必须兑不动、一分不入账。这一条才是脱敏的意义。
rid1=$(head -1 "$P50" | cut -d' ' -f1); rcode1=$(head -1 "$P50" | cut -d' ' -f2-)
bal50=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
d50=$(curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/redeem" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d "{\"code\":\"$rcode1\"}"); sleep 1
bal50a=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
m50=$(python3 -c "import json;print(json.load(open('$GB')).get('message') or '')" 2>/dev/null)
ntx50=$(q "SELECT COUNT(*) FROM finance_consumption_transactions t JOIN gateway_redemption_codes r ON t.ref='redeem:'||r.code WHERE r.batch_id='$batch50'")
# /disable/{id} 与 /page 共用同一个 toVO，但「共用」是会被改散的，所以单独验一次。
dis50=$(curl -s --max-time 20 -X POST "$U/admin/gateway/redemption/disable/$rid1" -H "Authorization: Bearer $GJWT")
dcode50=$(printf '%s' "$dis50" | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('code',''))" 2>/dev/null)
# 404「兑换码无效」而不是 400「格式不正确」：前者是「查不到这张码」，后者意味着脱敏串
# 归一化后反而变长了 —— 两者都兑不动，但只有前者是设计意图。
[ "$m50" = "REDEMPTION_CODE_NOT_FOUND" ] && okmsg=1 || okmsg=0
[ "$d50" = "404" ] && [ "$okmsg" = "1" ] && [ "$bal50a" = "$bal50" ] && [ "$ntx50" = "0" ] && [ "$dcode50" = "$rcode1" ] && [ -n "$dcode50" ] \
  && pass "拿 /page 的脱敏串去兑 → 404「${m50}」、余额 ${bal50}→${bal50a} 一分未动、本批 redeem 台账 ${ntx50} 条；/disable 的响应同样脱敏（${dcode50}）" \
  || fail "脱敏形同虚设: 兑 /page 给的串 HTTP=${d50}(期望404) message='${m50}'(期望 REDEMPTION_CODE_NOT_FOUND) 余额=${bal50}->${bal50a}(期望不变) 台账=${ntx50}(期望0) /disable 返回='${dcode50}'(期望等于 /page 的 '${rcode1}')"
rm -f "$P50"

# ══ S51 额度撤回：能发就得能收，收了要真收得住 ══
# 缺口：QuotaController 到本轮之前只有 grant，没有反向操作。运营误发额度（金额多打一个 0）
# 之后没有任何受支持的撤回路径，剩下唯一的工具是直接改库 —— 而台账是只增不改的审计链，
# balance_after 逐行累加，改掉一行会让它之后所有行的 balance_after 全部失真，等于把
# 「钱的唯一审计来源」弄坏。所以这条场景锁的不是「有个撤回接口」，而是撤回真的落在账上。
#
# 撤回的语义与 settle 一致（无条件扣、允许转负）而不是与 consume 一致（不足即拒）。
# 块 C 因此断言的是**转负成功**：若哪天有人把它改成看起来更安全的「余额不足即拒」，块 C 与
# 块 G 会一起红 —— 那种改法会让撤回在最需要它的场景下失效（误发的额度被用户赶紧花掉就撤不
# 回来了），而拒绝的理由听起来永远像是谨慎。
echo "[S51] 额度撤回：真扣钱、幂等、允许转负、非法入参与越权一律挡住"
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
# 零角色主体自建，不沿用 S46 的 csjwt：S51 要能独立成立，不该因为 S46 改了 token 就连带失败。
q "INSERT INTO system_users (id, username, password_hash, nickname, status, created_at, updated_at) SELECT 951, 'cs_s51', password_hash, 'S51 客服', 1, 0, 0 FROM system_users WHERE id=1 ON CONFLICT (id) DO NOTHING" >/dev/null
csjwt51=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" \
  -d '{"username":"cs_s51","password":"admin123"}' \
  | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
csrole51=$(q "SELECT COUNT(*) FROM system_user_roles WHERE user_id=951")
# 环境自建，且**不跑 seed_reset**：它会 TRUNCATE finance_consumption_transactions，而台账正是本场景
# 的断言对象。渠道/定价/上游都用 S51 独占的名字与端口，不碰 S48 留下的那套。
fake ok 9951; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c51','openai_compatible','http://127.0.0.1:9951','default','m-rv51',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c51'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-rv51','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
rv51() { curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/quota/revoke" \
  -H "Authorization: Bearer $1" -H "$CT" -d "$2"; }
relay51() { curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" \
  -H "$AUTH" -H "$CT" -d '{"model":"m-rv51","messages":[]}'; }
msg51() { python3 -c "import json;print(json.load(open('$GB')).get('message') or '')" 2>/dev/null; }
# relay 的错误信封与 admin 的不是同一个形状，取值函数因此必须分开：
#   admin 走框架统一信封，message 在顶层；
#   relay 走 respondError → inbound.errorBody，OpenAiAdapter 产出
#   {"error":{"message":...,"type":"<code>","code":"<code>"}} —— 顶层没有 message。
# 共用一个抽取函数正是本场景第一版翻红的成因：402 拿到了、reserved 归零了、余额没动了，
# 唯独理由是空串，于是「撤回真的挡住了请求」这条最关键的因果看起来像没成立。
# 分开之后，将来哪个信封改了只会红对应的那一块，不会让两类断言互相污染。
rmsg51() { python3 -c "import json;d=json.load(open('$GB'));e=d.get('error') or {};print(e.get('message') or '')" 2>/dev/null; }
rtype51() { python3 -c "import json;d=json.load(open('$GB'));e=d.get('error') or {};print(e.get('type') or '')" 2>/dev/null; }

# ── 块 G 的前半：撤回**之前**必须先证明这条路是通的 ──
# 没有这一发对照，后面的 402 可以来自任何原因（渠道挂了、定价缺失、上游没起），
# 而场景会绿着放行一个「谁都调不通」的接口。与 S46 的 admin 对照同一个道理。
rpre51=$(relay51); sleep 1

# ── 块 A：撤回真扣钱、台账 type='revoke'、balance_after 对得上、reserved_balance 不被碰 ──
bala51=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
resa51=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
hA51=$(rv51 "$GJWT" '{"userId":1,"amount":30000,"ref":"revoke:s51-a"}'); sleep 1
balA51=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
resA51=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
rowA51=$(q "SELECT amount||'|'||balance_after FROM finance_consumption_transactions WHERE ref='revoke:s51-a' AND type='revoke'")
nA51=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='revoke:s51-a'")
# voA51 取的是 revokedAmount，期望值 **30000 而不是 -30000**：撤回量恒正，而台账的 amount 是
# 「余额变动了多少」（带符号，撤回为负，就是上面 rowA51 期望里的 -30000）。
# 第一版断言把两者当成同一个东西，于是其余五项真实数字全对、只有这一项不符而翻红。
# 字段当时叫 amount，与台账同名不同义 —— 歧义活在 JSON 里，而我是照着 JSON 字段名写的断言，
# 所以光在 Kotlin 侧加 KDoc 兜不住，已把它改名成 revokedAmount（理由写在 VO 的类级 KDoc 里）。
voA51=$(python3 -c "import json;d=json.load(open('$GB')).get('data') or {};print(d.get('balance'),d.get('revokedAmount'),d.get('ref'))" 2>/dev/null)
[ "$hA51" = "200" ] && [ "$balA51" = "$((bala51-30000))" ] && [ "$rowA51" = "-30000|$balA51" ] && [ "$nA51" = "1" ] \
  && [ "$resA51" = "$resa51" ] && [ "$voA51" = "$balA51 30000 revoke:s51-a" ] \
  && pass "撤回真扣钱：余额 ${bala51}→${balA51}(-30000)、台账 1 行 type=revoke amount=-30000 balance_after=${balA51}、reserved_balance ${resa51}→${resA51} 未被碰、响应与库一致（${voA51}）" \
  || fail "撤回没落在账上: HTTP=${hA51}(期望200) 余额=${bala51}->${balA51}(期望比前值少 30000) 台账行='${rowA51}'(期望 -30000|${balA51}) 台账数=${nA51}(期望1) reserved=${resa51}->${resA51}(期望不变) 响应='${voA51}'(期望 '${balA51} 30000 revoke:s51-a'，中间一项是恒正的撤回量)"

# ── 块 B：同 ref 重放只扣一次 ──
# ref 是撤回唯一的幂等键，所以它必填（块 E 断言）。运营在后台双击一次就是双扣的话，
# 台账上看不出这是两次还是一次 —— 与 S36 的重兑、S8 的重复 ref 同一套路数。
hB51=$(rv51 "$GJWT" '{"userId":1,"amount":30000,"ref":"revoke:s51-a"}'); sleep 1
balB51=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
nB51=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='revoke:s51-a'")
[ "$hB51" = "200" ] && [ "$balB51" = "$balA51" ] && [ "$nB51" = "1" ] \
  && pass "同 ref 重放幂等：HTTP=${hB51}（幂等跳过不报错）、余额仍 ${balB51}、台账仍 ${nB51} 行" \
  || fail "撤回不幂等: HTTP=${hB51}(期望200) 余额=${balA51}->${balB51}(期望不变) 台账=${nB51}(期望1)"

# ── 块 D+E：非法入参给干净的 400，且零副作用 ──
# 负数 amount 不是输入卫生问题：revoke(-50000) 就是一次发放，持有 gateway:quota:revoke 的人
# 借此绕过 gateway:quota:grant，两个权限的分离形同虚设。所以拒绝理由必须**点名 grant**，
# 与 S47 要求点名权限串同理 —— 只断 400 的话，任何一处校验失败都长得一样。
balD51=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
nledD51=$(q "SELECT COUNT(*) FROM finance_consumption_transactions")
hD51=$(rv51 "$GJWT" '{"userId":1,"amount":-50000,"ref":"revoke:s51-d"}'); mD51=$(msg51)
hE51=$(rv51 "$GJWT" '{"userId":1,"amount":1000,"ref":""}'); mE51=$(msg51)
hE251=$(rv51 "$GJWT" '{"userId":1,"amount":0,"ref":"revoke:s51-e2"}'); mE251=$(msg51)
sleep 1
balD51b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
nledD51b=$(q "SELECT COUNT(*) FROM finance_consumption_transactions")
[ "$mD51" = "QUOTA_REVOKE_AMOUNT_INVALID" ] && okD51=1 || okD51=0
[ "$hD51" = "400" ] && [ "$okD51" = "1" ] && [ "$hE51" = "400" ] && [ "$hE251" = "400" ] \
  && [ "$balD51b" = "$balD51" ] && [ "$nledD51b" = "$nledD51" ] \
  && pass "非法入参一律 400 且零副作用：负数 amount=${hD51}（理由点名 gateway:quota:grant）、空 ref=${hE51}、零 amount=${hE251}；余额仍 ${balD51b}、台账仍 ${nledD51b} 行" \
  || fail "非法入参没挡住: 负数=${hD51}(期望400) 点名grant=${okD51}(期望1，message='${mD51}') 空ref=${hE51}(期望400，'${mE51}') 零amount=${hE251}(期望400，'${mE251}') 余额=${balD51}->${balD51b}(期望不变) 台账=${nledD51}->${nledD51b}(期望不变)"

# ── 块 F：零角色主体必须 403 且点名权限，admin 对照 200 ──
balF51=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
hF51=$(rv51 "$csjwt51" '{"userId":1,"amount":1000,"ref":"revoke:s51-f"}'); mF51=$(msg51); sleep 1
balF51b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
nF51=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='revoke:s51-f'")
[ "$mF51" = "PERMISSION_DENIED" ] && okF51=1 || okF51=0
[ -n "$csjwt51" ] && [ "$csrole51" = "0" ] && [ "$hF51" = "403" ] && [ "$okF51" = "1" ] \
  && [ "$balF51b" = "$balF51" ] && [ "$nF51" = "0" ] && [ "$hA51" = "200" ] \
  && pass "撤回要授权不只是认证：零角色账号（角色数 ${csrole51}）登录成功但撤回=${hF51} 且理由点名 gateway:quota:revoke、余额仍 ${balF51b}、台账 ${nF51} 行；同一接口换 super_admin → ${hA51}" \
  || fail "撤回的授权边界不对: cs登录=$([ -n "$csjwt51" ] && echo yes || echo no)(期望yes) 角色数=${csrole51}(期望0) HTTP=${hF51}(期望403) 点名权限=${okF51}(期望1，message='${mF51}') 余额=${balF51}->${balF51b}(期望不变) 台账=${nF51}(期望0) admin对照=${hA51}(期望200)"

# ── 块 C：撤到转负也必须成功（这是与 consume 的分界线）──
balC51=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
over51=$((balC51 + 50000))
hC51=$(rv51 "$GJWT" "{\"userId\":1,\"amount\":${over51},\"ref\":\"revoke:s51-c\"}"); sleep 1
balC51b=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
availC51=$(q "SELECT balance - reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
voC51=$(python3 -c "import json;d=json.load(open('$GB')).get('data') or {};print(d.get('balance'),d.get('available'))" 2>/dev/null)
[ "$hC51" = "200" ] && [ "$balC51b" = "-50000" ] && [ "$availC51" = "-50000" ] && [ "$voC51" = "-50000 -50000" ] \
  && pass "撤到转负成功（不是「余额不足被拒」）：余额 ${balC51} 撤 ${over51} → ${balC51b}、可用余额 ${availC51}、响应 balance/available 与库一致" \
  || fail "撤回在余额不足时被拒了（语义被改成了 consume 那一套）: HTTP=${hC51}(期望200) 余额=${balC51}->${balC51b}(期望-50000) 可用=${availC51}(期望-50000) 响应='${voC51}' message='$(msg51)'"

# ── 块 G 的后半：撤回生效 = 用户真的用不了了 ──
# 数字变了不等于功能生效。这一发证明撤回落在了一条真实的商业通路上：余额转负后新请求必须
# 402 insufficient_quota。顺带把 402 这条路径第一次纳入 harness —— 此前 run.sh 里没有任何
# 场景断言过余额不足，而它是「没钱就不给调上游」唯一的闸门。
# 还要断言 402 之后 reserved_balance 归零：reserve 失败时 SettlementLogic 会补偿撤销刚占的
# token 预留（净效果为零），若那道补偿被改掉，这里会留下泄漏的预留，用户后续充值也用不掉。
hG51=$(relay51); sleep 1
mG51=$(rmsg51)
tG51=$(rtype51)
resG51=$(q "SELECT reserved_balance FROM finance_consumption_accounts WHERE user_id=1")
balG51=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
nlogG51=$(q "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-rv51'")
ntxG51=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE type='consume' AND created_at > 0")
# type 精确断言 insufficient_quota，message 还须含 balance：RelayEngine 里 402（账户余额不足）与
# 429（token 预算耗尽）共用同一个 error.type，只断 type 分不清这一发到底是被「撤回扣掉的账户
# 余额」挡的、还是被某个 token 的预算挡的。而本场景要证的因果恰恰是前者 —— 撤回动的是
# finance_consumption_accounts.balance，与 token 预算无关。message 含 balance 才把这条因果钉死。
case "$mG51" in *balance*) okG51=1;; *) okG51=0;; esac
[ "$rpre51" = "200" ] && [ "$hG51" = "402" ] && [ "$tG51" = "insufficient_quota" ] && [ "$okG51" = "1" ] \
  && [ "$resG51" = "0" ] && [ "$balG51" = "$balC51b" ] \
  && pass "撤回真的生效：撤回前 relay=${rpre51}（对照，证明渠道/定价/上游都正常）→ 撤到转负后 relay=${hG51} type=${tG51} 理由='${mG51}'（是账户余额不足，不是 token 预算）；402 之后 reserved_balance=${resG51}（无泄漏预留）、余额仍 ${balG51}、m-rv51 用量日志 ${nlogG51} 行" \
  || fail "撤回没落到真实通路上: 撤回前 relay=${rpre51}(期望200，若不是则本块环境就没搭好) 撤回后=${hG51}(期望402) type='${tG51}'(期望 insufficient_quota) 理由含balance=${okG51}(期望1，message='${mG51}') reserved=${resG51}(期望0) 余额=${balC51b}->${balG51}(期望不变) 用量日志=${nlogG51} consume台账=${ntxG51}"

# ══ S52 用户控制台接线完整性：装配了的页面必须有侧栏入口，icon 名必须真的存在 ══
# C 端与 B 端是两套毫不相干的接线，所以 S49 那三道断言对用户控制台一条都不适用：管理台的侧栏
# 来自数据库（system_menus → buildNav），用户侧的侧栏来自一个静态数组
# （netonapi-client/apps/console/src/config/console.nav.ts），与库、与 RBAC、与权限全无关系
# —— layout 给 AppShell 传的是 roles={[]} permissions={[]}，每个登录用户看到的都一样。
# 这个数组此前就是空的：`export const consoleNav: NavItem[] = [];`。后果是 console 装配的 5 个
# 页面路由全在、组件全能渲染、typecheck 全绿，而用户登录后侧栏一片空白，进入任何一页的唯一
# 方式是手敲 URL。**没有任何一条既有断言会因此变红** —— 「页面装配了」记在各模块的 manifest.ts
# 里、「页面有入口」记在 app 的 nav 里，两套文件谁都不检查对方。这与 S49 要抓的洞同构：
# 能力本身存在，授予它的那根接线断了，而断掉是静默的。
# 三处静默失配各钉一道：
# ① 已装配页面 → nav 或 consoleSubPages 里有条目（漏了就是只能手敲 URL 的隐形页）；
# ② nav 条目 → 页面真存在（漏了就是点进去 404 的死链接：页面被删而 nav 忘了跟着改）；
# ③ icon 名 → app-shell 的 iconMap 里真有这个键。NavItem.icon 的类型是 string|null，写错任何串
#    typecheck 都放行，resolveIcon 静默回落 CircleDot —— 图标错了不报错，只是侧栏长得不对。
# ①② 互为守卫：页面集若被算空，① 会假绿（0 个页面自然 0 个无入口）而 ② 立刻红（nav 的 5 条
# 全成了悬空）。但两边同时算空时①②都绿 —— 那恰好是原始缺陷的形状，所以 ① 另加一条 >=5 的下限。
# 页面集取自 console 自己 package.json 的 file: 依赖、再读各模块 manifest.ts，不读
# modules.generated.ts：生成物要跑 pnpm 才有，manifest 是源码、永远在。cs 模块存在于仓库但没进
# console 的依赖，所以不计入 —— 「装配了什么」由 app 说了算，不由模块自己说了算。
echo "[S52] 用户控制台接线完整性：页面有入口、入口有页面、icon 名存在"
CONSOLE52="$ROOT/netonapi-client/apps/console"
NAV52="$CONSOLE52/src/config/console.nav.ts"
SHELL52="$CONSOLE52/src/components/app-shell.tsx"
B1=/tmp/s52-mods-$$; B2=/tmp/s52-pages-$$; B3=/tmp/s52-nav-$$; B4=/tmp/s52-icons-$$; B5=/tmp/s52-iconmap-$$
if [ -f "$CONSOLE52/package.json" ] && [ -f "$NAV52" ] && [ -f "$SHELL52" ]; then
  grep -oE '"@neton/application-client-[a-z]+": "file:[^"]+"' "$CONSOLE52/package.json" \
    | sed 's/.*"file://;s/"$//' > "$B1"
  # 产品独有的模块在本仓 packages/ 下、以 workspace:* 引入（如 client-gateway）：按包名找到目录，同样计入
  grep -oE '"@neton/application-client-[a-z]+": "workspace:[^"]*"' "$CONSOLE52/package.json" \
    | sed -E 's/^"@neton\/application-(client-[a-z]+)".*/\1/' | while read -r w52; do
      if [ -f "$CONSOLE52/../../packages/$w52/src/manifest.ts" ]; then echo "../../packages/$w52"; fi
    done >> "$B1"
  : > "$B2"
  # while read 而不是 for $mods：for 靠词分割，而词分割在 zsh 下不发生（整个多行串被当成一个
  # 路径）。本场景的提取链就是这么断过一次 —— 页面数算成 0，5 条正确的 nav 全被报成悬空入口。
  while read -r m52; do
    [ -n "$m52" ] || continue
    d52=$(cd "$CONSOLE52/$m52" 2>/dev/null && pwd) || continue
    [ -f "$d52/src/manifest.ts" ] || continue
    grep -oE 'path: "[^"]+"' "$d52/src/manifest.ts" | sed 's/path: "//;s/"$//' >> "$B2"
  done < "$B1"
  sort -u "$B2" -o "$B2"
  grep -oE 'path: "[^"]+"' "$NAV52" | sed 's/path: "//;s/"$//' | sort -u > "$B3"
  nm52=$(wc -l < "$B1" | tr -d ' '); np52=$(wc -l < "$B2" | tr -d ' '); nn52=$(wc -l < "$B3" | tr -d ' ')
  hide=$(comm -23 "$B2" "$B3" | tr '\n' ' '); nhide=$(comm -23 "$B2" "$B3" | wc -l | tr -d ' ')
  dead=$(comm -13 "$B2" "$B3" | tr '\n' ' '); ndead=$(comm -13 "$B2" "$B3" | wc -l | tr -d ' ')
  [ "$nhide" = "0" ] && [ "$np52" -ge 5 ] \
    && pass "每个已装配页面都有入口（${nm52} 个 client 模块 → ${np52} 个页面 vs 侧栏 + 二级页 ${nn52} 条，隐形页 0）" \
    || fail "隐形页 ${nhide} 个（路由与组件都在、typecheck 也绿，用户却只能手敲 URL 进去）: ${hide} | 页面=${np52}(期望>=5：gateway 3 页 + member 1 页 + payment 1 页) nav=${nn52}"
  [ "$ndead" = "0" ] \
    && pass "每条侧栏入口都指向真页面（悬空 0）" \
    || fail "nav 里有 ${ndead} 条指向不存在的页面（点进去 404）: ${dead} | 页面=${np52} nav=${nn52}"
  grep -oE 'icon: "[^"]+"' "$NAV52" | sed 's/icon: "//;s/"$//' | sort -u > "$B4"
  sed -n '/^const iconMap/,/^};/p' "$SHELL52" | grep -oE '^ *"?[A-Za-z-]+"?:' | tr -d ' ":' | sort -u > "$B5"
  ni52=$(wc -l < "$B4" | tr -d ' '); nk52=$(wc -l < "$B5" | tr -d ' ')
  badicon=$(comm -23 "$B4" "$B5" | tr '\n' ' '); nbad=$(comm -23 "$B4" "$B5" | wc -l | tr -d ' ')
  [ "$nbad" = "0" ] && [ "$nk52" -ge 1 ] \
    && pass "每个 icon 名都在 iconMap 里（nav 用了 ${ni52} 个图标 vs iconMap ${nk52} 个键，非法 0）" \
    || fail "nav 引用了不存在的 icon ${nbad} 个（NavItem.icon 是自由串，typecheck 放行，resolveIcon 静默回落 CircleDot）: ${badicon} | iconMap 键=${nk52}(期望>=1，为 0 说明提取链断了)"
else
  # CI 只 checkout 后端模块（见 backend-ci.yml），用户控制台仓不在 —— 这三道在那里无从执行。
  echo "  ⚠️  跳过用户控制台接线比对：$CONSOLE52 下文件不齐（CI 不 checkout 前端仓）" >&2
fi
rm -f "$B1" "$B2" "$B3" "$B4" "$B5"

# ══ S53 充值单回读：跳转付款回来后前端唯一的完成信号，且只能读自己的单 ══
# POST /app/gateway/recharge 在 displayMode=REDIRECT_URL 时把用户送出本站，回来后那个标签页对
# 「回调到底落了没有」一无所知。此前唯一可用的信号是轮询 usage/balance，而「余额没变」分不清
# 三种情况 —— 还在等 / 回调失败 / 单子已被服务端关掉。三者的处置分别是等、找运营、重新下单，
# 混成一个「没变」等于让用户自己猜。S32/S33 已经把「回调 → 入账」这半边钉死了，钉的是库里的
# 数字；用户看不到库。这一场景补的是从库到用户眼前那一段。
#
# 块 A/B 钉「回读说的与账面一致」：只断 payStatus 的话，一个把状态写对却不入账的实现照样绿，
# 而「已支付但没额度」正是 S33 要消灭的那种静默错账 —— 不能让 pay_status 一个字段替它作证。
# 块 C/D 钉归属门：跨用户必须 404，且与「查无此单」**逐字同形**。分成 403/404 两种就等于给
# 探测者装了一台「哪些 id 存在」的预言机，而 rechargeId 自增，那台预言机几乎零成本。
# 块 D 另加一条「message 非空」的下限守卫：提取链断掉时两边都是空串，相等会假绿 ——
# 与 S52 给隐形页那条加 >=5 下限是同一个理由。
# 块 E 钉第三种状态可读：下单失败被 close() 关掉的单必须回读成 payStatus=2，不能被过滤掉。
# 过滤掉的话用户拿到 404，于是「我点了充值、什么也没发生、什么也查不到」—— 那正是最容易变成
# 工单的一类。这里走的是**真 close() 路径**（未知渠道 → payment 抛 → 意图单被关闭），与 S40 同源；
# 不用 SQL 把 pay_status 改成 2 假装，那只会验到「字段能透传」，验不到 close 真的写了它。
echo "[S53] 充值单回读：状态与账面一致、跨用户与不存在同形 404、已关闭单可读"
st53() { curl -s --max-time 15 -o "$GB" -w "%{http_code}" "$U/app/gateway/recharge/get/$1" \
  -H "Authorization: Bearer $2"; }
jf53() { python3 -c "import json;v=(json.load(open('$GB')).get('data') or {}).get('$1');print('null' if v is None else v)" 2>/dev/null; }
jmsg53() { python3 -c "import json;print(json.load(open('$GB')).get('message') or '')" 2>/dev/null; }

# ── 块 A：刚下的单 —— 待支付、额度已算定、paidAt 还是空 ──
bal53=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
rc53=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"sandbox_alipay"}')
RID53=$(jf53 rechargeId); MOID53=$(jf53 merchantOrderId); AMT53=$(jf53 amountMicro)
# 下单响应的 message 与 body 必须在这里就存下来：下面 st53 会覆盖 $GB，那时再取就变成
# 回读端点的响应了 —— fail 信息指着错的那半边，比没有信息更坑（S8 就踩过这类坑）。
mrc53=$(jmsg53); brc53=$(head -c 200 "$GB")
hA53=$(st53 "${RID53:-0}" "$UJWT")
rowA53="$(jf53 payStatus) $(jf53 amountMicro) $(jf53 price) $(jf53 merchantOrderId) $(jf53 paidAt)"
[ "$rc53" = "200" ] && [ "$hA53" = "200" ] && [ "$rowA53" = "0 $AMT53 100 gateway:quota:$RID53 null" ] \
  && pass "块A 刚下的单可读：下单 ${rc53} → 回读 ${hA53}，payStatus=0(待支付) amountMicro=${AMT53} price=100 merchantOrderId=gateway:quota:${RID53} paidAt=null" \
  || fail "块A 回读与下单对不上: 下单=${rc53}(期望200) 回读=${hA53}(期望200) 回读行='${rowA53}'(期望'0 ${AMT53} 100 gateway:quota:${RID53} null') 下单响应 rechargeId=${RID53} merchantOrderId=${MOID53} amountMicro=${AMT53} message='${mrc53}' body=${brc53}"

# ── 块 B：回调落定后，回读说「已入账」而账面也真的入了 ──
cb53=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST \
  "$U/app/pay/channel-notify/sandbox_alipay/mock-success" -H "$CT" -d "{\"merchantOrderId\":\"$MOID53\"}")
sleep 1
hB53=$(st53 "$RID53" "$UJWT")
psB53=$(jf53 payStatus); paB53=$(jf53 paidAt); moB53=$(jf53 merchantOrderId)
balB53=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
ntx53=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='$MOID53' AND type='recharge'")
# paidAt 必须是正数时间戳：null/空/0 都算没写。-gt 对非数字会报错，所以先用 case 拦住。
okpa53=0; case "$paB53" in ''|null) ;; *) [ "$paB53" -gt 0 ] 2>/dev/null && okpa53=1;; esac
[ "$cb53" = "200" ] && [ "$hB53" = "200" ] && [ "$psB53" = "1" ] && [ "$okpa53" = "1" ] \
  && [ "$moB53" = "gateway:quota:$RID53" ] && [ "$ntx53" = "1" ] && [ "$balB53" = "$((bal53+AMT53))" ] \
  && pass "块B 回读与账面一致：回调 ${cb53} → payStatus=${psB53}(已入账) paidAt=${paB53}(>0) merchantOrderId=${moB53}；余额 ${bal53}→${balB53}(+${AMT53})、type='recharge' 台账 ${ntx53} 条" \
  || fail "块B 状态写对了但账没对上（或反之）: 回调=${cb53}(期望200) 回读=${hB53}(期望200) payStatus=${psB53}(期望1) paidAt=${paB53}(期望>0) merchantOrderId=${moB53}(期望gateway:quota:${RID53}) 台账=${ntx53}(期望1) 余额=${bal53}->${balB53}(期望$((bal53+AMT53)))"

# ── 块 C：另一个真会员读同一张单 → 404（不是 403） ──
read -r c53 tc53 <<<"$(sms_register '+8615000053001')"
hC53=$(st53 "$RID53" "$tc53"); mC53=$(jmsg53)
[ "$c53" != "0" ] && [ "$c53" != "1" ] && [ "$hC53" = "404" ] \
  && pass "块C 跨用户读不到：新会员 id=${c53} 读 user 1 的单 ${RID53} → ${hC53}（403 会确认单子存在，rechargeId 自增，那就是零成本的枚举预言机）" \
  || fail "块C 归属门没拦住: 新会员 id=${c53}(期望非0且非1，0 说明注册失败、环境未搭好) 回读=${hC53}(期望404) message='${mC53}'"

# ── 块 D：不存在的 id 也是 404，且 message 与块 C 逐字相同 ──
hD53=$(st53 999999999 "$UJWT"); mD53=$(jmsg53)
[ "$hD53" = "404" ] && [ -n "$mC53" ] && [ "$mC53" = "$mD53" ] \
  && pass "块D 「不是你的」与「不存在」同形：两者均 404 且 message 逐字相同（'${mD53}'）—— 分开就等于把存在性泄给了探测者" \
  || fail "块D 两种 404 可区分: 不存在id=${hD53}(期望404) message='${mD53}' vs 跨用户 message='${mC53}'（两者必须非空且相等，空串相等是提取链断了的假绿）"

# ── 块 E：下单失败被 close() 关掉的单仍可读，且回读成「已关闭」 ──
bal53e=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
bad53=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"no_such_channel_53"}')
sleep 1
# 这条路回 400（payment 的 resolveRoute 抛），响应体里没有 rechargeId，只能取 MAX(id) ——
# 与 S40 同一做法：本场景没有并发写手。多断一条 rid53e != RID53 把「根本没建新行」这种情况
# 从「pay_status 对不上」里分出来，否则 fail 信息会把人指到错的那半边。
rid53e=$(q "SELECT COALESCE(MAX(id),0) FROM gateway_quota_recharges")
psE53db=$(q "SELECT pay_status FROM gateway_quota_recharges WHERE id=$rid53e")
hE53=$(st53 "$rid53e" "$UJWT")
psE53=$(jf53 payStatus); paE53=$(jf53 paidAt)
ntx53e=$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='gateway:quota:$rid53e'")
bal53f=$(q "SELECT balance FROM finance_consumption_accounts WHERE user_id=1")
[ "$bad53" = "400" ] && [ "$rid53e" != "$RID53" ] && [ "$psE53db" = "2" ] && [ "$hE53" = "200" ] \
  && [ "$psE53" = "2" ] && [ "$paE53" = "null" ] && [ "$ntx53e" = "0" ] && [ "$bal53f" = "$bal53e" ] \
  && pass "块E 已关闭的单可读：未知渠道 → 下单 ${bad53}、意图单 ${rid53e} 被 close() 置 pay_status=${psE53db}；回读 ${hE53} payStatus=${psE53} paidAt=${paE53}、台账 ${ntx53e} 条、余额未动(${bal53f})" \
  || fail "块E 已关闭单的回读不对: 下单=${bad53}(期望400) 新单id=${rid53e}(期望!=${RID53}) 库中pay_status=${psE53db}(期望2) 回读=${hE53}(期望200，404 意味着已关闭单被过滤掉了) payStatus=${psE53}(期望2) paidAt=${paE53}(期望null) 台账=${ntx53e}(期望0) 余额=${bal53e}->${bal53f}(期望不变)"

# ══ S54 给用户设约定价时校验 userId：打错一位数字必须响，不能静默按标准价计费 ══
# userId 只校验正数的话：把 10001 打成 100001，save 返回 200，规则静静躺在 gateway_price_rules 里，
# 而价目表是按**发起请求的那个** userId 查的，永远够不着它 —— 客户继续按标准价计费，
# 协议价没生效而**双方都不报错**：客户按标准价付了钱，运营以为给了折扣。
#
# 五块各钉一件事，少一块就有一种「看着对」的实现能溜过去：
#  A 不存在的 id → 400 且一行也不写（400 而不是 500：message 要进信封，管理端才看得到原因）。
#  B NORMAL 会员 → 200 且规则真的落库 —— 证明校验没把合法写入一起挡掉。
#  C **注销会员 → 400，且库里确实查得到这个会员**：account 的自助注销只把 status 置 DELETED、
#    不动 deleted 列，只判「查得到」的实现会放行它。
#  D DISABLED 会员 → 400：判据是白名单 status == NORMAL，不是 status != DELETED。
#  E 注销会员的**既有**规则仍可删除 → 拦写入、不拦清理。
echo "[S54] 设用户约定价校验 userId：不存在/注销/禁用一律 400 且零副作用，既有规则仍可清理"
# 显式 id 远离 account_users_id_seq（自增从 10001 起）。status 必须显式写：DDL 默认 0(DISABLED)。
q "INSERT INTO account_users (id,nickname,status,deleted,created_at,updated_at) VALUES
     (90541,'s54-normal',1,0,0,0),(90542,'s54-deleted',2,0,0,0),(90543,'s54-disabled',0,0,0,0)
   ON CONFLICT (id) DO UPDATE SET status=EXCLUDED.status, deleted=0;
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,listed,deleted,created_at,updated_at)
     VALUES ('m-s54','1','2','0','0',1024,'manual',1,0,0,0) ON CONFLICT DO NOTHING;
   DELETE FROM gateway_price_rules WHERE subject_type='USER' AND subject_id IN ('90541','90542','90543','999554');" >/dev/null
pm54=$(q "SELECT COUNT(*) FROM gateway_model_prices WHERE model='m-s54' AND deleted=0")
ov54() { curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X PUT "$U/admin/gateway/price-rule/save" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"subjectType\":\"USER\",\"subjectId\":\"$1\",\"model\":\"m-s54\",\"mode\":\"OFFICIAL_DISCOUNT\",\"discount\":\"0.9\"}"; }
jm54() { python3 -c "import json;print(json.load(open('$GB')).get('message') or '')" 2>/dev/null; }
row54() { q "SELECT COUNT(*) FROM gateway_price_rules WHERE subject_type='USER' AND subject_id='$1'"; }

# ── 块 A：不存在的 id → 400、点名原因、一行也不写 ──
aA54=$(ov54 999554); mA54=$(jm54); nA54=$(row54 999554)
[ "$pm54" = "1" ] && [ "$aA54" = "400" ] && [ "$nA54" = "0" ] && [ "$mA54" = "MEMBER_NOT_CHARGEABLE" ] \
  && pass "块A 打错 id 会响：userId=999554（库里没有）→ ${aA54} ${mA54}，一行也没写进去(${nA54})" \
  || fail "块A 不存在的 userId 没被拦: 价格行=${pm54}(期望1，否则这发测的是模型校验) save=${aA54}(期望400) 写入行数=${nA54}(期望0) message='${mA54:0:120}'(期望 MEMBER_NOT_CHARGEABLE)"

# ── 块 B：NORMAL 会员 → 200 且规则真的落库 ──
aB54=$(ov54 90541); nB54=$(row54 90541)
[ "$aB54" = "200" ] && [ "$nB54" = "1" ] \
  && pass "块B 合法写入没被挡：NORMAL 会员 90541 → ${aB54}，库里 ${nB54} 行（校验不是无条件拒绝）" \
  || fail "块B 把合法写入也挡了（校验过宽）: save=${aB54}(期望200) 行数=${nB54}(期望1) body=$(head -c 160 "$GB" 2>/dev/null)"

# ── 块 C：注销会员（status=DELETED 但 deleted=0）→ 400 ──
mbr54c=$(q "SELECT COUNT(*) FROM account_users WHERE id=90542 AND deleted=0")
st54c=$(q "SELECT status FROM account_users WHERE id=90542")
aC54=$(ov54 90542); nC54=$(row54 90542)
[ "$mbr54c" = "1" ] && [ "$st54c" = "2" ] && [ "$aC54" = "400" ] && [ "$nC54" = "0" ] \
  && pass "块C 注销会员设不了约定价：account_users(90542) 查得到(${mbr54c}) 而 status=${st54c}(DELETED)；实际 ${aC54} 且零副作用(${nC54})" \
  || fail "块C 注销会员被放行了: 查得到=${mbr54c}(期望1) status=${st54c}(期望2) save=${aC54}(期望400) 行数=${nC54}(期望0)"

# ── 块 D：DISABLED 会员 → 400 ──
st54d=$(q "SELECT status FROM account_users WHERE id=90543")
aD54=$(ov54 90543); nD54=$(row54 90543)
[ "$st54d" = "0" ] && [ "$aD54" = "400" ] && [ "$nD54" = "0" ] \
  && pass "块D 禁用会员也设不了：status=${st54d}(DISABLED) → ${aD54}、零副作用(${nD54})，判据是 status==NORMAL 白名单" \
  || fail "块D 禁用会员被放行了: status=${st54d}(期望0) save=${aD54}(期望400) 行数=${nD54}(期望0)"

# ── 块 E：注销会员的**既有**规则仍可删除（拦写入、不拦清理）──
q "INSERT INTO gateway_price_rules (subject_type,subject_id,model,mode,discount,created_at,updated_at) VALUES ('USER','90542','m-s54','OFFICIAL_DISCOUNT','0.8',0,0)" >/dev/null
pre54e=$(row54 90542)
aE54=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X DELETE "$U/admin/gateway/price-rule/delete?subjectType=USER&subjectId=90542&model=m-s54" -H "Authorization: Bearer $GJWT")
post54e=$(row54 90542)
[ "$pre54e" = "1" ] && [ "$aE54" = "200" ] && [ "$post54e" = "0" ] \
  && pass "块E 清理不受拦：注销会员 90542 的既有规则 → delete ${aE54}、行已消失(${post54e})" \
  || fail "块E delete 被 status 拦了: 手插后行数=${pre54e}(期望1) delete=${aE54}(期望200) 删后行数=${post54e}(期望0)"
q "DELETE FROM gateway_price_rules WHERE subject_type='USER' AND subject_id IN ('90541','90542','90543','999554'); DELETE FROM gateway_model_prices WHERE model='m-s54';" >/dev/null

# ════════════════════════════════════════════════════════════════════
# S55 计费归因：每笔钱都得说得出「走的是哪个组、这个组是哪一层给的」
#
# 修的是两处**静默白传**。BillingGroupResolver 早就算出了 GroupSource —— 它的 KDoc 第一句就是
# 「进日志：错账排查第一个要问的就是来源」，而 RelayEngine 解析那一步写的是 `-> r.group`，
# source 当场被扔掉。group code 的遭遇更奇怪：它被一路传过 execute / streamWithPreflight / bill /
# recordLog 四层签名，最后 recordLog 构造 UsageLog 时也没用它 —— 表里根本没有那两列。Kotlin 不
# 对未使用的**函数参数**报警告（只报未使用的局部变量），所以这两处一次也没响过。
# 后果：pricing_snapshot 逐笔冻结了 ratio，「按什么倍率收了多少」查得出；但倍率相同的四层含义
# 完全不同（令牌口子 / 大客户谈判价 / 会员套餐 / 标准价），「为什么是这个倍率」答不上来。bill 里
# 那条毛利倒挂告警是活例 —— 它打了 ratio 与 costDiscount 却没打组，运营看到「ratio=3.0 倒挂」时
# 无法判断是谈判价配错了还是标准价本身配错了。撤销用户例外时这个缺口最疼：那张表是硬删。
#
# 四块各钉一件事，少一块就有一种「看着对」的实现能溜过去：
#   A Key 没绑分组 → DEFAULT，charged 作后两块的基准
#   B 把分组设为用户可选、用户把 Key 绑上去 → TOKEN_SELECTED，**且 charged 恰好翻倍**：把归因与金额绑成
#     同一件事的两面，硬编码一个假 source 骗得过字符串断言，骗不过「金额也跟着变了」
#   C 运营指定分组（group_assigned=1）→ TOKEN_OVERRIDE，金额跟着它。没有这一块，「运营指定」与
#     「用户自选」在归因里分不出来
#   D 上游 403 → 失败请求那行也带归因。成功行由 finalize 落、失败行由 recordLog 落，进的是同一
#     张表；失败行缺归因，这张表就只能按组统计成功量，「某个组是不是在集中撞某个上游」问不出来
# 两块表都断言（usage_logs 与 settlements）：finalize 的日志维度全部取自结算行，worker 重放时
# 可能已是另一个进程，所以归因必须先固化在 settlements 上 —— 只断言 usage_logs 会漏掉「重放丢归因」。
# 不覆盖 MEMBER_GROUP 那层：它要 NETONAPI_MEMBER_GROUP_BILLING 开关加会员组映射（其解析行为 S26
# 已覆盖），而本场景要证的是「source 落库了、且跟着优先级走」，三层足够。
# ════════════════════════════════════════════════════════════════════
echo "[S55] 计费归因落库：DEFAULT / TOKEN_SELECTED / TOKEN_OVERRIDE + 失败请求也带归因"
# seed_reset 会 TRUNCATE usage_logs 与 settlements，所以本场景里「最新一行」是干净的。
# 端口避开 S4 的 9950(err403)/9940(err429) 与 S48 的 9948：那些 fake 进程整轮都活着。
seed_reset; fake ok 9955; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c55','openai_compatible','http://127.0.0.1:9955','default,vip55','m-grp',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c55'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-grp','2.5','10','0','0',5000,'manual',0,0,0);
   UPDATE gateway_groups SET deleted=0, ratio='1.0' WHERE code='default';
   UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null
g55=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X POST "$U/admin/gateway/group/create" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"code":"vip55","name":"归因两倍","ratio":"2.0"}')
# 归因读取。'<null>' 而不是空串：空串与「列不存在/查不出」在 shell 里分不开，而 NULL 是本场景
# 要能识别的一种真实状态（V007 之前的旧行就是 NULL）。
attr55() { q "SELECT COALESCE(group_code,'<null>')||'/'||COALESCE(group_source,'<null>') FROM gateway_usage_logs ORDER BY id DESC LIMIT 1"; }
sattr55() { q "SELECT COALESCE(group_code,'<null>')||'/'||COALESCE(group_source,'<null>') FROM gateway_settlements ORDER BY id DESC LIMIT 1"; }
chg55() { q "SELECT charged FROM gateway_usage_logs ORDER BY id DESC LIMIT 1"; }

# ── 块 A：兜底层也要有归因 ──
rA55=$(relay26); sleep 1
atA55=$(attr55); satA55=$(sattr55); chA55=$(chg55)
[ "$g55" = "200" ] && [ "$rA55" = "200" ] && [ "$atA55" = "default/DEFAULT" ] && [ "$satA55" = "default/DEFAULT" ] \
  && [ -n "$chA55" ] && [ "$chA55" -gt 0 ] 2>/dev/null \
  && pass "块A 兜底层有归因：建 vip55(ratio 2.0)=${g55} → relay=${rA55}；usage_logs 最新行 group/source=${atA55}、settlements 最新行=${satA55}（两张表都落了），charged=${chA55}（default ratio 1.0，作块B 的基准）" \
  || fail "块A 归因没落库: 建组=${g55}(期望200) relay=${rA55}(期望200) usage_logs='${atA55}'(期望 default/DEFAULT；'<null>/<null>' 说明 V007 的列没被写进去、空串说明查询本身没出行) settlements='${satA55}'(期望同) charged=${chA55}(期望>0)"

# ── 块 B：用户自选的分组，且金额跟着变 ──
# 运营把 vip55 设为「用户可选」，用户把 Key 绑上去（用户自选，group_assigned=0）
crB55=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X PUT "$U/admin/gateway/group/update" \
  -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"id\":$(GID vip55),\"code\":\"vip55\",\"name\":\"归因两倍\",\"ratio\":\"2.0\",\"selectable\":1}")
q "UPDATE gateway_tokens SET group_override='vip55', group_assigned=0 WHERE key_hash='$TOKEN_HASH'" >/dev/null
rB55=$(relay26); sleep 1
atB55=$(attr55); satB55=$(sattr55); chB55=$(chg55)
[ "$crB55" = "200" ] && [ "$rB55" = "200" ] && [ "$atB55" = "vip55/TOKEN_SELECTED" ] && [ "$satB55" = "vip55/TOKEN_SELECTED" ] \
  && [ "$chB55" = "$((chA55*2))" ] \
  && pass "块B 用户自选的分组有归因、且金额跟着变：设为用户可选=${crB55} → relay=${rB55}；group/source=${atB55}（结算行 ${satB55}），charged ${chA55}→${chB55} 恰好两倍（vip55 ratio 2.0）。归因与计价是同一件事的两面：写死一个假 source 能过字符串断言，过不了这条" \
  || fail "块B 归因或金额不对: 设为用户可选=${crB55}(期望200) relay=${rB55}(期望200) usage_logs='${atB55}'(期望 vip55/TOKEN_SELECTED) settlements='${satB55}'(期望同) charged=${chB55}(期望$(( ${chA55:-0} * 2 ))，基准 ${chA55})"

# ── 块 C：运营指定的分组，归因与金额都跟着它 ──
# vip55(2.0) 仍对用户开放，运营把这把 Key 指定到 default(1.0)。若来源报 TOKEN_OVERRIDE 而金额回到块A 的
# 水平，就同时证明了「记的是运营指定」与「计价也真按它」—— 只断言字符串的话，一个把 source
# 写死成 TOKEN_OVERRIDE 的实现同样能过。
q "UPDATE gateway_tokens SET group_override='default', group_assigned=1 WHERE key_hash='$TOKEN_HASH'" >/dev/null
rC55=$(relay26); sleep 1
atC55=$(attr55); satC55=$(sattr55); chC55=$(chg55)
[ "$rC55" = "200" ] && [ "$atC55" = "default/TOKEN_OVERRIDE" ] && [ "$satC55" = "default/TOKEN_OVERRIDE" ] \
  && [ "$chC55" = "$chA55" ] \
  && pass "块C 归因跟着运营指定走：Key 被指定到 default（用户仍可选 vip55） → relay=${rC55}；group/source=${atC55}（结算行 ${satC55}），charged=${chC55} 回到块A 水平而不是 vip55 的 ${chB55} —— 来源与金额取自同一层" \
  || fail "块C 优先级归因不对: relay=${rC55}(期望200) usage_logs='${atC55}'(期望 default/TOKEN_OVERRIDE；若是 default/TOKEN_SELECTED 则 group_assigned 没被认出来) settlements='${satC55}'(期望同) charged=${chC55}(期望=${chA55}，即按 default 计而非 vip55)"
q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null

# ── 块 D：上游 403 的失败请求也带归因（recordLog 那半边）──
# 403 是我们在上游的账号问题：网关记一行 error、换渠道，只有这一条渠道时回通用 503（不透传上游原话）。
# 换端口而不是改 fake 模式：既有惯例就是不同端口跑不同模式（见 S4），且 listEnabled() 每次查库、
# 无缓存，所以 UPDATE base_url 立即生效。一发 403 不会禁用 Key —— S4 证明要连续 5 发。
fake err403 9956; sleep 1
q "UPDATE gateway_channels SET base_url='http://127.0.0.1:9956' WHERE name='c55';
   UPDATE gateway_groups SET selectable=1 WHERE code='vip55';
   UPDATE gateway_tokens SET group_override='vip55', group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null
rD55=$(relay26); sleep 1
# 按 status='error' 取行，不取「最新一行」：worker 可能在 TTL 后把结算行 finalize 掉、
# 于是最新那行变成成功行，断言就会指着错的那半边。
atD55=$(q "SELECT COALESCE(group_code,'<null>')||'/'||COALESCE(group_source,'<null>')||'/'||status FROM gateway_usage_logs WHERE status='error' ORDER BY id DESC LIMIT 1")
[ "$rD55" = "503" ] && [ "$atD55" = "vip55/TOKEN_SELECTED/error" ] \
  && pass "块D 失败请求也有归因：上游 403 → relay=${rD55}；usage_logs 里 status=error 那行 group/source=${atD55}（recordLog 路径 —— 此前它的 group 参数从 V001 起就白传，这一行连组都没有）" \
  || fail "块D 失败路径缺归因: relay=${rD55}(期望503；200 说明 err403 的 fake 没起来或 base_url 没改到、这一发其实成功了) error 行='${atD55}'(期望 vip55/TOKEN_SELECTED/error；'<null>/<null>/error' 说明 recordLog 仍没写归因、只修了 finalize 那半边；空串说明这一发根本没写 error 行)"

# ════════════════════════════════════════════════════════════════════
# S56 支付回调地址：发出去的 notify_url 必须是一条**活路由**
#
# 修的是「装配层从不 bind PayPlatformRegistry」：FinanceRuntimeBootstrap 用 getOrNull 取不到就静默
# 回落到 default(http)，两个回调地址 hook 全是空串，于是下单时既不发 notify_url 也不发 return_url。
# 账面上一切正常 —— 下单 200、钱也能到账（定时任务 pay-order-reconcile 十来分钟一轮查单兜底），所以这条缺陷
# 在本机永远测不出来：本机没有公网地址，回调本来就打不进来。也正因如此，本场景不试图证明「渠道能
# 打回来」，只证两件事：地址**发出去了**、以及发出去的那条路径在本进程里**真是一条注册过的路由**。
#
# 五块各钉一件事：
#   A 配了基址 → payload 里的 notify_url 是逐字的绝对地址（断相等，不是断「包含」），return_url 同理，
#     且 biz_content 里带 quit_url（支付宝用它让用户从收银台跳回）；启动日志 INFO 念出生效值
#   B 把 A 里真发出去的 notify_url 剥掉基址、打回本机 → 200；同一路径多挂一段 → 404 作对照。
#     这一块与单测各证一半：单测钉得住字面量，钉不住「路由真注册了」；反过来改常量时两处一起改，
#     这一块仍绿（钉字面量的是 PayNotifyRouteTest）
#   C/D 缺少或写错回调时禁用真实下单，独立检查返回地址和启动日志。
#   E 历史待支付单同时失去回调和查单时必须告警。
# 不覆盖沙箱渠道：SandboxPayPlatform 的 payload 是站内相对地址（模拟收银台），它本就不该带公网回调。
# 基址用 .test 保留域（RFC 2606）：本场景从不真去连它（alipay 的 WAP 下单是页面接口，不发请求），
# 但万一哪天有人拿这个 payload 去 curl，也不会打到一个真实第三方身上。
# ════════════════════════════════════════════════════════════════════
echo "[S56] 支付回调地址：下单 payload 带 notify_url/return_url、那条地址真打得回来，且两条到账路径全断时必须响"
# 下单响应里取字段（同 S53 的 jf53，只是缺失时回显空串而不是 'null'，好与「参数没发出去」对齐）。
jf56() { python3 -c "import json;v=(json.load(open('$GB')).get('data') or {}).get('$1');print('' if v is None else v)" 2>/dev/null; }
# 从 payload 的 query 里取某个参数的**解码后**值，没有就回显空串。
# 用 Python 而不是 sed/IFS：值里有 %3A%2F 这类转义，而 biz_content 自己是一串编码过的 JSON，
# 手写切分迟早在这儿出错 —— 切错了的表现是「参数不存在」，正好与本场景要断言的东西同形。
pq56() { python3 -c '
import sys, urllib.parse
p = sys.argv[1]; k = sys.argv[2] + "="
q = p.split("?", 1)[1] if "?" in p else ""
print(next((urllib.parse.unquote(x[len(k):]) for x in q.split("&") if x.startswith(k)), ""))
' "$1" "$2" 2>/dev/null; }
# 启动日志里那行「回调地址配没配」。all.log 跨重启累积，故取最后一条 = 当前这次 boot 的配置
# （与 S42 取 invite reward attached 同一个做法）。按 env 名过滤：两行共用同一个 logger 名。
lg56() { grep "payment.callback-url" "$WORK/logs/all.log" 2>/dev/null | grep "$1" | tail -1; }
# 级别取字段而不是 grep 整行（同 S33 的 loglvl）：整行 grep 的话，消息里出现「INFO」也会算命中。
lvl56() { printf '%s' "$1" | grep -oE " (ERROR|WARN|INFO) " | head -1 | tr -d ' '; }
# 密钥取自 module-finance 的测试 fixture，不在 harness 里抄第二份：抄一份的话日后 fixture 换密钥，
# 这里会静默过期，表现同样是下单 500「签名失败」，但原因在 harness 自己。那份 fixture 由 13 条单测
# 盯着，不会悄悄消失；缺少 fixture 时回归失败。
KEYS56="$ROOT/../Neton/neton-application-module-finance/src/commonTest/kotlin/channel/AlipayTestKeys.kt"
rk56() { python3 -c '
import sys
Q = chr(34)
for line in open(sys.argv[1]):
    if line.strip().startswith("const val " + sys.argv[2]):
        print(line.split(Q)[1]); break
else:
    print("")
' "$KEYS56" "$1" 2>/dev/null; }
PRIV56=$(rk56 PRIVATE_KEY); PUB56=$(rk56 PUBLIC_KEY)
if [ -z "$PRIV56" ] || [ -z "$PUB56" ]; then
  fail "S56 缺少 Finance 测试 fixture $KEYS56"
else
BASE56="https://pay.netonapi.test"; RET56="https://console.netonapi.test/billing"
# config 用 json.dumps 组装：私钥是 1.6KB base64，手拼进 SQL 迟早漏一个转义。
CFG56=$(python3 -c '
import json, sys
print(json.dumps({"appId": "2021000000000056", "privateKey": sys.argv[1], "alipayPublicKey": sys.argv[2]}))
' "$PRIV56" "$PUB56")
# 真平台与模拟支付互斥（PaymentSettingKeys.MOCK_PAY_ENABLED：打开模拟支付会禁用全部真实渠道），
# 所以跑真 alipay 必须把它关掉。currentValue() 每次查表、无缓存 → 改完立即生效，末尾还原成 'true'。
# 副作用可控：S56 是最后一段，而关着它只会让 sandbox_* 一律「不可用的支付通道」，对账任务也因同一个
# 判据不会去查前面场景留下的沙箱单 —— 全程不发一个外网请求（WAP 下单本身就是页面接口）。
stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000 NETONAPI_PAY_NOTIFY_BASE="$BASE56" NETONAPI_PAY_RETURN_URL="$RET56"
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
q "INSERT INTO system_settings (category,setting_key,value,name,created_at,updated_at)
     VALUES ('payment','payment.mock.enabled','false','模拟支付模式',0,0)
     ON CONFLICT (setting_key) DO UPDATE SET value='false';
   DELETE FROM finance_channels WHERE code='alipay56';
   INSERT INTO finance_channels (code,platform_code,method,platform_channel_id,display_mode,config,status,remark)
     VALUES ('alipay56','alipay','ALIPAY','WAP','REDIRECT_URL','$CFG56',1,'S56 回调地址');" >/dev/null
rc56=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"alipay56"}')
pl56=$(jf56 payload)
nu56=$(pq56 "$pl56" notify_url); ru56=$(pq56 "$pl56" return_url); bc56=$(pq56 "$pl56" biz_content)
ENU56="$BASE56/app/pay/channel-notify/alipay56"
qa56=no; grep -q "\"quit_url\":\"$RET56\"" <<< "$bc56" && qa56=yes
la56=$(lg56 NETONAPI_PAY_NOTIFY_BASE); la56l=$(lvl56 "$la56")

# ── 块 A：配了基址 → 两个地址逐字进 payload ──
[ "$rc56" = "200" ] && [ "$nu56" = "$ENU56" ] && [ "$ru56" = "$RET56" ] && [ "$qa56" = "yes" ] && [ "$la56l" = "INFO" ] \
  && pass "块A 回调地址真发出去了：下单=${rc56} → notify_url=${nu56}、return_url=${ru56}（都是逐字相等，不是「包含」），biz_content 里 quit_url=${qa56}（支付宝用它让用户从收银台跳回）；启动日志 ${la56l} 念出生效基址" \
  || fail "块A 回调地址没进 payload: 下单=${rc56}(期望200；400「不可用的支付通道」= 模拟支付没关掉或 alipay56 没插进去，500 = 密钥/config 有问题) notify_url='${nu56}'(期望 '${ENU56}'；空串说明 hook 没被 bind、或基址被判非法) return_url='${ru56}'(期望 '${RET56}') quit_url=${qa56}(期望yes) 启动日志级别='${la56l}'(期望INFO，行内容 '${la56:0:140}')"

# ── 块 B：发出去的那条地址，剥掉基址后在本进程里真是一条注册过的路由 ──
# 用 Python 剥前缀而不是 ${nu56#$BASE56}：前缀不匹配时后者会**原样返回整条 URL**，
# 于是下面那一发会打到一个奇怪的绝对地址上，失败信息指向错误的原因。
pb56=$(python3 -c '
import sys
print(sys.argv[1][len(sys.argv[2]):] if sys.argv[1].startswith(sys.argv[2]) else "")
' "$nu56" "$BASE56")
hb56=$(curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X POST "$U$pb56" -H "$CT" -d '{}')
ab56=$(head -c 40 "$GB" 2>/dev/null)
# 对照：同一条路径多挂一段 → 404。没有这一发，「不是 404」可能只是某个兜底路由给的假绿
# （S28 那次正是这个形状：结果码不变、理由全错）。
hc56=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U$pb56/nope" -H "$CT" -d '{}')
[ -n "$pb56" ] && [ "$hb56" = "200" ] && [ "$hc56" = "404" ] \
  && pass "块B 那条地址是活路由：把 A 里发出去的 notify_url 剥掉基址得 ${pb56} → 打回本机 ${hb56}、回执 '${ab56}'（验签不过，符合预期：本发只证路由存在）；对照 ${pb56}/nope → ${hc56}，所以那个 ${hb56} 是真匹配上的，不是兜底路由" \
  || fail "块B 发出去的地址打不回来: 剥基址后的路径='${pb56}'(期望 /app/pay/channel-notify/alipay56；空串说明块A 的 notify_url 不以配置的基址开头) 打回本机=${hb56}(期望200；404 说明注册的路由与发出去的地址各说各话 —— 那正是本条缺陷) 对照多挂一段=${hc56}(期望404；非404 说明有兜底路由在应答，那么「打回本机不是 404」就不证明任何事) 回执='${ab56}'"

# 无 HTTPS 回调时真实渠道不可用。无支付单、无未关闭的意图。
orders56() { q "SELECT (SELECT count(*) FROM finance_orders WHERE channel_code='alipay56')||':'||(SELECT count(*) FROM gateway_quota_recharges WHERE user_id=1 AND pay_status=0)"; }
before56=$(orders56)
stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
rcC56=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"alipay56"}')
blocked56() {
  grep -q 'PAY_CHANNEL_UNAVAILABLE' "$GB" && ! grep -q 'openapi.alipay.com' "$GB" &&
    [ "$(orders56)" = "$before56" ]
}
lcC56=$(lg56 NETONAPI_PAY_NOTIFY_BASE); lcC56l=$(lvl56 "$lcC56")
lrC56=$(lg56 NETONAPI_PAY_RETURN_URL); lrC56l=$(lvl56 "$lrC56")
# 两行各说各的后果：return_url 没配与「渠道会不会回调」无关。共用一句文案的话其中一行会说谎，
# 而运维读到那行会去查一条没坏的路 —— 所以两行都要断：说了自己的、没借对方的。
own56=no; grep -q "pay-order-reconcile" <<< "$lcC56" && own56=yes
# 日志里那个名字必须是后台任务页上真能搜到的那一个（handler 列 = @Job.id）。
# 写类名 PayOrderReconcileJob 的话运维搜不到 —— 所以这里反向钉一条：不许出现类名。
cls56=no; grep -q "PayOrderReconcileJob" <<< "$lcC56" && cls56=yes
back56=no; grep -q "回不来" <<< "$lrC56" && back56=yes
lie56=no; grep -q "pay-order-reconcile" <<< "$lrC56" && lie56=yes
[ "$rcC56" = 400 ] && blocked56 &&
  [ "$lcC56l/$lrC56l/$own56/$cls56/$back56/$lie56" = WARN/WARN/yes/no/yes/no ] &&
  pass "块C 回调缺失阻止真实下单，查单与跳转告警独立" || fail "块C 拦截或告警异常 $rcC56 $lcC56l $lrC56l"

BAD56="pay.netonapi.test"
stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000 NETONAPI_PAY_NOTIFY_BASE="$BAD56" NETONAPI_PAY_RETURN_URL="$RET56"
[ -n "$GJWT" ] || GJWT=$(admin_jwt)   # 复用：admin 登录有 IP 限流，token 跨重启有效
rcD56=$(curl -s --max-time 15 -o "$GB" -w "%{http_code}" -X POST "$U/app/gateway/recharge" \
  -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"price":100,"channelCode":"alipay56"}')
ldD56=$(lg56 NETONAPI_PAY_NOTIFY_BASE); ldD56l=$(lvl56 "$ldD56")
lrD56=$(lg56 NETONAPI_PAY_RETURN_URL); lrD56l=$(lvl56 "$lrD56")
[ "$rcD56" = 400 ] && blocked56 && [ "$ldD56l/$lrD56l" = ERROR/INFO ] &&
  grep -q "$BAD56" <<< "$ldD56" &&
  pass "块D 非法回调被拦截，合法跳转地址仍生效" || fail "块D 拦截或日志异常 $rcD56 $ldD56l $lrD56l"

# ── 块 E：两条到账路径同时断 → 必须响，而且不能无条件响 ──
# notify 没生效时到账只剩对账任务这一条路，而 infra_jobs 是运行期调度真源 —— 那个任务能被停用
# （DDL 里 status 默认还是 0）。两条同时断 = 真实支付的钱到账了、额度永远不发，
# 而块C 那行 WARN 恰恰承诺了「靠对账任务兜底」。承诺不成立时必须响，所以这里要看到 ERROR。
# E2/E3 两个对照同样要紧：配了基址、或任务还开着，就还剩一条路，此时不该再报「两条都断」。
# 没有对照，一个无条件打 ERROR 的实现也能过 E1 —— 与块A/块C 的正反配对同一个道理。
#
# all.log 是 O_APPEND（neton-logging 的 FileSinkNative 用 O_WRONLY|O_CREAT|O_APPEND 打开），
# 所以「这次启动新增了什么」必须按行号切片：直接 grep 整个文件会把 E1 那行 ERROR 算进 E2/E3 的
# 对照里，对照于是假红；而切片方向写错（比如忘了 +1）会连旧行一起当成新增，那就是假绿。
JOB56="pay-order-reconcile"
nj56=$(q "SELECT count(*) FROM infra_jobs WHERE handler_name='$JOB56';" 2>/dev/null | tail -1 | tr -d ' ')
if [ "$nj56" != "1" ]; then
  echo "  ⚠️  infra_jobs 里 '$JOB56' 不是恰好一行（count='${nj56}'）：块E 整段跳过" >&2
else
  ln56() { wc -l < "$WORK/logs/all.log" 2>/dev/null | tr -d ' '; }
  new56() { tail -n +$((${1:-0} + 1)) "$WORK/logs/all.log" 2>/dev/null | grep "payment.callback-url"; }

  # E1：停用对账任务 + 不配基址 → 两条都断，ERROR 点名是哪两条
  q "UPDATE infra_jobs SET status=0 WHERE handler_name='$JOB56';" >/dev/null
  n1e56=$(ln56); stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000
  e1e56=$(new56 "$n1e56" | grep "两条到账路径" | tail -1)
  e1l56=$(lvl56 "$e1e56")
  # 同一次启动还该有那行 WARN（未配置本身仍然要说）—— ERROR 是**加**上去的，不是替换掉它
  w1e56=$(new56 "$n1e56" | grep NETONAPI_PAY_NOTIFY_BASE | grep -v "两条到账路径" | tail -1)
  w1l56=$(lvl56 "$w1e56")

  # E2 对照：任务仍停用，但配上基址 → 渠道能回调，还剩一条路
  n2e56=$(ln56); stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000 NETONAPI_PAY_NOTIFY_BASE="$BASE56"
  e2e56=$(new56 "$n2e56" | grep -c "两条到账路径")
  i2e56=$(lvl56 "$(new56 "$n2e56" | grep NETONAPI_PAY_NOTIFY_BASE | tail -1)")

  # E3 对照：任务恢复启用 + 不配基址 → 就是块C 那个形状，只该有 WARN
  q "UPDATE infra_jobs SET status=1 WHERE handler_name='$JOB56';" >/dev/null
  n3e56=$(ln56); stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000
  e3e56=$(new56 "$n3e56" | grep -c "两条到账路径")
  w3l56=$(lvl56 "$(new56 "$n3e56" | grep NETONAPI_PAY_NOTIFY_BASE | tail -1)")

  [ "$e1l56" = "ERROR" ] && [ "$w1l56" = "WARN" ] && [ "$e2e56" = "0" ] && [ "$i2e56" = "INFO" ] \
    && [ "$e3e56" = "0" ] && [ "$w3l56" = "WARN" ] && grep -q "$JOB56" <<< "$e1e56" \
    && pass "块E 两条到账路径同时断就响、且只在那时响：停用 $JOB56 + 不配基址 → 新增 ${e1l56} 行点名两条都断（且含 job id=$(printf '%s' "$e1e56" | grep -c "$JOB56")），那行 WARN 也仍在(${w1l56})；对照①任务仍停用但配了基址 → 新增那类 ERROR=${e2e56} 条、基址行是 ${i2e56}；对照②任务启用且不配基址 → 新增那类 ERROR=${e3e56} 条、基址行是 ${w3l56}" \
    || fail "块E 组合检查不对: E1(停用+没配) ERROR 行级别='${e1l56}'(期望ERROR；空说明这个「钱到账了额度永远不发」的组合压根没人说 —— 用户只会投诉付了钱没额度) E1 同次启动的 WARN 行级别='${w1l56}'(期望WARN；ERROR 该是加上去的，不是把未配置那行替换掉) E1 行点名 job id=$(printf '%s' "$e1e56" | grep -c "$JOB56")(期望≥1；后台任务页那一列是 @Job.id，写类名就搜不到) E2(停用+配了基址) 新增该类 ERROR=${e2e56}(期望0；非0 说明它是无条件报的，那么这行 ERROR 不携带任何信息) E2 基址行级别='${i2e56}'(期望INFO) E3(启用+没配) 新增该类 ERROR=${e3e56}(期望0) E3 基址行级别='${w3l56}'(期望WARN) E1 行内容='${e1e56:0:200}'"
fi

# 还原：本场景是最后一段，但库要等到 cleanup 才 drop，而「悄悄关着的模拟支付」会让任何后来追加的
# 沙箱场景一律拿到「不可用的支付通道」—— 那条错误信息与「渠道被关了」完全一样，排查会走错方向。
q "UPDATE system_settings SET value='true' WHERE setting_key='payment.mock.enabled';
   DELETE FROM finance_channels WHERE code='alipay56';" >/dev/null
fi

# ══ S57 健康端点：匿名可读，DB 可达即 200（容器 HEALTHCHECK / compose depends_on / 反代健康检查都靠它）══
echo "[S57] /health"
hc=$(curl -s --max-time 5 -o /tmp/netonapi-health.json -w "%{http_code}" "$U/health"); hb=$(cat /tmp/netonapi-health.json 2>/dev/null)
[ "$hc" = "200" ] && grep -q '"status":"ok"' <<< "$hb" \
  && pass "/health 匿名 200 且 status=ok" \
  || fail "/health 错: HTTP=${hc} body=${hb}"

# ══ S58 模型映射反向：响应里的 model 是客户端请求的名字，上游名不外泄；日志记的仍是上游名 ══
echo "[S58] 模型映射反向改写"
# S55 给 user 1 留了 vip55 的用户例外，后面三个场景都只在 default 组开渠道，先清掉
q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null
seed_reset; fake ok 9958; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-map','openai_compatible','http://127.0.0.1:9958','default','gpt-x','{\"gpt-x\":\"up-x\"}',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-map'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('gpt-x','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
mb=$(curl -s --max-time 15 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"gpt-x","messages":[]}')
grep -q '"model":"gpt-x"' <<< "$mb" && ! grep -q 'up-x' <<< "$mb" \
  && pass "非流式响应 model 改回 gpt-x" || fail "非流式响应 model 未改回: $mb"
ms=$(curl -sN --max-time 15 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"gpt-x","stream":true,"messages":[]}')
mc=$(echo "$ms" | grep -c '"model":"gpt-x"')
[ "$mc" -ge 3 ] && ! grep -q 'up-x' <<< "$ms" \
  && pass "流式每块 model 改回 gpt-x（$mc 块）" || fail "流式 model 未改回: chunks=$mc body=$(echo "$ms" | head -c 300)"
um=$(wait_rows "SELECT upstream_model FROM gateway_usage_logs WHERE request_model='gpt-x' ORDER BY id LIMIT 1" up-x)
[ "$um" = "up-x" ] && pass "usage_log.upstream_model 仍记上游名 up-x" || fail "usage_log.upstream_model=$um"

# ══ S59 Azure OpenAI 原生：api-key 头 + /openai/deployments/{部署}/chat/completions?api-version= ══
echo "[S59] Azure OpenAI 端点形状"
seed_reset; export AZURE_DEPLOYMENT=dep-1 AZURE_KEY=sk-azure; fake azure 9959; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,api_version,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-az','azure_openai','http://127.0.0.1:9959','default','gpt-a','{\"gpt-a\":\"dep-1\"}','2024-06-01',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-az'),'sk-azure',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('gpt-a','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
ac=$(curl -s --max-time 15 -o /tmp/netonapi-az.json -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"gpt-a","messages":[]}'); ab=$(cat /tmp/netonapi-az.json)
[ "$ac" = "200" ] && grep -q '"model":"gpt-a"' <<< "$ab" \
  && pass "Azure 形状正确（200，model 改回 gpt-a）" || fail "Azure 请求形状错: HTTP=$ac body=$ab"
unset AZURE_DEPLOYMENT AZURE_KEY

# ══ S60 跨协议上游错误：Anthropic 入口打到 OpenAI 上游的 400（请求本身的问题），错误体按 Anthropic 格式返回 ══
# 用 400 而不是 403：401/402/403 是我们在上游的账号问题，网关换渠道、全部失败回通用 503（S4 / S55 覆盖），不透传上游原话。
echo "[S60] 跨协议错误体改写"
seed_reset; fake err400 9961; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-400','openai_compatible','http://127.0.0.1:9961','default','m-x',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-400'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-x','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
xc=$(curl -s --max-time 15 -o /tmp/netonapi-x.json -w "%{http_code}" -X POST "$U/v1/messages" -H "$AUTH" -H "$CT" -d '{"model":"m-x","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}'); xb=$(cat /tmp/netonapi-x.json)
[ "$xc" = "400" ] && grep -q '"type":"error"' <<< "$xb" && grep -q 'bad parameter' <<< "$xb" \
  && pass "Anthropic 入口收到 Anthropic 形状的 400（含上游原话）" || fail "跨协议错误体: HTTP=$xc body=$xb"
oc=$(curl -s --max-time 15 -o /tmp/netonapi-o.json -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-x","messages":[]}'); ob=$(cat /tmp/netonapi-o.json)
[ "$oc" = "400" ] && [ "$ob" = '{"error": "bad parameter"}' ] \
  && pass "同协议 400 仍原样透传" || fail "同协议透传变了: HTTP=$oc body=$ob"

# ══ S61 渠道连通性探测：按渠道协议打最小请求；不计费、不记日志、不动 Key 失败计数 ══
echo "[S61] 渠道探测"
seed_reset; fake ok 9962; fake err403 9963; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('c-p1','openai_compatible','http://127.0.0.1:9962','default','m-p',1,1,1,30000,90000,'1.0',0,0,0),
   ('c-p2','openai_compatible','http://127.0.0.1:9963','default','m-p',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-p1'),'k',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='c-p2'),'k',1,0,0,0,0);" >/dev/null
p1=$(q "SELECT id FROM gateway_channels WHERE name='c-p1'"); p2=$(q "SELECT id FROM gateway_channels WHERE name='c-p2'")
pb1=$(curl -s --max-time 15 -X POST "$U/admin/gateway/channel/probe/$p1" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{}')
grep -q '"ok":true' <<< "$pb1" && grep -q '"status":200' <<< "$pb1" \
  && pass "健康渠道探测 ok/200" || fail "健康渠道探测: $pb1"
pb2=$(curl -s --max-time 15 -X POST "$U/admin/gateway/channel/probe/$p2" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"model":"m-p"}')
grep -q '"ok":false' <<< "$pb2" && grep -q '"status":403' <<< "$pb2" && grep -q 'forbidden' <<< "$pb2" \
  && pass "403 渠道探测 ok=false 且带上游原话" || fail "403 渠道探测: $pb2"
pf=$(q "SELECT fail_count FROM gateway_channel_keys WHERE channel_id=$p2"); pl=$(q "SELECT COUNT(*) FROM gateway_usage_logs")
[ "$pf" = "0" ] && [ "$pl" = "0" ] && pass "探测不动 Key 失败计数、不写 usage_log" || fail "探测有副作用: fail_count=$pf usage_logs=$pl"

# ══ S62 拉取上游模型清单：用渠道自己的 Key 打 /v1/models，返回去重排序后的 id ══
echo "[S62] 拉取上游模型"
seed_reset; fake ok 9964; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-ls','openai_compatible','http://127.0.0.1:9964','default','',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-ls'),'k-ls',1,0,0,0,0);" >/dev/null
ls_id=$(q "SELECT id FROM gateway_channels WHERE name='c-ls'")
lsb=$(curl -s --max-time 15 -X POST "$U/admin/gateway/channel/models/$ls_id" -H "Authorization: Bearer $GJWT" -H "$CT")
grep -q '"ok":true' <<< "$lsb" && grep -q '"models":\["m-list-a","m-list-b"\]' <<< "$lsb" \
  && pass "上游模型清单 ok 且排序去重" || fail "上游模型清单: $lsb"

# ══ S63 定价批量导入：整批校验、按 model upsert、overwrite=false 跳过已有 ══
echo "[S63] 定价批量导入"
seed_reset
imp1=$(curl -s --max-time 15 -X POST "$U/admin/gateway/price/import" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"items":[{"model":"imp-a","inputPrice":"1","outputPrice":"2"},{"model":"imp-b","inputPrice":"3","outputPrice":"4"},{"model":"imp-a","inputPrice":"9","outputPrice":"9"}]}')
ia=$(q "SELECT input_price||'/'||output_price||'/'||source FROM gateway_model_prices WHERE model='imp-a'"); ic=$(q "SELECT COUNT(*) FROM gateway_model_prices WHERE model LIKE 'imp-%'")
grep -q '"created":2' <<< "$imp1" && [ "$ic" = "2" ] && [ "$ia" = "1/2/import" ] \
  && pass "首次导入 created=2（同批重复 model 只取第一条）" || fail "首次导入: resp=$imp1 rows=$ic imp-a=$ia"
imp2=$(curl -s --max-time 15 -X POST "$U/admin/gateway/price/import" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"overwrite":false,"items":[{"model":"imp-a","inputPrice":"5","outputPrice":"6"},{"model":"imp-c","inputPrice":"7","outputPrice":"8"}]}')
ia2=$(q "SELECT input_price FROM gateway_model_prices WHERE model='imp-a'")
grep -q '"created":1' <<< "$imp2" && grep -q '"skipped":1' <<< "$imp2" && [ "$ia2" = "1" ] \
  && pass "overwrite=false：新增 1、跳过 1、旧价不动" || fail "不覆盖导入: resp=$imp2 imp-a=$ia2"
imp3=$(curl -s --max-time 15 -X POST "$U/admin/gateway/price/import" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"items":[{"model":"imp-d","inputPrice":"1","outputPrice":"2"},{"model":"imp-e","inputPrice":"bad","outputPrice":"2"}]}')
id_rows=$(q "SELECT COUNT(*) FROM gateway_model_prices WHERE model='imp-d'")
grep -q '"errors":\["#2 imp-e' <<< "$imp3" && [ "$id_rows" = "0" ] \
  && pass "有一条不合法则整批不写，错误带行号" || fail "整批校验: resp=$imp3 imp-d rows=$id_rows"

# ══ S64 管理台概览：从用量日志现算的汇总与上面 S1 一样的口径 ══
echo "[S64] 网关概览"
seed_reset; fake ok 9965; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-ov','openai_compatible','http://127.0.0.1:9965','default','m-ov',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-ov'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-ov','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
for _ in 1 2 3; do curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-ov","messages":[]}'; done
ovn=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-ov'" 3)
ovc=$(q "SELECT COALESCE(SUM(charged),0) FROM gateway_usage_logs WHERE request_model='m-ov'")
ov=$(curl -s --max-time 15 "$U/admin/gateway/info/overview?days=7" -H "Authorization: Bearer $GJWT")
ov_req=$(echo "$ov" | python3 -c "import sys,json;d=json.load(sys.stdin)['data'];print(d['today']['requests'])" 2>/dev/null)
ov_model=$(echo "$ov" | python3 -c "import sys,json;d=json.load(sys.stdin)['data'];m=[x for x in d['topModels'] if x['model']=='m-ov'][0];print(m['requests'],m['charged'])" 2>/dev/null)
ov_ch=$(echo "$ov" | python3 -c "import sys,json;d=json.load(sys.stdin)['data'];c=[x for x in d['channels'] if x['name']=='c-ov'][0];print(c['requests'],c['status'])" 2>/dev/null)
[ "$ovn" = "3" ] && [ "$ov_req" = "3" ] && [ "$ov_model" = "3 $ovc" ] && [ "$ov_ch" = "3 1" ] \
  && pass "概览：今日 3 请求、模型 m-ov 3 次/charged=${ovc}、渠道 c-ov 3 次" || fail "概览: logs=$ovn today=$ov_req model='$ov_model' channel='$ov_ch' body=$(echo "$ov" | head -c 300)"

# ══ S65 Responses API：同协议透传、usage 按 input_/output_tokens 计、流式 usage 取自 response.completed、映射反向生效 ══
echo "[S65] /v1/responses"
seed_reset; fake ok 9966; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-rs','openai_compatible','http://127.0.0.1:9966','default','m-rs','{\"m-rs\":\"up-rs\"}',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-rs'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-rs','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
rsc=$(curl -s --max-time 15 -o /tmp/netonapi-rs.json -w "%{http_code}" -X POST "$U/v1/responses" -H "$AUTH" -H "$CT" -d '{"model":"m-rs","input":"hi","max_output_tokens":50}'); rsb=$(cat /tmp/netonapi-rs.json)
[ "$rsc" = "200" ] && grep -q '"object": "response"' <<< "$rsb" && grep -q '"model":"m-rs"' <<< "$rsb" && ! grep -q 'up-rs' <<< "$rsb" \
  && pass "非流式 200、响应 model 改回 m-rs" || fail "非流式: HTTP=$rsc body=$rsb"
rs1=$(wait_rows "SELECT prompt_tokens||'/'||completion_tokens||'/'||charged||'/'||upstream_model FROM gateway_usage_logs WHERE request_model='m-rs' ORDER BY id LIMIT 1" "1000/500/7500/up-rs")
[ "$rs1" = "1000/500/7500/up-rs" ] && pass "usage 按 input_/output_tokens 入账（1000/500 → charged 7500）" || fail "非流式 usage_log: $rs1"
rss=$(curl -sN --max-time 15 -X POST "$U/v1/responses" -H "$AUTH" -H "$CT" -d '{"model":"m-rs","input":"hi","stream":true,"max_output_tokens":50}')
grep -q 'response.completed' <<< "$rss" && [ "$(echo "$rss" | grep -c '"model":"m-rs"')" -ge 2 ] && ! grep -q 'up-rs' <<< "$rss" \
  && pass "流式透传到 response.completed，事件里的 model 改回 m-rs" || fail "流式: $(echo "$rss" | head -c 400)"
rs2=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-rs' AND stream=1 AND prompt_tokens=1000 AND completion_tokens=500 AND charged=7500" 1)
[ "$rs2" = "1" ] && pass "流式 usage 取自 response.completed 并入账" || fail "流式 usage_log 行数=$rs2 $(q "SELECT status,error_code,prompt_tokens,completion_tokens FROM gateway_usage_logs WHERE request_model='m-rs' AND stream=1")"

# ══ S66 图片生成：images 能力 + 按次计价；没声明能力的渠道不参与 ══
echo "[S66] /v1/images/generations"
seed_reset; fake ok 9967; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,capabilities,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('c-img','openai_compatible','http://127.0.0.1:9967','default','m-img','chat,images',1,1,1,30000,90000,'1.0',0,0,0),
   ('c-noimg','openai_compatible','http://127.0.0.1:9967','default','m-img2','chat',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-img'),'k',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='c-noimg'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,source,deleted,created_at,updated_at) VALUES ('m-img','0','0','0','0',20000,'manual',0,0,0),('m-img2','0','0','0','0',20000,'manual',0,0,0);" >/dev/null
imc=$(curl -s --max-time 15 -o /tmp/netonapi-img.json -w "%{http_code}" -X POST "$U/v1/images/generations" -H "$AUTH" -H "$CT" -d '{"model":"m-img","prompt":"a cat","n":1,"size":"1024x1024"}'); imb=$(cat /tmp/netonapi-img.json)
[ "$imc" = "200" ] && grep -q '"url": "http://127.0.0.1/x.png"' <<< "$imb" \
  && pass "图片生成 200 透传" || fail "图片生成: HTTP=$imc body=$imb"
iml=$(wait_rows "SELECT charged||'/'||prompt_tokens||'/'||status FROM gateway_usage_logs WHERE request_model='m-img' LIMIT 1" "20000/0/ok")
[ "$iml" = "20000/0/ok" ] && pass "按次计价入账 20000 μUSD（无 usage 也不算 0）" || fail "图片 usage_log: $iml"
imn=$(curl -s --max-time 15 -o /tmp/netonapi-img2.json -w "%{http_code}" -X POST "$U/v1/images/generations" -H "$AUTH" -H "$CT" -d '{"model":"m-img2","prompt":"a cat"}')
[ "$imn" = "404" ] && grep -q 'model_not_found' /tmp/netonapi-img2.json && pass "没声明 images 能力的渠道不参与 → 404 model_not_found" || fail "能力缺失: HTTP=$imn body=$(cat /tmp/netonapi-img2.json)"

source "$HERE/media-regression.sh"
source "$HERE/provider-regression.sh"
source "$HERE/wan-regression.sh"

# ══ S67 公开接入信息：匿名可读，端点清单齐全 ══
echo "[S67] /app/gateway/public-info"
pic=$(curl -s --max-time 5 -o /tmp/netonapi-pi.json -w "%{http_code}" "$U/app/gateway/public-info"); pib=$(cat /tmp/netonapi-pi.json)
[ "$pic" = "200" ] && grep -q '/v1/chat/completions' <<< "$pib" && grep -q '/v1/images/generations' <<< "$pib" && grep -q '/v1/messages' <<< "$pib" \
  && pass "public-info 匿名 200 且列出各协议端点" || fail "public-info: HTTP=$pic body=$pib"

# ══ S68 用户自助：改 Key 的名称/预算/有效期/模型范围，改不了运营设定的限速与计价组；用量汇总口径与日志一致 ══
echo "[S68] 用户自助 Key 更新与用量汇总"
seed_reset; fake ok 9968; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-st','openai_compatible','http://127.0.0.1:9968','default','m-st',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-st'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-st','2.5','10','0','0',5000,'manual',0,0,0);" >/dev/null
s68tok=$(curl -s --max-time 10 -X POST "$U/app/gateway/token/create" -H "Authorization: Bearer $UJWT" -H "$CT" -d '{"name":"s68"}')
S68ID=$(echo "$s68tok" | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('id',''))" 2>/dev/null)
q "UPDATE gateway_tokens SET rpm_limit=7, group_override='default', group_assigned=1 WHERE id=$S68ID" >/dev/null
s68future=$(( $(date +%s) * 1000 + 86400000 ))
up=$(curl -s --max-time 10 -o /tmp/netonapi-s68.json -w "%{http_code}" -X PUT "$U/app/gateway/token/update" -H "Authorization: Bearer $UJWT" -H "$CT" \
  -d "{\"id\":$S68ID,\"name\":\"s68-renamed\",\"quotaBudget\":5000000,\"expiresAt\":$s68future,\"allowedModels\":\"m-st\",\"allowedIps\":\"\"}")
row=$(q "SELECT name||'/'||quota_budget||'/'||allowed_models||'/'||rpm_limit||'/'||COALESCE(group_override,'<null>') FROM gateway_tokens WHERE id=$S68ID")
[ "$up" = "200" ] && [ "$row" = "s68-renamed/5000000/m-st/7/default" ] \
  && pass "自助更新：名称/预算/模型范围改了，rpm_limit=7 与 group_override 原样" || fail "自助更新: HTTP=$up row=$row body=$(cat /tmp/netonapi-s68.json)"
# 运营指定的分组（group_assigned=1）用户改不了：带别的 group 来 → 400 TOKEN_GROUP_LOCKED，分组不动
lk=$(curl -s --max-time 10 -o /tmp/netonapi-s68.json -w "%{http_code}" -X PUT "$U/app/gateway/token/update" -H "Authorization: Bearer $UJWT" -H "$CT" \
  -d "{\"id\":$S68ID,\"name\":\"s68-renamed\",\"group\":\"vip26\"}")
lkg=$(q "SELECT COALESCE(group_override,'<null>')||'/'||group_assigned FROM gateway_tokens WHERE id=$S68ID")
[ "$lk" = "400" ] && grep -q TOKEN_GROUP_LOCKED /tmp/netonapi-s68.json && [ "$lkg" = "default/1" ] \
  && pass "运营指定的分组用户改不了：HTTP=${lk} TOKEN_GROUP_LOCKED，分组仍是 ${lkg}" \
  || fail "用户改掉了运营指定的分组: HTTP=${lk}(期望400) 分组=${lkg}(期望 default/1) body=$(cat /tmp/netonapi-s68.json)"
inj=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/gateway/token/update" -H "Authorization: Bearer $UJWT" -H "$CT" \
  -d "{\"id\":$S68ID,\"name\":\"x\",\"rpmLimit\":9999}")
rl=$(q "SELECT rpm_limit FROM gateway_tokens WHERE id=$S68ID")
[ "$inj" = "400" ] && [ "$rl" = "7" ] && pass "塞 rpmLimit 被拒（400）且限速不变" || fail "限速注入: HTTP=$inj rpm_limit=$rl"
# 限速只有运营能设：管理端 update-limits 生效，非正数 400 且不改库，app 组没有这条路由
[ -n "$GJWT" ] || GJWT=$(admin_jwt)
lim=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/token/update-limits" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"id\":$S68ID,\"rpmLimit\":11,\"tpmLimit\":null,\"concurrencyLimit\":3}")
limbad=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/token/update-limits" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"id\":$S68ID,\"rpmLimit\":0}")
limapp=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/gateway/token/update-limits" -H "Authorization: Bearer $UJWT" -H "$CT" \
  -d "{\"id\":$S68ID,\"rpmLimit\":99999}")
limrow=$(q "SELECT COALESCE(rpm_limit::text,'-')||'/'||COALESCE(tpm_limit::text,'-')||'/'||COALESCE(concurrency_limit::text,'-') FROM gateway_tokens WHERE id=$S68ID")
[ "$lim" = "200" ] && [ "$limbad" = "400" ] && [ "$limapp" = "404" ] && [ "$limrow" = "11/-/3" ] \
  && pass "限速由运营在后台设：update-limits=${lim} → ${limrow}，非正数=${limbad}，app 组无此路由=${limapp}" \
  || fail "限速设置不对: update-limits=${lim}(期望200) 非正数=${limbad}(期望400) app组=${limapp}(期望404) 库里=${limrow}(期望 11/-/3)"
past=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/gateway/token/update" -H "Authorization: Bearer $UJWT" -H "$CT" \
  -d "{\"id\":$S68ID,\"name\":\"x\",\"expiresAt\":1000}")
[ "$past" = "400" ] && pass "过去的有效期被拒" || fail "过去有效期: HTTP=$past"
for _ in 1 2; do curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-st","messages":[]}'; done
stn=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-st'" 2)
st=$(curl -s --max-time 10 "$U/app/gateway/usage/stats?days=7" -H "Authorization: Bearer $UJWT")
stv=$(echo "$st" | python3 -c "import sys,json;d=json.load(sys.stdin)['data'];m=[x for x in d['byModel'] if x['model']=='m-st'][0];print(d['today']['requests'],m['requests'],m['charged'],d['byToken'][0]['requests'])" 2>/dev/null)
[ "$stn" = "2" ] && [ "$stv" = "2 2 15000 2" ] && pass "用量汇总：今日 2 次、模型 m-st 2 次/15000、按 Key 2 次" || fail "用量汇总: logs=$stn stats='$stv' body=$(echo "$st" | head -c 300)"
# 用户自己的调用日志：有扣费，但不能带出内部成本价、渠道与上游实际模型（那些只给运营看）
lgp=$(curl -s --max-time 10 "$U/app/gateway/usage/log/page?pageNo=1&pageSize=5" -H "Authorization: Bearer $UJWT")
lgv=$(echo "$lgp" | python3 -c "import sys,json;l=json.load(sys.stdin)['data']['list'][0];print('charged' in l, sorted(k for k in ('cost','channelId','upstreamModel','groupSource') if k in l))" 2>/dev/null)
[ "$lgv" = "True []" ] && pass "用户调用日志带扣费、不暴露成本价 / 渠道 / 上游模型" || fail "用户日志字段: '$lgv' body=$(echo "$lgp" | head -c 300)"

# ══ S69 控制台自助注册：用户名密码模式必须开着（NetonAPI 在 Main.kt 绑定了 MemberAuthPolicy）══
echo "[S69] 用户名密码注册"
rg=$(curl -s --max-time 30 -o /tmp/netonapi-reg.json -w "%{http_code}" -X POST "$U/app/auth/register" -H "$CT" \
  -d '{"device":{"deviceId":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","platform":"web"},"mode":"USERNAME_PASSWORD","username":"s69user","password":"s69pass123","nickname":"s69"}'); rgb=$(cat /tmp/netonapi-reg.json)
lg=$(curl -s --max-time 30 -o /tmp/netonapi-lg.json -w "%{http_code}" -X POST "$U/app/auth/login-username" -H "$CT" -d '{"device":{"deviceId":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","platform":"web"},"username":"s69user","password":"s69pass123"}')
[ "$rg" = "200" ] && grep -q '"code":0' <<< "$rgb" && [ "$lg" = "200" ] && grep -q 'accessToken' /tmp/netonapi-lg.json \
  && pass "用户名注册 200 且能用该账号登录" || fail "注册: HTTP=$rg body=$rgb 登录 HTTP=$lg body=$(head -c 200 /tmp/netonapi-lg.json)"

# ══ S70 跨协议保真：Anthropic 入口（Claude Code 形状）打 OpenAI 上游的工具调用、thinking、缓存用量、多轮回填 ══
echo "[S70] Anthropic 入口 ↔ OpenAI 上游：工具调用与 thinking"
q "UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null
seed_reset; fake tools 9970; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-tools','openai_compatible','http://127.0.0.1:9970','default','m-tl',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-tools'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-tl','2.5','10','0.25','0',5000,'manual',0,0,0);" >/dev/null
REQ1='{"model":"m-tl","max_tokens":100,"system":[{"type":"text","text":"be terse","cache_control":{"type":"ephemeral"}}],"thinking":{"type":"enabled","budget_tokens":2000},"tools":[{"name":"read_file","description":"read","input_schema":{"type":"object","properties":{"path":{"type":"string"}}}},{"type":"web_search_20250305","name":"web_search"}],"messages":[{"role":"user","content":"read a.txt"}]}'
a1=$(curl -s --max-time 15 -X POST "$U/v1/messages" -H "x-api-key: $TOKEN_PLAINTEXT" -H "anthropic-version: 2023-06-01" -H "$CT" -d "$REQ1")
a1v=$(echo "$a1" | python3 -c "
import sys,json;d=json.load(sys.stdin);b=d['content']
print(d['stop_reason'], b[0]['type'], b[1]['type'], b[1]['name'], b[1]['input']['path'], b[1]['id'], d['usage']['input_tokens'], d['usage']['cache_read_input_tokens'])" 2>/dev/null)
[ "$a1v" = "tool_use thinking tool_use read_file a.txt call_1 60 40" ] && pass "非流式：thinking 块 + tool_use 块、stop_reason=tool_use、缓存用量拆分（60 + 40）" || fail "非流式跨协议: '$a1v' body=$(echo "$a1" | head -c 300)"
REQ2='{"model":"m-tl","max_tokens":100,"tools":[{"name":"read_file","input_schema":{"type":"object"}}],"messages":[{"role":"user","content":"read a.txt"},{"role":"assistant","content":[{"type":"thinking","thinking":"need tool","signature":""},{"type":"tool_use","id":"call_1","name":"read_file","input":{"path":"a.txt"}}]},{"role":"user","content":[{"type":"text","text":"here"},{"type":"tool_result","tool_use_id":"call_1","content":[{"type":"text","text":"FILE-BODY"}]}]}]}'
a2=$(curl -s --max-time 15 -X POST "$U/v1/messages" -H "x-api-key: $TOKEN_PLAINTEXT" -H "$CT" -d "$REQ2")
grep -q 'FILE-BODY' <<< "$a2" && grep -q '"stop_reason":"end_turn"' <<< "$a2" \
  && pass "第二轮：tool_result 回填成 OpenAI tool 消息并排在文本前，上游读到了结果" || fail "第二轮回填: $(echo "$a2" | head -c 300)"
a3=$(curl -sN --max-time 15 -X POST "$U/v1/messages" -H "x-api-key: $TOKEN_PLAINTEXT" -H "$CT" -d "$(echo "$REQ1" | sed 's/"max_tokens":100/"max_tokens":100,"stream":true/')")
a3ev=$(echo "$a3" | grep -oE "^event: [a-z_]+" | sed 's/event: //' | tr '\n' ' ')
[ "$a3ev" = "message_start content_block_start content_block_delta content_block_delta content_block_delta content_block_stop content_block_start content_block_delta content_block_delta content_block_stop message_delta message_stop " ] \
  && grep -q '"thinking_delta"' <<< "$a3" && grep -q '"partial_json"' <<< "$a3" && grep -q '"stop_reason":"tool_use"' <<< "$a3" && grep -q '"cache_read_input_tokens":40' <<< "$a3" \
  && pass "流式：thinking 块 → tool_use 块顺序正确、块先关后开、message_delta 带缓存用量" || fail "流式事件序列: '$a3ev' $(echo "$a3" | head -c 400)"
tl=$(wait_rows "SELECT prompt_tokens||'/'||cache_read_tokens||'/'||completion_tokens FROM gateway_usage_logs WHERE request_model='m-tl' ORDER BY id LIMIT 1" "100/40/20")
[ "$tl" = "100/40/20" ] && pass "计费仍按上游原生 usage（100 prompt 含 40 缓存）" || fail "跨协议计费: $tl"

# ══ S71 重排序端点：rerank 能力 + usage 只有 total_tokens 时按输入计 ══
echo "[S71] /v1/rerank"
seed_reset; fake rerank 9933; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,capabilities,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-rr','openai_compatible','http://127.0.0.1:9933','default','m-rr','chat,rerank',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-rr'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-rr','1','0','0','0',1,'manual',0,0,0);" >/dev/null
rrc=$(curl -s --max-time 15 -o /tmp/netonapi-rr.json -w "%{http_code}" -X POST "$U/v1/rerank" -H "$AUTH" -H "$CT" -d '{"model":"m-rr","query":"q","documents":["a","b","c"]}')
[ "$rrc" = "200" ] && grep -q '"relevance_score"' /tmp/netonapi-rr.json && pass "rerank 200 透传" || fail "rerank: HTTP=$rrc $(head -c 200 /tmp/netonapi-rr.json)"
rrl=$(wait_rows "SELECT prompt_tokens||'/'||completion_tokens||'/'||status FROM gateway_usage_logs WHERE request_model='m-rr' LIMIT 1" "77/0/ok")
[ "$rrl" = "77/0/ok" ] && pass "total_tokens=77 计为输入、状态 ok" || fail "rerank usage_log: $rrl"

# ══ S72 价源同步 + 指标 + 渠道测速落库 ══
echo "[S72] 价源检查 / metrics / 测速"
seed_reset; fake ok 9934; sleep 1
# 旧的同步变量已删除：设着就拒绝启动（应用先停，免得第二个实例因端口占用退出而让断言失去意义）
stop_app
( cd "$WORK" && env NETONAPI_PRICE_SYNC_URL=http://127.0.0.1:9934/prices.json "$APP" > /tmp/netonapi-legacy-sync.log 2>&1 ) & lp=$!
for _ in $(seq 1 40); do kill -0 $lp 2>/dev/null || break; sleep 0.5; done
if kill -0 $lp 2>/dev/null; then pkill -P $lp 2>/dev/null; kill $lp 2>/dev/null; wait $lp 2>/dev/null; lrc=running; else wait $lp; lrc=$?; fi
[ "$lrc" != "0" ] && [ "$lrc" != "running" ] && grep -q 'NETONAPI_PRICE_SYNC_URL removed' /tmp/netonapi-legacy-sync.log \
  && pass "设了已删除的 NETONAPI_PRICE_SYNC_URL → 拒绝启动并提示改用后台价源配置" || fail "旧同步变量: 退出=${lrc} $(tail -c 200 /tmp/netonapi-legacy-sync.log)"
rm -f /tmp/netonapi-legacy-sync.log
q "INSERT INTO system_settings (category,setting_key,value,name,created_at,updated_at) VALUES
     ('gateway','gateway.pricing.source_format','netonapi','官方价价源格式',0,0),
     ('gateway','gateway.pricing.source_url','http://127.0.0.1:9934/prices.json','官方价价源地址',0,0)
   ON CONFLICT (setting_key) DO UPDATE SET value=EXCLUDED.value;
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('sync-a','1','2','0','0',4096,'manual',0,0,0);" >/dev/null
boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000 NETONAPI_METRICS_TOKEN=mt
sy=$(curl -s --max-time 15 -X POST "$U/admin/gateway/price/sync" -H "Authorization: Bearer $GJWT" -H "$CT")
sya=$(q "SELECT input_price||'/'||output_price||'/'||source FROM gateway_model_prices WHERE model='sync-a'")
syr=$(q "SELECT changed||'/'||COALESCE(error,'') FROM gateway_price_sync_runs ORDER BY id DESC LIMIT 1")
grep -q '"status":"CHANGED"' <<< "$sy" && [ "$sya" = "1/2/manual" ] && [ "$syr" = "1/" ] \
  && pass "价源检查只记差异、不改价：sync-a 价源 1.5/6 与库里 1/2 不同 → 检查记录 changed=1，价格表仍是 ${sya}" \
  || fail "价源检查: 结果=$(echo "$sy" | head -c 200) 价格=${sya}(期望1/2/manual) 记录=${syr}(期望1/)"
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-pr','openai_compatible','http://127.0.0.1:9934','default','m-pr2',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-pr'),'k',1,0,0,0,0);" >/dev/null
prid=$(q "SELECT id FROM gateway_channels WHERE name='c-pr'")
curl -s --max-time 15 -o /dev/null -X POST "$U/admin/gateway/channel/probe/$prid" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{}'
prow=$(q "SELECT last_probe_ok||'/'||(last_probe_ms IS NOT NULL)||'/'||(last_probe_at > 0) FROM gateway_channels WHERE id=$prid")
[ "$prow" = "1/true/true" ] && pass "探测结果落到渠道行（ok/ms/at）" || fail "测速落库: $prow"
m401=$(curl -s --max-time 5 -o /dev/null -w "%{http_code}" "$U/metrics")
mb=$(curl -s --max-time 5 "$U/metrics" -H "Authorization: Bearer mt")
[ "$m401" = "401" ] && grep -q '^netonapi_channel_probe_ok{channel="c-pr"' <<< "$mb" && grep -q '^netonapi_settlements_manual_review ' <<< "$mb" \
  && pass "/metrics 带 token 才可读，含渠道测速与结算指标" || fail "metrics: noauth=$m401 body=$(echo "$mb" | head -c 300)"
grep -q '^netonapi_price_pending_changes 1$' <<< "$mb" && pass "/metrics 给出待确认的官方价变动数（1）" || fail "价源待确认指标: $(echo "$mb" | grep price_pending)"
q "DELETE FROM system_settings WHERE setting_key LIKE 'gateway.pricing.source_%';" >/dev/null

# ══ S73 真实 Claude Code CLI（装了才跑）：完整两轮工具调用经网关打 OpenAI 上游 ══
if command -v claude >/dev/null 2>&1; then
echo "[S73] Claude Code CLI"
seed_reset; fake tools 9935; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-cc','openai_compatible','http://127.0.0.1:9935','default','m-cc',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-cc'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-cc','2.5','10','0.25','0',8192,'manual',0,0,0);" >/dev/null
mkdir -p "$WORK/claude-home" "$WORK/claude-fixture"
printf 'mock\n' > "$WORK/claude-fixture/a.txt"
ccout=$(cd "$WORK/claude-fixture" && env -i PATH="$PATH" HOME="$WORK/claude-home" CLAUDE_CONFIG_DIR="$WORK/claude-home" ANTHROPIC_BASE_URL="$U" ANTHROPIC_API_KEY="$TOKEN_PLAINTEXT" CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_TELEMETRY=1 timeout 120 claude -p "read a.txt" --model m-cc --max-turns 3 --output-format json < /dev/null 2>"$LOGS/s73.stderr")
ccv=$(echo "$ccout" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('num_turns'),d.get('stop_reason'),d.get('is_error'),d.get('result'))" 2>/dev/null)
[ "$ccv" = "2 end_turn False done" ] && pass "Claude Code 两轮（tool_use → tool_result → 文本）经网关跑通" || fail "Claude Code: '$ccv' $(echo "$ccout" | head -c 300)"
ccn=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-cc' AND status='ok'" 2)
[ "$ccn" = "2" ] && pass "两轮都计费成功" || fail "Claude Code 计费行数=$ccn"
else
echo "[S73] Claude Code CLI 未安装，跳过"
fi

# ══ S74 AWS Bedrock：SigV4 签名由假上游用同一对 AK/SK 重算校验；非流式 + event-stream 流式；OpenAI 入口跨协议也通 ══
echo "[S74] Bedrock"
seed_reset; fake bedrock 9936; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-br','bedrock','http://127.0.0.1:9936','default','claude-br','{\"claude-br\":\"anthropic.claude-3-5-sonnet-20241022-v2:0\"}',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-br'),'AKIAFAKE:fakesecret',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('claude-br','3','15','0','0',4096,'manual',0,0,0);" >/dev/null
# 假上游的 region 来自主机名；本机是 127.0.0.1，所以给渠道一个可推 region 的 Base URL 做不到 —— 走厂商参数
q "UPDATE gateway_channels SET provider_config='{\"region\":\"us-east-1\"}' WHERE name='c-br'" >/dev/null
brc=$(curl -s --max-time 15 -o /tmp/netonapi-br.json -w "%{http_code}" -X POST "$U/v1/messages" -H "x-api-key: $TOKEN_PLAINTEXT" -H "$CT" -d '{"model":"claude-br","max_tokens":50,"messages":[{"role":"user","content":"hi"}]}')
[ "$brc" = "200" ] && grep -q '"from bedrock"' /tmp/netonapi-br.json && pass "Bedrock 非流式：SigV4 通过校验、body 形状正确" || fail "Bedrock 非流式: HTTP=$brc $(head -c 400 /tmp/netonapi-br.json)"
brs=$(curl -sN --max-time 15 -X POST "$U/v1/messages" -H "x-api-key: $TOKEN_PLAINTEXT" -H "$CT" -d '{"model":"claude-br","max_tokens":50,"stream":true,"messages":[{"role":"user","content":"hi"}]}')
brev=$(echo "$brs" | grep -oE "^event: [a-z_]+" | sed 's/event: //' | tr '\n' ' ')
[ "$brev" = "message_start content_block_start content_block_delta content_block_delta content_block_stop message_delta message_stop " ] && grep -q 'bedrock' <<< "$brs" \
  && pass "Bedrock 流式：event-stream 二进制帧还原成 Anthropic SSE（跨包切帧）" || fail "Bedrock 流式: '$brev' $(echo "$brs" | head -c 300)"
bro=$(curl -s --max-time 15 -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"claude-br","messages":[{"role":"user","content":"hi"}]}')
grep -q '"content":"from bedrock"' <<< "$bro" && pass "OpenAI 入口 → Bedrock 跨协议" || fail "OpenAI→Bedrock: $(echo "$bro" | head -c 300)"
brl=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='claude-br' AND status='ok' AND prompt_tokens=11 AND completion_tokens=4" 3)
[ "$brl" = "3" ] && pass "三次都按 Anthropic usage 计费（11/4）" || fail "Bedrock 计费行=$brl"

# ══ S75 Vertex AI：Bearer 直用、project/location 走厂商参数；Anthropic 与 Gemini 两个发布者 ══
echo "[S75] Vertex AI"
seed_reset; fake vertex 9937; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,provider_config,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
   ('c-va','vertex_anthropic','http://127.0.0.1:9937','default','claude-va','{\"claude-va\":\"claude-sonnet-4@20250514\"}','{\"project\":\"proj-x\",\"location\":\"us-east5\"}',1,1,1,30000,90000,'1.0',0,0,0),
   ('c-vg','vertex_gemini','http://127.0.0.1:9937','default','gemini-vg','{\"gemini-vg\":\"gemini-2.5-pro\"}','{\"project\":\"proj-x\",\"location\":\"us-east5\"}',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-va'),'vtx-token',1,0,0,0,0),((SELECT id FROM gateway_channels WHERE name='c-vg'),'vtx-token',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('claude-va','3','15','0','0',4096,'manual',0,0,0),('gemini-vg','1','5','0','0',4096,'manual',0,0,0);" >/dev/null
vac=$(curl -s --max-time 15 -o /tmp/netonapi-va.json -w "%{http_code}" -X POST "$U/v1/messages" -H "x-api-key: $TOKEN_PLAINTEXT" -H "$CT" -d '{"model":"claude-va","max_tokens":50,"messages":[{"role":"user","content":"hi"}]}')
[ "$vac" = "200" ] && grep -q '"from vertex"' /tmp/netonapi-va.json && pass "Vertex Anthropic：Bearer + rawPredict 路径 + anthropic_version" || fail "Vertex Anthropic: HTTP=$vac $(head -c 300 /tmp/netonapi-va.json)"
vgc=$(curl -s --max-time 15 -o /tmp/netonapi-vg.json -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"gemini-vg","messages":[{"role":"user","content":"hi"}]}')
[ "$vgc" = "200" ] && grep -q '"from vertex gemini"' /tmp/netonapi-vg.json && pass "Vertex Gemini：OpenAI 入口跨协议到 generateContent" || fail "Vertex Gemini: HTTP=$vgc $(head -c 300 /tmp/netonapi-vg.json)"

# ══ S76 音频：TTS 二进制原样回 + 按输入字符计费；转写 multipart 原样透传、model 字段改写、text 响应类型保真 ══
echo "[S76] /v1/audio/*"
seed_reset; fake audio 9938; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,capabilities,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c-au','openai_compatible','http://127.0.0.1:9938','default','tts-1,stt-1','{\"stt-1\":\"whisper-up\"}','chat,audio',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-au'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,source,deleted,created_at,updated_at) VALUES ('tts-1','15','0','0','0',NULL,'manual',0,0,0),('stt-1','0','0','0','0',6000,'manual',0,0,0);" >/dev/null
spc=$(curl -s --max-time 15 -o /tmp/netonapi-tts.bin -w "%{http_code} %{content_type}" -X POST "$U/v1/audio/speech" -H "$AUTH" -H "$CT" -d '{"model":"tts-1","input":"hello world","voice":"alloy"}')
spsz=$(wc -c < /tmp/netonapi-tts.bin | tr -d ' '); sphead=$(head -c 8 /tmp/netonapi-tts.bin)
[ "$spc" = "200 audio/mpeg" ] && [ "$sphead" = "ID3AUDIO" ] && [ "$spsz" = "1043" ] \
  && pass "TTS：二进制 1043 字节与 audio/mpeg 原样回（不经文本解码）" || fail "TTS: $spc size=$spsz head=$sphead"
spl=$(wait_rows "SELECT prompt_tokens||'/'||completion_tokens||'/'||charged||'/'||status FROM gateway_usage_logs WHERE request_model='tts-1' LIMIT 1" "11/0/165/ok")
[ "$spl" = "11/0/165/ok" ] && pass "TTS 按 11 个输入字符计费（15 USD/百万字符 → 165 μUSD）、状态 ok" || fail "TTS usage_log: $spl"
head -c 3000 /dev/urandom > /tmp/netonapi-in.wav
trc=$(curl -s --max-time 15 -o /tmp/netonapi-tr.json -w "%{http_code}" -X POST "$U/v1/audio/transcriptions" -H "$AUTH" -F model=stt-1 -F language=zh -F file=@/tmp/netonapi-in.wav)
[ "$trc" = "200" ] && grep -q '"transcript of netonapi-in.wav (3000 bytes)"' /tmp/netonapi-tr.json && grep -q '"model": "whisper-up"' /tmp/netonapi-tr.json && grep -q '"language": "zh"' /tmp/netonapi-tr.json \
  && pass "转写：文件字节完整到达、model 改写成 whisper-up、其它字段不动" || fail "转写: HTTP=$trc $(head -c 300 /tmp/netonapi-tr.json)"
trt=$(curl -s --max-time 15 -w " %{content_type}" -X POST "$U/v1/audio/translations" -H "$AUTH" -F model=stt-1 -F response_format=text -F file=@/tmp/netonapi-in.wav)
[ "$trt" = "transcript of netonapi-in.wav text/plain; charset=utf-8" ] && pass "response_format=text 时按上游的 text/plain 回" || fail "text 响应: '$trt'"
trl=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='stt-1' AND charged=6000 AND status='ok'" 2)
[ "$trl" = "2" ] && pass "两次转写都按次计 6000 μUSD 且 ok" || fail "转写计费行=$trl"
nomp=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/v1/audio/transcriptions" -H "$AUTH" -H "$CT" -d '{"model":"stt-1"}')
[ "$nomp" = "400" ] && pass "非 multipart 请求 400" || fail "非 multipart: HTTP=$nomp"

# ══ S77 邮件通道：自定义 HTTP 厂商发信；绑定邮箱 → 邮箱找回密码 → 新密码登录；未知邮箱不发也不报错 ══
echo "[S77] 邮件通道与邮箱找回密码"
# S77/S78 验的是真实投递（厂商 HTTP 与 SMTP 握手），而 harness 全局开着验证码模拟通道（只存不发，
# 短信与邮件一视同仁）。这两段临时以环境变量关掉模拟重启网关，S78 之后按 S72 的环境恢复。
S72_ENV=(NETONAPI_PAY_NOTIFY_BASE=https://pay.netonapi.test NETONAPI_QUOTA_PER_PRICE_UNIT=1000 NETONAPI_METRICS_TOKEN=mt)
stop_app; boot_app "${S72_ENV[@]}" NETON_SECURITY__VERIFICATION__SIMULATE=false
fake mail 9939; sleep 1
q "DELETE FROM system_message_channels WHERE type='email'" >/dev/null 2>&1
mac=$(curl -s --max-time 10 -o /tmp/netonapi-mac.json -w "%{http_code}" -X POST "$U/admin/system/mail-account/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"mail":"noreply@netonapi.test","fromName":"NetonAPI","vendor":"http","apiKey":"mail-key","endpoint":"http://127.0.0.1:9939/send","status":1}')
[ "$mac" = "200" ] && pass "邮箱账号（vendor=http）创建成功，SMTP 字段不再必填" || fail "邮箱账号创建: HTTP=$mac $(head -c 200 /tmp/netonapi-mac.json)"
rg=$(curl -s --max-time 30 -X POST "$U/app/auth/register" -H "$CT" -d '{"device":{"deviceId":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","platform":"web"},"mode":"USERNAME_PASSWORD","username":"s77user","password":"s77pass123","nickname":"s77"}')
S77T=$(echo "$rg" | python3 -c "import sys,json;print(json.load(sys.stdin)['data']['accessToken'])" 2>/dev/null)
sc=$(curl -s --max-time 10 -o /tmp/netonapi-sec.json -w "%{http_code}" -X POST "$U/app/member/user/send-email-code" -H "Authorization: Bearer $S77T" -H "$CT" -d '{"email":"S77@Example.com","scene":"bind_email"}')
lm=$(curl -s --max-time 5 "http://127.0.0.1:9939/last-mail")
code=$(echo "$lm" | python3 -c "import sys,json,re;d=json.load(sys.stdin);print(re.search(r'\\d{6}', d['body']['text']).group(0))" 2>/dev/null)
lmv=$(echo "$lm" | python3 -c "import sys,json;d=json.load(sys.stdin);b=d['body'];print(d['auth'],d['path'],b['from'],b['to'][0],b['subject'])" 2>/dev/null)
[ "$sc" = "200" ] && [ -n "$code" ] && [ "$lmv" = "Bearer mail-key /send noreply@netonapi.test s77@example.com 验证码" ] \
  && pass "发码：厂商收到 Bearer 鉴权、发件人、小写归一的收件人与主题，正文含 6 位码" || fail "发码: HTTP=$sc code='$code' mail='$lmv' $(echo "$lm" | head -c 200)"
bd=$(curl -s --max-time 10 -o /tmp/netonapi-bd.json -w "%{http_code}" -X PUT "$U/app/member/user/bind-email" -H "Authorization: Bearer $S77T" -H "$CT" -d "{\"email\":\"s77@example.com\",\"code\":\"$code\"}")
em=$(q "SELECT email FROM account_users WHERE username='s77user'")
[ "$bd" = "200" ] && [ "$em" = "s77@example.com" ] && pass "绑定邮箱落库" || fail "绑定邮箱: HTTP=$bd email=$em $(head -c 200 /tmp/netonapi-bd.json)"
wrong=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/member/user/bind-email" -H "Authorization: Bearer $S77T" -H "$CT" -d "{\"email\":\"s77@example.com\",\"code\":\"$code\"}")
[ "$wrong" = "400" ] && pass "验证码一次性：重放被拒" || fail "验证码重放: HTTP=$wrong"
curl -s --max-time 5 -X POST "http://127.0.0.1:9939/reset" -H "$CT" -d '{}' >/dev/null
unk=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/app/auth/send-email-code" -H "$CT" -d '{"email":"nobody@example.com","scene":"reset_password"}')
lm2=$(curl -s --max-time 5 "http://127.0.0.1:9939/last-mail" | python3 -c "import sys,json;print(json.load(sys.stdin).get('body',{}).get('to',[''])[0])" 2>/dev/null)
[ "$unk" = "200" ] && [ "$lm2" != "nobody@example.com" ] && pass "未绑定的邮箱：返回 200 但不发信（不泄露账号存在）" || fail "未知邮箱: HTTP=$unk lastTo=$lm2"
# 同一收件人 60 秒内只能发一次码（VerificationCodeService 的重发冷却，跨用途）。上面刚给这个邮箱发过
# 绑定码，这里与路由限流同样处理：先清冷却位再发。
rkdel "*vc:cooldown:*"
curl -s --max-time 10 -o /dev/null -X POST "$U/app/auth/send-email-code" -H "$CT" -d '{"email":"s77@example.com","scene":"reset_password"}'
code2=$(curl -s --max-time 5 "http://127.0.0.1:9939/last-mail" | python3 -c "import sys,json,re;d=json.load(sys.stdin);print(re.search(r'\\d{6}', d['body']['text']).group(0))" 2>/dev/null)
rp=$(curl -s --max-time 10 -o /tmp/netonapi-rp.json -w "%{http_code}" -X PUT "$U/app/auth/reset-password-by-email" -H "$CT" -d "{\"email\":\"s77@example.com\",\"code\":\"$code2\",\"newPassword\":\"newpass12345\"}")
lg=$(curl -s --max-time 30 -o /dev/null -w "%{http_code}" -X POST "$U/app/auth/login-username" -H "$CT" -d '{"device":{"deviceId":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","platform":"web"},"username":"s77user","password":"newpass12345"}')
old=$(curl -s --max-time 30 -o /dev/null -w "%{http_code}" -X POST "$U/app/auth/login-username" -H "$CT" -d '{"device":{"deviceId":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","platform":"web"},"username":"s77user","password":"s77pass123"}')
[ "$rp" = "200" ] && [ "$lg" = "200" ] && [ "$old" != "200" ] && pass "邮箱找回密码：新密码能登、旧密码失效" || fail "找回密码: reset=$rp newLogin=$lg oldLogin=$old $(head -c 200 /tmp/netonapi-rp.json)"
# 重置密码作废该账号的全部会话（spec identity-realm）：旧令牌必须 401；S78 继续用这个账号，按新密码重新登录。
stale77=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/app/member/user/get" -H "Authorization: Bearer $S77T")
S77T=$(curl -s --max-time 30 -X POST "$U/app/auth/login-username" -H "$CT" -d '{"device":{"deviceId":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","platform":"web"},"username":"s77user","password":"newpass12345"}' | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('accessToken',''))" 2>/dev/null)
[ "$stale77" = "401" ] && [ -n "$S77T" ] && pass "重置密码后旧令牌失效" || fail "重置密码后会话: 旧令牌=${stale77}(期望401) 新令牌=${S77T:-无}"
ml=$(q "SELECT COUNT(*) FROM system_message_logs WHERE receiver='s77@example.com' AND send_status=0")
[ "$ml" = "2" ] && pass "两封验证码邮件都进了邮件日志" || fail "邮件日志行=$ml"

# ══ S78 SMTP 发信：假 SMTP 服务器走完整握手；AUTH LOGIN、MIME 头、RFC 2047 主题、base64 正文、验证码可用 ══
echo "[S78] SMTP 发信"
rm -f /tmp/netonapi-smtp.json
PORT=2526 DUMP=/tmp/netonapi-smtp.json python3 "$HERE/smtp_fake.py" >/dev/null 2>&1 & PIDS+=($!)
# 等端口真的在听再往下走：固定 sleep 1 偶尔不够（Python 启动慢的机器上后端连过去被拒，整段 S78 连带失败）
for _ in $(seq 1 40); do nc -z 127.0.0.1 2526 2>/dev/null && break; sleep 0.25; done
q "DELETE FROM system_message_channels WHERE type='email'" >/dev/null 2>&1
smc=$(curl -s --max-time 10 -o /tmp/netonapi-smc.json -w "%{http_code}" -X POST "$U/admin/system/mail-account/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"mail":"robot@netonapi.test","fromName":"NetonAPI 通知","vendor":"smtp","host":"127.0.0.1","port":2526,"username":"robot@netonapi.test","password":"smtp-pw","sslEnable":false,"starttlsEnable":false,"status":1}')
[ "$smc" = "200" ] && pass "SMTP 邮箱账号创建" || fail "SMTP 账号: HTTP=$smc $(head -c 200 /tmp/netonapi-smc.json)"
sc8=$(curl -s --max-time 30 -o /tmp/netonapi-sec8.json -w "%{http_code}" -X POST "$U/app/member/user/send-email-code" -H "Authorization: Bearer $S77T" -H "$CT" -d '{"email":"s78@example.com","scene":"bind_email"}')
smv=$(python3 -c "
import json;d=json.load(open('/tmp/netonapi-smtp.json'))
print(d['user'],d['password'],d['from'],d['rcpts'][0],d['subject'],d['content_type'],d['has_date'],d['has_message_id'],'NetonAPI' in d['from_header'])" 2>/dev/null)
code8=$(python3 -c "import json,re;print(re.search(r'\\d{6}', json.load(open('/tmp/netonapi-smtp.json'))['body']).group(0))" 2>/dev/null)
[ "$sc8" = "200" ] && [ "$smv" = "robot@netonapi.test smtp-pw robot@netonapi.test s78@example.com 验证码 text/plain True True True" ] && [ -n "$code8" ] \
  && pass "SMTP：AUTH LOGIN 凭据、信封、RFC 2047 中文主题与发件人名、Date/Message-ID、base64 正文含验证码" || fail "SMTP 发信: HTTP=$sc8 parsed='$smv' code='$code8' $(head -c 300 /tmp/netonapi-sec8.json)"
bd8=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/member/user/bind-email" -H "Authorization: Bearer $S77T" -H "$CT" -d "{\"email\":\"s78@example.com\",\"code\":\"$code8\"}")
em8=$(q "SELECT email FROM account_users WHERE username='s77user'")
[ "$bd8" = "200" ] && [ "$em8" = "s78@example.com" ] && pass "SMTP 发出的验证码可用于绑定" || fail "SMTP 码绑定: HTTP=$bd8 email=$em8"

# ══ S88 定价体检：VIP 折扣把毛利压穿时查得出来；单模型加价率能修；改官方价不冲掉售价设置；
#    同步不把写死的售价变成亏本价；渠道映射到便宜模型时成本按上游模型算 ══
echo "[S88] 定价体检"
seed_reset; fake ok 9996
q "DELETE FROM gateway_groups WHERE code='vip88';
   INSERT INTO gateway_groups (code,name,ratio,description,deleted,created_at,updated_at) VALUES ('vip88','VIP 88','0.8',NULL,0,0,0);
   INSERT INTO system_settings (category,setting_key,value,name,created_at,updated_at) VALUES ('gateway','gateway.pricing.markup','1.2','全站加价率',0,0)
     ON CONFLICT (setting_key) DO UPDATE SET value='1.2';
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES
     ('m-pc','2','10','0','0',5000,'manual',0,0,0),('m-map','10','10','0','0',5000,'manual',0,0,0),('m-cheap','1','1','0','0',5000,'manual',0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
     ('c-pc','openai_compatible','http://127.0.0.1:9996','default,vip88','m-pc,m-map','{\"m-map\":\"m-cheap\"}',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-pc'),'k',1,0,0,0,0);" >/dev/null
# 加价率是后台配置（带 10 秒缓存），重启让它立即生效
stop_app; boot_app "${S72_ENV[@]}"
[ -n "$GJWT" ] || GJWT=$(admin_jwt)
chk88() { curl -s --max-time 15 "$U/admin/gateway/price/check" -H "Authorization: Bearer $GJWT" | python3 -c "
import sys,json
d=json.load(sys.stdin).get('data') or {}
r=next((x for x in d.get('rows',[]) if x['model']==sys.argv[1]),{})
w=r.get('worst') or {}
print(d.get('markup'), r.get('status'), r.get('mode'), w.get('groupCode'), w.get('costModel'), r.get('saleInput'))" "$1" 2>/dev/null; }
c1=$(chk88 m-pc)
# 售价 2×1.2=2.4，VIP 0.8 倍 → 实收 1.92 < 成本 2：亏本，最坏组合是 vip88
[ "$c1" = "1.2 LOSS FOLLOW vip88 m-pc 2.4" ] \
  && pass "体检查出 VIP 折扣造成的亏本（售价 2.4 × 0.8 = 1.92 < 成本 2，最坏组合 vip88）" || fail "体检亏本: '$c1'（期望 '1.2 LOSS FOLLOW vip88 m-pc 2.4'）"
PID88=$(q "SELECT id FROM gateway_model_prices WHERE model='m-pc'")
upd88() { curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/price/update" -H "Authorization: Bearer $GJWT" -H "$CT" -d "$1"; }
u1=$(upd88 "{\"id\":$PID88,\"model\":\"m-pc\",\"inputPrice\":\"2\",\"outputPrice\":\"10\",\"defaultMaxOutputTokens\":5000,\"saleOverride\":\"{\\\"markup\\\":\\\"1.3\\\"}\"}")
c2=$(chk88 m-pc)
[ "$u1" = "200" ] && [ "$c2" = "1.2 OK MODEL_MARKUP vip88 m-pc 2.6" ] \
  && pass "本模型加价率 1.3 → VIP 实收 2.08 ≥ 成本 2，体检转正常" || fail "单模型加价率: HTTP=$u1 体检='$c2'（期望 '1.2 OK MODEL_MARKUP vip88 m-pc 2.6'）"
# 只改官方价（请求不带 saleOverride）：售价设置要保留
u2=$(upd88 "{\"id\":$PID88,\"model\":\"m-pc\",\"inputPrice\":\"1.9\",\"outputPrice\":\"10\",\"defaultMaxOutputTokens\":5000}")
so88=$(q "SELECT sale_override FROM gateway_model_prices WHERE id=$PID88")
[ "$u2" = "200" ] && [ "$so88" = '{"markup":"1.3"}' ] \
  && pass "只改官方价不冲掉单独设的售价（sale_override 仍为 ${so88}）" || fail "改官方价冲掉了售价设置: HTTP=$u2 sale_override='$so88'"
# 写死售价后同步一个更高的官方价：会亏本 → 扣下不写，旧官方价保留
u3=$(upd88 "{\"id\":$PID88,\"model\":\"m-pc\",\"inputPrice\":\"1.9\",\"outputPrice\":\"10\",\"defaultMaxOutputTokens\":5000,\"saleOverride\":\"{\\\"input\\\":\\\"2.5\\\",\\\"output\\\":\\\"13\\\"}\"}")
imp88=$(curl -s --max-time 15 -X POST "$U/admin/gateway/price/import" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"items":[{"model":"m-pc","inputPrice":"3","outputPrice":"10"}],"overwrite":true}' | python3 -c "import sys,json;d=json.load(sys.stdin).get('data') or {};print(d.get('updated'),','.join(d.get('heldForLoss') or []))" 2>/dev/null)
ip88=$(q "SELECT input_price FROM gateway_model_prices WHERE id=$PID88")
[ "$u3" = "200" ] && [ "$imp88" = "0 m-pc" ] && [ "$ip88" = "1.9" ] \
  && pass "写死售价 2.5 时同步官方价 3 会亏本 → 扣下不写（官方价仍 ${ip88}）" || fail "同步亏本闸门: 设价=$u3 导入='$imp88'（期望 '0 m-pc'） 官方价=$ip88（期望 1.9）"
# 模型映射：m-map 映射到 m-cheap，成本按 m-cheap（1/1）而不是 m-map（10/10）
c4=$(chk88 m-map)
curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-map","messages":[]}'
wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-map'" 1 30 >/dev/null
cc88=$(q "SELECT charged||' '||cost FROM gateway_usage_logs WHERE request_model='m-map' ORDER BY id DESC LIMIT 1")
ch88=${cc88% *}; co88=${cc88#* }
[ "$(echo "$c4" | cut -d' ' -f5)" = "m-cheap" ] && [ -n "$co88" ] && [ "${co88:-0}" -gt 0 ] && [ $(( co88 * 5 )) -lt "${ch88:-0}" ] \
  && pass "渠道映射到便宜模型：体检与结算都按 m-cheap 算成本（收入 ${ch88} / 成本 ${co88}）" \
  || fail "映射成本: 体检='$c4' 收入/成本='${cc88}'（期望成本约为收入的 1/12）"
q "DELETE FROM system_settings WHERE setting_key='gateway.pricing.markup'; DELETE FROM gateway_groups WHERE code='vip88';" >/dev/null
# 加价率带 10 秒缓存（PricingPolicy.TTL_MILLIS）：直接改库后等它过期，后面的场景才按默认加价率 1 计价
sleep 11
seed_reset

# ══ S89 校准官方价：价源差异看得到、只写勾选的、写了留调价记录；OpenRouter 的厂商前缀能对上 ══
echo "[S89] 校准官方价"
seed_reset
q "INSERT INTO system_settings (category,setting_key,value,name,created_at,updated_at) VALUES
     ('gateway','gateway.pricing.source_format','basellm','官方价价源格式',0,0),
     ('gateway','gateway.pricing.source_url','http://127.0.0.1:9996/basellm.json','官方价价源地址',0,0)
   ON CONFLICT (setting_key) DO UPDATE SET value=EXCLUDED.value;
   DELETE FROM gateway_price_history;
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES
     ('cal-a','2.5','10','0.25','0',5000,'manual',0,0,0),('cal-b','1','2','0','0',5000,'manual',0,0,0),('cal-odd','1','1','0','0',5000,'manual',0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
     ('c-cal','openai_compatible','http://127.0.0.1:9996','default','cal-a,cal-b,cal-new',1,1,1,30000,90000,'1.0',0,0,0);" >/dev/null
calp() { curl -s --max-time 20 "$U/admin/gateway/price/calibrate/preview" -H "Authorization: Bearer $GJWT" | python3 -c "
import sys,json
d=json.load(sys.stdin).get('data') or {}
print(' '.join(f\"{r['model']}:{r['status']}:{r.get('sourceInput')}:{r.get('changeBp')}:{r.get('sourceKey')}\" for r in d.get('rows',[])), d.get('error') or '')" 2>/dev/null; }
p1=$(calp)
[ "$p1" = "cal-a:CHANGED:3:5000:cal-a cal-b:SAME:1:0:cal-b cal-odd:UNPARSABLE:None:0:None cal-new:NEW:0.5:0:cal-new " ] \
  && pass "basellm 价源（new-api 同源计费表达式）：cal-a 有变化（输出 10→15，+50%）、cal-b 一致、cal-odd 写法认不出单独列出、渠道已承载未定价的 cal-new 建议新增" \
  || fail "校准预览: '$p1'"
ap89=$(curl -s --max-time 20 -X POST "$U/admin/gateway/price/calibrate/apply" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"models":["cal-a","cal-new"]}' \
  | python3 -c "import sys,json;d=json.load(sys.stdin).get('data') or {};print(d.get('created'),d.get('updated'),len(d.get('errors') or []))" 2>/dev/null)
pa89=$(q "SELECT input_price||'/'||output_price||'/'||cache_read_price||'/'||source FROM gateway_model_prices WHERE model='cal-a'")
pn89=$(q "SELECT input_price||'/'||output_price||'/'||COALESCE(default_max_output_tokens::text,'') FROM gateway_model_prices WHERE model='cal-new'")
pb89=$(q "SELECT source FROM gateway_model_prices WHERE model='cal-b'")
h89=$(q "SELECT action FROM gateway_price_history WHERE model='cal-a' ORDER BY id DESC LIMIT 1")
[ "$ap89" = "1 1 0" ] && [ "$pa89" = "3/15/0.3/calibrate" ] && [ "$pn89" = "0.5/1/" ] && [ "$pb89" = "manual" ] && [ "$h89" = "calibrate" ] \
  && pass "应用所选：cal-a 写成价源价（${pa89}）、cal-new 新增、没勾的 cal-b 不动，调价记录有 calibrate" \
  || fail "校准应用: 结果='$ap89'(期望 '1 1 0') cal-a='$pa89' cal-new='$pn89' cal-b.source='$pb89' 记录='$h89'"
q "UPDATE system_settings SET value='models_dev' WHERE setting_key='gateway.pricing.source_format';
   UPDATE system_settings SET value='http://127.0.0.1:9996/models-dev.json' WHERE setting_key='gateway.pricing.source_url';" >/dev/null
pmd=$(calp)
[ "$(echo "$pmd" | tr ' ' '\n' | grep '^cal-a:')" = "cal-a:SAME:3:0:cal-a" ] \
  && pass "models.dev 价源：同名模型取厂商自营（anthropic 3 美元）而不是转售商的 9 美元" || fail "models.dev: '$pmd'"
q "UPDATE system_settings SET value='openrouter' WHERE setting_key='gateway.pricing.source_format';
   UPDATE system_settings SET value='http://127.0.0.1:9996/openrouter.json' WHERE setting_key='gateway.pricing.source_url';" >/dev/null
p2=$(calp)
[ "$(echo "$p2" | tr ' ' '\n' | grep '^cal-a:')" = "cal-a:CHANGED:4:3333:acme/cal-a" ] \
  && pass "OpenRouter 价源：acme/cal-a 去掉厂商前缀后对上 cal-a" || fail "OpenRouter 匹配: '$p2'"
q "DELETE FROM system_settings WHERE setting_key LIKE 'gateway.pricing.source_%';" >/dev/null
seed_reset

# ══ S90 利润看板与运营指定 Key 分组：亏本请求在概览里看得到；分组/渠道有收入；令牌只能指向存在的分组 ══
echo "[S90] 利润看板与令牌分组"
seed_reset
q "INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-loss','10','10','0','0',5000,'manual',0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
     ('c-loss','openai_compatible','http://127.0.0.1:9996','default','m-loss',1,1,1,30000,90000,'2.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-loss'),'k',1,0,0,0,0);" >/dev/null
loss90=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-loss","messages":[]}')
[ "$loss90" = 503 ] && [ "$(q "SELECT status FROM gateway_settlements")" = RELEASED ] && [ "$(q "SELECT count(*) FROM gateway_usage_logs")" = 0 ] \
  && pass "采购价上涨导致亏损时阻断并释放预留" || fail "亏损请求未阻断或预留未释放 HTTP=$loss90"
# 回放旧版历史亏损，保留看板聚合测试。
q "INSERT INTO gateway_usage_logs(user_id,token_id,channel_id,group_code,request_model,upstream_model,charged,cost,created_at)
   SELECT 1,(SELECT id FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'),id,'default','m-loss','m-loss',15000,30000,(extract(epoch from now())*1000)::bigint FROM gateway_channels WHERE name='c-loss';" >/dev/null
ov90=$(curl -s --max-time 15 "$U/admin/gateway/info/overview?days=1" -H "Authorization: Bearer $GJWT" | python3 -c "
import sys,json
d=json.load(sys.stdin).get('data') or {}
g={x['groupCode']:x for x in d.get('groups',[])}.get('default',{})
c={x['name']:x for x in d.get('channels',[])}.get('c-loss',{})
print(d.get('lossRequests'), d.get('lossAmount',0)>0, g.get('charged',0)>0, c.get('charged',0)>0 and c.get('cost',0)>c.get('charged',0))" 2>/dev/null)
[ "$ov90" = "1 True True True" ] \
  && pass "概览：历史渠道出现 1 笔亏损，亏损金额、分组收入、渠道收入与成本都看得到" || fail "利润看板: '$ov90'（期望 '1 True True True'）"
TID90=$(q "SELECT id FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
q "DELETE FROM gateway_groups WHERE code='vip90'; INSERT INTO gateway_groups (code,name,ratio,description,deleted,created_at,updated_at) VALUES ('vip90','VIP 90','0.9',NULL,0,0,0);" >/dev/null
g1=$(curl -s --max-time 10 -o /tmp/ng-s90.json -w "%{http_code}" -X PUT "$U/admin/gateway/token/update-group?id=$TID90&groupCode=ghost90" -H "Authorization: Bearer $GJWT")
gm1=$(grep -o 'GROUP_CODE_UNKNOWN' /tmp/ng-s90.json | head -1)
go1=$(q "SELECT COALESCE(group_override,'') FROM gateway_tokens WHERE id=$TID90")
g2=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/token/update-group?id=$TID90&groupCode=vip90" -H "Authorization: Bearer $GJWT")
go2=$(q "SELECT COALESCE(group_override,'') FROM gateway_tokens WHERE id=$TID90")
g3=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/gateway/token/update-group?id=$TID90&groupCode=" -H "Authorization: Bearer $GJWT")
go3=$(q "SELECT COALESCE(group_override,'<null>') FROM gateway_tokens WHERE id=$TID90")
[ "$g1" = "400" ] && [ "$gm1" = "GROUP_CODE_UNKNOWN" ] && [ -z "$go1" ] && [ "$g2" = "200" ] && [ "$go2" = "vip90" ] && [ "$g3" = "200" ] && [ "$go3" = "<null>" ] \
  && pass "运营指定 Key 分组：不存在的组被拒（GROUP_CODE_UNKNOWN）、存在的组能设、留空即取消" \
  || fail "令牌分组: 悬空=${g1}/${gm1}/'${go1}' 设置=${g2}/'${go2}' 取消=${g3}/'${go3}'"
q "DELETE FROM gateway_groups WHERE code='vip90';" >/dev/null; rm -f /tmp/ng-s90.json
seed_reset

# ══ S91 分档计价：总输入跨过门槛按高档收钱、记成本；预留按最贵档 ══
echo "[S91] 分档计价"
seed_reset
q "INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,tiers,source,deleted,created_at,updated_at) VALUES
     ('m-tier','1','2','0','0',5000,'[{\"maxPromptTokens\":1000,\"input\":\"1\",\"output\":\"2\",\"cacheRead\":\"0\",\"cacheWrite\":\"0\"},{\"maxPromptTokens\":null,\"input\":\"4\",\"output\":\"8\",\"cacheRead\":\"0\",\"cacheWrite\":\"0\"}]','manual',0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
     ('c-tier','openai_compatible','http://127.0.0.1:9996','default','m-tier',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-tier'),'k',1,0,0,0,0);" >/dev/null
t91() { curl -s --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d "{\"model\":\"m-tier\",\"messages\":[],\"x_fake_prompt_tokens\":$1}"; }
h1=$(t91 500); wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-tier'" 1 30 >/dev/null
h2=$(t91 5000); wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-tier'" 2 30 >/dev/null
low=$(q "SELECT charged||'/'||cost FROM gateway_usage_logs WHERE request_model='m-tier' AND prompt_tokens=500")
high=$(q "SELECT charged||'/'||cost FROM gateway_usage_logs WHERE request_model='m-tier' AND prompt_tokens=5000")
res=$(q "SELECT MAX(reserved_amount) FROM gateway_settlements")
# 低档：500×1 + 500×2 = 1500 μUSD；高档：5000×4 + 500×8 = 24000 μUSD（加价率 1、倍率 1、折扣 1，成本 = 收入）
[ "$h1" = "200" ] && [ "$h2" = "200" ] && [ "$low" = "1500/1500" ] && [ "$high" = "24000/24000" ] \
  && pass "分档计价：输入 500 按低档 1500、输入 5000 跨过 1000 门槛按高档 24000（收入与成本同档）" \
  || fail "分档计价: HTTP=${h1}/${h2} 低档='${low}'(期望1500/1500) 高档='${high}'(期望24000/24000)"
# 预留按最贵档估上界：输出上限 5000 × 8 = 40000 至少要在里面
[ "${res:-0}" -ge 40000 ] && pass "预留按最贵档估上界（最大预留 ${res} μUSD ≥ 输出上限×高档输出价 40000）" || fail "分档预留: 最大预留=${res}（期望 ≥ 40000）"
pt91=$(curl -s --max-time 10 "$U/app/gateway/model/list" | python3 -c "
import sys,json
d=json.load(sys.stdin).get('data') or []
m=next((x for x in d if x['model']=='m-tier'),{})
print(','.join(f\"{t.get('maxPromptTokens')}:{t['input']}\" for t in (m.get('tiers') or [])))" 2>/dev/null)
[ "$pt91" = "1000:1,None:4" ] && pass "公开价格接口带出分档售价（用户能看到长输入按更贵的档收费）" || fail "公开分档: '${pt91}'（期望 1000:1,None:4）"
seed_reset

# ══ S92 渠道真实成本：渠道成本表优先、不乘折扣；上游价目接口同步、异常变动挂起、过期提示 ══
echo "[S92] 渠道真实成本"
seed_reset
q "INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-cc','10','10','0','0',5000,'manual',0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
     ('c-cc','openai_compatible','http://127.0.0.1:9996','default','m-cc',1,1,1,30000,90000,'2.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c-cc'),'k',1,0,0,0,0);" >/dev/null
# 维持官方价 × 2 的采购成本，同时保证新路由的实际售价可覆盖成本。
q "UPDATE gateway_model_prices SET sale_override='{\"markup\":\"2.1\"}' WHERE model='m-cc'" >/dev/null
CC92=$(q "SELECT id FROM gateway_channels WHERE name='c-cc'")
cc92() { curl -s --max-time 15 -o /dev/null -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-cc","messages":[]}'
  wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-cc'" "$1" 30 >/dev/null
  q "SELECT cost FROM gateway_usage_logs WHERE request_model='m-cc' ORDER BY id DESC LIMIT 1"; }
# 没有渠道成本行：官方 10/10 × 折扣 2.0；1000 输入 + 500 输出 → (10000 + 5000) × 2 = 30000
c1=$(cc92 1)
q "INSERT INTO gateway_channel_model_costs (channel_id,model,input_price,output_price,source,updated_at) VALUES ($CC92,'m-cc','0.5','0.5','manual',0)" >/dev/null
# 有渠道成本行：0.5/0.5，不再乘折扣 → 500 + 250 = 750
c2=$(cc92 2)
[ "$c1" = "30000" ] && [ "$c2" = "750" ] \
  && pass "渠道成本：没有成本行按官方价 × 折扣 2.0（${c1}），有成本行按实付价且不乘折扣（${c2}）" || fail "渠道成本: 无成本行=${c1}(期望30000) 有成本行=${c2}(期望750)"
v92=$(curl -s --max-time 10 -o /tmp/netonapi-s92.json -w "%{http_code}" -X PUT "$U/admin/gateway/channel/update" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"id\":$CC92,\"name\":\"c-cc\",\"type\":\"openai_compatible\",\"baseUrl\":\"http://127.0.0.1:9996\",\"groups\":\"default\",\"models\":\"m-cc\",\"capabilities\":\"chat\",\"costSource\":\"upstream\"}")
grep -q 'CHANNEL_PRICING_FORMAT_REQUIRED' /tmp/netonapi-s92.json && [ "$v92" = "400" ] \
  && pass "成本来源选上游价目接口却不选格式 → 400 CHANNEL_PRICING_FORMAT_REQUIRED" || fail "上游格式校验: HTTP=${v92} $(head -c 200 /tmp/netonapi-s92.json)"
rm -f /tmp/netonapi-s92.json
# 价目同步连接参数仍需明确填写，模型倍率由独立的模型配置接口维护。
ck92() { curl -s --max-time 10 -X POST "$U/admin/gateway/channel/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"name\":\"c-ck92\",\"type\":\"openai_compatible\",\"baseUrl\":\"http://127.0.0.1:9996\"$1}" | grep -oE 'CHANNEL_[A-Z_]+_REQUIRED' | head -1; }
k4=$(ck92 ',"costSource":"upstream","upstreamPricingFormat":"newapi"')
k5=$(ck92 ',"costSource":"upstream","upstreamPricingFormat":"newapi","upstreamGroupRatio":"0.1"')
k6=$(ck92 ',"costSource":"upstream","upstreamPricingFormat":"newapi","upstreamGroupRatio":"0.1","upstreamCreditRate":""')
n92=$(q "SELECT COUNT(*) FROM gateway_channels WHERE name='c-ck92'")
[ "$k4" = "CHANNEL_UPSTREAM_GROUP_RATIO_REQUIRED" ] && [ "$k5" = "CHANNEL_UPSTREAM_CREDIT_RATE_REQUIRED" ] && [ "$k6" = "CHANNEL_UPSTREAM_CREDIT_RATE_REQUIRED" ] && [ "$n92" = "0" ] \
  && pass "上游价目同步须填写分组倍率与额度单价" \
  || fail "价目同步设置: 缺分组倍率=${k4} 缺汇率=${k5} 空汇率=${k6} 落库=${n92}(期望0)"
# 从官方价改成上游价目接口：库里的分组倍率 / 汇率 1 只是占位，必须重新给出
v92b=$(curl -s --max-time 10 -X PUT "$U/admin/gateway/channel/update" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"id\":$CC92,\"name\":\"c-cc\",\"type\":\"openai_compatible\",\"baseUrl\":\"http://127.0.0.1:9996\",\"groups\":\"default\",\"models\":\"m-cc\",\"capabilities\":\"chat\",\"costSource\":\"upstream\",\"upstreamPricingFormat\":\"newapi\"}" \
  | grep -oE 'CHANNEL_[A-Z_]+_REQUIRED' | head -1)
[ "$v92b" = "CHANNEL_UPSTREAM_GROUP_RATIO_REQUIRED" ] && pass "改成上游价目接口时必须给出上游分组倍率与充值汇率（不沿用占位的 1）" \
  || fail "切换到上游价目接口未要求分组倍率: ${v92b}"

# 上游价目接口：假 new-api（9997）报 up-a 倍率 1 → 输入 2 美元/1M；× 上游分组倍率 0.5 × 额度单价 0.2 = 0.2
export PRICING_JSON=/tmp/netonapi-s92-pricing.json
echo '{"success":true,"data":[{"model_name":"up-a","quota_type":0,"model_ratio":1,"completion_ratio":1}]}' > "$PRICING_JSON"
fake newapi_pricing 9997
q "INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,deleted,created_at,updated_at) VALUES ('m-up','10','10','0','0',5000,'manual',0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,model_mapping,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,cost_source,upstream_pricing_format,upstream_group_ratio,upstream_credit_rate,deleted,created_at,updated_at) VALUES
     ('c-up','openai_compatible','http://127.0.0.1:9997','default','m-up','{\"m-up\":\"up-a\"}',1,1,1,30000,90000,'1.0','upstream','newapi','0.5','0.2',0,0,0);" >/dev/null
UP92=$(q "SELECT id FROM gateway_channels WHERE name='c-up'")
sy92() { curl -s --max-time 20 -X POST "$U/admin/gateway/channel-cost/sync?channelId=$UP92" -H "Authorization: Bearer $GJWT" -H "$CT" | python3 -c "import sys,json;d=json.load(sys.stdin).get('data') or {};print(d.get('updated'),d.get('pending'),d.get('stale'),d.get('error') or '')" 2>/dev/null; }
row92() { q "SELECT input_price||'/'||stale FROM gateway_channel_model_costs WHERE channel_id=$UP92 AND model='m-up'"; }
s1=$(sy92); r1=$(row92)
[ "$s1" = "1 0 0 " ] && [ "$r1" = "0.2/0" ] \
  && pass "上游价目接口：new-api 倍率 1 → 2 美元 × 分组倍率 0.5 × 额度单价 0.2 = 0.2，按模型映射写到对外模型 m-up" || fail "上游同步: 结果='${s1}' 成本行='${r1}'(期望0.2/0)"
# 上游涨价 +100%：挂起，不写成本表；接受后才生效
echo '{"success":true,"data":[{"model_name":"up-a","quota_type":0,"model_ratio":2,"completion_ratio":1}]}' > "$PRICING_JSON"
s2=$(sy92); r2=$(row92)
pid92=$(q "SELECT id FROM gateway_price_history WHERE channel_id=$UP92 AND status='pending' ORDER BY id DESC LIMIT 1")
s2b=$(sy92)
npend=$(q "SELECT COUNT(*) FROM gateway_price_history WHERE channel_id=$UP92 AND status='pending'")
ac=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/channel-cost/pending/$pid92/accept" -H "Authorization: Bearer $GJWT" -H "$CT")
r3=$(row92)
[ "$s2" = "0 1 0 " ] && [ "$r2" = "0.2/0" ] && [ "$npend" = "1" ] && [ "$ac" = "200" ] && [ "$r3" = "0.4/0" ] \
  && pass "上游涨价 100% → 挂起待确认（成本仍 0.2、重复同步不重复挂起），接受后变 0.4" \
  || fail "异常变动挂起: 同步='${s2}' 挂起中成本='${r2}' 待确认数=${npend}(期望1，第二次同步='${s2b}') 接受=${ac} 接受后='${r3}'(期望0.4/0)"
# 上游下架 up-a：保留旧值并标过期；上游报错：成本不动、记错误
echo '{"success":true,"data":[]}' > "$PRICING_JSON"
s4=$(sy92); r4=$(row92)
echo '{"success":false,"message":"maintenance"}' > "$PRICING_JSON"
s5=$(sy92); r5=$(row92); e5=$(q "SELECT COALESCE(cost_sync_error,'') FROM gateway_channels WHERE id=$UP92")
[ "$s4" = "0 0 1 " ] && [ "$r4" = "0.4/1" ] && [ "${s5##* }" != "" ] && [ "$r5" = "0.4/1" ] && grep -q maintenance <<< "$e5" \
  && pass "上游不再报价 → 保留 0.4 并标过期；上游返回 success=false → 成本不动、记下错误（${e5}）" \
  || fail "过期/报错: 下架同步='${s4}' 成本='${r4}'(期望0.4/1) 报错同步='${s5}' 成本='${r5}' 错误='${e5}'"
# 价目地址也走渠道的受控出站客户端：localhost 不在出站白名单（harness 只放行 127.0.0.1 这个字面量）→ 连接被拒，成本不动
echo '{"success":true,"data":[{"model_name":"up-a","quota_type":0,"model_ratio":3,"completion_ratio":1}]}' > "$PRICING_JSON"
q "UPDATE gateway_channels SET upstream_pricing_url='http://localhost:9997/api/pricing' WHERE id=$UP92" >/dev/null
s6=$(sy92); r6=$(row92)
[ "${s6%% *}" = "0" ] && [ -n "${s6#0 0 0 }" ] && [ "$r6" = "0.4/1" ] \
  && pass "上游价目地址经受控出站客户端：指向出站策略不允许的 localhost → 拒绝连接、成本不动（${s6#0 0 0 }）" \
  || fail "价目地址出站策略: 同步='${s6}' 成本='${r6}'(期望0.4/1，且有错误)"
rm -f "$PRICING_JSON"; unset PRICING_JSON
seed_reset
# 对外模型视图：两条渠道承载 m-pi，优先级高的那条反而更贵 → 体检提示（不改路由）
q "INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,display_name,source,deleted,created_at,updated_at) VALUES ('m-pi','1','1','0','0',5000,'PI 1.0','manual',0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
     ('c-hi','openai_compatible','http://127.0.0.1:9996','default','m-pi',10,1,1,30000,90000,'0.9',0,0,0),
     ('c-lo','openai_compatible','http://127.0.0.1:9996','default','m-pi',5,1,1,30000,90000,'0.3',0,0,0);" >/dev/null
pi92=$(curl -s --max-time 15 "$U/admin/gateway/price/check" -H "Authorization: Bearer $GJWT" | python3 -c "
import sys,json
d=json.load(sys.stdin).get('data') or {}
r=next((x for x in d.get('rows',[]) if x['model']=='m-pi'),{})
print(r.get('displayName'), ','.join(c['name'] for c in r.get('channels',[])), ','.join(r.get('hints',[])))" 2>/dev/null)
[ "$pi92" = "PI 1.0 c-hi,c-lo PRIORITY_COST_INVERSION" ] \
  && pass "对外模型视图：展示名、按优先级排列的承载渠道；优先级更高的 c-hi（折扣 0.9）比 c-lo（0.3）贵 → 提示" || fail "对外模型视图: '${pi92}'"
seed_reset

# ══ S87 人机验证（Turnstile）：后端强制核验、凭证绑定动作、一次性、拿真实客户端 IP 去核验、缺 secret 拒绝而不是放行 ══
echo "[S87] 人机验证"
# 核验地址指到本地假 siteverify（fakes.py turnstile：secret 必须是 ts-secret，凭证 ok:<action> 通过且只能用一次）
fake turnstile 9895
stop_app; boot_app "${S72_ENV[@]}" NETON_CAPTCHA_SECRET=ts-secret NETON_CAPTCHA_VERIFY_URL=http://127.0.0.1:9895/siteverify \
  NETON_ROUTING__RATELIMIT__TRUSTED_PROXIES=127.0.0.1,::1
rkdel "*ratelimit:*"
GJWT=$(admin_jwt)
q "INSERT INTO system_settings (category,setting_key,value,name,created_at,updated_at) VALUES
     ('system','system.security.captcha.enabled','true','人机验证',0,0),
     ('system','system.security.captcha.site_key','sk-test','人机验证站点 key',0,0),
     ('system','system.security.captcha.actions','register,send_code,admin_login','需要人机验证的动作',0,0)
   ON CONFLICT (setting_key) DO UPDATE SET value=EXCLUDED.value;" >/dev/null
pub87=$(curl -s --max-time 10 "$U/admin/system/site/public" | python3 -c "import sys,json;c=(json.load(sys.stdin).get('data') or {}).get('captcha') or {};print(c.get('provider'),c.get('siteKey'),','.join(c.get('actions') or []))" 2>/dev/null)
[ "$pub87" = "turnstile sk-test register,send_code,admin_login" ] \
  && pass "公开配置下发供应商、站点 key 与动作（不含 secret）" || fail "人机验证公开配置: '$pub87'"

reg87() { # $1=凭证（空=不带） $2=用户名 $3=XFF
  local h=(); [ -n "$1" ] && h=(-H "X-Captcha-Token: $1")
  curl -s --max-time 15 -o /tmp/ng-s87.json -w "%{http_code}" -X POST "$U/app/auth/register" -H "$CT" ${h[@]+"${h[@]}"} -H "X-Forwarded-For: $3" \
    -d "{\"device\":{\"deviceId\":\"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f\",\"platform\":\"web\"},\"mode\":\"USERNAME_PASSWORD\",\"username\":\"$2\",\"password\":\"s87pass123\"}"
}
msg87() { python3 -c "import json;print(json.load(open('/tmp/ng-s87.json')).get('message',''))" 2>/dev/null; }
r1=$(reg87 "" s87a 203.0.113.91); m1=$(msg87)
r2=$(reg87 "ok:send_code" s87a 203.0.113.92); m2=$(msg87)
n87=$(q "SELECT COUNT(*) FROM account_users WHERE username='s87a'")
[ "$r1" = "400" ] && [ "$m1" = "CAPTCHA_REQUIRED" ] && [ "$r2" = "400" ] && [ "$m2" = "CAPTCHA_INVALID" ] && [ "$n87" = "0" ] \
  && pass "注册：不带凭证 → CAPTCHA_REQUIRED；拿发码的凭证来注册 → CAPTCHA_INVALID；都没建出账号" \
  || fail "注册拦截: 无凭证=${r1}/${m1} 错动作=${r2}/${m2} 账号数=${n87}(期望0)"

r3=$(reg87 "ok:register" s87a 203.0.113.93)
lv87=$(curl -s --max-time 5 http://127.0.0.1:9895/last-verify | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('secret'),d.get('remoteip'))" 2>/dev/null)
r4=$(reg87 "ok:register" s87b 203.0.113.94); m4=$(msg87)
n87b=$(q "SELECT COUNT(*) FROM account_users WHERE username IN ('s87a','s87b')")
[ "$r3" = "200" ] && [ "$lv87" = "ts-secret 203.0.113.93" ] && [ "$r4" = "400" ] && [ "$m4" = "CAPTCHA_INVALID" ] && [ "$n87b" = "1" ] \
  && pass "凭证有效 → 注册成功，核验带 secret 与真实客户端 IP（${lv87#* }）；同一凭证再用 → CAPTCHA_INVALID" \
  || fail "注册放行/重放: 有效=${r3} 核验='${lv87}'(期望 ts-secret 203.0.113.93) 重放=${r4}/${m4} 账号数=${n87b}(期望1)"

al1=$(curl -s --max-time 15 -o /tmp/ng-s87.json -w "%{http_code}" -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}'); am1=$(msg87)
al2=$(curl -s --max-time 15 -o /tmp/ng-s87.json -w "%{http_code}" -X POST "$U/admin/system/auth/login" -H "$CT" -H "X-Captcha-Token: ok:admin_login" -d '{"username":"admin","password":"admin123"}')
[ "$al1" = "400" ] && [ "$am1" = "CAPTCHA_REQUIRED" ] && [ "$al2" = "200" ] \
  && pass "管理员登录：不带凭证 → CAPTCHA_REQUIRED（先于密码校验），带凭证 → 200" \
  || fail "管理员登录人机验证: 无凭证=${al1}/${am1} 有凭证=${al2}"

# 缺 secret：打开了开关却没配密钥，必须拒绝，不能退化成不验证
stop_app; boot_app "${S72_ENV[@]}" NETON_CAPTCHA_VERIFY_URL=http://127.0.0.1:9895/siteverify NETON_ROUTING__RATELIMIT__TRUSTED_PROXIES=127.0.0.1,::1
r5=$(reg87 "ok:register" s87c 203.0.113.95); m5=$(msg87)
n87c=$(q "SELECT COUNT(*) FROM account_users WHERE username='s87c'")
[ "$r5" = "503" ] && [ "$m5" = "CAPTCHA_UNAVAILABLE" ] && [ "$n87c" = "0" ] \
  && pass "开了人机验证却没配 secret → 503 CAPTCHA_UNAVAILABLE，不放行" \
  || fail "缺 secret 应拒绝: HTTP=${r5}/${m5} 账号数=${n87c}(期望0)"
q "DELETE FROM system_settings WHERE setting_key LIKE 'system.security.captcha.%'" >/dev/null
rm -f /tmp/ng-s87.json

# ══ S85 管理员 MFA：要求 MFA 后密码登录只拿到挑战，TOTP 通过才签发会话；动态码不能重放 ══
stop_app; boot_app "${S72_ENV[@]}"
echo "[S85] 管理员 MFA"
totp() { python3 -c "
import base64,hmac,hashlib,struct,time,sys
k=base64.b32decode(sys.argv[1].upper()+'='*(-len(sys.argv[1])%8)); t=int(time.time())//30+int(sys.argv[2])
h=hmac.new(k,struct.pack('>Q',t),hashlib.sha1).digest(); o=h[-1]&15
print('%06d'%((struct.unpack('>I',h[o:o+4])[0]&0x7fffffff)%1000000))" "$1" "${2:-0}"; }
# JSON null 输出空串：挑战阶段 accessToken 是 null，print(None) 会变成非空的 "None"
jf() { python3 -c "import sys,json;d=json.load(open(sys.argv[1])).get('data') or {};v=d.get(sys.argv[2]);print('' if v is None else v)" "$1" "$2" 2>/dev/null; }
mlogin() { curl -s --max-time 30 -o /tmp/ng-mfa-login.json -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"s85mfa","password":"s85pass1234"}'; }
curl -s --max-time 30 -o /tmp/ng-mfa-u.json -X POST "$U/admin/system/user/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"username":"s85mfa","password":"s85pass1234","nickname":"S85 MFA"}'
uid85=$(python3 -c "import json;print(json.load(open('/tmp/ng-mfa-u.json')).get('data',''))" 2>/dev/null)
q "INSERT INTO system_user_roles (user_id, role_id, created_at) SELECT $uid85, id, 0 FROM system_roles WHERE code='readonly'" >/dev/null
rkdel "*ratelimit:*"
mlogin; plain=$(jf /tmp/ng-mfa-login.json accessToken)
pol=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/system/user/mfa/$uid85" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"required":true}')
stale=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/admin/system/auth/get-permission-info" -H "Authorization: Bearer $plain")
mlogin; st1=$(jf /tmp/ng-mfa-login.json status); ch1=$(jf /tmp/ng-mfa-login.json challengeToken); tok1=$(jf /tmp/ng-mfa-login.json accessToken)
[ -n "$plain" ] && [ "$pol" = "200" ] && [ "$stale" = "401" ] && [ "$st1" = "mfa_enrollment_required" ] && [ ${#ch1} -eq 64 ] && [ -z "$tok1" ] \
  && pass "要求 MFA 后：旧会话立即失效(401)，密码登录只得到绑定挑战、不签发 token" \
  || fail "MFA 策略: 未开时token=${plain:+有} 设置=$pol 旧会话=$stale 状态=$st1 挑战长度=${#ch1} 是否发token=${tok1:+是}"
curl -s --max-time 10 -o /tmp/ng-mfa-en.json -X POST "$U/admin/system/auth/mfa/enrollment" -H "$CT" -d "{\"challengeToken\":\"$ch1\"}"
secret=$(jf /tmp/ng-mfa-en.json secret)
bad=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/system/auth/mfa/verify" -H "$CT" -d "{\"challengeToken\":\"$ch1\",\"code\":\"000000\"}")
code1=$(totp "$secret")
curl -s --max-time 10 -o /tmp/ng-mfa-v.json -X POST "$U/admin/system/auth/mfa/verify" -H "$CT" -d "{\"challengeToken\":\"$ch1\",\"code\":\"$code1\"}"
mjwt=$(jf /tmp/ng-mfa-v.json accessToken)
pi=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/admin/system/auth/get-permission-info" -H "Authorization: Bearer $mjwt")
[ -n "$secret" ] && [ "$bad" != "200" ] && [ -n "$mjwt" ] && [ "$pi" = "200" ] \
  && pass "绑定：错误动态码被拒(HTTP=$bad)，正确 TOTP 通过后签发会话且可调用后台接口" \
  || fail "MFA 绑定: secret=${secret:+有} 错码=$bad token=${mjwt:+有} 后台接口=$pi body=$(head -c 160 /tmp/ng-mfa-v.json)"
mlogin; st2=$(jf /tmp/ng-mfa-login.json status); ch2=$(jf /tmp/ng-mfa-login.json challengeToken)
replay=$(curl -s --max-time 10 -o /tmp/ng-mfa-r.json -w "%{http_code}" -X POST "$U/admin/system/auth/mfa/verify" -H "$CT" -d "{\"challengeToken\":\"$ch2\",\"code\":\"$code1\"}")
rtok=$(jf /tmp/ng-mfa-r.json accessToken)
[ "$st2" = "mfa_required" ] && [ -z "$rtok" ] \
  && pass "再次登录要求输入动态码；同一个动态码不能重放(HTTP=$replay)" \
  || fail "MFA 二次登录: 状态=$st2 重放HTTP=$replay 是否发token=${rtok:+是}"
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/system/user/mfa/$uid85" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"required":false}'

# ══ S84 会员个人资料：响应不带密码哈希；昵称 / 设密码 / 换绑手机走各自的接口 ══
echo "[S84] 会员个人资料与安全设置"
read -r m84 t84 <<<"$(sms_register '+8615000084001')"
mget() { curl -s --max-time 10 "$U/app/member/user/get" -H "Authorization: Bearer $t84"; }
leak=$(mget | python3 -c "import sys,json;d=json.load(sys.stdin).get('data') or {};print(','.join(k for k in ('password','sessionVersion','currentDeviceId','deleted') if k in d) or 'none', d.get('hasPassword'))" 2>/dev/null)
[ "$leak" = "none False" ] && pass "资料接口不再带出密码哈希与会话内部字段，并给出 hasPassword=false（短信注册的账号）" \
  || fail "资料接口: 泄露字段/hasPassword=${leak}（会员 ${m84}）"
nk=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/member/user/update-nickname" -H "Authorization: Bearer $t84" -H "$CT" -d '{"nickname":"S84 会员"}')
nkv=$(mget | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('nickname'))" 2>/dev/null)
[ "$nk" = "200" ] && [ "$nkv" = "S84 会员" ] && pass "改昵称走 update-nickname（页面原来调的 /update 并不存在）" || fail "改昵称: HTTP=$nk 读到=$nkv"
setpw=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/member/user/update-password" -H "Authorization: Bearer $t84" -H "$CT" -d '{"oldPassword":"","newPassword":"s84-pass-123"}')
# 设密码同样作废该账号的全部会话（spec identity-realm）：旧令牌 401，用手机号 + 新密码重新登录。
stale84=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/app/member/user/get" -H "Authorization: Bearer $t84")
t84=$(curl -s --max-time 30 -X POST "$U/app/auth/login" -H "$CT" -d '{"device":{"deviceId":"6f1c2d3e-4a5b-4c6d-8e7f-9a0b1c2d3e4f","platform":"web"},"mobile":"+8615000084001","password":"s84-pass-123"}' | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('accessToken',''))" 2>/dev/null)
[ "$stale84" = "401" ] && [ -n "$t84" ] && pass "设密码后旧令牌失效，新密码可登录" || fail "设密码后会话: 旧令牌=${stale84}(期望401) 新登录令牌=${t84:-无}"
haspw=$(mget | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('hasPassword'))" 2>/dev/null)
wrongpw=$(curl -s --max-time 10 -o /tmp/ng-wrongpw-$$.json -w "%{http_code}" -X PUT "$U/app/member/user/update-password" -H "Authorization: Bearer $t84" -H "$CT" -d '{"oldPassword":"nope-nope","newPassword":"s84-pass-456"}')
[ "$setpw" = "200" ] && [ "$haspw" = "True" ] && [ "$wrongpw" = "401" ] && grep -q '"message":"INVALID_CREDENTIALS"' /tmp/ng-wrongpw-$$.json \
  && pass "无密码账号可直接设密码，之后 hasPassword=true，再改必须验旧密码" || fail "设密码: 设=$setpw hasPassword=$haspw 错旧密码=$wrongpw(期望401 INVALID_CREDENTIALS) $(head -c 160 /tmp/ng-wrongpw-$$.json)"
rm -f /tmp/ng-wrongpw-$$.json
rkdel "*ratelimit:*"
curl -s --max-time 10 -o /dev/null -X POST "$U/app/member/user/send-sms-code" -H "Authorization: Bearer $t84" -H "$CT" -d '{"mobile":"+8615000084002","scene":2}'
mc84=$(sms_code_of "+8615000084002")
um=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/member/user/update-mobile" -H "Authorization: Bearer $t84" -H "$CT" -d "{\"mobile\":\"+8615000084002\",\"smsCode\":\"$mc84\"}")
newm=$(mget | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('mobile'))" 2>/dev/null)
[ -n "$mc84" ] && [ "$um" = "200" ] && [ "$newm" = "+8615000084002" ] && pass "换绑手机：验证码发到新号码，填对后生效" \
  || fail "换绑手机: 验证码=${mc84:-无} HTTP=$um 当前手机=$newm"

# ══ S83 个人中心：只能改自己的展示字段；改密码必须验旧密码 ══
echo "[S83] 个人资料与修改密码"
pget() { curl -s --max-time 10 "$U/admin/system/user/profile/get" -H "Authorization: Bearer $GJWT" | python3 -c "import sys,json;d=json.load(sys.stdin).get('data') or {};print(d.get('nickname'),d.get('deptId'),d.get('status'),sep='|')" 2>/dev/null; }
IFS='|' read -r nick0 dept0 st0 <<< "$(pget)"
# 夹带 deptId / status：部门决定数据权限，自己改部门就是越权
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/system/user/profile/update" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"nickname":"S83 Admin","deptId":999999,"status":0}'
IFS='|' read -r nick1 dept1 st1 <<< "$(pget)"
[ "$dept1" = "$dept0" ] && [ "$st1" = "$st0" ] && pass "资料接口改不了自己的部门和状态（部门=$dept1 状态=${st1}）" \
  || fail "越权字段生效了: 部门 ${dept0}→$dept1 状态 ${st0}→$st1"
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/system/user/profile/update" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"nickname":"S83 Admin"}'
IFS='|' read -r nick2 _ _ <<< "$(pget)"
[ "$nick2" = "S83 Admin" ] && pass "昵称能改" || fail "昵称没改成: $nick2"
curl -s --max-time 10 -o /dev/null -X PUT "$U/admin/system/user/profile/update" -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"nickname\":\"$nick0\"}"
pw() { curl -s --max-time 10 -o /tmp/netonapi-pw.json -w "%{http_code}" -X PUT "$U/admin/system/user/profile/update-password" -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"oldPassword\":\"$1\",\"newPassword\":\"$2\"}"; }
nopw=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/system/user/profile/update-password" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{"newPassword":"s83-new-pass"}')
wrong=$(pw "not-my-password" "s83-new-pass")
[ "$nopw" = "400" ] && [ "$wrong" = "400" ] && grep -q "OLD_PASSWORD_INCORRECT" /tmp/netonapi-pw.json \
  && pass "改密码：不带旧密码 400，旧密码错误 400（OLD_PASSWORD_INCORRECT）" || fail "改密码校验: 不带=$nopw 错误=$wrong body=$(head -c 160 /tmp/netonapi-pw.json)"
ok1=$(pw "admin123" "s83-new-pass")
# 改密作废该管理员的全部会话（spec identity-realm）：旧令牌必须 401，用新密码重新登录后再改回。
stale=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" "$U/admin/system/user/profile/get" -H "Authorization: Bearer $GJWT")
GJWT=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"s83-new-pass"}' | python3 -c "import sys,json;print((json.load(sys.stdin).get('data') or {}).get('accessToken',''))" 2>/dev/null)
newlogin=$([ -n "$GJWT" ] && echo 1 || echo 0)
ok2=$(pw "s83-new-pass" "admin123")
GJWT=$(admin_jwt)
[ "$ok1" = "200" ] && [ "$stale" = "401" ] && [ "$newlogin" = "1" ] && [ "$ok2" = "200" ] && [ -n "$GJWT" ] \
  && pass "旧密码正确能改，改后旧令牌失效，新密码能登录，已改回" \
  || fail "改密码: 改=$ok1 旧令牌=${stale}(期望401) 新密码登录=$newlogin 改回=$ok2"

# ══ S82 站点品牌：后台「配置管理」里改名，用户端匿名读到（登录页在登录前就要显示产品名）══
echo "[S82] 站点品牌配置"
site() { curl -s --max-time 10 "$U/admin/system/site/public" | python3 -c "import sys,json;d=json.load(sys.stdin).get('data') or {};print(d.get('name',''),'|',d.get('tagline',''))" 2>/dev/null; }
setsite() { curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/system/setting/update" -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"key\":\"$1\",\"value\":\"$2\"}"; }
listed=$(curl -s --max-time 10 "$U/admin/system/setting/list?category=system" -H "Authorization: Bearer $GJWT" | grep -o '"key":"system\.site\.[a-z]*"' | sort | tr '\n' ' ')
# 只要求品牌两项都在：system 模块以后再加站点设置（如 system.site.locale）不该让这条误报
case "$listed" in *'"key":"system.site.name"'*'"key":"system.site.tagline"'*) pass "配置管理里列出 system.site.name / system.site.tagline（全部：${listed}）";; *) fail "配置管理列表: $listed";; esac
[ "$(site)" = "Neton | " ] && pass "匿名读到默认品牌（Neton，副标题空）" || fail "默认品牌: $(site)"
c1=$(setsite system.site.name "Neton Cloud"); c2=$(setsite system.site.tagline "API GATEWAY")
[ "$c1" = "200" ] && [ "$c2" = "200" ] && [ "$(site)" = "Neton Cloud | API GATEWAY" ] \
  && pass "后台改名后匿名接口立即返回新值" || fail "改名: HTTP=$c1/$c2 读到=$(site)"
c3=$(setsite system.site.tagline ""); c4=$(setsite system.site.name "")
[ "$c3" = "200" ] && [ "$c4" != "200" ] && [ "$(site)" = "Neton Cloud | " ] \
  && pass "副标题可清空，站点名称不能清空（HTTP=${c4}）" || fail "清空: 副标题HTTP=$c3 名称HTTP=$c4 读到=$(site)"
# 命名规则：分类 = 模块名，key 首段 = 分类（system.site.name）。代码里声明时已强制，这里再兜住库里的行
badkey=$(q "SELECT COALESCE(string_agg(setting_key, ' '), '') FROM system_settings WHERE setting_key NOT LIKE category || '.%'")
[ -z "$badkey" ] && pass "设置 key 首段都是模块名（与分类一致）" || fail "首段不是模块名的设置 key: $badkey"
q "DELETE FROM system_settings WHERE setting_key IN ('system.site.name','system.site.tagline')" >/dev/null

# ══ S81 支付渠道后台：充值链路的配置前提（页面此前建不出渠道，且侧栏里没有入口）══
echo "[S81] 支付渠道后台"
# 建渠道用的是前端表单现在的字段形状；此前表单第一项是必填的「应用 ID」，而 finance_channels 没有那一列
pc=$(curl -s --max-time 10 -o /tmp/netonapi-pc.json -w "%{http_code}" -X POST "$U/admin/pay/channel/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"code":"s81_alipay","platformCode":"alipay","method":"alipay","displayMode":"REDIRECT_URL","config":"{}","feeRate":6,"status":1}')
pcid=$(python3 -c "import json;print(json.load(open('/tmp/netonapi-pc.json')).get('data',''))" 2>/dev/null)
[ "$pc" = "200" ] && [ -n "$pcid" ] && pass "按前端表单的形状能建出渠道（扁平模型，无 appId）" || fail "建渠道: HTTP=$pc body=$(head -c 200 /tmp/netonapi-pc.json)"
# 带 appId 必须被拒：这正是旧表单的形状，留着会让人以为还能那么填
oldshape=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/pay/channel/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"appId":1,"code":"s81_old","config":"{}"}')
[ "$oldshape" = "400" ] && pass "旧表单形状（带 appId）被拒 400" || fail "旧形状没被拒: HTTP=$oldshape"
# 重复编码要给人话，不能是 500
dup=$(curl -s --max-time 10 -o /tmp/netonapi-dup.json -w "%{http_code}" -X POST "$U/admin/pay/channel/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"code":"s81_alipay","platformCode":"alipay","method":"alipay","displayMode":"REDIRECT_URL","config":"{}"}')
grep -q '"message":"PAY_CHANNEL_CODE_EXISTS"' /tmp/netonapi-dup.json && [ "$dup" = "409" ] \
  && pass "重复编码给的是机器码 PAY_CHANNEL_CODE_EXISTS 而不是 500（HTTP=${dup}）" || fail "重复编码: HTTP=$dup body=$(head -c 200 /tmp/netonapi-dup.json)"
# 侧栏里要有入口，且用户端能看到这条渠道
pcmenu=$(q "SELECT COUNT(*) FROM system_menus WHERE component='pay/channel/index' AND status=1 AND parent_id=(SELECT id FROM system_menus WHERE name='财务中心' AND type=1 AND parent_id=0)")
# 收银台只列此刻真能下单的通道：模拟支付关着时只有真实通道，开着时只有沙箱通道（与下单同一互斥）
setsite payment.mock.enabled false >/dev/null
applist=$(curl -s --max-time 10 "$U/app/pay/channel/list" -H "Authorization: Bearer $UJWT")
python3 -c 'import json,sys; d=json.load(sys.stdin);assert d["code"]==0 and isinstance(d["data"],list) and all(c["code"]!="s81_alipay" for c in d["data"])' <<< "$applist" &&
  pass "收银台隐藏不完整的支付宝配置" || fail "未正确过滤不完整渠道"
# 通过管理接口补齐测试商户配置，验证同一渠道在具备下单条件后可见。
config81=$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$CFG56")
curl -fsS --max-time 10 -o /dev/null -X PUT "$U/admin/pay/channel/update" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"id\":${pcid:-0},\"code\":\"s81_alipay\",\"platformCode\":\"alipay\",\"method\":\"alipay\",\"displayMode\":\"REDIRECT_URL\",\"config\":$config81,\"feeRate\":6,\"status\":1}" || fail "补齐渠道配置失败"
applist=$(curl -fsS --max-time 10 "$U/app/pay/channel/list" -H "Authorization: Bearer $UJWT")
pcapp=$(grep -c "s81_alipay" <<< "$applist"); sboff=$(grep -c "sandbox_" <<< "$applist")
setsite payment.mock.enabled true >/dev/null
applist=$(curl -s --max-time 10 "$U/app/pay/channel/list" -H "Authorization: Bearer $UJWT")
pcon=$(grep -c "s81_alipay" <<< "$applist"); sbon=$(grep -c "sandbox_" <<< "$applist")
[ "$sboff" = "0" ] && [ "$pcon" = "0" ] && [ "$sbon" = "1" ] \
  && pass "收银台通道随模拟开关互斥：关 → 只有真实通道、不列沙箱；开 → 只有沙箱通道" \
  || fail "收银台互斥: 关时沙箱=${sboff}(期望0) 开时真实=${pcon}(期望0) 开时沙箱=${sbon}(期望1) ${applist:0:200}"
[ "$pcmenu" = "1" ] && [ "$pcapp" = "1" ] && pass "财务中心下有「支付渠道」入口，且用户端选渠道时看得到它" \
  || fail "入口或用户端可见性: 菜单=$pcmenu 用户端命中=$pcapp"

# 编辑渠道（停用 / 改配置）是对接正式通道的日常操作：整行写回不能丢 created_at（曾每次编辑都 500）
pcc0=$(q "SELECT created_at FROM finance_channels WHERE id=${pcid:-0}")
pu=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/pay/channel/update" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"id\":${pcid:-0},\"code\":\"s81_alipay\",\"platformCode\":\"alipay\",\"method\":\"alipay\",\"displayMode\":\"REDIRECT_URL\",\"config\":\"{}\",\"feeRate\":6,\"status\":0}")
pcs=$(q "SELECT status || ':' || created_at FROM finance_channels WHERE id=${pcid:-0}")
[ "$pu" = "200" ] && [ "$pcs" = "0:${pcc0}" ] && pass "编辑支付渠道（停用）：200、状态落库、创建时间不变" \
  || fail "编辑支付渠道: HTTP=${pu} 状态:创建时间=${pcs}(期望 0:${pcc0})"
# 通道配置里的密钥只写不读：列表只给遮罩；带遮罩 / 留空 / 不写保存都沿用原值，填新值才替换；新建不收遮罩
pcfg() { curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/admin/pay/channel/update" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"id\":${pcid:-0},\"code\":\"s81_alipay\",\"platformCode\":\"alipay\",\"method\":\"alipay\",\"displayMode\":\"REDIRECT_URL\",\"config\":$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$1"),\"feeRate\":6,\"status\":0}"; }
s1=$(pcfg '{"appId":"app81","privateKey":"pk-real-81","alipayPublicKey":"pub-81"}')
listed81=$(curl -s --max-time 10 "$U/admin/pay/channel/page?pageNo=1&pageSize=50&code=s81_alipay" -H "Authorization: Bearer $GJWT")
byc81=$(curl -s --max-time 10 "$U/admin/pay/channel/get-by-app-and-code?code=s81_alipay" -H "Authorization: Bearer $GJWT")
s2=$(pcfg '{"appId":"app81b","privateKey":"******","alipayPublicKey":"pub-81"}'); k2=$(q "SELECT config::json->>'privateKey' || '|' || (config::json->>'appId') FROM finance_channels WHERE id=${pcid:-0}")
s3=$(pcfg '{"appId":"app81b","alipayPublicKey":"pub-81"}'); k3=$(q "SELECT config::json->>'privateKey' FROM finance_channels WHERE id=${pcid:-0}")
s4=$(pcfg '{"appId":"app81b","privateKey":"pk-new-81","alipayPublicKey":"pub-81"}'); k4=$(q "SELECT config::json->>'privateKey' FROM finance_channels WHERE id=${pcid:-0}")
mk81=$(curl -s --max-time 10 -X POST "$U/admin/pay/channel/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d '{"code":"s81_masked","platformCode":"alipay","method":"alipay","displayMode":"REDIRECT_URL","config":"{\"appId\":\"x\",\"privateKey\":\"******\"}"}')
nmk81=$(q "SELECT COUNT(*) FROM finance_channels WHERE code='s81_masked'")
[ "$s1" = "200" ] && ! grep -q "pk-real-81" <<< "$listed81$byc81" && grep -q 'privateKey\\":\\"\*\*\*\*\*\*' <<< "$listed81" && grep -q "pub-81" <<< "$listed81" \
  && [ "$s2" = "200" ] && [ "$k2" = "pk-real-81|app81b" ] && [ "$s3" = "200" ] && [ "$k3" = "pk-real-81" ] && [ "$s4" = "200" ] && [ "$k4" = "pk-new-81" ] \
  && grep -q "PAY_CHANNEL_SECRET_REQUIRED" <<< "$mk81" && [ "$nmk81" = "0" ] \
  && pass "支付通道密钥只写不读：列表 / 详情只给 ******（公钥照常）、带遮罩或不写保存沿用原值、填新值替换、新建不收遮罩" \
  || fail "通道密钥: 存=${s1} 列表漏密钥=$(grep -c pk-real-81 <<< "$listed81$byc81") 遮罩保存=${s2}/${k2} 不写保存=${s3}/${k3} 新值=${s4}/${k4} 新建遮罩=${mk81:0:120} 落库=${nmk81} 列表=${listed81:0:300}"
# ══ S80 权限字符串规范（RBAC spec §3）：格式、冻结词汇表、死授权 ══
echo "[S80] 权限字符串规范"
# 1) 格式：三段式、全小写、复合词用连字符（§3.1 / §3.3）
badfmt=$(q "SELECT COALESCE(string_agg(DISTINCT permission, ' '), '') FROM system_menus WHERE permission <> '' AND permission !~ '^[a-z]+:[a-z0-9-]+:[a-z0-9-]+$'")
[ -z "$badfmt" ] && pass "权限串格式全部合规（三段式 / 小写 / 连字符）" || fail "格式不合规: $badfmt"
# 2) 冻结词汇表：读一律 query，page/list/detail/overview/menu 不得再出现（§3.4）
badact=$(q "SELECT COALESCE(string_agg(DISTINCT permission, ' '), '') FROM system_menus WHERE permission ~ ':(page|list|detail|overview|menu)$'")
[ -z "$badact" ] && pass "动作词合规：读已统一为 query，无 page/list/detail/overview/menu" || fail "动作词偏离: $badact"
# 3) 死授权：启用菜单里的 permission 必须在后端 @Permission 里存在（§3.5 约束 1）
#    模块源码路径沿用本 harness 一贯的仓库布局假设（与 gradle 的 ../../Neton 同源）
MODSRC="$HERE/../../Neton"
if [ -d "$MODSRC" ]; then
  # gateway 模块在服务端仓 module-gateway/，其余是 Neton/ 下的通用模块
  for d in "$MODSRC"/neton-application-module-{system,infra,account,member,finance,platform} "$BACKEND_DIR/module-gateway"; do
    grep -rhoE '^[[:space:]]*@(neton\.core\.annotations\.)?Permission\("[^"]+"\)' "$d/src/commonMain/kotlin" 2>/dev/null | cut -d '"' -f2
  done | sort -u > /tmp/netonapi-backend-perms.txt
  q "SELECT DISTINCT permission FROM system_menus WHERE permission <> '' AND status = 1" | sort -u > /tmp/netonapi-menu-perms.txt
  dead=$(comm -13 /tmp/netonapi-backend-perms.txt /tmp/netonapi-menu-perms.txt | tr '\n' ' ')
  [ -z "$dead" ] && pass "无死授权：$(wc -l < /tmp/netonapi-menu-perms.txt | tr -d ' ') 个启用菜单权限全部能在后端找到接口" \
    || fail "死授权（菜单有、后端无，授了也调不通）: $dead"
else
  echo "  ⚠️  找不到模块源码目录，跳过死授权检查"
fi

# ══ S79 管理台信息架构与角色划分（V012）：菜单裁剪、排序、预置角色的真实权限隔离 ══
echo "[S79] 管理台菜单与预置角色"
# 1) 菜单：产品核心排第一，无关模块不进树，藏起来的支付回调补上了入口
top1=$(q "SELECT name FROM system_menus WHERE type=1 AND parent_id=0 AND status=1 ORDER BY sort LIMIT 1")
# 按 component 查，不按权限串：权限串会被改名迁移改掉，用它做断言会在「该停的没停」时静默通过
#（V012 就是这么漏掉转账/提现/冻结的 —— payment V002 先把 :list 改成了 :query）
gone=$(q "SELECT COUNT(*) FROM system_menus WHERE status=1 AND component IN (
  'platform/api/index','member/signin/config/index','pay/withdraw/index','pay/transfer/index',
  'pay/wallet/freeze/index','system/social/user/index','infra/file/index')")
# 「消息中心」与「短信管理」指向同一批 component，只能按权限串区分（保留短信、下架消息中心）
msgctr=$(q "SELECT COUNT(*) FROM system_menus WHERE status=1 AND permission LIKE 'system:message-%'")
deadpg=$(q "SELECT COUNT(*) FROM system_menus WHERE component IN ('pay/notify/index','pay/app/index') AND status=1")
leftget=$(q "SELECT COUNT(*) FROM system_menus WHERE permission ~ '^gateway:[a-z_]+:get$'")
gworder=$(q "SELECT string_agg(path, ',' ORDER BY sort) FROM system_menus WHERE type=2 AND status=1 AND parent_id=(SELECT id FROM system_menus WHERE name='AI 网关' AND type=1 AND parent_id=0)")
# V031 将两个旧钱包页换成财务中心的用户余额页，旧页和失效的授权都应下架。
oldwallet=$(q "SELECT COUNT(*) FROM system_menus WHERE status=1 AND component IN ('pay/wallet/balance/index','pay/wallet/rechargePackage/index')")
resolver=$(q "SELECT string_agg(r.code,',' ORDER BY r.code) FROM system_role_menus rm JOIN system_roles r ON rm.role_id=r.id JOIN system_menus m ON rm.menu_id=m.id WHERE m.permission='gateway:settlement:resolve' AND r.code <> 'super_admin'")
wallet=$(q "SELECT COUNT(*) FROM system_menus WHERE status=1 AND component='pay/consumption-balance/index' AND parent_id=(SELECT id FROM system_menus WHERE name='财务中心' AND type=1 AND parent_id=0)")
# 授权行不得指向已停用的菜单：留着不越权，但会让角色管理页面勾着一堆看不见的东西
ghost=$(q "SELECT COUNT(*) FROM system_role_menus rm JOIN system_menus m ON m.id=rm.menu_id JOIN system_roles r ON r.id=rm.role_id WHERE m.status=0 AND r.code <> 'super_admin'")
[ "$top1" = "AI 网关" ] && [ "$gone" = "0" ] && [ "$msgctr" = "0" ] && [ "$deadpg" = "0" ] && [ "$leftget" = "0" ] && [ "$wallet/$oldwallet/$resolver" = "1/0/finance" ] && [ "$ghost" = "0" ] \
  && [ "$gworder" = "overview,log,channel,price,user-price,token,group,redemption,settlement" ] \
  && pass "菜单：AI 网关排第一且内部按使用频率排序，6 类无关页面下架，两个后端 404 的死页面也下架，权限动词无 :get 残留" \
  || fail "菜单: 第一组=$top1 无关页残留=$gone 消息中心残留=$msgctr 死页面残留=$deadpg 残留get=$leftget 余额页/旧钱包/复核角色=$wallet/$oldwallet/$resolver 幽灵授权=$ghost 网关顺序=$gworder"

# 2) 四个预置角色存在
roles=$(q "SELECT string_agg(code, ',' ORDER BY sort) FROM system_roles WHERE code<>'super_admin' AND status=1")
[ "$roles" = "gateway_ops,finance,support,readonly" ] && pass "预置四个角色（网关运营 / 财务 / 客服 / 只读）" || fail "预置角色: $roles"

# 3) 端到端：建真实用户 → 绑客服角色 → 登录 → 权限计算链路
#    这里不查 SQL 而是走 /get-permission-info，因为要验的正是「角色 → 菜单 → 权限」这条链路本身
for rc in support finance gateway_ops; do
  uc=$(curl -s --max-time 30 -o /tmp/ng-u-$rc.json -w "%{http_code}" -X POST "$U/admin/system/user/create" -H "Authorization: Bearer $GJWT" -H "$CT" \
    -d "{\"username\":\"s79$rc\",\"password\":\"s79pass123\",\"nickname\":\"S79 $rc\"}")
  uid=$(python3 -c "import sys,json;print(json.load(open('/tmp/ng-u-$rc.json')).get('data',''))" 2>/dev/null)
  q "INSERT INTO system_user_roles (user_id, role_id, created_at) SELECT $uid, id, 0 FROM system_roles WHERE code='$rc'" >/dev/null
  jwt=$(curl -s --max-time 30 -X POST "$U/admin/system/auth/login" -H "$CT" -d "{\"username\":\"s79$rc\",\"password\":\"s79pass123\"}" | python3 -c "import sys,json;print(json.load(sys.stdin).get('data',{}).get('accessToken',''))" 2>/dev/null)
  curl -s --max-time 10 "$U/admin/system/auth/get-permission-info" -H "Authorization: Bearer $jwt" -o /tmp/ng-pi-$rc.json
  eval "JWT_$rc=\$jwt"
  [ "$uc" = "200" ] && [ -n "$jwt" ] || fail "S79 建 $rc 用户失败: HTTP=$uc uid=$uid"
done
has() { python3 -c "import sys,json;print('yes' if '$2' in json.load(open('/tmp/ng-pi-$1.json'))['data']['permissions'] else 'no')" 2>/dev/null; }
menus() { python3 -c "import sys,json;print(','.join(m['name'] for m in json.load(open('/tmp/ng-pi-$1.json'))['data']['menus']))" 2>/dev/null; }
sup_ok=$(has support gateway:quota:grant); sup_no=$(has support gateway:channel:update); sup_menu=$(menus support)
[ "$sup_ok" = "yes" ] && [ "$sup_no" = "no" ] && [ "$sup_menu" = "AI 网关,会员中心,财务中心" ] \
  && pass "客服：能发放额度（客诉补偿），改不了上游渠道；侧栏只有三组业务菜单" \
  || fail "客服权限: 发额度=$sup_ok 改渠道=$sup_no 菜单=$sup_menu"
fin_pay=$(has finance pay:channel:create); fin_order=$(has finance pay:order:query)
[ "$fin_pay" = "yes" ] && [ "$fin_order" = "yes" ] \
  && pass "财务拿得到收款通道与支付订单（充值链路的配置前提）" || fail "财务缺支付权限: 建渠道=$fin_pay 查订单=$fin_order"
fin_ok=$(has finance gateway:price:update); fin_no=$(has finance gateway:channel:update)
ops_ok=$(has gateway_ops gateway:channel:update); ops_no=$(has gateway_ops gateway:price:update)
[ "$fin_ok" = "yes" ] && [ "$fin_no" = "no" ] && [ "$ops_ok" = "yes" ] && [ "$ops_no" = "no" ] \
  && pass "财务与运营互不越界：财务改价不改渠道，运营改渠道不改价" \
  || fail "职责隔离: 财务(改价=$fin_ok 改渠道=$fin_no) 运营(改渠道=$ops_ok 改价=$ops_no)"

# 4) 负向：权限不是只在前端藏按钮，后端必须真拦
deny=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/channel/create" -H "Authorization: Bearer $JWT_support" -H "$CT" \
  -d '{"name":"s79-should-fail","type":"openai_compatible","baseUrl":"http://127.0.0.1:1","keys":["k"]}')
allow=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X GET "$U/admin/gateway/usage-log/page?pageNo=1&pageSize=1" -H "Authorization: Bearer $JWT_support")
created=$(q "SELECT COUNT(*) FROM gateway_channels WHERE name='s79-should-fail'")
[ "$deny" != "200" ] && [ "$created" = "0" ] && pass "后端真拦：客服建渠道被拒（HTTP=${deny}），库里没有多出渠道行" \
  || fail "越权没拦住: 建渠道 HTTP=$deny 库里行数=${created}（查日志 HTTP=${allow}）"


# ══ S93 定价规则与用户价目表（docs/gateway-pricing-spec.md §4.3）══
# 查价 = 用户规则 ?: 分组规则 ?: 平台价 × 分组倍率；以官方价为锚；命中折扣 / 固定价不乘分组倍率；
# RULES_ONLY 模型只对有规则的用户 / 分组可用；保存时亏本拒绝；本进程写入立即生效（长 TTL 下验证）。
echo "[S93] 定价规则：官方价折扣 / 固定价 / 仅开放、优先级、亏本拦截、限定开放、缓存失效"
[ -n "$GJWT" ] || GJWT=$(admin_jwt)
seed_reset; fake ok 9993; sleep 1
q "DELETE FROM gateway_price_rules;
   DELETE FROM gateway_groups WHERE code='vip93';
   INSERT INTO gateway_groups (code,name,ratio,description,selectable,deleted,created_at,updated_at) VALUES ('vip93','VIP 93','0.9',NULL,0,0,0,0);
   INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('c93','openai_compatible','http://127.0.0.1:9993','default,vip93','m-93,m-93r,m-93t',1,1,1,30000,90000,'0.5',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='c93'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,access,deleted,created_at,updated_at) VALUES
     ('m-93','2.5','10','0','0',5000,'manual','ALL',0,0,0),
     ('m-93r','2.5','10','0','0',5000,'manual','RULES_ONLY',0,0,0),
     ('m-93t','2.5','10','0','0',5000,'manual','ALL',0,0,0);
   UPDATE gateway_model_prices SET tiers='[{\"maxPromptTokens\":200000,\"input\":\"2.5\",\"output\":\"10\",\"cacheRead\":\"0\",\"cacheWrite\":\"0\"},{\"maxPromptTokens\":null,\"input\":\"5\",\"output\":\"20\",\"cacheRead\":\"0\",\"cacheWrite\":\"0\"}]' WHERE model='m-93t';
   UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH';" >/dev/null
relay93() { curl -s --max-time 20 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d "{\"model\":\"$1\",\"messages\":[]}"; }
charged93() { q "SELECT charged FROM gateway_usage_logs WHERE request_model='$1' ORDER BY id DESC LIMIT 1"; }
rule93() { curl -s --max-time 10 -o "$GB" -w "%{http_code}" -X PUT "$U/admin/gateway/price-rule/save" -H "Authorization: Bearer $GJWT" -H "$CT" -d "$1"; }
near() { [ -n "$1" ] && [ -n "$2" ] && [ $(( $1 > $2 ? $1 - $2 : $2 - $1 )) -le 2 ]; }
U93=1
# (a) 基线：default 组、无规则 → 平台价（加价率 1）× 1
b0=$(relay93 m-93); sleep 1; base=$(charged93 m-93)
# (b) 用户规则：官方价 6 折 → 实付 = 基线 × 0.6
r1=$(rule93 "{\"subjectType\":\"USER\",\"subjectId\":\"$U93\",\"model\":\"m-93\",\"mode\":\"OFFICIAL_DISCOUNT\",\"discount\":\"0.6\"}")
b1=$(relay93 m-93); sleep 1; c1=$(charged93 m-93)
[ "$b0" = "200" ] && [ -n "$base" ] && [ "$base" -gt 0 ] && [ "$r1" = "200" ] && [ "$b1" = "200" ] && near "$c1" "$((base*6/10))" \
  && pass "用户规则官方价 6 折：基线 ${base} → ${c1}（= 官方价 × 0.6）" \
  || fail "用户规则不对: 基线=${b0}/${base} 保存=${r1} 规则后=${b1}/${c1}(期望≈$((${base:-0}*6/10))) body=$(head -c 200 "$GB")"
# (c) 亏本拦截：渠道成本是官方价 5 折，约定 4 折必须拒绝，预览给出 LOSS
lossp=$(curl -s --max-time 10 -X POST "$U/admin/gateway/price-rule/preview" -H "Authorization: Bearer $GJWT" -H "$CT" \
  -d "{\"subjectType\":\"USER\",\"subjectId\":\"$U93\",\"model\":\"m-93\",\"mode\":\"OFFICIAL_DISCOUNT\",\"discount\":\"0.4\"}" | python3 -c "import sys,json;print(json.load(sys.stdin)['data']['status'])" 2>/dev/null)
loss=$(rule93 "{\"subjectType\":\"USER\",\"subjectId\":\"$U93\",\"model\":\"m-93\",\"mode\":\"OFFICIAL_DISCOUNT\",\"discount\":\"0.4\"}")
lossbody=$(grep -c MODEL_PRICE_BELOW_COST "$GB")
still=$(q "SELECT discount FROM gateway_price_rules WHERE subject_type='USER' AND subject_id='$U93' AND model='m-93'")
[ "$lossp" = "LOSS" ] && [ "$loss" = "409" ] && [ "$lossbody" -ge 1 ] && [ "$still" = "0.6" ] \
  && pass "亏本拦截：成本 5 折、约定 4 折 → 预览 ${lossp}、保存 ${loss} MODEL_PRICE_BELOW_COST，库里仍是 ${still}" \
  || fail "亏本没拦住: 预览=${lossp}(期望LOSS) 保存=${loss}(期望409) 机器码=${lossbody} 库里=${still}(期望0.6)"
# (d) 优先级与分组规则：Key 指定到 vip93（倍率 0.9），分组对 m-93 固定价 8 折；用户规则仍优先；删掉用户规则后走分组固定价（不乘 0.9）
q "UPDATE gateway_tokens SET group_override='vip93', group_assigned=1 WHERE key_hash='$TOKEN_HASH'" >/dev/null
g1=$(rule93 '{"subjectType":"GROUP","subjectId":"vip93","model":"m-93","mode":"FIXED","prices":"{\"input\":\"2\",\"output\":\"8\"}"}')
b2=$(relay93 m-93); sleep 1; c2=$(charged93 m-93)
del=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X DELETE "$U/admin/gateway/price-rule/delete?subjectType=USER&subjectId=$U93&model=m-93" -H "Authorization: Bearer $GJWT")
b3=$(relay93 m-93); sleep 1; c3=$(charged93 m-93)
b4=$(relay93 m-93t); sleep 1; c4=$(charged93 m-93t)
[ "$g1" = "200" ] && near "$c2" "$((base*6/10))" && [ "$del" = "200" ] && near "$c3" "$((base*8/10))" && [ "$b4" = "200" ] && near "$c4" "$((base*9/10))" \
  && pass "优先级：用户规则 ${c2}（6 折）> 分组固定价 ${c3}（8 折，不乘分组 0.9）；无规则模型 ${c4} = 平台价 × 0.9" \
  || fail "优先级不对: 分组规则保存=${g1} 有用户规则=${b2}/${c2}(期望≈$((${base:-0}*6/10))) 删用户规则=${del} 分组固定价=${b3}/${c3}(期望≈$((${base:-0}*8/10))) 无规则=${b4}/${c4}(期望≈$((${base:-0}*9/10))) body=$(head -c 160 "$GB")"
# (e) 分档模型不能用固定价
tier=$(rule93 '{"subjectType":"GROUP","subjectId":"vip93","model":"m-93t","mode":"FIXED","prices":"{\"input\":\"2\",\"output\":\"8\"}"}')
tierbody=$(grep -c PRICE_RULE_FIXED_TIERED "$GB")
[ "$tier" = "400" ] && [ "$tierbody" -ge 1 ] && pass "分档模型拒绝固定价：${tier} PRICE_RULE_FIXED_TIERED" || fail "分档模型固定价没拦: ${tier} body=$(head -c 160 "$GB")"
# (f) 限定开放：RULES_ONLY 的 m-93r 没规则时 /v1/models 不列、公开目录不列、转发 404；给用户一条「仅开放」规则后可用
lsA=$(curl -s --max-time 10 "$U/v1/models" -H "$AUTH" | grep -c '"m-93r"')
pubA=$(curl -s --max-time 10 "$U/app/gateway/model/list" | grep -c '"m-93r"')
rA=$(relay93 m-93r)
op=$(rule93 "{\"subjectType\":\"USER\",\"subjectId\":\"$U93\",\"model\":\"m-93r\",\"mode\":\"PLATFORM\"}")
lsB=$(curl -s --max-time 10 "$U/v1/models" -H "$AUTH" | grep -c '"m-93r"')
pubB=$(curl -s --max-time 10 "$U/app/gateway/model/list" | grep -c '"m-93r"')
rB=$(relay93 m-93r); sleep 1; cB=$(charged93 m-93r)
[ "$lsA" = "0" ] && [ "$pubA" = "0" ] && [ "$rA" = "404" ] && [ "$op" = "200" ] && [ "$lsB" = "1" ] && [ "$pubB" = "0" ] && [ "$rB" = "200" ] && near "$cB" "$((base*9/10))" \
  && pass "限定开放：无规则时 /v1/models=${lsA}、公开目录=${pubA}、转发=${rA}；仅开放规则后 /v1/models=${lsB}、转发=${rB}、按平台价 × 0.9 = ${cB}，公开目录仍=${pubB}" \
  || fail "限定开放不对: 前 v1=${lsA} pub=${pubA} relay=${rA}(期望0/0/404) 开放=${op} 后 v1=${lsB} pub=${pubB} relay=${rB}/${cB}(期望1/0/200/≈$((${base:-0}*9/10)))"
# (g) 我的价目表：与转发同一口径
mine=$(curl -s --max-time 10 "$U/app/gateway/pricebook/mine" -H "Authorization: Bearer $UJWT" | python3 -c "
import sys,json
d=json.load(sys.stdin)['data']; rows={r['model']:r for g in d if g['groupCode']=='vip93' for r in g['rows']}
print(rows.get('m-93',{}).get('source'), rows.get('m-93',{}).get('discountBp'), rows.get('m-93r',{}).get('source'))" 2>/dev/null)
[ "$mine" = "GROUP 8000 USER" ] && pass "我的价目表：m-93 来源分组约定、官方价 8 折；m-93r 来源用户规则（${mine}）" || fail "我的价目表不对: '${mine}'(期望 'GROUP 8000 USER')"
# (h) 用户自助接口没有写规则的路由
appw=$(curl -s --max-time 10 -o /dev/null -w "%{http_code}" -X PUT "$U/app/gateway/price-rule/save" -H "Authorization: Bearer $UJWT" -H "$CT" -d '{}')
[ "$appw" = "404" ] && pass "app 组没有定价规则写路由(${appw})" || fail "app 组暴露了定价规则写路由: ${appw}"
# (i) 缓存：长 TTL 下，直接改库要等 TTL；管理端写入立即生效
stop_app; boot_app NETONAPI_PRICEBOOK_TTL_MILLIS=600000 NETONAPI_QUOTA_PER_PRICE_UNIT=1000
relay93 m-93t >/dev/null; sleep 1; w0=$(charged93 m-93t)
q "UPDATE gateway_model_prices SET input_price='25', output_price='100', tiers=NULL WHERE model='m-93t'" >/dev/null
relay93 m-93t >/dev/null; sleep 1; w1=$(charged93 m-93t)
api=$(rule93 '{"subjectType":"GROUP","subjectId":"vip93","model":"m-93t","mode":"OFFICIAL_DISCOUNT","discount":"0.7"}')
relay93 m-93t >/dev/null; sleep 1; w2=$(charged93 m-93t)
q "DELETE FROM gateway_price_rules; UPDATE gateway_tokens SET group_override=NULL, group_assigned=0 WHERE key_hash='$TOKEN_HASH'" >/dev/null
[ "$w1" = "$w0" ] && [ "$api" = "200" ] && near "$w2" "$((base*70/10))" \
  && pass "缓存：长 TTL 下直接改库不生效（${w0}→${w1}），管理端写规则立即生效（→${w2} = 新官方价 × 0.7）" \
  || fail "缓存失效不对: 改库前=${w0} 改库后=${w1}(期望不变) 规则=${api} 规则后=${w2}(期望≈$((${base:-0}*70/10)))"
stop_app; boot_app NETONAPI_QUOTA_PER_PRICE_UNIT=1000

# ══ S94 非流式长回答不被网关截断 ══
# 非流式请求要等上游整段生成完才有响应：推理模型、长回答经常超过 30 秒。框架 HTTP 服务默认 [http] timeout=30000，
# 超时就 504 —— 用户拿不到结果，上游照样收钱，我们却没扣到费。application.conf 把它放到 600000（与上游客户端总上限一致）。
echo "[S94] 非流式长回答（上游 35 秒才返回）不被网关截断，照常扣费"
seed_reset; SLOW_DELAY=35 fake slowok 9894; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('slow94','openai_compatible','http://127.0.0.1:9894','default','m-slow94',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='slow94'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,listed,deleted,created_at,updated_at) VALUES ('m-slow94','1','2','0','0',1000,'manual',1,0,0,0);" >/dev/null
t94=$(date +%s)
c94=$(curl -s --max-time 120 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-slow94","max_tokens":500,"messages":[{"role":"user","content":"hi"}]}')
d94=$(( $(date +%s) - t94 ))
ch94=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-slow94' AND status='ok' AND charged=2000" 1 50)
[ "$c94" = "200" ] && [ "$d94" -ge 34 ] && [ "$ch94" = "1" ] \
  && pass "上游 35 秒才返回的非流式请求：HTTP ${c94}、耗时 ${d94}s，结算 1 行、按 1000+500 tokens 扣 2000 μUSD" \
  || fail "长回答被截断或没扣费: HTTP=${c94}(期望200) 耗时=${d94}s 结算行=${ch94}(期望1) body=$(head -c 160 "$GB" 2>/dev/null)"

# ══ S95 上游 404 model_not_found → 换渠道，不计 Key 失败、不把上游原文透给用户 ══
# new-api 类中转站对「你这把 Key 的分组里没有这个模型」回 404 model_not_found。这是渠道服务不了它，不是用户请求错了：
# 换下一条渠道；Key 对别的模型照样能用，不能计失败（否则被自动停用）；全部失败时回通用 503，不透出上游请求号。
echo "[S95] 上游 404 model_not_found：换到下一条渠道成功、不计 Key 失败；全部如此则 503 且不透出上游原文"
seed_reset; fake err404model 9883; fake ok 9884; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
     ('nf95','openai_compatible','http://127.0.0.1:9883','default','m-nf95,m-nf95b',10,1,1,30000,90000,'1.0',0,0,0),
     ('ok95','openai_compatible','http://127.0.0.1:9884','default','m-nf95',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES
     ((SELECT id FROM gateway_channels WHERE name='nf95'),'k',1,0,0,0,0), ((SELECT id FROM gateway_channels WHERE name='ok95'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,listed,deleted,created_at,updated_at) VALUES
     ('m-nf95','1','2','0','0',1000,'manual',1,0,0,0), ('m-nf95b','1','2','0','0',1000,'manual',1,0,0,0);" >/dev/null
a95=$(curl -s --max-time 30 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-nf95","max_tokens":50,"messages":[{"role":"user","content":"hi"}]}')
e95=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-nf95' AND error_code='upstream_model_not_found'" 1 30)
o95=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-nf95' AND status='ok'" 1 30)
f95=$(q "SELECT fail_count FROM gateway_channel_keys WHERE channel_id=(SELECT id FROM gateway_channels WHERE name='nf95')")
b95=$(curl -s --max-time 30 -o "$GB" -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d '{"model":"m-nf95b","max_tokens":50,"messages":[{"role":"user","content":"hi"}]}')
leak95=$(grep -c "request id" "$GB" 2>/dev/null)
[ "$a95" = "200" ] && [ "$e95" = "1" ] && [ "$o95" = "1" ] && [ "$f95" = "0" ] && [ "$b95" = "503" ] && [ "$leak95" = "0" ] \
  && pass "404 model_not_found 换渠道：HTTP ${a95}（错误行 ${e95}、成功行 ${o95}）、Key 失败计数 ${f95}；唯一渠道也是 404 时 HTTP ${b95}、不透出上游原文" \
  || fail "404 换渠道不对: 有备用=${a95}(期望200) 错误行=${e95} 成功行=${o95} Key失败=${f95}(期望0) 无备用=${b95}(期望503) 透出=${leak95} body=$(head -c 160 "$GB" 2>/dev/null)"

# ══ S96 Gemini 流式入站 → OpenAI 兼容上游：上游必须收到 stream:true，客户端收到 Gemini 形状的流 ══
# Gemini 的「流式」写在路径上（:streamGenerateContent），请求体没有 stream 字段；转成 OpenAI 时不补，上游回非流式 JSON，
# 网关却按 SSE 解析 —— 客户端拿到一个 200 的空流（线上真实上游实测踩到）。
echo "[S96] Gemini 流式入站打到 OpenAI 兼容上游：返回 Gemini 形状的流且带内容"
seed_reset; fake ok 9882; sleep 1
q "INSERT INTO gateway_channels (name,type,base_url,groups,models,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES ('gs96','openai_compatible','http://127.0.0.1:9882','default','m-gs96',1,1,1,30000,90000,'1.0',0,0,0);
   INSERT INTO gateway_channel_keys (channel_id,api_key,status,fail_count,deleted,created_at,updated_at) VALUES ((SELECT id FROM gateway_channels WHERE name='gs96'),'k',1,0,0,0,0);
   INSERT INTO gateway_model_prices (model,input_price,output_price,cache_read_price,cache_write_price,default_max_output_tokens,source,listed,deleted,created_at,updated_at) VALUES ('m-gs96','1','2','0','0',1000,'manual',1,0,0,0);" >/dev/null
gs96=$(curl -sN --max-time 30 -X POST "$U/v1beta/models/m-gs96:streamGenerateContent?alt=sse" -H "x-goog-api-key: ${TOKEN_PLAINTEXT}" -H "$CT" -d '{"contents":[{"role":"user","parts":[{"text":"hi"}]}]}')
fr96=$(printf '%s' "$gs96" | grep -c '"candidates"')
ok96=$(wait_rows "SELECT COUNT(*) FROM gateway_usage_logs WHERE request_model='m-gs96' AND status='ok' AND stream=1" 1 30)
[ "$fr96" -ge 1 ] && [ "$ok96" = "1" ] \
  && pass "Gemini 流式 → OpenAI 上游：${fr96} 帧 Gemini candidates，结算 1 行（stream=1）" \
  || fail "Gemini 流式跨协议不对: 帧=${fr96}(期望≥1) 结算行=${ok96}(期望1) body=$(printf '%s' "$gs96" | head -c 200)"

source "$HERE/settlement-regression.sh"

echo "═══ 结果：$PASS passed, $FAIL failed ═══"
[ "$FAIL" -eq 0 ] || { echo "详细日志见 $LOGS/"; exit 1; }

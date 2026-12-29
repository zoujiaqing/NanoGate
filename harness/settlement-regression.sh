# 由 run.sh 载入，使用它创建的隔离数据库、Redis、网关与管理员会话。
echo "[S97] 零缓存采购价、备用渠道和真实结算"
seed_reset
fake review 9998
q "INSERT INTO gateway_channels(name,type,base_url,groups,models,cost_discount,cost_source,priority)
   VALUES ('review','openai_compatible','http://127.0.0.1:9998','default','m-cache,m-empty,m-zero','1','manual',100);
   INSERT INTO gateway_channel_keys(channel_id,api_key) SELECT id,'k' FROM gateway_channels;
   INSERT INTO gateway_model_prices(model,input_price,output_price,cache_read_price,default_max_output_tokens)
   VALUES ('m-cache','2','3','0.2',5000), ('m-empty','2','3','0.2',5000), ('m-zero','2','3','0.2',5000);
   INSERT INTO gateway_channel_model_costs(channel_id,model,input_price,output_price,cache_read_price,source)
   SELECT id,'m-cache','1','2','0','manual' FROM gateway_channels;" >/dev/null
preview97=$(curl -fsS --max-time 12 "$U/admin/gateway/price/check" -H "Authorization: Bearer $GJWT" | python3 -c '
import json,sys
r=next(x for x in json.load(sys.stdin)["data"]["rows"] if x["model"]=="m-cache")
w=r["worst"]
print(r["status"],w["dimension"],w["revenue"],w["cost"],w["marginBp"])')
relay97() {
    curl -sS --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/v1/chat/completions" -H "$AUTH" -H "$CT" -d "{\"model\":\"$1\",\"messages\":[]}"
}
[ "$preview97" = "LOSS cacheRead 200000 1000000 -40000" ] && [ "$(relay97 m-cache)" = 503 ] &&
  [ "$(q "SELECT count(*) FROM gateway_settlements WHERE status='RELEASED' AND channel_id IS NULL")" = 1 ] \
  && pass "缓存缺价回退到输入价，体检 -400%，调用前拦截" || fail "缓存成本口径错误 $preview97"
q "INSERT INTO gateway_channels(name,type,base_url,groups,models,cost_discount,cost_source,priority)
   VALUES ('safe','openai_compatible','http://127.0.0.1:9998','default','m-cache','0.5','official',1);
   INSERT INTO gateway_channel_keys(channel_id,api_key) SELECT id,'k' FROM gateway_channels WHERE name='safe';" >/dev/null
[ "$(relay97 m-cache)" = 200 ] && [ "$(wait_rows "SELECT count(*) FROM gateway_usage_logs l JOIN gateway_channels c ON c.id=l.channel_id WHERE c.name='safe' AND l.charged=200 AND l.cost=100" 1)" = 1 ] \
  && pass "跳过高优先级亏损路线，安全渠道缓存命中实收 200 成本 100" || fail "备用渠道结算错误"

echo "[S98] 用量缺失、零用量、人工结算、释放和并发幂等"
seed97=$(q "SELECT id FROM gateway_tokens WHERE key_hash='$TOKEN_HASH'")
q "DELETE FROM gateway_meter_decisions; DELETE FROM gateway_meter_evidence; DELETE FROM gateway_usage_logs; DELETE FROM finance_consumption_transactions; DELETE FROM gateway_settlements;
   UPDATE gateway_tokens SET quota_used=0 WHERE id=$seed97;
   UPDATE finance_consumption_accounts SET balance=100000000 WHERE user_id=1;" >/dev/null
[ "$(relay97 m-empty)" = 200 ] && [ "$(relay97 m-zero)" = 200 ] &&
  [ "$(wait_rows "SELECT count(*) FROM gateway_settlements WHERE status='MANUAL_REVIEW'" 2)" = 2 ] &&
  [ "$(q "SELECT count(*) FROM gateway_usage_logs")" = 0 ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE t.id=$seed97 AND balance=100000000 AND reserved_balance=quota_reserved AND quota_reserved>0")" = 1 ] \
  && pass "没有可信用量时保留双预留，不生成零元账单" || fail "缺失用量未进入复核"
empty98=$(q "SELECT settlement_id FROM gateway_settlements WHERE request_model='m-empty'")
zero98=$(q "SELECT settlement_id FROM gateway_settlements WHERE request_model='m-zero'")
review98() {
    curl -sS --max-time 15 -o /dev/null -w "%{http_code}" -X POST "$U/admin/gateway/settlement/resolve" -H "Authorization: Bearer $GJWT" -H "$CT" \
      -d "{\"settlementId\":\"$1\",\"action\":\"$2\",\"reason\":\"invoice 98\",\"promptTokens\":$3,\"completionTokens\":0}"
}
[ "$(review98 "$empty98" FINALIZE 0)" = 400 ] && pass "禁止未核实用量直接扣费" || fail "空用量裁决未拒绝"
q "UPDATE gateway_model_prices SET input_price='20' WHERE model='m-empty'" >/dev/null
# 强制最后一条审计写入失败。扣款、两侧预留、用量、流水和状态应全部回滚。
q "ALTER TABLE gateway_settlement_reviews ADD CONSTRAINT test_review_rollback CHECK (settlement_id <> '$empty98')" >/dev/null
rollback98=$(review98 "$empty98" FINALIZE 1000)
q "ALTER TABLE gateway_settlement_reviews DROP CONSTRAINT test_review_rollback" >/dev/null
[ "$rollback98" != 200 ] && [ "$(q "SELECT count(*) FROM gateway_usage_logs")" = 0 ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_transactions")" = 0 ] &&
  [ "$(q "SELECT status FROM gateway_settlements WHERE settlement_id='$empty98'")" = MANUAL_REVIEW ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE t.id=$seed97 AND balance=100000000 AND quota_used=0 AND reserved_balance=quota_reserved AND quota_reserved=(SELECT SUM(reserved_amount) FROM gateway_settlements)")" = 1 ] \
  && pass "审计写失败时状态、流水、用量、余额和预留全部回滚" || fail "人工裁决事务回滚异常 HTTP=$rollback98"
review98 "$empty98" FINALIZE 1000 >"$WORK/a98" & pid98=$!
code98=$(review98 "$empty98" FINALIZE 1000)
wait "$pid98"
[ "$code98/$(cat "$WORK/a98")" = 200/200 ] && [ "$(review98 "$empty98" RELEASE 0)" = 409 ] &&
  [ "$(review98 "$empty98" FINALIZE 999)" = 409 ] && [ "$(review98 "$zero98" RELEASE 0)" = 200 ] &&
  [ "$(review98 "$zero98" RELEASE 0)" = 200 ] &&
  [ "$(q "SELECT count(*) FROM gateway_settlement_reviews WHERE settlement_id IN ('$empty98','$zero98') AND actor_id>0")" = 2 ] &&
  [ "$(q "SELECT count(*) FROM gateway_usage_logs WHERE charged=2000 AND cost=2000 AND prompt_tokens=1000")" = 1 ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE type='consume'")" = 1 ] &&
  [ "$(q "SELECT balance,reserved_balance,quota_used,quota_reserved FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE t.id=$seed97")" = "99998000|0|2000|0" ] \
  && pass "按冻结价格扣款一次，重复提交幂等、矛盾裁决拒绝、释放不扣款、审计两行" || fail "人工裁决账务错误 HTTP=$code98/$(cat "$WORK/a98")"

if [ "${NETONAPI_ADMIN_REVIEW_E2E:-0}" = 1 ]; then source "$HERE/admin-review.sh"; fi

echo "[S99] 无人工 tick 时调度器实际恢复，包含在途保护"
seed_reset
stop_app
q "INSERT INTO gateway_settlements(settlement_id,user_id,token_id,request_model,endpoint,status,reserved_amount,pricing_snapshot,created_at,updated_at)
   VALUES ('auto99',1,$seed97,'m-x','/v1/chat/completions','RESERVED',4000,'{}',0,0),
          ('stuck99',1,$seed97,'m-x','/v1/chat/completions','UPSTREAM_STARTED',6000,'{}',(extract(epoch FROM now())*1000)::bigint-2400000,0),
          ('release99',1,$seed97,'m-x','/v1/chat/completions','RELEASE_PENDING',3000,'{}',0,0),
          ('final99',1,$seed97,'m-x','/v1/chat/completions','FINALIZE_PENDING',2000,'{}',0,0);
   UPDATE gateway_settlements SET charged=900,cost=600,usage_json='{}',prompt_tokens=300,outcome='ok' WHERE settlement_id='final99';
   UPDATE finance_consumption_accounts SET reserved_balance=15000 WHERE user_id=1;
   UPDATE gateway_tokens SET quota_reserved=15000 WHERE id=$seed97;" >/dev/null
boot_app
GJWT=$(admin_jwt)
[ "$(wait_rows "SELECT count(*) FROM gateway_settlements WHERE status IN ('RELEASED','MANUAL_REVIEW','FINALIZED')" 4 370)" = 4 ] &&
  [ "$(q "SELECT balance,reserved_balance,quota_reserved FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE t.id=$seed97")" = "99999100|6000|6000" ] &&
  [ "$(q "SELECT count(*) FROM gateway_usage_logs WHERE charged=900 AND cost=600 AND prompt_tokens=300")" = 1 ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE amount=-900 AND ref='settlement:final99'")" = 1 ] &&
  [ "$(q "SELECT quota_used FROM gateway_tokens WHERE id=$seed97")" = 900 ] &&
  [ "$(review98 stuck99 FINALIZE 100)" = 400 ] && [ "$(review98 stuck99 RELEASE 0)" = 200 ] \
  && pass "重启后自动完成待扣、待释放及未发送请求，已发送转人工，损坏快照禁止补扣" || fail "定时任务或坏快照复核失败"
metrics99=$(curl -fsS --max-time 5 "$U/metrics")
grep -Eq '^netonapi_settlements_last_scan_seconds [1-9][0-9]*$' <<< "$metrics99" &&
  grep -q '^netonapi_settlements_held_micro 0$' <<< "$metrics99" &&
  grep -q '^netonapi_settlements_oldest_seconds 0$' <<< "$metrics99" \
  && pass "恢复扫描有心跳，复核后积压金额与等待时长归零" || fail "恢复扫描指标异常"

echo "[S100] 预留不一致时回滚并退避，耗尽重试后复核"
seed_reset
q "INSERT INTO gateway_settlements(settlement_id,user_id,token_id,request_model,endpoint,status,reserved_amount,pricing_snapshot,created_at,updated_at)
   VALUES ('retry100',1,$seed97,'m-x','/v1/chat/completions','RELEASE_PENDING',4000,'{}',0,0);
   UPDATE finance_consumption_accounts SET reserved_balance=4000 WHERE user_id=1;
   UPDATE gateway_tokens SET quota_reserved=3000 WHERE id=$seed97;" >/dev/null
tick100() { curl -fsS --max-time 10 -o /dev/null -X POST "$U/admin/gateway/settlement/tick" -H "Authorization: Bearer $GJWT" -H "$CT" -d '{}'; }
tick100
r100=$(q "SELECT count(*) FROM gateway_settlements WHERE status='RELEASE_PENDING' AND attempts=1 AND next_retry_at>0 AND lease_owner IS NULL")
q "UPDATE gateway_settlements SET attempts=8,next_retry_at=0 WHERE settlement_id='retry100';" >/dev/null
tick100
[ "$r100" = 1 ] && [ "$(q "SELECT status,retry_action FROM gateway_settlements WHERE settlement_id='retry100'")" = "MANUAL_REVIEW|RELEASE" ] &&
  [ "$(q "SELECT balance,reserved_balance,quota_reserved FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE t.id=$seed97")" = "100000000|4000|3000" ] \
  && pass "预留不符不强制清零，每次任务计一次，耗尽后留待财务核实" || fail "重试或预留保护异常"

echo "[S101] 缺少计量的复核到期释放，账务冲突和已知金额受保护"
seed_reset
q "INSERT INTO gateway_settlements(settlement_id,user_id,token_id,request_model,endpoint,status,retry_action,reserved_amount,created_at,updated_at)
   SELECT k,1,$seed97,'m-x','/v1/chat/completions','MANUAL_REVIEW','FINALIZE',1000,
          (extract(epoch FROM now())*1000)::bigint - CASE WHEN k='young101' THEN 3300000 ELSE 3700000 END,0
   FROM (VALUES ('expired101'),('young101'),('known101'),('meter101')) AS ids(k);
   UPDATE gateway_settlements SET charged=500 WHERE settlement_id='known101';
   UPDATE gateway_settlements SET usage_json='{}',prompt_tokens=50 WHERE settlement_id='meter101';
   UPDATE finance_consumption_accounts SET reserved_balance=4000 WHERE user_id=1;
   UPDATE gateway_tokens SET quota_reserved=3000 WHERE id=$seed97;" >/dev/null
holds101() { q "SELECT balance,reserved_balance,quota_used,quota_reserved FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE t.id=$seed97"; }
tick100
[ "$(holds101)" = "100000000|4000|0|3000" ] &&
  [ "$(q "SELECT count(*) FROM gateway_settlements WHERE settlement_id='expired101' AND status='MANUAL_REVIEW' AND next_retry_at>0")" = 1 ] &&
  pass "不动用其他订单的预留" || fail "预留不符时自动释放未被阻止"
q "ALTER TABLE gateway_settlement_reviews ADD CONSTRAINT rollback101 CHECK (settlement_id <> 'expired101');
   UPDATE gateway_tokens SET quota_reserved=4000 WHERE id=$seed97;
   UPDATE gateway_settlements SET next_retry_at=0;" >/dev/null
tick100
[ "$(holds101)" = "100000000|4000|0|4000" ] &&
  [ "$(q "SELECT count(*) FROM gateway_settlements WHERE status='MANUAL_REVIEW'")" = 4 ] &&
  pass "系统裁决审计失败回滚" || fail "系统释放事务未回滚"
q "ALTER TABLE gateway_settlement_reviews DROP CONSTRAINT rollback101;
   UPDATE gateway_settlements SET next_retry_at=0;" >/dev/null
tick100 & pid101=$!
tick100
wait "$pid101"
tick100
[ "$(holds101)" = "100000000|3000|0|3000" ] &&
  [ "$(q "SELECT count(*) FROM gateway_settlements WHERE status='MANUAL_REVIEW' AND attempts=0")" = 3 ] &&
  [ "$(q "SELECT status FROM gateway_settlements WHERE settlement_id='expired101'")" = RELEASED ] &&
  [ "$(q "SELECT count(*) FROM gateway_settlement_reviews WHERE settlement_id='expired101' AND actor_id=0 AND action='RELEASE' AND charged=0 AND cost=0")" = 1 ] &&
  [ "$(review98 expired101 FINALIZE 500)" = 409 ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_transactions")" = 0 ] &&
  [ "$(q "SELECT count(*) FROM gateway_usage_logs")" = 0 ] &&
  pass "超时只释放一次，未到期和有计量或金额的订单保留，禁止事后扣款" || fail "到期释放或终态保护异常"

echo "[V041] 追加裁决、成本隔离、重复异常及终态保护"
seed_reset
q "INSERT INTO gateway_settlements(settlement_id,user_id,token_id,channel_id,request_model,endpoint,status,outcome,charged,cost,reserved_amount,created_at,updated_at)
SELECT 'v041-'||i,1,$seed97,88,'m-x','/v1/chat/completions','FINALIZED','partial',0,0,1000,(extract(epoch FROM now())*1000)::bigint,0 FROM generate_series(1,4) i;
UPDATE gateway_settlements SET charged=2,cost=4,outcome='ok' WHERE settlement_id='v041-4';" >/dev/null
meter41="$U/admin/gateway/settlement/metering"
report41() { curl -fsS --max-time 10 -H "Authorization: Bearer $GJWT" "$meter41?filter=$1&before=0&orderId=0"; }
decide41() { curl -sS --max-time 10 -o /dev/null -w "%{http_code}" -X POST "$meter41/decision" -H "Authorization: Bearer $GJWT" -H "$CT" -d "{\"sid\":\"v041-$1\",\"decision\":\"$2\",\"reason\":\"fixture\",\"amount\":$3}"; }
before41=$(holds101)
report41 pending | python3 -c 'import json,sys;r=json.load(sys.stdin);r=r.get("data",r);assert r["unknown"]==3 and r["margin"]==-2 and r["pending"]==4 and len(r["rows"])==4 and {a["dimension"] for a in r["alerts"]}=={"USER","KEY","CHANNEL"}' &&
 [ "$(decide41 4 ACK_LOSS null)" = 200 ] && [ "$(decide41 1 ACK_UNKNOWN null)" = 200 ] &&
 [ "$(decide41 1 ACK_UNKNOWN null)" != 200 ] && [ "$(decide41 1 ESTIMATED 7)" = 200 ] &&
 [ "$(q "select cost_status,cost from gateway_meter_report where sid='v041-1'")" = 'ESTIMATED|7' ] &&
 [ "$(decide41 1 RECONCILED 6)" = 200 ] && [ "$(decide41 1 RECONCILED 8)" != 200 ] &&
 [ "$(q "select cost_status,cost,original_cost from gateway_meter_report where sid='v041-1'")" = 'RECONCILED|6|0' ] &&
 [ "$(q "select count(*) from gateway_meter_decisions")" = 4 ] &&
 [ "$(holds101)" = "$before41" ] && [ "$(q 'select count(*) from finance_consumption_transactions')" = 0 ] &&
 pass "成本裁决独立于 Finance，已核对成本不可覆盖" || fail "V041 成本裁决或异常聚合错误"

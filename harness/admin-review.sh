# Loaded only by S98, on the newly created harness database.
q "INSERT INTO account_users (id,username,nickname,status,deleted,created_at,updated_at)
   VALUES (941001,'canary_manual_rc','Manual billing fixture',1,0,0,0);
   INSERT INTO system_users (username,password_hash,nickname,status,created_at,updated_at)
   SELECT 'review_'||r.code,u.password_hash,r.code,1,0,0 FROM system_users u CROSS JOIN system_roles r
   WHERE u.id=1 AND r.code IN ('readonly','finance');
   INSERT INTO system_user_roles (user_id,role_id,created_at)
   SELECT u.id,r.id,0 FROM system_roles r JOIN system_users u ON u.username='review_'||r.code
   WHERE r.code IN ('readonly','finance');
   UPDATE gateway_model_prices SET input_price='2' WHERE model='m-empty';" >/dev/null || exit 1
[ "$(relay97 m-empty)" = 200 ] && [ "$(relay97 m-zero)" = 200 ] &&
  [ "$(wait_rows "SELECT count(*) FROM gateway_settlements WHERE status='MANUAL_REVIEW'" 2)" = 2 ] || exit 1
charge_ui=$(q "SELECT settlement_id FROM gateway_settlements WHERE request_model='m-empty' AND status='MANUAL_REVIEW'")
release_ui=$(q "SELECT settlement_id FROM gateway_settlements WHERE request_model='m-zero' AND status='MANUAL_REVIEW'")
q "UPDATE gateway_model_prices SET input_price='20' WHERE model='m-empty';" >/dev/null
NETONAPI_TEST_CREDIT=1 node "$HERE/admin-review.mjs" "$PORT" "$charge_ui" "$release_ui" &&
  [ "$(q "SELECT count(*),sum(amount),count(distinct ref) FROM finance_consumption_transactions t JOIN system_users u ON t.operator_id=u.id WHERE u.username='review_finance' AND t.user_id=941001 AND t.remark='fixture invoice '||substring(ref FROM 7)")" = "3|1000002|3" ] &&
  [ "$(q "SELECT balance,reserved_balance FROM finance_consumption_accounts WHERE user_id=941001")" = "1000002|0" ] &&
  [ "$(q "SELECT count(*) FROM gateway_settlement_reviews v JOIN system_users u ON u.id=v.actor_id WHERE u.username='review_finance' AND v.reason='test invoice '||v.settlement_id AND ((v.settlement_id='$charge_ui' AND v.action='FINALIZE' AND v.charged=2000 AND v.cost=2000) OR (v.settlement_id='$release_ui' AND v.action='RELEASE' AND v.charged=0 AND v.cost=0))")" = 2 ] &&
  [ "$(q "SELECT count(*),sum(amount) FROM finance_consumption_transactions WHERE ref IN ('settlement:$charge_ui','settlement:$release_ui')")" = "1|-2000" ] &&
  [ "$(q "SELECT balance,reserved_balance,quota_used,quota_reserved FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE t.id=$seed97")" = "99996000|0|4000|0" ] &&
  pass "财务浏览器复核通过，两侧预留清零，冻结价格扣款一次，释放不扣款" || fail "财务浏览器复核或账务核对失败"

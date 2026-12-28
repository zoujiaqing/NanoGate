# Isolated synthetic account, S66 fake and authenticated admin from S66b.
echo '[S66d] Wan async image jobs, mask editing and recovery'
seed_reset
q "INSERT INTO gateway_channels(name,type,base_url,groups,models,model_mapping,capabilities,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at)
VALUES ('wan','qwen','http://127.0.0.1:9967','default','draw39,edit39,modern39','{\"draw39\":\"wan2.5-t2i-preview\",\"edit39\":\"wanx2.1-imageedit\",\"modern39\":\"wan2.6-image\"}','images',1,1,1,30000,90000,'0.5',0,0,0);
INSERT INTO gateway_channel_keys(channel_id,api_key,status,fail_count,deleted,created_at,updated_at)
SELECT id,'k',1,0,0,0,0 FROM gateway_channels;
INSERT INTO gateway_model_prices(model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,source,deleted,created_at,updated_at)
SELECT m,'0','0','0','0',20000,'manual',0,0,0 FROM unnest(ARRAY['draw39','edit39','modern39']) AS m;
INSERT INTO gateway_media_rates SELECT model,'IMAGE','{}',1,0 FROM gateway_model_prices;" >/dev/null
wan_create() { curl -sS --max-time 15 "$U/v1/images/generations" -H "$AUTH" -H "$CT" -H 'Prefer: respond-async' -d "$1"; }
wan_get() { curl -sS --max-time 15 "$U/v1/images/tasks/$1" -H "$AUTH"; }
wan_body=$(wan_create '{"model":"draw39","prompt":"partial","parameters":{"n":2,"size":"1280*720","negative_prompt":"noise"}}')
wid=$(video_id <<< "$wan_body")
if [[ "$wid" =~ ^[a-f0-9]{32}$ ]]; then
  [[ "$wan_body" != *wanfixture* ]] && [ "$(q "SELECT reserved_amount FROM gateway_settlements WHERE settlement_id='$wid'")" = 40000 ] &&
    pass 'Wan platform id and nested n metering' || fail "Wan initial $wan_body"
  q "UPDATE gateway_model_prices SET per_request_price=30000 WHERE model='draw39'" >/dev/null
  wpids=()
  for i in 1 2 3 4; do wan_get "$wid" >/dev/null & wpids+=($!); done
  for wpid in "${wpids[@]}"; do wait "$wpid"; done
  wan_done=$(wan_get "$wid")
  wan_fact=$(q "SELECT status||'/'||charged||'/'||cost FROM gateway_settlements WHERE settlement_id='$wid'")
  [[ "$wan_done" == *wan.png* ]] && [ "$wan_fact" = FINALIZED/20000/10000 ] &&
    [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$wid' AND amount=-20000")" = 1 ] &&
    pass 'Wan concurrent polls, partial delivery, frozen amount and one debit' || fail "Wan poll $wan_done $wan_fact"
  q "UPDATE gateway_model_prices SET per_request_price=20000 WHERE model='draw39'" >/dev/null
  [ "$(curl -sS -o /dev/null -w '%{http_code}' "$U/v1/videos/$wid" -H "$AUTH")" = 404 ] &&
    pass 'Wan tasks excluded from video routes' || fail 'Wan task leaked into video route'
  wan_other="sk-test-wan-000000000000000000000000000000000000"
  whash=$(python3 -c "import hashlib;print(hashlib.sha256('$wan_other'.encode()).hexdigest())")
  q "INSERT INTO gateway_tokens(user_id,name,key_hash,key_display,status,deleted,created_at,updated_at) VALUES (1,'other-wan','$whash','sk-wan',1,0,0,0)" >/dev/null
  [ "$(curl -sS -o /dev/null -w '%{http_code}' "$U/v1/images/tasks/$wid" -H "Authorization: Bearer $wan_other")" = 404 ] &&
    pass 'Wan job scoped to original Key' || fail 'Wan key isolation'
  q "DELETE FROM gateway_tokens WHERE key_hash='$whash';UPDATE gateway_video_jobs SET result_expires_at=0 WHERE sid='$wid'" >/dev/null
  expired=$(wan_get "$wid")
  [[ "$expired" == *expired* && "$expired" != *wan.png* ]] && pass 'Wan expired results hidden' || fail "Wan expiry $expired"
else fail "Wan submission $wan_body"; fi
duplicate=$(wan_create '{"model":"draw39","prompt":"partial","parameters":{"n":2,"size":"1280*720","negative_prompt":"noise"}}')
[[ "$duplicate" == *invalid_image_submission* ]] &&
  [ "$(q "SELECT count(*) FROM gateway_video_jobs WHERE remote_id='wanfixture-partial'")" = 1 ] &&
  pass 'duplicate remote image id rejected' || fail "Wan duplicate $duplicate"
for action in fail cancel worker; do
  img=$(wan_create "{\"model\":\"draw39\",\"prompt\":\"$action\"}" | video_id)
  curl -sS --max-time 15 "$media_url/tick" -H "$media_auth" -H "$CT" -d '{}' >/dev/null
  if [ "$action" = worker ]; then
    [ "$(q "SELECT state FROM gateway_video_jobs WHERE sid='$img'")" = in_progress ] &&
      pass 'Wan running status persisted' || fail 'Wan running status'
    q "UPDATE gateway_video_jobs SET next_poll=0 WHERE sid='$img'" >/dev/null
    curl -sS --max-time 15 "$media_url/tick" -H "$media_auth" -H "$CT" -d '{}' >/dev/null
    [ "$(q "SELECT status FROM gateway_settlements WHERE settlement_id='$img'")" = UPSTREAM_STARTED ] &&
      [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$img'")" = 0 ] &&
      pass 'unrelated Wan result cannot finalize' || fail 'Wan identity mismatch'
    q "UPDATE gateway_video_jobs SET next_poll=0 WHERE sid='$img'" >/dev/null
    curl -sS --max-time 15 "$media_url/tick" -H "$media_auth" -H "$CT" -d '{}' >/dev/null
    [ "$(q "SELECT count(*) FROM gateway_video_jobs WHERE sid='$wid' AND image_result IS NOT NULL")" = 0 ] &&
      pass 'Wan scheduler purges expired result' || fail 'Wan result not purged'
  fi
  state=$(q "SELECT status FROM gateway_settlements WHERE settlement_id='$img'")
  if [ "$action" = worker ]; then
    [ "$state" = FINALIZED ] && pass 'Wan scheduler completes without client' || fail "Wan worker $state"
  else
    [ "$state" = RELEASED ] && [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$img'")" = 0 ] &&
      pass "Wan $action releases without debit" || fail "Wan $action $state"
  fi
done
wmask=$(mktemp); printf def >"$wmask"
masked=$(printf abc | curl -sS --max-time 35 "$U/v1/images/edits" -H "$AUTH" -F model=edit39 -F prompt=repair -F strength=0.5 -F 'image=@-;type=image/png' -F "mask=@$wmask;type=image/png")
[[ "$masked" == *wan.png* ]] && pass 'Wanx native mask and synchronous response' || fail "Wanx edit $masked"
modern=$(printf abc | curl -sS --max-time 35 "$U/v1/images/edits" -H "$AUTH" -F model=modern39 -F prompt=repair -F thinking_mode=false -F 'image=@-;type=image/png')
[[ "$modern" == *wan.png* ]] && pass 'Wan modern editing with typed options' || fail "modern edit $modern"
bad_mask=$(printf abc | curl -sS --max-time 12 -o /dev/null -w '%{http_code}' "$U/v1/images/edits" -H "$AUTH" -F model=modern39 -F prompt=repair -F 'image=@-;type=image/png' -F "mask=@$wmask;type=image/png")
rm -f "$wmask"
[ "$bad_mask" = 400 ] && pass 'unsupported mask rejected' || fail "bad mask $bad_mask"
wtotal=$(q "SELECT balance||'/'||quota_used||'/'||reserved_balance||'/'||quota_reserved FROM finance_consumption_accounts JOIN gateway_tokens USING(user_id) WHERE key_hash='$TOKEN_HASH'")
[ "$wtotal" = 99920000/80000/0/0 ] && [ "$(q "SELECT count(*)||'/'||sum(amount) FROM finance_consumption_transactions")" = 4/-80000 ] &&
  pass 'Wan ledger, balance, Key and holds reconcile' || fail "Wan totals $wtotal"

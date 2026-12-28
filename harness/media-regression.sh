# S66b uses S66's existing synthetic account and channel only.
echo '[S66b] media task and finance invariants'
q "UPDATE gateway_channels SET capabilities='images,videos,video_cancel' WHERE name='c-img';
   INSERT INTO gateway_media_rates VALUES ('m-img','IMAGE','{}',1,0)" >/dev/null
edit=$(curl -sS --max-time 12 "$U/v1/images/edits" -H "$AUTH" -F model=m-img -F n=3 -F image=@- <<< 'image')
[ "$(q "SELECT charged FROM gateway_settlements WHERE endpoint='/v1/images/edits' AND status='FINALIZED'")" = 40000 ] &&
  pass 'edit: 3 reserved, 2 delivered' || fail "edit: $edit"
q "UPDATE gateway_media_rates SET unit='SECOND',sizes='{\"1280x720\":2}' WHERE model='m-img'" >/dev/null
video_submit() {
  curl -sS --max-time 15 "$U/v1/videos" -H "$AUTH" -H "$CT" -d "{\"model\":\"m-img\",\"seconds\":8,\"size\":\"1280x720\",\"prompt\":\"$1\"}"
}
video_id() { python3 -c 'import json,sys;print(json.load(sys.stdin).get("id","none"))'; }
parent_body=$(video_submit ok)
parent=$(video_id <<< "$parent_body")
if [[ $parent =~ ^[a-f0-9]{32}$ ]]; then
  [ "$(q "SELECT reserved_amount FROM gateway_settlements WHERE settlement_id='$parent'")" = 320000 ] &&
    pass 'video task returns local id and reserves upper bound' || fail 'video reserve'
  q "UPDATE gateway_model_prices SET per_request_price=30000 WHERE model='m-img'" >/dev/null
  polls=()
  for i in 1 2 3 4; do
    curl --max-time 12 -sS "$U/v1/videos/$parent" -H "$AUTH" > /dev/null & polls+=($!)
  done
  for pid in "${polls[@]}"; do wait "$pid"; done
  summary=$(q "SELECT status||'/'||charged||'/'||cost FROM gateway_settlements WHERE settlement_id='$parent'")
  [ "$summary" = FINALIZED/160000/160000 ] && [ "$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='settlement:$parent' AND amount=-160000")" = 1 ] &&
    pass 'concurrent polling, frozen snapshot and one Finance debit' || fail "video settlement: $summary"
  [ "$(curl -sS --max-time 10 "$U/v1/videos/$parent/content" -H "$AUTH")" = video-bytes ] && pass 'binary download' || fail 'video bytes'
  q "UPDATE gateway_model_prices SET per_request_price=20000 WHERE model='m-img'" >/dev/null
  other="sk-media-other-000000000000000000000000000000000000"
  hash=$(python3 -c "import hashlib;print(hashlib.sha256('$other'.encode()).hexdigest())")
  q "INSERT INTO gateway_tokens(user_id,name,key_hash,key_display,status,deleted,created_at,updated_at) VALUES (1,'other-media','$hash','sk-media',1,0,0,0)" >/dev/null
  [ "$(curl -sS -o /dev/null -w '%{http_code}' "$U/v1/videos/$parent" -H "Authorization: Bearer $other")" = 404 ] &&
    pass 'another Key cannot read this task' || fail 'video key isolation'
  q "DELETE FROM gateway_tokens WHERE key_hash='$hash'" >/dev/null
  child=$(curl -sS "$U/v1/videos/$parent/remix" -H "$AUTH" -H "$CT" -d '{"prompt":"remix"}' | video_id)
  curl -sS "$U/v1/videos/$child" -H "$AUTH" >/dev/null
  [ "$(q "SELECT COUNT(*) FROM gateway_video_jobs WHERE parent_sid='$parent' AND state='completed'")" = 1 ] &&
    pass 'remix creates a new settled child' || fail 'remix'
  for action in bad stop; do
    vid=$(video_submit "$action" | video_id)
    if [ "$action" = stop ]; then curl -sS -X POST "$U/v1/videos/$vid/cancel" -H "$AUTH" -H "$CT" -d '{}' >/dev/null; fi
    curl -sS "$U/v1/videos/$vid" -H "$AUTH" >/dev/null
    curl -sS "$U/v1/videos/$vid" -H "$AUTH" >/dev/null
    [ "$(q "SELECT status FROM gateway_settlements WHERE settlement_id='$vid'")" = RELEASED ] &&
      [ "$(q "SELECT COUNT(*) FROM finance_consumption_transactions WHERE ref='settlement:$vid'")" = 0 ] &&
      pass "video $action releases exactly once" || fail "video $action refund"
  done
  q "UPDATE gateway_channels SET capabilities='videos,video_doubao' WHERE name='c-img'" >/dev/null
  ark=$(video_submit ark | video_id)
  curl -sS "$U/v1/videos/$ark" -H "$AUTH" >/dev/null
  totals=$(q "SELECT balance||'/'||reserved_balance||'/'||quota_used||'/'||quota_reserved FROM finance_consumption_accounts a JOIN gateway_tokens t ON t.user_id=a.user_id WHERE key_hash='$TOKEN_HASH'")
  [ "$totals" = '99460000/0/540000/0' ] && pass 'Doubao and OpenAI media balance, Key and holds' || fail "media totals: $totals"
else
  fail "video submit: $parent_body"
fi
# Authentication and scheduled polling without a client waiting for the result.
media_admin=$(curl -sS --max-time 20 "$U/admin/system/auth/login" -H "$CT" -d '{"username":"admin","password":"admin123"}' |
    python3 -c 'import sys,json;print((json.load(sys.stdin).get("data") or {}).get("accessToken",""))')
media_url="$U/admin/gateway/settlement"
media_auth="Authorization: Bearer $media_admin"
media_panel=$(curl -sS --max-time 10 "$media_url/media" -H "$media_auth")
if grep -q '"model":"m-img"' <<< "$media_panel" && ! grep -q '"remote_id"' <<< "$media_panel"; then
   pass 'admin task list and settlement facts'
else fail "admin media list: ${media_panel:0:180}"; fi
rate_saved=$(curl -sS --max-time 10 "$media_url/media-rate" -H "$media_auth" -H "$CT" -d '{"model":"m-img","unit":"REQUEST","sizes":{}}')
[ "$(q "SELECT unit FROM gateway_media_rates WHERE model='m-img'")" = REQUEST ] &&
    pass 'admin updates pricing' || fail "admin rate: ${rate_saved:0:160}"
q "UPDATE gateway_channels SET capabilities='videos' WHERE name='c-img';
   UPDATE gateway_channel_model_discounts SET discount='0.5' WHERE model='m-img'" >/dev/null
worker_id=$(curl -sS "$U/v1/videos" -H "$AUTH" -F model=m-img -F prompt=test -F seconds=4 -F 'input_reference=@-;type=image/png' <<< 'image' | video_id)
for i in 1 2; do curl -sS --max-time 14 "$media_url/tick" -H "$media_auth" -H "$CT" -d '{}' >/dev/null; done
worker_money=$(q "SELECT status||'/'||charged||'/'||cost||'/'||(charged-cost) FROM gateway_settlements WHERE settlement_id='$worker_id'")
[ "$worker_money" = FINALIZED/20000/10000/10000 ] && pass 'multipart video / worker reentry / positive margin' || fail "worker settlement: $worker_money"
for vendor in ali vidu kling gemini hailuo jimeng vertex; do
  q "UPDATE gateway_channels SET capabilities='videos,video_$vendor' WHERE name='c-img'" >/dev/null
  if [ "$vendor" = kling ]; then
    job=$(printf abc | curl -sS --max-time 12 "$U/v1/videos" -H "$AUTH" -F model=m-img -F prompt=test -F seconds=5 -F 'input_reference=@-;type=image/png' | video_id)
  else
    job=$(curl -sS --max-time 12 "$U/v1/videos" -H "$AUTH" -H "$CT" -d '{"model":"m-img","seconds":5,"size":"1280x720","prompt":"waves"}' | video_id)
  fi
  curl -sS --max-time 12 "$U/v1/videos/$job" -H "$AUTH" >/dev/null
  [ "$(q "SELECT count(*) FROM gateway_settlements WHERE settlement_id='$job' AND status='FINALIZED' AND charged=20000 AND cost=10000")" = 1 ] &&
    pass "video_$vendor submit, poll and settle" || fail "video_$vendor settlement"
done
[ "$(curl -sS --max-time 12 "$U/v1/videos/$job/content" -H "$AUTH")" = abc ] && pass 'Vertex inline content' || fail 'Vertex content'
# Native endpoints share the same task ledger. The fake independently verifies wire signatures.
native_call() { local route="$1"; shift; curl -sS --max-time 12 -H "$AUTH" -H "$CT" "$U$route" "$@"; }
native_id() { python3 -c 'import json,sys;print(json.load(sys.stdin).get("data",{}).get("task_id","none"))'; }
native_paid() {
  [[ $1 =~ ^[a-f0-9]{32}$ ]] &&
    [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$1' AND amount=-20000")" = 1 ]
}
q "UPDATE gateway_channels SET capabilities='videos,video_kling' WHERE name='c-img';
   UPDATE gateway_channel_keys SET api_key='fixture|fixture-secret' WHERE channel_id=(SELECT id FROM gateway_channels WHERE name='c-img')" >/dev/null
for variant in text image; do
  endpoint="/kling/v1/videos/${variant}2video"
  params='{"model_name":"m-img","prompt":"native","duration":"5"}'
  if [ "$variant" = image ]; then params='{"model_name":"m-img","image":"a","image_tail":"b","prompt":"native"}'; fi
  native_job=$(native_call "$endpoint" -d "$params" | native_id)
  result=$(native_call "$endpoint/$native_job")
  native_call "$endpoint/$native_job" >/dev/null
  [[ "$result" == *https://example.test/k* ]] && native_paid "$native_job" &&
    pass "Kling $variant signed submit/poll/duplicate" || fail "Kling $variant ${result:0:180}"
done
[ "$(native_call "/kling/v1/videos/text2video/$native_job" -o /dev/null -w '%{http_code}')" = 404 ] &&
  pass 'native protocol isolation' || fail 'native protocol isolation'
q "UPDATE gateway_channels SET capabilities='videos,video_jimeng' WHERE name='c-img'" >/dev/null
native_job=$(native_call '/jimeng/?Action=CVSync2AsyncSubmitTask&Version=2022-08-31' -d '{"req_key":"m-img","frames":241,"prompt":"native","image_urls":["a","b","c"]}' | native_id)
result=$(native_call '/jimeng/?Action=CVSync2AsyncGetResult&Version=2022-08-31' -d "{\"task_id\":\"$native_job\"}")
[[ "$result" == *https://example.test/j* ]] && native_paid "$native_job" &&
  pass 'Jimeng signed submit/poll' || fail "Jimeng ${result:0:180}"
q "UPDATE gateway_channels SET capabilities='videos,video_vidu' WHERE name='c-img';
   UPDATE gateway_channel_keys SET api_key='k' WHERE channel_id=(SELECT id FROM gateway_channels WHERE name='c-img')" >/dev/null
for frames in '"keyframes":["a","b"]' '"reference_images":["a","b","c"]'; do
  job=$(native_call /v1/videos -d "{\"model\":\"m-img\",\"prompt\":\"test\",$frames}" | video_id)
  native_call "/v1/videos/$job" >/dev/null
  native_paid "$job" && pass "Vidu $frames" || fail "Vidu $frames"
done

printf abc > "$LOGS/first-$$.png"
printf def > "$LOGS/last-$$.jpg"
job=$(curl -sS --max-time 12 "$U/v1/videos" -H "$AUTH" -F model=m-img -F prompt=multi-upload \
  -F "keyframes=@$LOGS/first-$$.png;type=image/png" -F "keyframes=@$LOGS/last-$$.jpg;type=image/jpeg" | video_id)
rm -f "$LOGS/first-$$.png" "$LOGS/last-$$.jpg"
native_call "/v1/videos/$job" >/dev/null
native_paid "$job" && pass 'multipart ordered frames' || fail 'multipart ordered frames'
[ "$(native_call /v1/videos -d '{"model":"m-img","images":["a","b"],"image":"c"}' -o /dev/null -w '%{http_code}')" = 400 ] &&
  pass 'ambiguous references rejected' || fail 'ambiguous references'
[ "$(native_call '/jimeng/?Action=unknown&Version=2022-08-31' -d '{}' -o /dev/null -w '%{http_code}')" = 400 ] &&
  pass 'unknown action rejected' || fail 'unknown action'

q "UPDATE gateway_channels SET capabilities='videos' WHERE name='c-img';
   UPDATE gateway_media_rates SET unit='SECOND' WHERE model='m-img'" >/dev/null
missing=$(video_submit missing | video_id)
curl -sS "$U/v1/videos/$missing" -H "$AUTH" >/dev/null
[ "$(q "SELECT status FROM gateway_settlements WHERE settlement_id='$missing'")" = MANUAL_REVIEW ] && pass 'unverified duration is never inferred' || fail 'missing duration'
q "UPDATE gateway_settlements SET created_at=created_at-3660000 WHERE settlement_id='$missing'" >/dev/null
curl -sS --max-time 14 "$media_url/tick" -H "$media_auth" -H "$CT" -d '{}' >/dev/null
[ "$(q "SELECT count(*) FROM gateway_settlements JOIN gateway_settlement_reviews USING(settlement_id) WHERE settlement_id='$missing' AND status='RELEASED' AND actor_id=0")" = 1 ] &&
   pass 'missing duration expires with system decision' || fail 'missing duration expiry'
# Full request deduplication, inventory and token-based image settlement.
dedup_media() {
  curl -sS --max-time 10 -w '%{http_code}' -o /dev/null -H "$AUTH" -H "$CT" -H 'Idempotency-Key: media-dedupe' \
    "$U/v1/videos" -d '{"model":"m-img","seconds":4,"prompt":"dedup"}'
}
first_media=$(dedup_media)
second_media=$(dedup_media)
[ "$first_media" = 200 ] && [ "$second_media" = 409 ] &&
  [ "$(q "SELECT count(*) FROM gateway_video_jobs WHERE remote_id='dedup'")" = 1 ] &&
  pass 'media duplicate submission rejected' || fail "dedup $first_media/$second_media"
dedup_id=$(q "SELECT sid FROM gateway_video_jobs WHERE remote_id='dedup'")
curl -sS --max-time 12 -H "$AUTH" "$U/v1/videos/$dedup_id" >/dev/null
q "UPDATE gateway_channels SET capabilities='images' WHERE name='c-img';
   UPDATE gateway_model_prices SET per_request_price=NULL,input_price='2',output_price='4',default_max_output_tokens=1000 WHERE model='m-img';
   UPDATE gateway_media_rates SET unit='TOKEN',sizes='{}' WHERE model='m-img'" >/dev/null
token_result=$(curl -sS --max-time 12 -H "$AUTH" -H "$CT" "$U/v1/images/generations" -d '{"model":"m-img","prompt":"metered-image"}')
token_meter=$(q "SELECT status||'/'||charged||'/'||cost||'/'||prompt_tokens||'/'||completion_tokens FROM gateway_settlements WHERE endpoint='/v1/images/generations' ORDER BY id DESC LIMIT 1")
[ "$token_meter" = 'FINALIZED/100/50/10/20' ] && pass 'image token usage, cost and margin' || fail "token image $token_meter ${token_result:0:120}"
# Verify that terminal poll evidence, not current prices, determines the ledger.
q "UPDATE gateway_channels SET capabilities='videos,video_doubao' WHERE name='c-img'" >/dev/null
seed_job=$(video_submit vtoken | video_id)
q "UPDATE gateway_model_prices SET output_price='8' WHERE model='m-img'" >/dev/null
for poll in 1 2; do native_call "/v1/videos/$seed_job" >/dev/null; done
seed_money=$(q "SELECT status||'/'||charged||'/'||cost||'/'||completion_tokens FROM gateway_settlements WHERE settlement_id='$seed_job'")
[ "$seed_money" = FINALIZED/548/274/137 ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$seed_job' AND amount=-548")" = 1 ] &&
  pass 'Seedance frozen token pricing and repeated polls' || fail "Seedance $seed_job $seed_money"
seed_bad=$(video_submit vtoken-fail | video_id)
for poll in 1 2; do native_call "/v1/videos/$seed_bad" >/dev/null; done
[ "$(q "SELECT status FROM gateway_settlements WHERE settlement_id='$seed_bad'")" = RELEASED ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$seed_bad'")" = 0 ] &&
  pass 'Seedance failed task releases without charging reported tokens' || fail "Seedance release $seed_bad"
q "UPDATE gateway_model_prices SET per_request_price=20000 WHERE model='m-img';
   UPDATE gateway_channels SET capabilities='videos,video_kling' WHERE name='c-img'" >/dev/null
spec_saved=$(curl -sS --max-time 10 "$media_url/media-rate" -H "$media_auth" -H "$CT" -d '{"model":"m-img","unit":"REQUEST","sizes":{},"kling":[{"version":"kling-v3","mode":"pro","seconds":5,"audio":"on","saleBps":15000,"costBps":12000}]}')
spec_payload='{"model":"m-img","prompt":"spec","version":"kling-v3","seconds":5,"mode":"pro","sound":"on"}'
[ "$(native_call /v1/videos -d "${spec_payload/pro\"/std\"}" -o /dev/null -w '%{http_code}')" = 400 ] &&
  pass 'Kling unpriced specification rejected' || fail "Kling rate $spec_saved"
for variant in spec-bad spec-empty; do
  lost=$(native_call /v1/videos -d "${spec_payload/spec/$variant}" | video_id)
  before_loss=$(q "SELECT count(*) FROM gateway_usage_logs WHERE status='undelivered' AND charged=0 AND cost=12000")
  for poll in 1 2; do native_call "/v1/videos/$lost" >/dev/null; done
  [ "$(q "SELECT status||'/'||charged||'/'||cost FROM gateway_settlements WHERE settlement_id='$lost'")" = RELEASED/0/12000 ] &&
    [ "$(q "SELECT count(*) FROM gateway_usage_logs WHERE status='undelivered' AND charged=0 AND cost=12000")" = "$((before_loss+1))" ] &&
    [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$lost'")" = 0 ] &&
    pass "Kling $variant records one platform loss without debit" || fail "Kling loss $variant $lost"
done
spec_job=$(native_call /v1/videos -d "$spec_payload" | video_id)
q "UPDATE gateway_media_rates SET kling_specs='[]' WHERE model='m-img'" >/dev/null
for poll in 1 2; do native_call "/v1/videos/$spec_job" >/dev/null; done
spec_money=$(q "SELECT status||'/'||reserved_amount||'/'||charged||'/'||cost FROM gateway_settlements WHERE settlement_id='$spec_job'")
[ "$spec_money" = FINALIZED/30000/30000/12000 ] &&
  [ "$(q "SELECT count(*) FROM finance_consumption_transactions WHERE ref='settlement:$spec_job' AND amount=-30000")" = 1 ] &&
  pass 'Kling frozen version duration mode audio and margin' || fail "Kling $spec_job $spec_money"
media_audit=$(q "SELECT count(*) FROM gateway_settlements s LEFT JOIN finance_consumption_transactions t ON t.ref='settlement:'||s.settlement_id
  WHERE s.endpoint IN ('/v1/videos','/v1/images/edits','/v1/images/generations') AND
    (s.status NOT IN ('FINALIZED','RELEASED') OR (s.status='FINALIZED' AND (t.amount IS NULL OR t.amount<>-s.charged))
      OR (s.status='RELEASED' AND t.id IS NOT NULL))")
[ "$media_audit" = 0 ] && [ "$(q "SELECT balance+quota_used||'/'||reserved_balance||'/'||quota_reserved FROM finance_consumption_accounts JOIN gateway_tokens USING(user_id) WHERE key_hash='$TOKEN_HASH'")" = 100000000/0/0 ] &&
  pass 'all media orders reconcile to Finance, account and Key' || fail "media reconciliation count=$media_audit"

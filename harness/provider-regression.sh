# S66c shares the isolated S66 fake upstream and user. All figures in micro USD.
echo '[S66c] neton-ai 0.4.0 operations and provider settlement'
seed_reset
q "INSERT INTO gateway_channels(name,type,base_url,groups,models,capabilities,priority,weight,status,ttfb_timeout_ms,idle_timeout_ms,cost_discount,deleted,created_at,updated_at) VALUES
('op','openai_compatible','http://127.0.0.1:9967','default','cmp12,mod12','compact@cmp12,moderation@mod12',1,1,1,30000,90000,'0.5',0,0,0),
('cn','qwen','http://127.0.0.1:9967','default','qw12,pic12','chat@qw12,thinking@qw12,images@pic12',1,1,1,30000,90000,'0.5',0,0,0),
('local','ollama','http://127.0.0.1:9967','default','ol12','chat',1,1,1,30000,90000,'0.5',0,0,0);
INSERT INTO gateway_channel_keys(channel_id,api_key,status,fail_count,deleted,created_at,updated_at)
SELECT id,'k',1,0,0,0,0 FROM gateway_channels;
INSERT INTO gateway_model_prices(model,input_price,output_price,cache_read_price,cache_write_price,per_request_price,default_max_output_tokens,source,deleted,created_at,updated_at)
SELECT m,'2','4','1','2',CASE WHEN m IN ('mod12','pic12') THEN 20000 ELSE NULL END,1000,'manual',0,0,0
FROM unnest(ARRAY['cmp12','mod12','qw12','pic12','ol12']) AS m;
INSERT INTO gateway_media_rates VALUES ('pic12','IMAGE','{}',1,0)" >/dev/null
provider_call() { curl -sS --max-time 15 "$U/v1/$1" -H "$AUTH" -H "$CT" -d "$2" -w ' %{http_code}'; }
op=$(provider_call responses/compact '{"model":"cmp12","input":"hello"}')
[[ "$op" == *opaque*200 ]] && [ "$(q "SELECT charged||'/'||cost||'/'||cache_read_tokens FROM gateway_settlements WHERE status='FINALIZED'")" = 240/120/40 ] &&
  pass 'compact: cached input, reasoning once, opaque output' || fail "compact $op"
opid=$(q "SELECT id FROM gateway_channels WHERE name='op'")
opadmin="$U/admin/gateway/channel/model-config"
saved=$(curl -sS --max-time 12 -X PUT "$opadmin" -H "$media_auth" -H "$CT" -d "{\"channelId\":$opid,\"model\":\"cmp12\",\"enabled\":true,\"costDiscount\":\"0.5\",\"capabilities\":\"chat,cache,compact\"}")
readback=$(curl -sS --max-time 12 "$opadmin/$opid" -H "$media_auth")
[[ "$readback" == *chat,cache,compact* ]] && pass 'admin writes and reads model capabilities' || fail "model-config $saved $readback"
op=$(provider_call chat/completions '{"model":"cmp12","messages":[{"role":"user","content":"hi"}],"neton":{"cache":"openai","key":"tenant","ttl":"24h"}}')
[[ "$op" == *cached-ok*200 ]] && pass 'cache policy scoped to user and actual usage returned' || fail "cache $op"
op=$(provider_call moderations '{"model":"cmp12","input":"hello"}')
[[ "$op" == *404 ]] && pass 'model capability isolation' || fail "capabilities $op"
op=$(provider_call moderations '{"model":"mod12","input":"hello"}')
[[ "$op" == *flagged*200 ]] && pass 'flagged moderation is a billable decision' || fail "moderation $op"
op=$(provider_call moderations '{"model":"mod12","input":"bad"}')
[[ "$op" == *502 ]] && [ "$(q "SELECT count(*) FROM gateway_settlements WHERE status='RELEASED'")" = 1 ] &&
  pass 'empty verdict rejected and released' || fail "bad moderation $op"
op=$(provider_call chat/completions '{"model":"qw12","messages":[{"role":"user","content":"hi"}],"neton":{"thinking":"high","budget":2048}}')
[[ "$op" == *thinking-ok*200 ]] && pass 'Qwen thinking budget' || fail "qwen $op"
op=$(provider_call images/generations '{"model":"pic12","prompt":"draw","n":2}')
[[ "$op" == *test.png*200 ]] && pass 'native image delivery' || fail "image $op"
op=$(printf abc | curl -sS --max-time 15 "$U/v1/images/edits" -H "$AUTH" -F model=pic12 -F prompt=edit -F 'image=@-;type=image/png' -w ' %{http_code}')
[[ "$op" == *test.png*200 ]] && pass 'native edit binary input' || fail "edit $op"
for streaming in true false; do
  op=$(provider_call chat/completions "{\"model\":\"ol12\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"stream\":$streaming}")
  [[ "$op" == *ollama-ok*200 ]] && pass "Ollama stream=$streaming" || fail "ollama $op"
done
provider_total=$(q "SELECT count(*)||'/'||sum(s.charged)||'/'||sum(s.cost)||'/'||sum(t.amount)
FROM gateway_settlements s JOIN finance_consumption_transactions t ON t.ref='settlement:'||s.settlement_id
WHERE s.status='FINALIZED' AND -t.amount=s.charged")
provider_balance=$(q "SELECT balance||'/'||quota_used||'/'||reserved_balance||'/'||quota_reserved FROM finance_consumption_accounts JOIN gateway_tokens USING(user_id) WHERE key_hash='$TOKEN_HASH'")
[ "$provider_total" = 8/60600/30300/-60600 ] && [ "$provider_balance" = 99939400/60600/0/0 ] &&
  pass 'provider settlement: revenue, margin, account, Key and Finance agree' || fail "provider totals $provider_total $provider_balance"

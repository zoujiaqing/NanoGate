-- psql -X -q -v ON_ERROR_STOP=1 -v start_ms=... -v end_ms=... -f scripts/settlement-audit.sql
-- Finance V006–V013 + gateway V036–V040. Read-only, UTC epoch milliseconds, half-open interval. No names, keys or account IDs.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '20s';
SET LOCAL lock_timeout = '1s';
-- Current snapshot (all dates). Count distinct problems, never add the two holds together.
WITH ledger AS (
 SELECT user_id, sum(amount) amount FROM finance_consumption_transactions GROUP BY user_id
), holds AS (
 SELECT user_id,token_id,reserved_amount FROM gateway_settlements WHERE status NOT IN ('FINALIZED','RELEASED')
), by_user AS (
 SELECT user_id,sum(reserved_amount) held FROM holds GROUP BY user_id
), by_key AS (
 SELECT token_id AS id,sum(reserved_amount) held FROM holds GROUP BY token_id
)
SELECT 'snapshot' AS source,
 (SELECT count(*) FROM finance_consumption_accounts a FULL JOIN ledger t USING(user_id)
    WHERE a.balance IS DISTINCT FROM coalesce(t.amount,0)) AS balance_diff,
 (SELECT count(*) FROM finance_consumption_accounts a FULL JOIN by_user u USING(user_id)
    WHERE a.reserved_balance IS DISTINCT FROM coalesce(u.held,0)) AS account_hold_diff,
 (SELECT count(*) FROM gateway_tokens k FULL JOIN by_key u USING(id)
    WHERE k.quota_reserved IS DISTINCT FROM coalesce(u.held,0)) AS key_hold_diff,
 (SELECT count(*) FROM finance_consumption_transactions t LEFT JOIN gateway_settlements s
    ON t.ref='settlement:'||s.settlement_id WHERE t.type='consume' AND s.settlement_id IS NULL) AS orphan_debits;

-- Include history before the selected period when checking the first opening balance.
WITH moves AS (
 SELECT user_id,type,ref,operator_id,remark,amount,balance_after,created_at,
        lag(balance_after,1,0::bigint) OVER (PARTITION BY user_id ORDER BY id) AS prior
 FROM finance_consumption_transactions
)
SELECT 'manual' AS source,type,coalesce(ref LIKE 'admin:%',false) AS admin_ref,
       count(*) AS entries,sum(amount) AS net_micro,count(distinct ref) AS refs,
       count(*) FILTER (WHERE operator_id IS NULL OR operator_id<=0 OR nullif(btrim(remark),'') IS NULL) AS incomplete_audit,
       count(*) FILTER (WHERE amount=0 OR (amount>0)<>(type<>'revoke')) AS wrong_sign,
       count(*) FILTER (WHERE prior::numeric+amount<>balance_after) AS discontinuities
FROM moves WHERE type IN ('manual_credit','grant','gift','revoke')
 AND created_at >= :'start_ms'::bigint AND created_at < :'end_ms'::bigint
GROUP BY type,admin_ref ORDER BY type,admin_ref;

WITH p AS (
 SELECT * FROM finance_orders WHERE merchant_order_id LIKE 'gateway:quota:%'
   AND status IN (1,2) AND success_time >= :'start_ms'::bigint AND success_time < :'end_ms'::bigint
), payment AS (
 SELECT p.channel_code, p.price, r.amount_micro, p.status,
   (p.price>0 AND p.price=r.price AND r.amount_micro>0 AND r.pay_order_id=p.id
   AND r.pay_channel_code=p.channel_code AND NULLIF(p.channel_order_no,'') IS NOT NULL
   AND r.pay_status=CASE p.status WHEN 1 THEN 1 ELSE 3 END
   AND t.type='recharge' AND t.amount=r.amount_micro AND t.user_id=r.user_id
   AND (p.status<>2 OR EXISTS(SELECT 1 FROM finance_refunds f WHERE f.order_id=p.id AND f.status=2))) AS matched
 FROM p LEFT JOIN gateway_quota_recharges r ON p.merchant_order_id='gateway:quota:'||r.id
 LEFT JOIN finance_consumption_transactions t ON t.ref=p.merchant_order_id
)
SELECT 'payment' AS source, channel_code, count(*) AS orders, sum(price) AS fiat_minor,
       sum(amount_micro) AS credit_micro, count(*) FILTER (WHERE matched IS NOT TRUE) AS mismatches
FROM payment GROUP BY channel_code;

-- A split refund's first posting uses the historical reference. Later ones
-- append the refund ID. Order by posting ID, not request ID (async callbacks).
-- Compute cumulative values before filtering to a reporting period.
WITH posted AS (
 SELECT p.id AS oid,p.channel_code,p.status AS order_state,p.price,r.pay_status,r.amount_micro,
        f.refund_price,t.amount,t.id AS posting,
        coalesce(nullif(f.success_time,0),t.created_at,nullif(f.updated_at,0),nullif(f.created_at,0)) AS confirmed,
        (r.pay_order_id=p.id AND f.pay_price=p.price AND r.price=p.price
         AND f.refund_price BETWEEN 1 AND p.price AND t.user_id=r.user_id AND t.type='refund') AS valid
 FROM finance_refunds f JOIN finance_orders p ON p.id=f.order_id
 LEFT JOIN gateway_quota_recharges r ON p.merchant_order_id='gateway:quota:'||r.id
 LEFT JOIN finance_consumption_transactions suffix ON suffix.ref='refund:'||p.merchant_order_id||':'||f.id
 LEFT JOIN finance_consumption_transactions t ON t.ref=coalesce(suffix.ref,'refund:'||p.merchant_order_id)
 WHERE f.status=2 AND p.merchant_order_id LIKE 'gateway:quota:%'
), totals AS (
 SELECT *,sum(refund_price) OVER (PARTITION BY oid) AS total,
        count(*) OVER (PARTITION BY oid,posting) AS uses,
        sum(refund_price) OVER (PARTITION BY oid ORDER BY posting ROWS UNBOUNDED PRECEDING) AS paid
 FROM posted
), refunds AS (
 SELECT *, (valid AND confirmed IS NOT NULL AND uses=1 AND total<=price
   AND order_state=CASE WHEN total=price THEN 2 ELSE 1 END
   AND pay_status=CASE WHEN total=price THEN 3 ELSE 1 END
   AND amount=div(amount_micro*(paid-refund_price),nullif(price,0))-div(amount_micro*paid,nullif(price,0))) AS matched
 FROM totals WHERE confirmed IS NULL OR (confirmed >= :'start_ms'::bigint AND confirmed < :'end_ms'::bigint)
)
SELECT 'refund' AS source,channel_code,count(*) AS refunds,sum(refund_price) AS fiat_minor,
 count(*) FILTER (WHERE matched IS NOT TRUE) AS mismatches FROM refunds GROUP BY channel_code;

SELECT 'orphan' AS source, count(*) AS orphan_credits
FROM gateway_quota_recharges r LEFT JOIN finance_orders p ON p.id=r.pay_order_id
WHERE r.paid_at >= :'start_ms'::bigint AND r.paid_at < :'end_ms'::bigint AND r.pay_status IN (1,3)
 AND (p.id IS NULL OR p.status NOT IN (1,2) OR p.success_time IS NULL OR p.merchant_order_id <> 'gateway:quota:'||r.id);

SELECT 'settlement' AS source,s.status,count(*) AS orders,
 count(*) FILTER (WHERE CASE WHEN s.status='FINALIZED' AND s.charged>0
    THEN t.user_id IS DISTINCT FROM s.user_id OR t.amount IS DISTINCT FROM -s.charged OR t.type IS DISTINCT FROM 'consume'
    ELSE t.ref IS NOT NULL END) AS mismatches,
 count(*) FILTER (WHERE (s.status='FINALIZED' OR (s.status='RELEASED' AND s.outcome='undelivered')) AND s.cost>s.charged) AS losses,
 count(*) FILTER (WHERE s.status='FINALIZED' AND s.outcome='partial' AND s.charged=0 AND s.cost=0
    AND s.prompt_tokens=0 AND s.completion_tokens=0 AND s.cache_read_tokens=0 AND s.cache_write_tokens=0) AS unknown_usage,
 sum(s.reserved_amount) FILTER (WHERE s.status NOT IN ('FINALIZED','RELEASED')) AS held_micro
FROM gateway_settlements s LEFT JOIN finance_consumption_transactions t ON t.ref='settlement:'||s.settlement_id
WHERE s.created_at >= :'start_ms'::bigint AND s.created_at < :'end_ms'::bigint
GROUP BY s.status ORDER BY s.status;

SELECT 'provider' AS source, channel_id, upstream_model, count(*) AS calls,
 sum(prompt_tokens) AS prompt, sum(completion_tokens) AS completion, sum(cache_read_tokens) AS cache_read,
 sum(cache_write_tokens) AS cache_write,sum(charged) AS charged_micro,sum(cost) AS cost_micro,
 sum(charged-cost) AS margin_micro
FROM gateway_settlements WHERE (status='FINALIZED' OR (status='RELEASED' AND outcome='undelivered'))
 AND created_at >= :'start_ms'::bigint AND created_at < :'end_ms'::bigint
GROUP BY channel_id,upstream_model ORDER BY channel_id,upstream_model;
COMMIT;

-- 1.0.0 only. Stream into reprice-legacy.py with psql -XqAt, never log the raw rows.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '20s';
SELECT json_build_object('snapshot',pricing_snapshot::jsonb,'usage',usage_json::jsonb,
                         'charged',charged,'cost',cost)
FROM gateway_settlements
WHERE status='FINALIZED'
 AND created_at >= :'start_ms'::bigint AND created_at < :'end_ms'::bigint;
COMMIT;

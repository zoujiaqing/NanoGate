-- 在隔离回归库中模拟异步渠道确认。显式指定测试主键，回滚后不留下业务行。
BEGIN;
INSERT INTO finance_consumption_accounts (id,user_id,balance,reserved_balance) VALUES (-86,-86,5,2);
INSERT INTO finance_orders (id,merchant_order_id,subject,price,status) VALUES (-86,'gateway:quota:-86','test',3,1);
INSERT INTO gateway_quota_recharges (id,user_id,amount_micro,price,pay_status,pay_order_id)
VALUES (-86,-86,10,3,1,-86);
INSERT INTO finance_refunds (id,order_id,merchant_refund_id,pay_price,refund_price,status)
VALUES (-861,-86,'async-a',3,1,1),(-862,-86,'async-b',3,1,1),(-863,-86,'async-c',3,1,1);
DO $$
DECLARE
    i int;
    actual bigint;
BEGIN
    IF (SELECT balance FROM finance_consumption_accounts WHERE user_id=-86) IS DISTINCT FROM 5 THEN
        RAISE EXCEPTION 'pending refund debited';
    END IF;
    FOR i IN 1..3 LOOP
        UPDATE finance_refunds SET status=2 WHERE id=-860-i;
        UPDATE finance_refunds SET status=2 WHERE id=-860-i;
        SELECT balance INTO STRICT actual FROM finance_consumption_accounts WHERE user_id=-86 AND reserved_balance=2;
        IF actual <> 5 - (10*i)/3 OR
           (SELECT count(*) FROM finance_consumption_transactions WHERE user_id=-86 AND type='refund') <> i OR
           (SELECT pay_status FROM gateway_quota_recharges WHERE id=-86) IS DISTINCT FROM
              (CASE WHEN i=3 THEN 3 ELSE 1 END) THEN
            RAISE EXCEPTION 'split refund % incorrect, balance %',i,actual;
        END IF;
    END LOOP;
END;
$$;
ROLLBACK;

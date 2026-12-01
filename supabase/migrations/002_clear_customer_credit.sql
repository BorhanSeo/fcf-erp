-- ============================================================
-- FCF ERP — 002: clear wrong customer credit (money that was never received)
-- ============================================================
-- Adds admin function fcf_clear_customer_credit(customer, reason):
--   * a payment that is not applied to any order at all  -> voided (kept in history)
--   * a payment that is partly applied to an order        -> amount reduced to the applied part
-- Order paid/due and customer due DO NOT change (only the unapplied extra is removed).
-- Then clears the credit of every customer that has credit right now (owner decision 2026-12-01).
-- Runs in one transaction and verifies dues/allocations are unchanged, otherwise rolls back.
-- ============================================================
BEGIN;

CREATE TEMP TABLE _b2_orders ON COMMIT DROP AS SELECT id, paid_amount, due_amount FROM orders;
CREATE TEMP TABLE _b2_customers ON COMMIT DROP AS SELECT id, total_due FROM customers;
CREATE TEMP TABLE _b2_alloc ON COMMIT DROP AS SELECT COALESCE(SUM(amount), 0) AS s FROM payment_allocations;

CREATE OR REPLACE FUNCTION fcf_clear_customer_credit(p_customer_id UUID, p_reason TEXT) RETURNS NUMERIC
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r RECORD; v_unapplied NUMERIC; v_applied NUMERIC; v_cleared NUMERIC := 0;
BEGIN
  -- admin only when called from the app (owner may also run it from the SQL editor)
  IF auth.uid() IS NOT NULL THEN PERFORM fcf_require_admin(); END IF;
  IF COALESCE(TRIM(p_reason), '') = '' THEN RAISE EXCEPTION 'কারণ লিখুন'; END IF;
  FOR r IN SELECT id, amount, note FROM payments
           WHERE customer_id = p_customer_id AND kind = 'receipt' AND status = 'active'
           ORDER BY payment_date, created_at FOR UPDATE LOOP
    v_unapplied := fcf_payment_unapplied(r.id);
    CONTINUE WHEN v_unapplied <= 0.005;
    v_applied := r.amount - v_unapplied;
    IF v_applied <= 0.005 THEN
      UPDATE payments SET status = 'void', voided_at = NOW(), voided_by = auth.uid(), void_reason = p_reason
      WHERE id = r.id;
    ELSE
      UPDATE payments SET amount = ROUND(v_applied, 2),
                          note = TRIM(BOTH ' ' FROM COALESCE(note, '') || ' [অতিরিক্ত ' || ROUND(v_unapplied, 2) || ' বাদ: ' || p_reason || ']')
      WHERE id = r.id;
    END IF;
    v_cleared := v_cleared + v_unapplied;
  END LOOP;
  PERFORM fcf_refresh_customer(p_customer_id);
  RETURN ROUND(v_cleared, 2);
END $$;

-- one-time: clear all current credit (owner: this money will not come)
SELECT c.name, fcf_clear_customer_credit(c.id, 'ভুল/ডুপ্লিকেট এন্ট্রি — টাকা পাওয়া যায়নি') AS cleared
FROM customers c WHERE c.credit_balance > 0;

DO $$
DECLARE n INT;
BEGIN
  SELECT COUNT(*) INTO n FROM orders o JOIN _b2_orders b ON b.id = o.id
  WHERE ABS(o.paid_amount - b.paid_amount) > 0.005 OR ABS(o.due_amount - b.due_amount) > 0.005;
  IF n > 0 THEN RAISE EXCEPTION 'VERIFY FAILED: % orders changed', n; END IF;
  SELECT COUNT(*) INTO n FROM customers c JOIN _b2_customers b ON b.id = c.id WHERE ABS(c.total_due - b.total_due) > 0.005;
  IF n > 0 THEN RAISE EXCEPTION 'VERIFY FAILED: % customer dues changed', n; END IF;
  IF ABS((SELECT COALESCE(SUM(amount), 0) FROM payment_allocations) - (SELECT s FROM _b2_alloc)) > 0.005 THEN
    RAISE EXCEPTION 'VERIFY FAILED: allocations changed';
  END IF;
  SELECT COUNT(*) INTO n FROM customers WHERE credit_balance > 0.005;
  IF n > 0 THEN RAISE EXCEPTION 'VERIFY FAILED: % customers still have credit', n; END IF;
  RAISE NOTICE 'VERIFY OK';
END $$;

COMMIT;

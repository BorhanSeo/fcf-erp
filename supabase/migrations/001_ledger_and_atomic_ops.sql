-- ============================================================
-- FCF ERP — 001: money ledger, atomic operations, audit log
-- ============================================================
-- What this does
--   * payments become the single, complete record of money received.
--     New table payment_allocations links each payment to the order(s) it pays.
--     Order paid/due and customer due are computed from it by the database.
--   * Order create/edit/payment/cancel, purchases, supplier payments and stock
--     adjustments move into database functions (all-or-nothing).
--   * Payments/purchases are voided/cancelled instead of deleted.
--   * Sale-time cost price saved on each order item.
--   * Document numbers come from a database counter (no duplicates).
--   * Stock can no longer silently go below zero.
--   * Every change to money/stock tables is written to audit_log.
--
-- Safety
--   * Runs in ONE transaction. A verification block at the end compares every
--     order's subtotal/total/paid/due, every customer's due and every product's
--     stock with the values before the migration. Any difference -> the whole
--     migration is rolled back and nothing changes.
--   * Existing order/invoice/payment numbers are not changed.
--   * The 5 customer payments that were never linked to an order are kept as
--     "unapplied customer credit" (customers.credit_balance). Customer due does
--     NOT change until the owner decides (fcf_apply_customer_credit or void).
--
-- DO NOT RUN ON LIVE WITHOUT OWNER APPROVAL. Take a full backup first.
-- ============================================================

BEGIN;

-- ------------------------------------------------------------
-- 0. Snapshot for verification
-- ------------------------------------------------------------
CREATE TEMP TABLE _fcf_before_orders ON COMMIT DROP AS
  SELECT id, subtotal, total_amount, paid_amount, due_amount FROM orders;
CREATE TEMP TABLE _fcf_before_customers ON COMMIT DROP AS
  SELECT id, total_due, total_purchase FROM customers;
CREATE TEMP TABLE _fcf_before_products ON COMMIT DROP AS
  SELECT id, stock_quantity FROM products;

-- ------------------------------------------------------------
-- 1. Drop every known legacy trigger (many overlapping versions were
--    applied over time; we recreate exactly what is needed below)
-- ------------------------------------------------------------
DROP TRIGGER IF EXISTS on_order_created                ON orders;
DROP TRIGGER IF EXISTS on_order_status_change          ON orders;
DROP TRIGGER IF EXISTS on_order_create_invoice         ON orders;
DROP TRIGGER IF EXISTS on_order_changed                ON orders;
DROP TRIGGER IF EXISTS on_order_totals_sync            ON orders;
DROP TRIGGER IF EXISTS on_order_stock_sync_update      ON orders;
DROP TRIGGER IF EXISTS on_order_stock_sync_delete      ON orders;
DROP TRIGGER IF EXISTS trg_order_stock_update          ON orders;
DROP TRIGGER IF EXISTS trg_order_stock_delete          ON orders;
DROP TRIGGER IF EXISTS fcf_trg_order_stock_ins_upd     ON orders;
DROP TRIGGER IF EXISTS fcf_trg_order_stock_del         ON orders;
DROP TRIGGER IF EXISTS fcf_trg_customer_totals_ins_upd ON orders;
DROP TRIGGER IF EXISTS fcf_trg_customer_totals_del     ON orders;
DROP TRIGGER IF EXISTS fcf_trg_order_item_delete       ON order_items;
DROP TRIGGER IF EXISTS fcf_trg_order_item_totals_sync  ON order_items;
DROP TRIGGER IF EXISTS on_payment_inserted             ON payments;
DROP TRIGGER IF EXISTS on_purchase_received            ON purchases;
DROP TRIGGER IF EXISTS on_supplier_payment_inserted    ON supplier_payments;

-- ------------------------------------------------------------
-- 2. Helpers
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fcf_today() RETURNS date
LANGUAGE sql STABLE AS $$ SELECT (now() AT TIME ZONE 'Asia/Dhaka')::date $$;

CREATE OR REPLACE FUNCTION fcf_require_user() RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'লগইন করা নেই (not authenticated)'; END IF;
  IF NOT EXISTS (SELECT 1 FROM profiles WHERE id = auth.uid() AND is_active) THEN
    RAISE EXCEPTION 'এই ইউজার সক্রিয় নয় (inactive user)';
  END IF;
  RETURN auth.uid();
END $$;

CREATE OR REPLACE FUNCTION fcf_require_admin() RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM fcf_require_user();
  IF get_my_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'শুধু অ্যাডমিন এটা করতে পারবেন (admin only)';
  END IF;
  RETURN auth.uid();
END $$;

-- Document counters ------------------------------------------
CREATE TABLE IF NOT EXISTS doc_counters (
  prefix TEXT NOT NULL,
  yr     INTEGER NOT NULL,
  last   INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (prefix, yr)
);

INSERT INTO doc_counters (prefix, yr, last)
SELECT pfx, yr, MAX(n) FROM (
  SELECT 'ORD' pfx, split_part(order_number,'-',2)::int yr, split_part(order_number,'-',3)::int n
    FROM orders WHERE order_number ~ '^ORD-[0-9]{4}-[0-9]+$'
  UNION ALL
  SELECT 'INV', split_part(invoice_number,'-',2)::int, split_part(invoice_number,'-',3)::int
    FROM invoices WHERE invoice_number ~ '^INV-[0-9]{4}-[0-9]+$'
  UNION ALL
  SELECT 'PAY', split_part(payment_number,'-',2)::int, split_part(payment_number,'-',3)::int
    FROM payments WHERE payment_number ~ '^PAY-[0-9]{4}-[0-9]+$'
  UNION ALL
  SELECT 'PUR', split_part(purchase_number,'-',2)::int, split_part(purchase_number,'-',3)::int
    FROM purchases WHERE purchase_number ~ '^PUR-[0-9]{4}-[0-9]+$'
  UNION ALL
  SELECT 'SPAY', split_part(payment_number,'-',2)::int, split_part(payment_number,'-',3)::int
    FROM supplier_payments WHERE payment_number ~ '^SPAY-[0-9]{4}-[0-9]+$'
) x GROUP BY pfx, yr
ON CONFLICT (prefix, yr) DO UPDATE SET last = GREATEST(doc_counters.last, EXCLUDED.last);

CREATE OR REPLACE FUNCTION fcf_next_number(p_prefix TEXT) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE y INT := EXTRACT(YEAR FROM fcf_today())::int; n INT;
BEGIN
  INSERT INTO doc_counters (prefix, yr, last) VALUES (p_prefix, y, 1)
  ON CONFLICT (prefix, yr) DO UPDATE SET last = doc_counters.last + 1
  RETURNING last INTO n;
  RETURN p_prefix || '-' || y || '-' || LPAD(n::text, 4, '0');
END $$;

-- ------------------------------------------------------------
-- 3. Schema changes
-- ------------------------------------------------------------
ALTER TABLE payments
  ADD COLUMN IF NOT EXISTS order_id    UUID REFERENCES orders(id),
  ADD COLUMN IF NOT EXISTS kind        TEXT NOT NULL DEFAULT 'receipt',
  ADD COLUMN IF NOT EXISTS refund_of   UUID REFERENCES payments(id),
  ADD COLUMN IF NOT EXISTS status      TEXT NOT NULL DEFAULT 'active',
  ADD COLUMN IF NOT EXISTS voided_at   TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS voided_by   UUID REFERENCES profiles(id),
  ADD COLUMN IF NOT EXISTS void_reason TEXT;
ALTER TABLE payments DROP CONSTRAINT IF EXISTS payments_kind_check;
ALTER TABLE payments ADD CONSTRAINT payments_kind_check CHECK (kind IN ('receipt','refund'));
ALTER TABLE payments DROP CONSTRAINT IF EXISTS payments_status_check;
ALTER TABLE payments ADD CONSTRAINT payments_status_check CHECK (status IN ('active','void'));

CREATE TABLE IF NOT EXISTS payment_allocations (
  id         UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  payment_id UUID NOT NULL REFERENCES payments(id) ON DELETE CASCADE,
  order_id   UUID NOT NULL REFERENCES orders(id),
  amount     NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_pay_alloc_order   ON payment_allocations(order_id);
CREATE INDEX IF NOT EXISTS idx_pay_alloc_payment ON payment_allocations(payment_id);

ALTER TABLE customers ADD COLUMN IF NOT EXISTS credit_balance NUMERIC(12,2) NOT NULL DEFAULT 0;
ALTER TABLE suppliers ADD COLUMN IF NOT EXISTS credit_balance NUMERIC(12,2) NOT NULL DEFAULT 0;

ALTER TABLE order_items ADD COLUMN IF NOT EXISTS cost_price NUMERIC(10,2);

ALTER TABLE purchase_items ADD COLUMN IF NOT EXISTS returned_qty INTEGER NOT NULL DEFAULT 0;
ALTER TABLE purchases DROP CONSTRAINT IF EXISTS purchases_status_check;
ALTER TABLE purchases ADD CONSTRAINT purchases_status_check
  CHECK (status IN ('pending','received','partial','returned','cancelled'));

ALTER TABLE supplier_payments
  ADD COLUMN IF NOT EXISTS purchase_id UUID REFERENCES purchases(id),
  ADD COLUMN IF NOT EXISTS status      TEXT NOT NULL DEFAULT 'active',
  ADD COLUMN IF NOT EXISTS voided_at   TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS voided_by   UUID REFERENCES profiles(id),
  ADD COLUMN IF NOT EXISTS void_reason TEXT;
ALTER TABLE supplier_payments DROP CONSTRAINT IF EXISTS supplier_payments_status_check;
ALTER TABLE supplier_payments ADD CONSTRAINT supplier_payments_status_check CHECK (status IN ('active','void'));

CREATE TABLE IF NOT EXISTS supplier_payment_allocations (
  id          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  payment_id  UUID NOT NULL REFERENCES supplier_payments(id) ON DELETE CASCADE,
  purchase_id UUID NOT NULL REFERENCES purchases(id),
  amount      NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  created_at  TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_spay_alloc_purchase ON supplier_payment_allocations(purchase_id);

ALTER TABLE stock_movements DROP CONSTRAINT IF EXISTS stock_movements_movement_type_check;
ALTER TABLE stock_movements ADD CONSTRAINT stock_movements_movement_type_check
  CHECK (movement_type IN ('purchase_in','sale_out','sale_revert','manual_in','manual_out','return_out','purchase_cancel'));

CREATE TABLE IF NOT EXISTS audit_log (
  id         BIGSERIAL PRIMARY KEY,
  table_name TEXT NOT NULL,
  row_id     TEXT,
  action     TEXT NOT NULL,
  old_data   JSONB,
  new_data   JSONB,
  user_id    UUID,
  created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE INDEX IF NOT EXISTS idx_audit_table_row ON audit_log(table_name, row_id);

-- ------------------------------------------------------------
-- 4. Backfill existing data (numbers do not change)
-- ------------------------------------------------------------
-- 4a. link payments that say "Payment for Order ORD-..." to that order
UPDATE payments p SET order_id = o.id
FROM orders o
WHERE p.order_id IS NULL
  AND o.order_number = substring(p.note FROM '(ORD-[0-9]{4}-[0-9]+)');

-- Apply each linked payment only up to the order's recorded paid amount (oldest first).
-- Duplicate entries / payments larger than the (later reduced) bill keep the extra
-- as unapplied customer credit for the owner to review — order paid/due stay the same.
INSERT INTO payment_allocations (payment_id, order_id, amount, created_at)
SELECT id, order_id, alloc, created_at FROM (
  SELECT p.id, p.order_id, p.created_at,
         LEAST(p.amount, GREATEST(0, o.paid_amount - COALESCE(SUM(p.amount) OVER (
           PARTITION BY p.order_id ORDER BY p.created_at, p.payment_number
           ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0))) AS alloc
  FROM payments p JOIN orders o ON o.id = p.order_id
  WHERE p.order_id IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM payment_allocations a WHERE a.payment_id = p.id)
) x WHERE alloc > 0.004;

-- 4b. money received at order creation (or via the orders-list pay button)
--     never had a payment row: create one per order for the missing part
INSERT INTO payments (payment_number, customer_id, amount, payment_method, payment_date,
                      note, created_by, created_at, order_id, kind, status)
SELECT 'PAY-INIT-' || o.order_number, o.customer_id, g.gap, 'cash',
       (o.created_at AT TIME ZONE 'Asia/Dhaka')::date,
       'Paid with order ' || o.order_number || ' (backfilled)', o.created_by, o.created_at,
       o.id, 'receipt', 'active'
FROM orders o
JOIN LATERAL (
  SELECT ROUND(o.paid_amount - COALESCE((SELECT SUM(a.amount) FROM payment_allocations a WHERE a.order_id = o.id), 0), 2) AS gap
) g ON TRUE
WHERE g.gap > 0.004;

INSERT INTO payment_allocations (payment_id, order_id, amount, created_at)
SELECT p.id, p.order_id, p.amount, p.created_at
FROM payments p
WHERE p.payment_number LIKE 'PAY-INIT-%'
  AND NOT EXISTS (SELECT 1 FROM payment_allocations a WHERE a.payment_id = p.id);

-- 4c. sale-time cost (best available: today's purchase price)
UPDATE order_items oi SET cost_price = p.purchase_price
FROM products p WHERE p.id = oi.product_id AND oi.cost_price IS NULL;

-- ------------------------------------------------------------
-- 5. Core calculations
-- ------------------------------------------------------------
CREATE OR REPLACE FUNCTION fcf_order_paid(p_order UUID) RETURNS NUMERIC
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(SUM(a.amount), 0)
  FROM payment_allocations a JOIN payments p ON p.id = a.payment_id
  WHERE a.order_id = p_order AND p.status = 'active'
$$;

CREATE OR REPLACE FUNCTION fcf_payment_unapplied(p_payment UUID) RETURNS NUMERIC
LANGUAGE sql STABLE AS $$
  SELECT p.amount
       - COALESCE((SELECT SUM(a.amount) FROM payment_allocations a WHERE a.payment_id = p.id), 0)
       - COALESCE((SELECT SUM(r.amount) FROM payments r WHERE r.refund_of = p.id AND r.status = 'active'), 0)
  FROM payments p WHERE p.id = p_payment
$$;

CREATE OR REPLACE FUNCTION fcf_refresh_customer(p_customer UUID) RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE customers c SET
    total_due      = COALESCE((SELECT SUM(due_amount)   FROM orders WHERE customer_id = c.id AND status <> 'cancelled'), 0),
    total_purchase = COALESCE((SELECT SUM(total_amount) FROM orders WHERE customer_id = c.id AND status <> 'cancelled'), 0),
    credit_balance = COALESCE((SELECT SUM(fcf_payment_unapplied(p.id)) FROM payments p
                               WHERE p.customer_id = c.id AND p.kind = 'receipt' AND p.status = 'active'), 0),
    updated_at = NOW()
  WHERE c.id = p_customer
$$;

-- Orders: totals are always computed by the database ----------
CREATE OR REPLACE FUNCTION fcf_order_before_update() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_paid NUMERIC;
BEGIN
  IF EXISTS (SELECT 1 FROM order_items WHERE order_id = NEW.id) THEN
    NEW.subtotal := (SELECT COALESCE(SUM(line_total), 0) FROM order_items WHERE order_id = NEW.id);
  END IF;  -- legacy orders without items keep their stored subtotal
  NEW.discount_amount := GREATEST(0, COALESCE(NEW.discount_amount, 0));
  NEW.total_amount := GREATEST(0, NEW.subtotal - NEW.discount_amount);
  v_paid := fcf_order_paid(NEW.id);
  IF v_paid > NEW.total_amount + 0.005 AND current_setting('fcf.defer_check', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION 'পরিশোধিত টাকা (%) বিলের মোট (%) থেকে বেশি হতে পারবে না। আগে পেমেন্ট ফেরত/বাতিল করুন।', v_paid, NEW.total_amount;
  END IF;
  IF NEW.status = 'cancelled' AND v_paid > 0.005 THEN
    RAISE EXCEPTION 'পেমেন্ট আছে এমন অর্ডার সরাসরি বাতিল করা যাবে না — "Cancel order" ব্যবহার করুন';
  END IF;
  NEW.paid_amount := v_paid;
  NEW.due_amount := NEW.total_amount - v_paid;
  NEW.payment_method := CASE WHEN NEW.due_amount <= 0.005 THEN 'cash' WHEN v_paid > 0 THEN 'partial' ELSE 'due' END;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION fcf_order_after_change() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    PERFORM fcf_refresh_customer(OLD.customer_id);
    RETURN OLD;
  END IF;
  PERFORM fcf_refresh_customer(NEW.customer_id);
  IF TG_OP = 'UPDATE' AND OLD.customer_id IS DISTINCT FROM NEW.customer_id THEN
    PERFORM fcf_refresh_customer(OLD.customer_id);
  END IF;
  UPDATE invoices SET customer_id = NEW.customer_id, total_amount = NEW.total_amount,
                      paid_amount = NEW.paid_amount, due_amount = NEW.due_amount
  WHERE order_id = NEW.id
    AND (customer_id, total_amount, paid_amount, due_amount)
        IS DISTINCT FROM (NEW.customer_id, NEW.total_amount, NEW.paid_amount, NEW.due_amount);
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION fcf_create_invoice() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  INSERT INTO invoices (invoice_number, order_id, customer_id, total_amount, paid_amount, due_amount)
  VALUES (fcf_next_number('INV'), NEW.id, NEW.customer_id, NEW.total_amount, NEW.paid_amount, NEW.due_amount)
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END $$;

-- Stock follows order status (never below zero) ---------------
CREATE OR REPLACE FUNCTION fcf_order_stock_sync() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE item RECORD; cur INT;
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status = 'delivered' THEN
      FOR item IN SELECT product_id, quantity FROM order_items WHERE order_id = OLD.id LOOP
        SELECT stock_quantity INTO cur FROM products WHERE id = item.product_id FOR UPDATE;
        UPDATE products SET stock_quantity = cur + item.quantity, updated_at = NOW() WHERE id = item.product_id;
        INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, reference_id, reference_type, note, created_by)
        VALUES (item.product_id, 'sale_revert', item.quantity, cur, cur + item.quantity, OLD.id, 'order', 'Order deleted (was Delivered): ' || OLD.order_number, auth.uid());
      END LOOP;
    END IF;
    RETURN OLD;
  END IF;

  IF (TG_OP = 'INSERT' AND NEW.status = 'delivered')
     OR (TG_OP = 'UPDATE' AND OLD.status IS DISTINCT FROM NEW.status AND NEW.status = 'delivered') THEN
    FOR item IN SELECT oi.product_id, oi.quantity, p.name, p.subject FROM order_items oi JOIN products p ON p.id = oi.product_id WHERE oi.order_id = NEW.id LOOP
      SELECT stock_quantity INTO cur FROM products WHERE id = item.product_id FOR UPDATE;
      IF cur < item.quantity THEN
        RAISE EXCEPTION 'স্টক নেই: % % — আছে %, লাগবে %', item.name, COALESCE(item.subject, ''), cur, item.quantity;
      END IF;
      UPDATE products SET stock_quantity = cur - item.quantity, updated_at = NOW() WHERE id = item.product_id;
      INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, reference_id, reference_type, note, created_by)
      VALUES (item.product_id, 'sale_out', item.quantity, cur, cur - item.quantity, NEW.id, 'order', 'Order Delivered: ' || NEW.order_number, auth.uid());
    END LOOP;
  ELSIF TG_OP = 'UPDATE' AND OLD.status = 'delivered' AND NEW.status IS DISTINCT FROM 'delivered' THEN
    FOR item IN SELECT product_id, quantity FROM order_items WHERE order_id = NEW.id LOOP
      SELECT stock_quantity INTO cur FROM products WHERE id = item.product_id FOR UPDATE;
      UPDATE products SET stock_quantity = cur + item.quantity, updated_at = NOW() WHERE id = item.product_id;
      INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, reference_id, reference_type, note, created_by)
      VALUES (item.product_id, 'sale_revert', item.quantity, cur, cur + item.quantity, NEW.id, 'order', 'Order Status changed Delivered → ' || NEW.status || ': ' || NEW.order_number, auth.uid());
    END LOOP;
  END IF;
  RETURN NEW;
END $$;

-- Order items ---------------------------------------------------
CREATE OR REPLACE FUNCTION fcf_order_item_before_insert() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.cost_price IS NULL THEN
    SELECT purchase_price INTO NEW.cost_price FROM products WHERE id = NEW.product_id;
  END IF;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION fcf_order_item_delete_handler() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE st TEXT; num TEXT; cur INT;
BEGIN
  SELECT status, order_number INTO st, num FROM orders WHERE id = OLD.order_id;
  IF st = 'delivered' THEN
    SELECT stock_quantity INTO cur FROM products WHERE id = OLD.product_id FOR UPDATE;
    UPDATE products SET stock_quantity = cur + OLD.quantity, updated_at = NOW() WHERE id = OLD.product_id;
    INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, reference_id, reference_type, note, created_by)
    VALUES (OLD.product_id, 'sale_revert', OLD.quantity, cur, cur + OLD.quantity, OLD.order_id, 'order', 'Item removed from Delivered Order: ' || num, auth.uid());
  END IF;
  RETURN OLD;
END $$;

CREATE OR REPLACE FUNCTION fcf_touch_order() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE orders SET updated_at = NOW() WHERE id = COALESCE(NEW.order_id, OLD.order_id);
  IF TG_OP = 'UPDATE' AND NEW.order_id IS DISTINCT FROM OLD.order_id THEN
    UPDATE orders SET updated_at = NOW() WHERE id = OLD.order_id;
  END IF;
  RETURN COALESCE(NEW, OLD);
END $$;

-- Payments -----------------------------------------------------
CREATE OR REPLACE FUNCTION fcf_payment_after_change() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE o UUID;
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.status IS DISTINCT FROM NEW.status THEN
    FOR o IN SELECT DISTINCT order_id FROM payment_allocations WHERE payment_id = NEW.id LOOP
      UPDATE orders SET updated_at = NOW() WHERE id = o;
    END LOOP;
  END IF;
  PERFORM fcf_refresh_customer(COALESCE(NEW.customer_id, OLD.customer_id));
  IF TG_OP = 'UPDATE' AND OLD.customer_id IS DISTINCT FROM NEW.customer_id THEN
    PERFORM fcf_refresh_customer(OLD.customer_id);
  END IF;
  RETURN COALESCE(NEW, OLD);
END $$;

CREATE OR REPLACE FUNCTION fcf_alloc_after_change() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c UUID;
BEGIN
  UPDATE orders SET updated_at = NOW() WHERE id = COALESCE(NEW.order_id, OLD.order_id);
  SELECT customer_id INTO c FROM payments WHERE id = COALESCE(NEW.payment_id, OLD.payment_id);
  IF c IS NOT NULL THEN PERFORM fcf_refresh_customer(c); END IF;
  RETURN COALESCE(NEW, OLD);
END $$;

-- Purchases ----------------------------------------------------
CREATE OR REPLACE FUNCTION fcf_purchase_paid(p_purchase UUID) RETURNS NUMERIC
LANGUAGE sql STABLE AS $$
  SELECT COALESCE(SUM(a.amount), 0)
  FROM supplier_payment_allocations a JOIN supplier_payments p ON p.id = a.payment_id
  WHERE a.purchase_id = p_purchase AND p.status = 'active'
$$;

CREATE OR REPLACE FUNCTION fcf_refresh_supplier(p_supplier UUID) RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE suppliers s SET
    total_due = COALESCE((SELECT SUM(due_amount) FROM purchases WHERE supplier_id = s.id AND status <> 'cancelled'), 0),
    credit_balance = COALESCE((SELECT SUM(p.amount - COALESCE((SELECT SUM(a.amount) FROM supplier_payment_allocations a WHERE a.payment_id = p.id), 0))
                               FROM supplier_payments p WHERE p.supplier_id = s.id AND p.status = 'active'), 0),
    updated_at = NOW()
  WHERE s.id = p_supplier
$$;

CREATE OR REPLACE FUNCTION fcf_purchase_before_update() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_paid NUMERIC;
BEGIN
  IF EXISTS (SELECT 1 FROM purchase_items WHERE purchase_id = NEW.id) THEN
    NEW.total_amount := (SELECT COALESCE(SUM((quantity - returned_qty) * unit_price), 0) FROM purchase_items WHERE purchase_id = NEW.id);
  END IF;
  IF NEW.status = 'cancelled' THEN NEW.total_amount := 0; END IF;
  v_paid := fcf_purchase_paid(NEW.id);
  IF v_paid > NEW.total_amount + 0.005 AND current_setting('fcf.defer_check', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION 'সাপ্লায়ারকে পরিশোধ (%) ক্রয়ের মোট (%) থেকে বেশি হতে পারবে না', v_paid, NEW.total_amount;
  END IF;
  NEW.paid_amount := v_paid;
  NEW.due_amount := NEW.total_amount - v_paid;
  NEW.payment_method := CASE WHEN NEW.due_amount <= 0.005 THEN 'cash' WHEN v_paid > 0 THEN 'partial' ELSE 'due' END;
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION fcf_purchase_after_change() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM fcf_refresh_supplier(COALESCE(NEW.supplier_id, OLD.supplier_id));
  RETURN COALESCE(NEW, OLD);
END $$;

CREATE OR REPLACE FUNCTION fcf_touch_purchase() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE purchases SET updated_at = NOW() WHERE id = COALESCE(NEW.purchase_id, OLD.purchase_id);
  RETURN COALESCE(NEW, OLD);
END $$;

CREATE OR REPLACE FUNCTION fcf_spay_after_change() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE pu UUID;
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.status IS DISTINCT FROM NEW.status THEN
    FOR pu IN SELECT DISTINCT purchase_id FROM supplier_payment_allocations WHERE payment_id = NEW.id LOOP
      UPDATE purchases SET updated_at = NOW() WHERE id = pu;
    END LOOP;
  END IF;
  PERFORM fcf_refresh_supplier(COALESCE(NEW.supplier_id, OLD.supplier_id));
  RETURN COALESCE(NEW, OLD);
END $$;

CREATE OR REPLACE FUNCTION fcf_spay_alloc_after_change() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE s UUID;
BEGIN
  UPDATE purchases SET updated_at = NOW() WHERE id = COALESCE(NEW.purchase_id, OLD.purchase_id);
  SELECT supplier_id INTO s FROM supplier_payments WHERE id = COALESCE(NEW.payment_id, OLD.payment_id);
  IF s IS NOT NULL THEN PERFORM fcf_refresh_supplier(s); END IF;
  RETURN COALESCE(NEW, OLD);
END $$;

-- Audit log ----------------------------------------------------
CREATE OR REPLACE FUNCTION fcf_audit() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE o JSONB; n JSONB;
BEGIN
  IF TG_OP <> 'INSERT' THEN o := to_jsonb(OLD); END IF;
  IF TG_OP <> 'DELETE' THEN n := to_jsonb(NEW); END IF;
  IF TG_OP = 'UPDATE' AND (o - 'updated_at' - 'sort_order') = (n - 'updated_at' - 'sort_order') THEN
    RETURN NEW;
  END IF;
  INSERT INTO audit_log (table_name, row_id, action, old_data, new_data, user_id)
  VALUES (TG_TABLE_NAME, COALESCE(n->>'id', o->>'id'), TG_OP, o, n, auth.uid());
  RETURN COALESCE(NEW, OLD);
END $$;

-- ------------------------------------------------------------
-- 6. Wire up triggers
-- ------------------------------------------------------------
DROP TRIGGER IF EXISTS fcf_trg_order_before_update ON orders;
CREATE TRIGGER fcf_trg_order_before_update BEFORE UPDATE ON orders
  FOR EACH ROW EXECUTE FUNCTION fcf_order_before_update();

DROP TRIGGER IF EXISTS fcf_trg_order_stock_ins_upd ON orders;
CREATE TRIGGER fcf_trg_order_stock_ins_upd AFTER INSERT OR UPDATE OF status ON orders
  FOR EACH ROW EXECUTE FUNCTION fcf_order_stock_sync();
DROP TRIGGER IF EXISTS fcf_trg_order_stock_del ON orders;
CREATE TRIGGER fcf_trg_order_stock_del BEFORE DELETE ON orders
  FOR EACH ROW EXECUTE FUNCTION fcf_order_stock_sync();

DROP TRIGGER IF EXISTS fcf_trg_order_after_change ON orders;
CREATE TRIGGER fcf_trg_order_after_change AFTER INSERT OR UPDATE OR DELETE ON orders
  FOR EACH ROW EXECUTE FUNCTION fcf_order_after_change();

DROP TRIGGER IF EXISTS fcf_trg_order_create_invoice ON orders;
CREATE TRIGGER fcf_trg_order_create_invoice AFTER INSERT ON orders
  FOR EACH ROW EXECUTE FUNCTION fcf_create_invoice();

DROP TRIGGER IF EXISTS fcf_trg_order_item_before_insert ON order_items;
CREATE TRIGGER fcf_trg_order_item_before_insert BEFORE INSERT ON order_items
  FOR EACH ROW EXECUTE FUNCTION fcf_order_item_before_insert();
DROP TRIGGER IF EXISTS fcf_trg_order_item_delete ON order_items;
CREATE TRIGGER fcf_trg_order_item_delete BEFORE DELETE ON order_items
  FOR EACH ROW EXECUTE FUNCTION fcf_order_item_delete_handler();
DROP TRIGGER IF EXISTS fcf_trg_order_item_touch ON order_items;
CREATE TRIGGER fcf_trg_order_item_touch AFTER INSERT OR UPDATE OR DELETE ON order_items
  FOR EACH ROW EXECUTE FUNCTION fcf_touch_order();

DROP TRIGGER IF EXISTS fcf_trg_payment_after_change ON payments;
CREATE TRIGGER fcf_trg_payment_after_change AFTER INSERT OR UPDATE OR DELETE ON payments
  FOR EACH ROW EXECUTE FUNCTION fcf_payment_after_change();
DROP TRIGGER IF EXISTS fcf_trg_alloc_after_change ON payment_allocations;
CREATE TRIGGER fcf_trg_alloc_after_change AFTER INSERT OR UPDATE OR DELETE ON payment_allocations
  FOR EACH ROW EXECUTE FUNCTION fcf_alloc_after_change();

DROP TRIGGER IF EXISTS fcf_trg_purchase_before_update ON purchases;
CREATE TRIGGER fcf_trg_purchase_before_update BEFORE UPDATE ON purchases
  FOR EACH ROW EXECUTE FUNCTION fcf_purchase_before_update();
DROP TRIGGER IF EXISTS fcf_trg_purchase_after_change ON purchases;
CREATE TRIGGER fcf_trg_purchase_after_change AFTER INSERT OR UPDATE OR DELETE ON purchases
  FOR EACH ROW EXECUTE FUNCTION fcf_purchase_after_change();
DROP TRIGGER IF EXISTS fcf_trg_purchase_item_touch ON purchase_items;
CREATE TRIGGER fcf_trg_purchase_item_touch AFTER INSERT OR UPDATE OR DELETE ON purchase_items
  FOR EACH ROW EXECUTE FUNCTION fcf_touch_purchase();
DROP TRIGGER IF EXISTS fcf_trg_spay_after_change ON supplier_payments;
CREATE TRIGGER fcf_trg_spay_after_change AFTER INSERT OR UPDATE OR DELETE ON supplier_payments
  FOR EACH ROW EXECUTE FUNCTION fcf_spay_after_change();
DROP TRIGGER IF EXISTS fcf_trg_spay_alloc_after_change ON supplier_payment_allocations;
CREATE TRIGGER fcf_trg_spay_alloc_after_change AFTER INSERT OR UPDATE OR DELETE ON supplier_payment_allocations
  FOR EACH ROW EXECUTE FUNCTION fcf_spay_alloc_after_change();

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['orders','order_items','payments','payment_allocations','purchases','purchase_items',
                           'supplier_payments','supplier_payment_allocations','products','customers','suppliers',
                           'expenses','profiles','settings']
  LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS fcf_trg_audit ON %I', t);
    EXECUTE format('CREATE TRIGGER fcf_trg_audit AFTER INSERT OR UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION fcf_audit()', t);
  END LOOP;
END $$;

-- ------------------------------------------------------------
-- 7. Business operations (called from the app with supabase.rpc)
-- ------------------------------------------------------------
-- internal: add a receipt and allocate it to one order or FIFO over a customer's due orders
CREATE OR REPLACE FUNCTION fcf_add_receipt(p_customer UUID, p_amount NUMERIC, p_method TEXT, p_date DATE,
                                           p_note TEXT, p_order UUID, p_fifo BOOLEAN)
RETURNS UUID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_pay UUID; v_left NUMERIC := ROUND(p_amount, 2); r RECORD; v_take NUMERIC;
BEGIN
  IF v_left <= 0 THEN RAISE EXCEPTION 'টাকার পরিমাণ সঠিক নয়'; END IF;
  INSERT INTO payments (payment_number, customer_id, amount, payment_method, payment_date, note, created_by, order_id, kind, status)
  VALUES (fcf_next_number('PAY'), p_customer, v_left, COALESCE(p_method, 'cash'), COALESCE(p_date, fcf_today()),
          NULLIF(p_note, ''), auth.uid(), p_order, 'receipt', 'active')
  RETURNING id INTO v_pay;

  IF p_order IS NOT NULL THEN
    SELECT due_amount INTO v_take FROM orders WHERE id = p_order FOR UPDATE;
    IF v_left > v_take + 0.005 THEN RAISE EXCEPTION 'পেমেন্ট (%) অর্ডারের বাকি (%) থেকে বেশি', v_left, v_take; END IF;
    INSERT INTO payment_allocations (payment_id, order_id, amount) VALUES (v_pay, p_order, v_left);
  ELSIF p_fifo THEN
    FOR r IN SELECT id, due_amount FROM orders
             WHERE customer_id = p_customer AND status <> 'cancelled' AND due_amount > 0.005
             ORDER BY created_at, order_number FOR UPDATE LOOP
      EXIT WHEN v_left <= 0.005;
      v_take := LEAST(v_left, r.due_amount);
      INSERT INTO payment_allocations (payment_id, order_id, amount) VALUES (v_pay, r.id, v_take);
      v_left := v_left - v_take;
    END LOOP;
  END IF;
  RETURN v_pay;
END $$;

-- internal: take back up to p_amount of allocations from an order (newest first);
-- if p_refund the freed money is recorded as refunded to the customer, else it stays as customer credit
CREATE OR REPLACE FUNCTION fcf_release_order_payments(p_order UUID, p_amount NUMERIC, p_refund BOOLEAN, p_note TEXT)
RETURNS NUMERIC LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_left NUMERIC := ROUND(p_amount, 2); r RECORD; v_take NUMERIC;
BEGIN
  FOR r IN SELECT a.id, a.amount, a.payment_id, p.customer_id, p.payment_method
           FROM payment_allocations a JOIN payments p ON p.id = a.payment_id
           WHERE a.order_id = p_order AND p.status = 'active'
           ORDER BY p.payment_date DESC, p.created_at DESC LOOP
    EXIT WHEN v_left <= 0.005;
    v_take := LEAST(v_left, r.amount);
    IF v_take >= r.amount - 0.005 THEN
      DELETE FROM payment_allocations WHERE id = r.id;
    ELSE
      UPDATE payment_allocations SET amount = amount - v_take WHERE id = r.id;
    END IF;
    IF p_refund THEN
      INSERT INTO payments (payment_number, customer_id, amount, payment_method, payment_date, note, created_by, order_id, kind, refund_of, status)
      VALUES (fcf_next_number('PAY'), r.customer_id, v_take, r.payment_method, fcf_today(), p_note, auth.uid(), p_order, 'refund', r.payment_id, 'active');
    END IF;
    v_left := v_left - v_take;
  END LOOP;
  RETURN ROUND(p_amount, 2) - v_left;
END $$;

CREATE OR REPLACE FUNCTION fcf_insert_order_items(p_order UUID, p_items JSONB)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE it JSONB; q INT; up NUMERIC; dc NUMERIC;
BEGIN
  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'অন্তত একটি পণ্য দিন';
  END IF;
  FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    q  := (it->>'quantity')::int;
    up := ROUND((it->>'unit_price')::numeric, 2);
    dc := ROUND(COALESCE((it->>'discount')::numeric, 0), 2);
    IF q IS NULL OR q <= 0 THEN RAISE EXCEPTION 'পরিমাণ সঠিক নয়'; END IF;
    IF up IS NULL OR up < 0 OR dc < 0 OR dc > q * up THEN RAISE EXCEPTION 'দাম/ছাড় সঠিক নয়'; END IF;
    INSERT INTO order_items (order_id, product_id, quantity, unit_price, discount, line_total)
    VALUES (p_order, (it->>'product_id')::uuid, q, up, dc, ROUND(q * up - dc, 2));
  END LOOP;
END $$;

-- Create order ---------------------------------------------------
-- p: {customer_id, status, discount_amount, paid_amount, money_method, payment_date, note, items:[{product_id,quantity,unit_price,discount}]}
CREATE OR REPLACE FUNCTION fcf_create_order(p JSONB) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_user(); v_id UUID; v_num TEXT; v_status TEXT := COALESCE(p->>'status', 'pending');
        v_paid NUMERIC := ROUND(COALESCE((p->>'paid_amount')::numeric, 0), 2); v_total NUMERIC;
BEGIN
  IF v_status NOT IN ('pending','confirmed','delivered') THEN RAISE EXCEPTION 'অর্ডারের অবস্থা সঠিক নয়'; END IF;
  IF NOT EXISTS (SELECT 1 FROM customers WHERE id = (p->>'customer_id')::uuid) THEN RAISE EXCEPTION 'কাস্টমার পাওয়া যায়নি'; END IF;
  v_num := fcf_next_number('ORD');
  INSERT INTO orders (order_number, customer_id, status, payment_method, subtotal, discount_amount, total_amount, paid_amount, due_amount, note, created_by)
  VALUES (v_num, (p->>'customer_id')::uuid, 'pending', 'due', 0, ROUND(COALESCE((p->>'discount_amount')::numeric, 0), 2), 0, 0, 0, NULLIF(p->>'note', ''), v_uid)
  RETURNING id INTO v_id;
  PERFORM fcf_insert_order_items(v_id, p->'items');
  SELECT total_amount INTO v_total FROM orders WHERE id = v_id;
  IF v_paid < 0 OR v_paid > v_total + 0.005 THEN RAISE EXCEPTION 'পরিশোধ (%) বিলের মোট (%) থেকে বেশি', v_paid, v_total; END IF;
  IF v_paid > 0 THEN
    PERFORM fcf_add_receipt((p->>'customer_id')::uuid, v_paid, p->>'money_method', (p->>'payment_date')::date,
                            'Paid with order ' || v_num, v_id, FALSE);
  END IF;
  IF v_status <> 'pending' THEN UPDATE orders SET status = v_status WHERE id = v_id; END IF;
  RETURN jsonb_build_object('id', v_id, 'order_number', v_num);
END $$;

-- Edit order -----------------------------------------------------
-- p: {customer_id, discount_amount, note, items:[...], paid_amount (optional target), money_method}
CREATE OR REPLACE FUNCTION fcf_update_order(p_order_id UUID, p JSONB) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_user(); o orders%ROWTYPE; v_new_cust UUID; v_paid NUMERIC; v_target NUMERIC; v_total NUMERIC;
BEGIN
  SELECT * INTO o FROM orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'অর্ডার পাওয়া যায়নি'; END IF;
  IF o.status = 'cancelled' THEN RAISE EXCEPTION 'বাতিল অর্ডার এডিট করা যাবে না'; END IF;
  v_new_cust := COALESCE((p->>'customer_id')::uuid, o.customer_id);

  IF v_new_cust <> o.customer_id THEN
    IF EXISTS (SELECT 1 FROM payment_allocations a JOIN payment_allocations b ON b.payment_id = a.payment_id AND b.order_id <> a.order_id
               WHERE a.order_id = p_order_id) THEN
      RAISE EXCEPTION 'এই অর্ডারের পেমেন্ট অন্য অর্ডারেও ভাগ করা আছে — কাস্টমার বদলানো যাবে না';
    END IF;
    UPDATE payments SET customer_id = v_new_cust
    WHERE id IN (SELECT payment_id FROM payment_allocations WHERE order_id = p_order_id) OR (order_id = p_order_id);
  END IF;

  PERFORM set_config('fcf.defer_check', 'on', true);
  IF o.status = 'delivered' THEN UPDATE orders SET status = 'confirmed' WHERE id = p_order_id; END IF;
  DELETE FROM order_items WHERE order_id = p_order_id;
  PERFORM fcf_insert_order_items(p_order_id, p->'items');
  UPDATE orders SET customer_id = v_new_cust,
                    discount_amount = ROUND(COALESCE((p->>'discount_amount')::numeric, discount_amount), 2),
                    note = CASE WHEN p ? 'note' THEN NULLIF(p->>'note', '') ELSE note END
  WHERE id = p_order_id;

  SELECT total_amount, paid_amount INTO v_total, v_paid FROM orders WHERE id = p_order_id;
  v_target := CASE WHEN p ? 'paid_amount' THEN ROUND((p->>'paid_amount')::numeric, 2) ELSE LEAST(v_paid, v_total) END;
  IF v_target < 0 OR v_target > v_total + 0.005 THEN RAISE EXCEPTION 'পরিশোধ (%) বিলের মোট (%) থেকে বেশি', v_target, v_total; END IF;
  IF v_target > v_paid + 0.005 THEN
    PERFORM fcf_add_receipt(v_new_cust, v_target - v_paid, p->>'money_method', fcf_today(), 'Paid on edit of ' || o.order_number, p_order_id, FALSE);
  ELSIF v_target < v_paid - 0.005 THEN
    PERFORM fcf_release_order_payments(p_order_id, v_paid - v_target, TRUE, 'Refund on edit of ' || o.order_number);
  END IF;

  PERFORM set_config('fcf.defer_check', 'off', true);
  UPDATE orders SET updated_at = NOW() WHERE id = p_order_id;  -- re-check paid <= total
  IF o.status = 'delivered' THEN UPDATE orders SET status = 'delivered' WHERE id = p_order_id; END IF;
  RETURN jsonb_build_object('id', p_order_id, 'order_number', o.order_number);
END $$;

-- Receive payment for one order (optionally with extra discount) ---
CREATE OR REPLACE FUNCTION fcf_receive_order_payment(p_order_id UUID, p_amount NUMERIC, p_discount NUMERIC DEFAULT 0,
                                                     p_method TEXT DEFAULT 'cash', p_date DATE DEFAULT NULL, p_note TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_user(); o orders%ROWTYPE; v_pay UUID;
BEGIN
  SELECT * INTO o FROM orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND OR o.status = 'cancelled' THEN RAISE EXCEPTION 'অর্ডার পাওয়া যায়নি বা বাতিল'; END IF;
  p_amount := ROUND(COALESCE(p_amount, 0), 2); p_discount := ROUND(COALESCE(p_discount, 0), 2);
  IF p_amount < 0 OR p_discount < 0 OR (p_amount = 0 AND p_discount = 0) THEN RAISE EXCEPTION 'টাকা বা ছাড়ের পরিমাণ দিন'; END IF;
  IF p_amount + p_discount > o.due_amount + 0.005 THEN RAISE EXCEPTION 'পেমেন্ট + ছাড় (%) অর্ডারের বাকি (%) থেকে বেশি', p_amount + p_discount, o.due_amount; END IF;
  IF p_discount > 0 THEN UPDATE orders SET discount_amount = discount_amount + p_discount WHERE id = p_order_id; END IF;
  IF p_amount > 0 THEN
    v_pay := fcf_add_receipt(o.customer_id, p_amount, p_method, p_date, COALESCE(NULLIF(p_note, ''), 'Payment for Order ' || o.order_number), p_order_id, FALSE);
  END IF;
  RETURN jsonb_build_object('payment_id', v_pay);
END $$;

-- Receive payment from a customer (applied to oldest dues first) ---
CREATE OR REPLACE FUNCTION fcf_receive_customer_payment(p_customer_id UUID, p_amount NUMERIC, p_method TEXT DEFAULT 'cash',
                                                        p_date DATE DEFAULT NULL, p_note TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_user(); v_pay UUID; v_unapplied NUMERIC;
BEGIN
  IF get_my_role() <> 'admin' AND COALESCE((SELECT value FROM settings WHERE key = 'perm_staff_payments'), 'false') <> 'true' THEN
    RAISE EXCEPTION 'এই কাজের অনুমতি নেই';
  END IF;
  v_pay := fcf_add_receipt(p_customer_id, p_amount, p_method, p_date, p_note, NULL, TRUE);
  v_unapplied := fcf_payment_unapplied(v_pay);
  RETURN jsonb_build_object('payment_id', v_pay, 'applied', ROUND(p_amount, 2) - v_unapplied, 'credit', v_unapplied);
END $$;

-- Apply a customer's unapplied credit to their oldest dues (admin) ---
CREATE OR REPLACE FUNCTION fcf_apply_customer_credit(p_customer_id UUID) RETURNS NUMERIC
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin(); r RECORD; o RECORD; v_left NUMERIC; v_take NUMERIC; v_applied NUMERIC := 0;
BEGIN
  FOR r IN SELECT id FROM payments WHERE customer_id = p_customer_id AND kind = 'receipt' AND status = 'active' ORDER BY payment_date, created_at LOOP
    v_left := fcf_payment_unapplied(r.id);
    CONTINUE WHEN v_left <= 0.005;
    FOR o IN SELECT id, due_amount FROM orders WHERE customer_id = p_customer_id AND status <> 'cancelled' AND due_amount > 0.005
             ORDER BY created_at, order_number FOR UPDATE LOOP
      EXIT WHEN v_left <= 0.005;
      SELECT due_amount INTO v_take FROM orders WHERE id = o.id;
      v_take := LEAST(v_left, v_take);
      CONTINUE WHEN v_take <= 0.005;
      INSERT INTO payment_allocations (payment_id, order_id, amount) VALUES (r.id, o.id, v_take);
      v_left := v_left - v_take; v_applied := v_applied + v_take;
    END LOOP;
  END LOOP;
  RETURN v_applied;
END $$;

-- Void a customer payment (admin) — money did not come / entered by mistake ---
CREATE OR REPLACE FUNCTION fcf_void_payment(p_payment_id UUID, p_reason TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin();
BEGIN
  IF COALESCE(TRIM(p_reason), '') = '' THEN RAISE EXCEPTION 'বাতিলের কারণ লিখুন'; END IF;
  UPDATE payments SET status = 'void', voided_at = NOW(), voided_by = v_uid, void_reason = p_reason
  WHERE (id = p_payment_id OR refund_of = p_payment_id) AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'পেমেন্ট পাওয়া যায়নি বা আগেই বাতিল'; END IF;
END $$;

-- Cancel order (admin) — stock comes back; payments refunded or kept as credit ---
CREATE OR REPLACE FUNCTION fcf_cancel_order(p_order_id UUID, p_reason TEXT, p_refund BOOLEAN DEFAULT TRUE) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin(); o orders%ROWTYPE;
BEGIN
  IF COALESCE(TRIM(p_reason), '') = '' THEN RAISE EXCEPTION 'বাতিলের কারণ লিখুন'; END IF;
  SELECT * INTO o FROM orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND OR o.status = 'cancelled' THEN RAISE EXCEPTION 'অর্ডার পাওয়া যায়নি বা আগেই বাতিল'; END IF;
  IF o.paid_amount > 0 THEN
    PERFORM fcf_release_order_payments(p_order_id, o.paid_amount, p_refund, 'Refund: order ' || o.order_number || ' cancelled');
  END IF;
  UPDATE orders SET status = 'cancelled',
                    note = TRIM(BOTH ' ' FROM COALESCE(note, '') || ' [বাতিল: ' || p_reason || ']')
  WHERE id = p_order_id;
END $$;

-- Stock adjustment (admin) ---------------------------------------
CREATE OR REPLACE FUNCTION fcf_adjust_stock(p_product_id UUID, p_type TEXT, p_qty INT, p_reason TEXT) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin(); cur INT; nxt INT;
BEGIN
  IF p_type NOT IN ('manual_in','manual_out') THEN RAISE EXCEPTION 'ধরন সঠিক নয়'; END IF;
  IF p_qty IS NULL OR p_qty <= 0 THEN RAISE EXCEPTION 'পরিমাণ সঠিক নয়'; END IF;
  IF COALESCE(TRIM(p_reason), '') = '' THEN RAISE EXCEPTION 'কারণ লিখুন'; END IF;
  SELECT stock_quantity INTO cur FROM products WHERE id = p_product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'পণ্য পাওয়া যায়নি'; END IF;
  nxt := CASE WHEN p_type = 'manual_in' THEN cur + p_qty ELSE cur - p_qty END;
  IF nxt < 0 THEN RAISE EXCEPTION 'স্টকে আছে %, এর বেশি কমানো যাবে না', cur; END IF;
  UPDATE products SET stock_quantity = nxt, updated_at = NOW() WHERE id = p_product_id;
  INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, note, created_by)
  VALUES (p_product_id, p_type, p_qty, cur, nxt, p_reason, v_uid);
  RETURN nxt;
END $$;

-- Supplier payment (admin): to one purchase or oldest purchase dues first ---
CREATE OR REPLACE FUNCTION fcf_receive_supplier_payment(p_supplier_id UUID, p_purchase_id UUID, p_amount NUMERIC,
                                                        p_method TEXT DEFAULT 'cash', p_date DATE DEFAULT NULL, p_note TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin(); v_pay UUID; v_left NUMERIC := ROUND(p_amount, 2); r RECORD; v_take NUMERIC;
BEGIN
  IF v_left IS NULL OR v_left <= 0 THEN RAISE EXCEPTION 'টাকার পরিমাণ সঠিক নয়'; END IF;
  INSERT INTO supplier_payments (payment_number, supplier_id, amount, payment_method, payment_date, note, created_by, purchase_id, status)
  VALUES (fcf_next_number('SPAY'), p_supplier_id, v_left, COALESCE(p_method, 'cash'), COALESCE(p_date, fcf_today()), NULLIF(p_note, ''), v_uid, p_purchase_id, 'active')
  RETURNING id INTO v_pay;
  FOR r IN SELECT id, due_amount FROM purchases
           WHERE supplier_id = p_supplier_id AND status <> 'cancelled' AND due_amount > 0.005
             AND (p_purchase_id IS NULL OR id = p_purchase_id)
           ORDER BY purchase_date, created_at FOR UPDATE LOOP
    EXIT WHEN v_left <= 0.005;
    v_take := LEAST(v_left, r.due_amount);
    INSERT INTO supplier_payment_allocations (payment_id, purchase_id, amount) VALUES (v_pay, r.id, v_take);
    v_left := v_left - v_take;
  END LOOP;
  IF p_purchase_id IS NOT NULL AND v_left > 0.005 THEN RAISE EXCEPTION 'পেমেন্ট ক্রয়ের বাকির চেয়ে বেশি'; END IF;
  RETURN jsonb_build_object('payment_id', v_pay, 'credit', v_left);
END $$;

CREATE OR REPLACE FUNCTION fcf_void_supplier_payment(p_payment_id UUID, p_reason TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin();
BEGIN
  IF COALESCE(TRIM(p_reason), '') = '' THEN RAISE EXCEPTION 'বাতিলের কারণ লিখুন'; END IF;
  UPDATE supplier_payments SET status = 'void', voided_at = NOW(), voided_by = v_uid, void_reason = p_reason
  WHERE id = p_payment_id AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'পেমেন্ট পাওয়া যায়নি বা আগেই বাতিল'; END IF;
END $$;

-- Create purchase (admin): stock in + weighted average cost + optional payment ---
-- p: {supplier_id, purchase_date, note, paid_amount, money_method, items:[{product_id,quantity,unit_price}]}
CREATE OR REPLACE FUNCTION fcf_create_purchase(p JSONB) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin(); v_id UUID; v_num TEXT; it JSONB; q INT; up NUMERIC; cur INT; cost NUMERIC;
        v_paid NUMERIC := ROUND(COALESCE((p->>'paid_amount')::numeric, 0), 2); v_total NUMERIC; v_pid UUID;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM suppliers WHERE id = (p->>'supplier_id')::uuid) THEN RAISE EXCEPTION 'সাপ্লায়ার পাওয়া যায়নি'; END IF;
  IF p->'items' IS NULL OR jsonb_array_length(p->'items') = 0 THEN RAISE EXCEPTION 'অন্তত একটি পণ্য দিন'; END IF;
  v_num := fcf_next_number('PUR');
  INSERT INTO purchases (purchase_number, supplier_id, status, payment_method, total_amount, paid_amount, due_amount, purchase_date, note, created_by)
  VALUES (v_num, (p->>'supplier_id')::uuid, 'received', 'due', 0, 0, 0, COALESCE((p->>'purchase_date')::date, fcf_today()), NULLIF(p->>'note', ''), v_uid)
  RETURNING id INTO v_id;
  FOR it IN SELECT * FROM jsonb_array_elements(p->'items') LOOP
    q := (it->>'quantity')::int; up := ROUND((it->>'unit_price')::numeric, 2); v_pid := (it->>'product_id')::uuid;
    IF q IS NULL OR q <= 0 OR up IS NULL OR up < 0 THEN RAISE EXCEPTION 'পরিমাণ/দাম সঠিক নয়'; END IF;
    INSERT INTO purchase_items (purchase_id, product_id, quantity, unit_price, line_total) VALUES (v_id, v_pid, q, up, ROUND(q * up, 2));
    SELECT stock_quantity, purchase_price INTO cur, cost FROM products WHERE id = v_pid FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'পণ্য পাওয়া যায়নি'; END IF;
    UPDATE products SET stock_quantity = cur + q,
                        purchase_price = ROUND((GREATEST(cur, 0) * cost + q * up) / NULLIF(GREATEST(cur, 0) + q, 0), 2),
                        updated_at = NOW()
    WHERE id = v_pid;
    INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, reference_id, reference_type, note, created_by)
    VALUES (v_pid, 'purchase_in', q, cur, cur + q, v_id, 'purchase', 'Purchase: ' || v_num, v_uid);
  END LOOP;
  SELECT total_amount INTO v_total FROM purchases WHERE id = v_id;
  IF v_paid < 0 OR v_paid > v_total + 0.005 THEN RAISE EXCEPTION 'পরিশোধ ক্রয়ের মোটের চেয়ে বেশি'; END IF;
  IF v_paid > 0 THEN
    PERFORM fcf_receive_supplier_payment((p->>'supplier_id')::uuid, v_id, v_paid, p->>'money_method', COALESCE((p->>'purchase_date')::date, fcf_today()), 'Paid with purchase ' || v_num);
  END IF;
  RETURN jsonb_build_object('id', v_id, 'purchase_number', v_num);
END $$;

-- Return goods to supplier (admin) ---------------------------------
-- p_items: [{purchase_item_id, quantity}]
CREATE OR REPLACE FUNCTION fcf_purchase_return(p_purchase_id UUID, p_items JSONB, p_reason TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin(); pu purchases%ROWTYPE; it JSONB; pi purchase_items%ROWTYPE; q INT; cur INT;
        v_total NUMERIC; v_paid NUMERIC; r RECORD; v_left NUMERIC; v_take NUMERIC;
BEGIN
  IF COALESCE(TRIM(p_reason), '') = '' THEN RAISE EXCEPTION 'ফেরতের কারণ লিখুন'; END IF;
  SELECT * INTO pu FROM purchases WHERE id = p_purchase_id FOR UPDATE;
  IF NOT FOUND OR pu.status = 'cancelled' THEN RAISE EXCEPTION 'ক্রয় পাওয়া যায়নি বা বাতিল'; END IF;
  PERFORM set_config('fcf.defer_check', 'on', true);
  FOR it IN SELECT * FROM jsonb_array_elements(p_items) LOOP
    q := (it->>'quantity')::int;
    CONTINUE WHEN q IS NULL OR q <= 0;
    SELECT * INTO pi FROM purchase_items WHERE id = (it->>'purchase_item_id')::uuid AND purchase_id = p_purchase_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'ক্রয়ের পণ্য পাওয়া যায়নি'; END IF;
    IF q > pi.quantity - pi.returned_qty THEN RAISE EXCEPTION 'ফেরতের পরিমাণ কেনা পরিমাণের চেয়ে বেশি'; END IF;
    SELECT stock_quantity INTO cur FROM products WHERE id = pi.product_id FOR UPDATE;
    IF cur < q THEN RAISE EXCEPTION 'স্টকে আছে %, ফেরত % সম্ভব নয়', cur, q; END IF;
    UPDATE products SET stock_quantity = cur - q, updated_at = NOW() WHERE id = pi.product_id;
    UPDATE purchase_items SET returned_qty = returned_qty + q WHERE id = pi.id;
    INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, reference_id, reference_type, note, created_by)
    VALUES (pi.product_id, 'return_out', q, cur, cur - q, p_purchase_id, 'purchase', 'Return: ' || pu.purchase_number || ' — ' || p_reason, v_uid);
  END LOOP;
  UPDATE purchases SET status = CASE WHEN NOT EXISTS (SELECT 1 FROM purchase_items WHERE purchase_id = p_purchase_id AND returned_qty < quantity)
                                     THEN 'returned' ELSE 'partial' END
  WHERE id = p_purchase_id;
  SELECT total_amount, paid_amount INTO v_total, v_paid FROM purchases WHERE id = p_purchase_id;
  v_left := v_paid - v_total;   -- money now owed back by supplier -> becomes supplier credit
  FOR r IN SELECT a.id, a.amount FROM supplier_payment_allocations a JOIN supplier_payments s ON s.id = a.payment_id
           WHERE a.purchase_id = p_purchase_id AND s.status = 'active' ORDER BY s.payment_date DESC, s.created_at DESC LOOP
    EXIT WHEN v_left <= 0.005;
    v_take := LEAST(v_left, r.amount);
    IF v_take >= r.amount - 0.005 THEN DELETE FROM supplier_payment_allocations WHERE id = r.id;
    ELSE UPDATE supplier_payment_allocations SET amount = amount - v_take WHERE id = r.id; END IF;
    v_left := v_left - v_take;
  END LOOP;
  PERFORM set_config('fcf.defer_check', 'off', true);
  UPDATE purchases SET updated_at = NOW() WHERE id = p_purchase_id;
END $$;

-- Cancel purchase (admin): remaining goods leave stock, payments become supplier credit ---
CREATE OR REPLACE FUNCTION fcf_cancel_purchase(p_purchase_id UUID, p_reason TEXT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_uid UUID := fcf_require_admin(); pu purchases%ROWTYPE; pi RECORD; cur INT; q INT;
BEGIN
  IF COALESCE(TRIM(p_reason), '') = '' THEN RAISE EXCEPTION 'বাতিলের কারণ লিখুন'; END IF;
  SELECT * INTO pu FROM purchases WHERE id = p_purchase_id FOR UPDATE;
  IF NOT FOUND OR pu.status = 'cancelled' THEN RAISE EXCEPTION 'ক্রয় পাওয়া যায়নি বা আগেই বাতিল'; END IF;
  FOR pi IN SELECT * FROM purchase_items WHERE purchase_id = p_purchase_id LOOP
    q := pi.quantity - pi.returned_qty;
    CONTINUE WHEN q <= 0;
    SELECT stock_quantity INTO cur FROM products WHERE id = pi.product_id FOR UPDATE;
    IF cur < q THEN RAISE EXCEPTION 'স্টকে আছে %, এই ক্রয় বাতিল করতে % লাগবে (মাল বিক্রি হয়ে গেছে)', cur, q; END IF;
    UPDATE products SET stock_quantity = cur - q, updated_at = NOW() WHERE id = pi.product_id;
    INSERT INTO stock_movements (product_id, movement_type, quantity, stock_before, stock_after, reference_id, reference_type, note, created_by)
    VALUES (pi.product_id, 'purchase_cancel', q, cur, cur - q, p_purchase_id, 'purchase', 'Purchase cancelled: ' || pu.purchase_number || ' — ' || p_reason, v_uid);
  END LOOP;
  DELETE FROM supplier_payment_allocations WHERE purchase_id = p_purchase_id;
  UPDATE purchases SET status = 'cancelled', note = TRIM(BOTH ' ' FROM COALESCE(note, '') || ' [বাতিল: ' || p_reason || ']')
  WHERE id = p_purchase_id;
END $$;

-- ------------------------------------------------------------
-- 8. Security: money/stock tables are written only through the functions above
-- ------------------------------------------------------------
ALTER TABLE payment_allocations          ENABLE ROW LEVEL SECURITY;
ALTER TABLE supplier_payment_allocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_log                    ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_counters                 ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "payments_all"    ON payments;
DROP POLICY IF EXISTS "payments_select" ON payments;
CREATE POLICY "payments_select" ON payments FOR SELECT USING (auth.uid() IS NOT NULL);

DROP POLICY IF EXISTS "pay_alloc_select" ON payment_allocations;
CREATE POLICY "pay_alloc_select" ON payment_allocations FOR SELECT USING (auth.uid() IS NOT NULL);

DROP POLICY IF EXISTS "supplier_payments_all"    ON supplier_payments;
DROP POLICY IF EXISTS "supplier_payments_select" ON supplier_payments;
CREATE POLICY "supplier_payments_select" ON supplier_payments FOR SELECT USING (get_my_role() = 'admin');
DROP POLICY IF EXISTS "spay_alloc_select" ON supplier_payment_allocations;
CREATE POLICY "spay_alloc_select" ON supplier_payment_allocations FOR SELECT USING (get_my_role() = 'admin');

DROP POLICY IF EXISTS "purchases_all"         ON purchases;
DROP POLICY IF EXISTS "purchases_select"      ON purchases;
CREATE POLICY "purchases_select" ON purchases FOR SELECT USING (get_my_role() = 'admin');
DROP POLICY IF EXISTS "purchase_items_all"    ON purchase_items;
DROP POLICY IF EXISTS "purchase_items_select" ON purchase_items;
CREATE POLICY "purchase_items_select" ON purchase_items FOR SELECT USING (get_my_role() = 'admin');

DROP POLICY IF EXISTS "orders_insert" ON orders;
DROP POLICY IF EXISTS "orders_delete" ON orders;
DROP POLICY IF EXISTS "order_items_all"    ON order_items;
DROP POLICY IF EXISTS "order_items_select" ON order_items;
CREATE POLICY "order_items_select" ON order_items FOR SELECT USING (auth.uid() IS NOT NULL);
-- "order_items_delete" (admin removes one item) is kept

DROP POLICY IF EXISTS "stock_movements_insert" ON stock_movements;
DROP POLICY IF EXISTS "stock_movements_delete" ON stock_movements;

DROP POLICY IF EXISTS "invoices_delete" ON invoices;

DROP POLICY IF EXISTS "audit_log_select" ON audit_log;
CREATE POLICY "audit_log_select" ON audit_log FOR SELECT USING (get_my_role() = 'admin');

-- internal helpers must not be callable from the app
REVOKE EXECUTE ON FUNCTION fcf_add_receipt(UUID, NUMERIC, TEXT, DATE, TEXT, UUID, BOOLEAN) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION fcf_release_order_payments(UUID, NUMERIC, BOOLEAN, TEXT) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION fcf_insert_order_items(UUID, JSONB) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION fcf_next_number(TEXT) FROM PUBLIC;
DO $$ BEGIN
  REVOKE EXECUTE ON FUNCTION fcf_add_receipt(UUID, NUMERIC, TEXT, DATE, TEXT, UUID, BOOLEAN) FROM anon, authenticated;
  REVOKE EXECUTE ON FUNCTION fcf_release_order_payments(UUID, NUMERIC, BOOLEAN, TEXT) FROM anon, authenticated;
  REVOKE EXECUTE ON FUNCTION fcf_insert_order_items(UUID, JSONB) FROM anon, authenticated;
  REVOKE EXECUTE ON FUNCTION fcf_next_number(TEXT) FROM anon, authenticated;
EXCEPTION WHEN undefined_object THEN NULL; END $$;

-- ------------------------------------------------------------
-- 8b. Dashboard views: Bangladesh dates, money from the payment ledger, sale-time cost
-- ------------------------------------------------------------
DROP VIEW IF EXISTS vw_today_summary;
CREATE VIEW vw_today_summary WITH (security_invoker = true) AS
SELECT
  COALESCE((SELECT SUM(total_amount) FROM orders WHERE status <> 'cancelled' AND (created_at AT TIME ZONE 'Asia/Dhaka')::date = fcf_today()), 0) AS today_sales,
  (SELECT COUNT(*) FROM orders WHERE status <> 'cancelled' AND (created_at AT TIME ZONE 'Asia/Dhaka')::date = fcf_today()) AS today_orders,
  COALESCE((SELECT SUM(CASE WHEN kind = 'refund' THEN -amount ELSE amount END) FROM payments WHERE status = 'active' AND payment_date = fcf_today()), 0) AS today_collection,
  COALESCE((SELECT SUM(due_amount) FROM orders WHERE status <> 'cancelled' AND (created_at AT TIME ZONE 'Asia/Dhaka')::date = fcf_today()), 0) AS today_due_added;

DROP VIEW IF EXISTS vw_monthly_pl;
CREATE VIEW vw_monthly_pl WITH (security_invoker = true) AS
WITH s AS (
  SELECT EXTRACT(YEAR FROM (o.created_at AT TIME ZONE 'Asia/Dhaka'))::int AS year,
         EXTRACT(MONTH FROM (o.created_at AT TIME ZONE 'Asia/Dhaka'))::int AS month,
         SUM(o.total_amount) AS revenue, COUNT(*) AS order_count,
         SUM((SELECT COALESCE(SUM(oi.quantity * COALESCE(oi.cost_price, 0)), 0) FROM order_items oi WHERE oi.order_id = o.id)) AS purchase_cost
  FROM orders o WHERE o.status <> 'cancelled' GROUP BY 1, 2
), c AS (
  SELECT EXTRACT(YEAR FROM payment_date)::int AS year, EXTRACT(MONTH FROM payment_date)::int AS month,
         SUM(CASE WHEN kind = 'refund' THEN -amount ELSE amount END) AS collected
  FROM payments WHERE status = 'active' GROUP BY 1, 2
)
SELECT COALESCE(s.year, c.year) AS year, COALESCE(s.month, c.month) AS month,
       COALESCE(s.revenue, 0) AS revenue, COALESCE(s.purchase_cost, 0) AS purchase_cost,
       COALESCE(s.revenue, 0) - COALESCE(s.purchase_cost, 0) AS gross_profit,
       COALESCE(c.collected, 0) AS collected, COALESCE(s.order_count, 0) AS order_count
FROM s FULL JOIN c ON c.year = s.year AND c.month = s.month;

-- ------------------------------------------------------------
-- 9. Recompute derived columns once and VERIFY nothing changed
-- ------------------------------------------------------------
UPDATE orders SET updated_at = updated_at;           -- runs fcf_order_before_update on every order
SELECT fcf_refresh_customer(id) FROM customers;
SELECT fcf_refresh_supplier(id) FROM suppliers;

DO $$
DECLARE n INT; msg TEXT;
BEGIN
  SELECT COUNT(*), string_agg(o.order_number || ' ' || b.subtotal || '/' || b.total_amount || '/' || b.paid_amount || '/' || b.due_amount
                              || ' -> ' || o.subtotal || '/' || o.total_amount || '/' || o.paid_amount || '/' || o.due_amount, '; ')
    INTO n, msg
  FROM orders o JOIN _fcf_before_orders b ON b.id = o.id
  WHERE ABS(o.subtotal - b.subtotal) > 0.005 OR ABS(o.total_amount - b.total_amount) > 0.005
     OR ABS(o.paid_amount - b.paid_amount) > 0.005 OR ABS(o.due_amount - b.due_amount) > 0.005;
  IF n > 0 THEN RAISE EXCEPTION 'VERIFY FAILED: % orders changed: %', n, left(msg, 2000); END IF;

  SELECT COUNT(*), string_agg(c.name || ' ' || b.total_due || ' -> ' || c.total_due, '; ') INTO n, msg
  FROM customers c JOIN _fcf_before_customers b ON b.id = c.id
  WHERE ABS(c.total_due - b.total_due) > 0.005 OR ABS(c.total_purchase - b.total_purchase) > 0.005;
  IF n > 0 THEN RAISE EXCEPTION 'VERIFY FAILED: % customers changed: %', n, left(msg, 2000); END IF;

  SELECT COUNT(*) INTO n FROM products p JOIN _fcf_before_products b ON b.id = p.id WHERE p.stock_quantity <> b.stock_quantity;
  IF n > 0 THEN RAISE EXCEPTION 'VERIFY FAILED: % products stock changed', n; END IF;

  SELECT COUNT(*) INTO n FROM invoices v JOIN orders o ON o.id = v.order_id
  WHERE ABS(v.total_amount - o.total_amount) > 0.005 OR ABS(v.due_amount - o.due_amount) > 0.005;
  IF n > 0 THEN RAISE EXCEPTION 'VERIFY FAILED: % invoices still out of sync', n; END IF;

  RAISE NOTICE 'VERIFY OK';
END $$;

COMMIT;

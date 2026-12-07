-- PM360 V1.0.1 — Migration 0006: phát hành khoản thu, thanh toán, phân bổ, cọc, ghi nhận doanh thu,
-- áp dụng phụ lục (delta theo kỳ), báo cáo phân bổ giá gói, sơ đồ phòng as-of, dashboard.

-- ============================================================ hệ thống tài khoản (nội bộ, cần kế toán duyệt)
CREATE FUNCTION app.seed_chart_of_accounts(p_org uuid) RETURNS void LANGUAGE sql AS $$
  INSERT INTO ledger_accounts (organization_id, code, name, account_type) VALUES
    (p_org, '1111', 'Tiền mặt', 'ASSET'),
    (p_org, '1121', 'Tiền gửi ngân hàng', 'ASSET'),
    (p_org, '131',  'Phải thu khách thuê', 'ASSET'),
    (p_org, '3387', 'Doanh thu chưa thực hiện', 'LIABILITY'),
    (p_org, '3388', 'Tiền khách trả trước / chưa phân bổ', 'LIABILITY'),
    (p_org, '344',  'Nhận ký quỹ, ký cược (tiền cọc thuê)', 'LIABILITY'),
    (p_org, '5113', 'Doanh thu cho thuê', 'REVENUE')
  ON CONFLICT (organization_id, code) DO NOTHING
$$;

-- ============================================================ VIEWS số dư (security_invoker → tôn trọng RLS)
CREATE VIEW v_receivable_balances WITH (security_invoker = true) AS
SELECT r.id AS receivable_id, r.organization_id, r.contract_id, r.property_id, c.tenant_id, r.kind, r.receivable_no,
       r.period_start, r.period_end, r.due_date, r.status, r.total_amount,
       CASE WHEN r.kind = 'CREDIT_NOTE' THEN 0 ELSE r.total_amount + coalesce(cr.credits, 0) END AS total_effective,
       coalesce(al.allocated, 0) AS allocated,
       coalesce(dd.deducted, 0) AS deducted,
       CASE WHEN r.kind = 'CREDIT_NOTE' THEN 0
            ELSE r.total_amount + coalesce(cr.credits, 0) - coalesce(al.allocated, 0) - coalesce(dd.deducted, 0) END AS outstanding
  FROM receivables r
  JOIN contracts c ON c.id = r.contract_id
  LEFT JOIN LATERAL (SELECT sum(ci.amount) AS credits FROM receivable_items ci
                       JOIN receivables cn ON cn.id = ci.receivable_id AND cn.status = 'ISSUED' AND cn.kind = 'CREDIT_NOTE'
                       JOIN receivable_items oi ON oi.id = ci.original_item_id
                      WHERE oi.receivable_id = r.id) cr ON true
  LEFT JOIN LATERAL (SELECT sum(a.amount) AS allocated FROM payment_allocations a
                      WHERE a.receivable_id = r.id AND a.reversed_at IS NULL) al ON true
  LEFT JOIN LATERAL (SELECT sum(d.amount) AS deducted FROM deposit_transactions d
                      WHERE d.receivable_id = r.id AND d.type = 'DEDUCT') dd ON true
 WHERE r.status = 'ISSUED';

CREATE VIEW v_payment_balances WITH (security_invoker = true) AS
SELECT p.id AS payment_id, p.organization_id, p.tenant_id, p.payment_date, p.amount, p.status,
       coalesce(sum(a.amount) FILTER (WHERE a.reversed_at IS NULL), 0) AS allocated,
       p.amount - coalesce(sum(a.amount) FILTER (WHERE a.reversed_at IS NULL), 0) AS unallocated
  FROM payments p LEFT JOIN payment_allocations a ON a.payment_id = p.id
 WHERE p.status = 'VERIFIED'
 GROUP BY p.id;

CREATE VIEW v_deposit_balances WITH (security_invoker = true) AS
SELECT d.id AS deposit_id, d.organization_id, d.contract_id, d.required_amount,
       coalesce(sum(t.amount) FILTER (WHERE t.type = 'RECEIVE'), 0)
     - coalesce(sum(t.amount) FILTER (WHERE t.type IN ('REFUND','DEDUCT')), 0) AS held,
       greatest(d.required_amount - (coalesce(sum(t.amount) FILTER (WHERE t.type = 'RECEIVE'), 0)
     - coalesce(sum(t.amount) FILTER (WHERE t.type IN ('REFUND','DEDUCT')), 0)), 0) AS shortfall
  FROM deposits d LEFT JOIN deposit_transactions t ON t.deposit_id = d.id
 GROUP BY d.id;

CREATE VIEW v_trial_balance WITH (security_invoker = true) AS
SELECT l.organization_id, a.code, a.name, a.account_type, sum(l.debit) AS debit, sum(l.credit) AS credit,
       sum(l.debit) - sum(l.credit) AS balance_dr
  FROM journal_lines l JOIN ledger_accounts a ON a.id = l.account_id
 GROUP BY l.organization_id, a.code, a.name, a.account_type;

-- ============================================================ PHÁT HÀNH
CREATE FUNCTION app.issue_receivable(p_rcv uuid, p_posting_date date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r receivables; v_total numeric; v_ev uuid;
BEGIN
  SELECT * INTO r FROM receivables WHERE id = p_rcv FOR UPDATE;
  IF r.status = 'ISSUED' THEN RETURN; END IF;
  SELECT coalesce(sum(amount), 0) INTO v_total FROM receivable_items WHERE receivable_id = r.id;
  v_ev := app.post_event(r.organization_id, 'RECEIVABLE', r.id,
            CASE r.kind WHEN 'CREDIT_NOTE' THEN 'CREDIT_NOTE_ISSUED' WHEN 'ADJUSTMENT' THEN 'ADJUSTMENT_ISSUED' ELSE 'RECEIVABLE_ISSUED' END,
            'RCV-ISSUE:' || r.id, p_posting_date,
            app.pair('131', '3387', v_total, r.receivable_no, r.property_id));
  UPDATE receivables SET total_amount = v_total, status = 'ISSUED', issued_at = now(), issue_event_id = v_ev WHERE id = r.id;
END $$;

-- Sinh khoản thu định kỳ (generation_key duy nhất; chạy lại không trùng)
CREATE FUNCTION public.fin_generate_receivables(p_contract uuid, p_through date, p_issue boolean DEFAULT true,
                                                p_posting_date date DEFAULT current_date) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; k int := 0; ps date; pe date; v_key text; r receivables; o record; res jsonb := '[]'::jsonb;
BEGIN
  c := app.contract_for_update(p_contract, NULL);
  PERFORM app.assert_access(c.organization_id, c.property_id, 'finance.post');
  IF c.status NOT IN ('SIGNED','ACTIVE','TERMINATING') THEN
    RAISE EXCEPTION 'Hợp đồng chưa ký, không sinh khoản thu' USING ERRCODE = 'PM409'; END IF;
  LOOP
    ps := app.add_months(c.start_date, k * c.payment_cycle);
    EXIT WHEN ps > p_through OR ps >= c.ends_before;
    pe := least(app.add_months(c.start_date, (k + 1) * c.payment_cycle), c.ends_before);
    k := k + 1;
    v_key := 'RENT:' || c.id || ':' || ps;
    SELECT * INTO r FROM receivables WHERE organization_id = c.organization_id AND generation_key = v_key FOR UPDATE;
    IF r.status = 'ISSUED' THEN CONTINUE; END IF;
    IF r.id IS NULL THEN
      INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                               due_date, generation_key)
      VALUES (c.organization_id, c.id, c.property_id, 'INVOICE', c.contract_no || '-' || to_char(ps, 'YYYYMMDD'), ps, pe - 1,
              app.due_date_for(ps, c.due_day), v_key)
      RETURNING * INTO r;
    ELSE
      DELETE FROM receivable_items WHERE receivable_id = r.id;    -- nháp: tính lại theo phiên bản hiện hành
    END IF;
    FOR o IN SELECT month_start, charge_id, charge_type, contract_unit_id, unit_id, min(service_from) sf,
                    max(service_ends_before) se, sum(amount) amt
               FROM app.contract_obligations(c.id, ps, pe) GROUP BY 1,2,3,4,5 ORDER BY 1, 5 NULLS FIRST LOOP
      CONTINUE WHEN o.amt = 0;
      INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                    contract_charge_id, service_from, service_ends_before)
      VALUES (c.organization_id, r.id, o.charge_type,
              CASE o.charge_type WHEN 'RENT' THEN 'Tiền thuê ' ELSE o.charge_type || ' ' END || to_char(o.month_start, 'MM/YYYY') ||
              CASE WHEN o.unit_id IS NULL THEN ' – trọn gói/cấp hợp đồng'
                   ELSE ' – phòng ' || (SELECT code FROM units WHERE id = o.unit_id) END,
              1, o.amt, o.amt, o.charge_id, o.sf, o.se);
    END LOOP;
    UPDATE receivables SET total_amount = (SELECT coalesce(sum(amount),0) FROM receivable_items WHERE receivable_id = r.id)
     WHERE id = r.id;
    IF p_issue THEN PERFORM app.issue_receivable(r.id, p_posting_date); END IF;
    res := res || jsonb_build_array(r.id);
  END LOOP;
  RETURN res;
END $$;

-- ============================================================ THANH TOÁN
CREATE FUNCTION public.fin_record_payment(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; v_hash text;
BEGIN
  PERFORM app.assert_access(p_org, NULL, 'finance.post');
  v_hash := md5((p - 'idempotency_key')::text);
  SELECT * INTO v FROM payments WHERE organization_id = p_org AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN
    IF v.payload_hash <> v_hash THEN RAISE EXCEPTION 'Idempotency key đã dùng với nội dung khác' USING ERRCODE = 'PM409'; END IF;
    RETURN v.id;
  END IF;
  BEGIN
    INSERT INTO payments (organization_id, tenant_id, payment_date, amount, method, transaction_ref, status, recorded_by,
                          idempotency_key, payload_hash)
    VALUES (p_org, (p->>'tenant_id')::uuid, (p->>'payment_date')::date, (p->>'amount')::numeric,
            coalesce(p->>'method','BANK_TRANSFER'), p->>'transaction_ref', 'PENDING', app.current_user_id(),
            p->>'idempotency_key', v_hash)
    RETURNING * INTO v;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Mã giao dịch % đã được ghi nhận', p->>'transaction_ref' USING ERRCODE = 'PM409';
  END;
  PERFORM app.audit(p_org, 'CREATE', 'payment', v.id, NULL, p);
  RETURN v.id;
END $$;

CREATE FUNCTION public.fin_verify_payment(p_payment uuid, p_posting_date date DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; v_ev uuid;
BEGIN
  SELECT * INTO v FROM payments WHERE id = p_payment FOR UPDATE;
  PERFORM app.assert_access(v.organization_id, NULL, 'finance.post');
  IF v.status = 'VERIFIED' THEN RETURN; END IF;
  IF v.status <> 'PENDING' THEN RAISE EXCEPTION 'Thanh toán không ở trạng thái chờ xác nhận' USING ERRCODE = 'PM409'; END IF;
  IF v.recorded_by IS NOT NULL AND v.recorded_by = app.current_user_id() THEN
    RAISE EXCEPTION 'Người ghi nhận không tự xác nhận thanh toán' USING ERRCODE = 'PM403'; END IF;
  v_ev := app.post_event(v.organization_id, 'PAYMENT', v.id, 'PAYMENT_RECEIVED', 'PAY-VERIFY:' || v.id,
            coalesce(p_posting_date, v.payment_date),
            app.pair(CASE v.method WHEN 'CASH' THEN '1111' ELSE '1121' END, '3388', v.amount,
                     'Thu tiền ' || coalesce(v.transaction_ref, ''), NULL));
  UPDATE payments SET status = 'VERIFIED', verified_by = app.current_user_id(), event_id = v_ev WHERE id = v.id;
END $$;

-- p_allocs: [{"receivable_id":..,"amount":..}]
CREATE FUNCTION public.fin_allocate_payment(p_payment uuid, p_allocs jsonb, p_key text, p_date date DEFAULT NULL) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; a jsonb; i int := 0; r receivables; v_tenant uuid; v_unalloc numeric; v_out numeric; v_amt numeric;
        v_id uuid; v_ev uuid; v_k text; n int := 0;
BEGIN
  SELECT * INTO v FROM payments WHERE id = p_payment FOR UPDATE;          -- khóa payment
  PERFORM app.assert_access(v.organization_id, NULL, 'finance.post');
  IF v.status <> 'VERIFIED' THEN RAISE EXCEPTION 'Chỉ phân bổ thanh toán đã xác nhận' USING ERRCODE = 'PM409'; END IF;
  -- khóa các khoản thu theo thứ tự id ổn định
  PERFORM 1 FROM receivables WHERE id IN (SELECT (e->>'receivable_id')::uuid FROM jsonb_array_elements(p_allocs) e)
    ORDER BY id FOR UPDATE;
  FOR a IN SELECT * FROM jsonb_array_elements(p_allocs) LOOP
    i := i + 1;
    v_k := p_key || ':' || i;
    IF EXISTS (SELECT 1 FROM payment_allocations WHERE organization_id = v.organization_id AND idempotency_key = v_k) THEN
      CONTINUE;                                                           -- retry
    END IF;
    v_amt := (a->>'amount')::numeric;
    SELECT * INTO r FROM receivables WHERE id = (a->>'receivable_id')::uuid;
    SELECT tenant_id INTO v_tenant FROM contracts WHERE id = r.contract_id;
    IF r.organization_id <> v.organization_id OR v_tenant <> v.tenant_id OR r.currency <> v.currency THEN
      RAISE EXCEPTION 'Khoản thu không cùng khách/tổ chức/tiền tệ với thanh toán' USING ERRCODE = 'PM422'; END IF;
    IF r.status <> 'ISSUED' OR r.kind = 'CREDIT_NOTE' THEN
      RAISE EXCEPTION 'Khoản thu chưa phát hành hoặc là chứng từ giảm' USING ERRCODE = 'PM422'; END IF;
    IF v_amt IS NULL OR v_amt <= 0 THEN RAISE EXCEPTION 'Số phân bổ phải > 0' USING ERRCODE = 'PM422'; END IF;
    SELECT unallocated INTO v_unalloc FROM v_payment_balances WHERE payment_id = v.id;
    SELECT outstanding INTO v_out FROM v_receivable_balances WHERE receivable_id = r.id;
    IF v_amt > v_unalloc THEN RAISE EXCEPTION 'Vượt số tiền chưa phân bổ (%)', v_unalloc USING ERRCODE = 'PM422'; END IF;
    IF v_amt > v_out THEN RAISE EXCEPTION 'Vượt số còn phải thu của % (%)', r.receivable_no, v_out USING ERRCODE = 'PM422'; END IF;
    v_id := gen_random_uuid();
    v_ev := app.post_event(v.organization_id, 'PAYMENT_ALLOCATION', v_id, 'PAYMENT_ALLOCATED', 'ALLOC:' || v_k,
              coalesce(p_date, v.payment_date), app.pair('3388', '131', v_amt, 'Phân bổ ' || r.receivable_no, r.property_id));
    INSERT INTO payment_allocations (id, organization_id, payment_id, receivable_id, amount, effective_date, event_id, idempotency_key)
    VALUES (v_id, v.organization_id, v.id, r.id, v_amt, coalesce(p_date, v.payment_date), v_ev, v_k);
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

-- Giải phân bổ phần vượt nghĩa vụ (sau credit): đánh dấu reversed + tạo dòng thay thế; tiền trở thành dư trả trước
CREATE FUNCTION app.unallocate_excess(p_rcv uuid, p_excess numeric, p_date date, p_ref text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE a payment_allocations; v_take numeric; v_ev uuid; v_ev2 uuid; v_rem numeric := p_excess; r receivables;
BEGIN
  SELECT * INTO r FROM receivables WHERE id = p_rcv;
  FOR a IN SELECT * FROM payment_allocations WHERE receivable_id = p_rcv AND reversed_at IS NULL
           ORDER BY created_at DESC, id FOR UPDATE LOOP
    EXIT WHEN v_rem <= 0;
    v_take := least(a.amount, v_rem);
    v_ev := app.post_event(a.organization_id, 'PAYMENT_ALLOCATION', a.id, 'ALLOCATION_REVERSED', 'ALLOC-REV:' || a.id || ':' || p_ref,
              p_date, app.pair('131', '3388', a.amount, 'Giải phân bổ ' || r.receivable_no, r.property_id));
    UPDATE payment_allocations SET reversed_at = now(), reversal_event_id = v_ev WHERE id = a.id;
    IF a.amount - v_take > 0 THEN
      v_ev2 := app.post_event(a.organization_id, 'PAYMENT_ALLOCATION', a.id, 'PAYMENT_ALLOCATED', 'ALLOC-REPL:' || a.id || ':' || p_ref,
                p_date, app.pair('3388', '131', a.amount - v_take, 'Phân bổ lại ' || r.receivable_no, r.property_id));
      INSERT INTO payment_allocations (organization_id, payment_id, receivable_id, amount, effective_date, event_id,
                                       replaces_allocation_id, idempotency_key)
      VALUES (a.organization_id, a.payment_id, a.receivable_id, a.amount - v_take, p_date, v_ev2, a.id, 'REPL:' || a.id || ':' || p_ref);
    END IF;
    v_rem := v_rem - v_take;
  END LOOP;
END $$;

-- ============================================================ CỌC (subledger riêng, không vào doanh thu)
CREATE FUNCTION app.deposit_for_update(p_contract uuid) RETURNS deposits LANGUAGE plpgsql AS $$
DECLARE d deposits; c contracts;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'finance.post');
  SELECT * INTO d FROM deposits WHERE contract_id = p_contract FOR UPDATE;
  RETURN d;
END $$;

-- p: {type RECEIVE|REFUND|DEDUCT, amount, date, method, receivable_id, approval_id, idempotency_key}
CREATE FUNCTION public.fin_deposit_transaction(p_contract uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE d deposits; c contracts; t deposit_transactions; v_id uuid := gen_random_uuid(); v_ev uuid; v_held numeric;
        v_amt numeric := (p->>'amount')::numeric; v_type text := p->>'type'; ap approvals; v_out numeric; v_cash text;
BEGIN
  d := app.deposit_for_update(p_contract);
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  SELECT * INTO t FROM deposit_transactions WHERE organization_id = d.organization_id AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN RETURN t.id; END IF;
  SELECT held INTO v_held FROM v_deposit_balances WHERE deposit_id = d.id;
  v_cash := CASE p->>'method' WHEN 'CASH' THEN '1111' ELSE '1121' END;
  IF v_type IN ('REFUND','DEDUCT') THEN
    SELECT * INTO ap FROM approvals WHERE id = (p->>'approval_id')::uuid AND organization_id = d.organization_id;
    IF ap.id IS NULL OR ap.status <> 'APPROVED' OR ap.entity_id <> d.id THEN
      RAISE EXCEPTION 'Hoàn/khấu trừ cọc cần phê duyệt hợp lệ' USING ERRCODE = 'PM403'; END IF;
    IF v_amt > v_held THEN RAISE EXCEPTION 'Vượt số cọc thực giữ (%)', v_held USING ERRCODE = 'PM422'; END IF;
  END IF;
  IF v_type = 'RECEIVE' THEN
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_RECEIVED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair(v_cash, '344', v_amt, 'Nhận cọc ' || c.contract_no, c.property_id));
  ELSIF v_type = 'REFUND' THEN
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_REFUNDED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair('344', v_cash, v_amt, 'Hoàn cọc ' || c.contract_no, c.property_id));
  ELSIF v_type = 'DEDUCT' THEN
    SELECT outstanding INTO v_out FROM v_receivable_balances
     WHERE receivable_id = (p->>'receivable_id')::uuid AND contract_id = c.id;
    IF v_out IS NULL OR v_amt > v_out THEN RAISE EXCEPTION 'Khấu trừ vượt công nợ khoản thu' USING ERRCODE = 'PM422'; END IF;
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_DEDUCTED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair('344', '131', v_amt, 'Khấu trừ cọc ' || c.contract_no, c.property_id));
  ELSE RAISE EXCEPTION 'Loại giao dịch cọc không hợp lệ' USING ERRCODE = 'PM422';
  END IF;
  INSERT INTO deposit_transactions (id, organization_id, deposit_id, type, amount, date, receivable_id, approval_id, event_id, idempotency_key)
  VALUES (v_id, d.organization_id, d.id, v_type, v_amt, (p->>'date')::date, (p->>'receivable_id')::uuid,
          (p->>'approval_id')::uuid, v_ev, p->>'idempotency_key');
  PERFORM app.audit(d.organization_id, v_type, 'deposit', d.id, NULL, p);
  RETURN v_id;
END $$;

-- ============================================================ GHI NHẬN DOANH THU THEO KỲ DỊCH VỤ
CREATE FUNCTION public.fin_recognize_revenue(p_org uuid, p_through date, p_posting_date date) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE it record; n int := 0;
BEGIN
  PERFORM app.assert_access(p_org, NULL, 'finance.post');
  FOR it IN SELECT ri.*, r.property_id FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
             WHERE r.organization_id = p_org AND r.status = 'ISSUED' AND ri.service_ends_before <= p_through + 1
               AND ri.amount <> 0
               AND NOT EXISTS (SELECT 1 FROM financial_events e WHERE e.organization_id = p_org
                                AND e.idempotency_key = 'REVREC:' || ri.id)
             ORDER BY ri.service_from, ri.id LOOP
    PERFORM app.post_event(p_org, 'REVENUE_RECOGNITION', it.id, 'REVENUE_RECOGNIZED', 'REVREC:' || it.id, p_posting_date,
              app.pair('3387', '5113', it.amount, it.description, it.property_id));
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

CREATE FUNCTION public.fin_set_period_status(p_period uuid, p_status text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE pr accounting_periods;
BEGIN
  SELECT * INTO pr FROM accounting_periods WHERE id = p_period FOR UPDATE;
  PERFORM app.assert_access(pr.organization_id, NULL, 'finance.approve');
  UPDATE accounting_periods SET status = p_status,
         locked_at = CASE WHEN p_status = 'LOCKED' THEN now() END,
         locked_by = CASE WHEN p_status = 'LOCKED' THEN app.current_user_id() END WHERE id = pr.id;
  PERFORM app.audit(pr.organization_id, 'PERIOD_' || p_status, 'accounting_period', pr.id, NULL, NULL);
END $$;

-- ============================================================ ÁP DỤNG PHỤ LỤC: delta theo kỳ đã phát hành
CREATE FUNCTION app.apply_case_inner(p_case uuid, p_posting_date date) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE k lease_change_cases; c contracts; n contract_versions; d record; v_adj uuid; v_cn uuid; oi record;
        v_rem numeric; v_take numeric; v_orig uuid; v_tag text; rb record; v_adj_total numeric := 0; v_cn_total numeric := 0;
BEGIN
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case;
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  SELECT * INTO n FROM contract_versions WHERE id = k.version_id;
  v_tag := coalesce(n.amendment_no, 'v' || n.version_no);
  FOR d IN SELECT * FROM app.case_deltas(k.id, false) WHERE delta <> 0 ORDER BY month_start, charge_type LOOP
    IF d.delta > 0 THEN
      IF v_adj IS NULL THEN
        INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                                 due_date, lease_change_case_id)
        VALUES (c.organization_id, c.id, c.property_id, 'ADJUSTMENT', c.contract_no || '-' || v_tag || '-DC', d.month_start,
                d.month_start, p_posting_date, k.id) RETURNING id INTO v_adj;
      END IF;
      SELECT ri.id INTO v_orig FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
       WHERE r.contract_id = c.id AND r.status = 'ISSUED' AND ri.amount > 0 AND ri.charge_type = d.charge_type
         AND app.month_start(ri.service_from) = d.month_start ORDER BY r.kind = 'INVOICE' DESC, ri.created_at LIMIT 1;
      INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                    lease_change_case_id, original_item_id, service_from, service_ends_before, adjustment_key)
      VALUES (c.organization_id, v_adj, d.charge_type,
              'Điều chỉnh tăng ' || to_char(d.month_start, 'MM/YYYY') || ' theo ' || v_tag || ': nghĩa vụ mới ' ||
              app.fmt_vnd(d.new_amount) || ' − đã phát hành ' || app.fmt_vnd(d.issued_amount),
              1, d.delta, d.delta, k.id, v_orig, greatest(d.month_start, k.effective_date), app.add_months(d.month_start, 1),
              k.id || ':' || d.month_start || ':' || d.charge_type);
      v_adj_total := v_adj_total + d.delta;
    ELSE
      IF v_cn IS NULL THEN
        INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                                 due_date, lease_change_case_id)
        VALUES (c.organization_id, c.id, c.property_id, 'CREDIT_NOTE', c.contract_no || '-' || v_tag || '-GG', d.month_start,
                d.month_start, p_posting_date, k.id) RETURNING id INTO v_cn;
      END IF;
      v_rem := -d.delta;
      -- tách credit theo các dòng gốc dương của tháng, mới nhất trước, không vượt giá trị còn lại của dòng gốc
      FOR oi IN SELECT ri.id, ri.amount + coalesce((SELECT sum(x.amount) FROM receivable_items x JOIN receivables xr ON xr.id = x.receivable_id
                                                      WHERE x.original_item_id = ri.id AND x.amount < 0 AND xr.status = 'ISSUED'), 0) AS cap
                  FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
                 WHERE r.contract_id = c.id AND r.status = 'ISSUED' AND ri.amount > 0 AND ri.charge_type = d.charge_type
                   AND app.month_start(ri.service_from) = d.month_start
                 ORDER BY ri.created_at DESC, ri.id LOOP
        EXIT WHEN v_rem <= 0;
        v_take := least(v_rem, oi.cap);
        CONTINUE WHEN v_take <= 0;
        INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                      lease_change_case_id, original_item_id, service_from, service_ends_before, adjustment_key)
        VALUES (c.organization_id, v_cn, d.charge_type,
                'Điều chỉnh giảm ' || to_char(d.month_start, 'MM/YYYY') || ' theo ' || v_tag || ': nghĩa vụ mới ' ||
                app.fmt_vnd(d.new_amount) || ' − đã phát hành ' || app.fmt_vnd(d.issued_amount),
                1, -v_take, -v_take, k.id, oi.id, greatest(d.month_start, k.effective_date), app.add_months(d.month_start, 1),
                k.id || ':' || d.month_start || ':' || d.charge_type || ':' || oi.id);
        v_rem := v_rem - v_take;
        v_cn_total := v_cn_total - v_take;
      END LOOP;
      IF v_rem > 0 THEN RAISE EXCEPTION 'Không tìm đủ dòng gốc để giảm % tháng %', v_rem, d.month_start USING ERRCODE = 'PM422'; END IF;
    END IF;
  END LOOP;
  IF v_adj IS NOT NULL THEN
    UPDATE receivables SET period_end = (SELECT max(service_ends_before) - 1 FROM receivable_items WHERE receivable_id = v_adj)
     WHERE id = v_adj;
    PERFORM app.issue_receivable(v_adj, p_posting_date);
  END IF;
  IF v_cn IS NOT NULL THEN
    UPDATE receivables SET period_end = (SELECT max(service_ends_before) - 1 FROM receivable_items WHERE receivable_id = v_cn)
     WHERE id = v_cn;
    PERFORM app.issue_receivable(v_cn, p_posting_date);
    -- phần đã phân bổ vượt nghĩa vụ mới → giải phân bổ thành tiền trả trước (không tự hoàn tiền, không sửa payment)
    FOR rb IN SELECT * FROM v_receivable_balances WHERE contract_id = c.id AND outstanding < 0 LOOP
      PERFORM app.unallocate_excess(rb.receivable_id, -rb.outstanding, p_posting_date, k.id::text);
    END LOOP;
  END IF;
  UPDATE deposits SET required_amount = n.deposit_required WHERE contract_id = c.id;
  UPDATE contracts SET monthly_rent = n.total_monthly_rent, deposit_required = n.deposit_required WHERE id = c.id;
  RETURN jsonb_build_object('adjustment_receivable_id', v_adj, 'adjustment_total', v_adj_total,
                            'credit_note_id', v_cn, 'credit_total', v_cn_total, 'net_delta', v_adj_total + v_cn_total);
END $$;

CREATE FUNCTION public.lease_change_apply(p_case uuid, p_posting_date date DEFAULT current_date,
                                          p_as_of date DEFAULT current_date) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE k lease_change_cases; c contracts; res jsonb;
BEGIN
  k := app.case_for_update(p_case, NULL);
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.sign');
  IF k.status = 'APPLIED' THEN
    RETURN jsonb_build_object('status', 'APPLIED', 'idempotent_replay', true,
      'adjustment_receivable_id', (SELECT id FROM receivables WHERE lease_change_case_id = k.id AND kind = 'ADJUSTMENT'),
      'credit_note_id', (SELECT id FROM receivables WHERE lease_change_case_id = k.id AND kind = 'CREDIT_NOTE'));
  END IF;
  IF k.status NOT IN ('SIGNED_SCHEDULED','FAILED_RETRYABLE') THEN
    RAISE EXCEPTION 'Chỉ áp dụng phụ lục đã ký (hiện %)', k.status USING ERRCODE = 'PM409'; END IF;
  IF k.effective_date > p_as_of THEN
    RAISE EXCEPTION 'Chưa đến ngày hiệu lực %', k.effective_date USING ERRCODE = 'PM409'; END IF;
  BEGIN
    res := app.apply_case_inner(k.id, p_posting_date);
    UPDATE lease_change_cases SET status = 'APPLIED', applied_at = now(), last_error = NULL,
           row_version = row_version + 1, updated_at = now() WHERE id = k.id;
    PERFORM app.audit(c.organization_id, 'APPLY', 'lease_change_case', k.id, NULL, res);
    RETURN res || jsonb_build_object('status', 'APPLIED');
  EXCEPTION WHEN OTHERS THEN
    -- không ghi một nửa: subtransaction đã rollback; chỉ đánh dấu lỗi để retry
    UPDATE lease_change_cases SET status = 'FAILED_RETRYABLE', last_error = SQLERRM, row_version = row_version + 1,
           updated_at = now() WHERE id = k.id;
    RETURN jsonb_build_object('status', 'FAILED_RETRYABLE', 'error', SQLERRM, 'sqlstate', SQLSTATE);
  END;
END $$;

-- ============================================================ CHIA/GỘP VẬT LÝ (DL20)
-- payload SPLIT: {old_unit_id, new_units:[{code,name,area}]}; MERGE: {old_unit_ids:[..], new_unit:{code,name,area}}
CREATE FUNCTION public.unit_apply_change(p_case uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE k unit_change_cases; olds uuid[]; o units; nu jsonb; v_new uuid; v_conf text; res jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO k FROM unit_change_cases WHERE id = p_case;
  PERFORM app.assert_access(k.organization_id, k.property_id, 'property.manage');
  PERFORM app.lock_property(k.property_id);
  SELECT * INTO k FROM unit_change_cases WHERE id = p_case FOR UPDATE;
  IF k.status = 'APPLIED' THEN RETURN jsonb_build_object('status','APPLIED'); END IF;
  IF k.status <> 'APPROVED' THEN RAISE EXCEPTION 'Case chia/gộp chưa duyệt' USING ERRCODE = 'PM409'; END IF;
  PERFORM app.expire_reservations(k.organization_id);
  olds := CASE k.type WHEN 'SPLIT' THEN ARRAY[(k.payload_json->>'old_unit_id')::uuid]
          ELSE ARRAY(SELECT jsonb_array_elements_text(k.payload_json->'old_unit_ids')::uuid) END;
  -- chặn nếu còn giữ chỗ/cam kết từ ngày hiệu lực trở đi
  SELECT string_agg(DISTINCT u.code || ' [' || ob.starts_on || ',' || ob.ends_before || ')', ', ') INTO v_conf
    FROM occupancy_blocks ob JOIN units u ON u.id = ob.unit_id
   WHERE ob.unit_id = ANY (olds) AND ob.status IN ('RESERVED','COMMITTED') AND ob.ends_before > k.effective_date;
  IF v_conf IS NOT NULL THEN
    RAISE EXCEPTION 'Còn cam kết/giữ chỗ tương lai trên phòng: %. Xử lý (chuyển phòng/thu hẹp) trước khi chia/gộp.', v_conf
      USING ERRCODE = 'PM409';
  END IF;
  FOR o IN SELECT * FROM units WHERE id = ANY (olds) FOR UPDATE LOOP
    UPDATE units SET valid_to = k.effective_date, updated_at = now() WHERE id = o.id;   -- giữ lịch sử mã cũ
  END LOOP;
  SELECT * INTO o FROM units WHERE id = olds[1];
  FOR nu IN SELECT * FROM jsonb_array_elements(CASE k.type WHEN 'SPLIT' THEN k.payload_json->'new_units'
                                                ELSE jsonb_build_array(k.payload_json->'new_unit') END) LOOP
    INSERT INTO units (organization_id, property_id, floor_id, parent_unit_id, code, name, type, rentable_area, valid_from)
    VALUES (k.organization_id, k.property_id, o.floor_id, o.parent_unit_id, nu->>'code', nu->>'name', o.type,
            (nu->>'area')::numeric, k.effective_date) RETURNING id INTO v_new;
    INSERT INTO unit_lineage (organization_id, case_id, old_unit_id, new_unit_id, transferred_area)
    SELECT k.organization_id, k.id, x, v_new, CASE k.type WHEN 'SPLIT' THEN (nu->>'area')::numeric
                                                ELSE (SELECT rentable_area FROM units WHERE id = x) END
      FROM unnest(olds) x;
    res := res || jsonb_build_array(v_new);
  END LOOP;
  UPDATE unit_change_cases SET status = 'APPLIED' WHERE id = k.id;
  PERFORM app.audit(k.organization_id, 'APPLY', 'unit_change_case', k.id, NULL, res);
  RETURN jsonb_build_object('status','APPLIED','new_units', res);
END $$;

-- ============================================================ BÁO CÁO
-- Phân bổ giá gói CHỈ để báo cáo: tổng đúng bằng giá gói, phần dư làm tròn dồn dòng cuối; không ghi gì.
CREATE FUNCTION public.report_package_allocation(p_version uuid, p_basis text DEFAULT 'AREA', p_weights jsonb DEFAULT NULL)
RETURNS TABLE (unit_id uuid, unit_code text, area numeric, weight numeric, allocated_amount numeric, label text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v contract_versions; c contracts; v_total numeric; v_wsum numeric;
BEGIN
  SELECT * INTO v FROM contract_versions WHERE id = p_version;
  SELECT * INTO c FROM contracts WHERE id = v.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.read');
  IF v.pricing_method = 'PER_UNIT' THEN RAISE EXCEPTION 'Phiên bản giá riêng không cần phân bổ' USING ERRCODE = 'PM422'; END IF;
  v_total := v.total_monthly_rent;
  RETURN QUERY
  WITH b AS (
    SELECT cu.unit_id, u.code, cu.rented_area,
           CASE WHEN p_basis = 'AREA' THEN cu.rented_area ELSE (p_weights->>(cu.unit_id::text))::numeric END AS w
      FROM contract_units cu JOIN units u ON u.id = cu.unit_id
     WHERE cu.contract_version_id = v.id AND cu.status = 'ACTIVE'),
  s AS (SELECT sum(w) AS ws FROM b),
  r AS (SELECT b.*, row_number() OVER (ORDER BY b.code) AS rn, count(*) OVER () AS cnt,
               round(v_total * b.w / s.ws, 0) AS amt FROM b, s)
  SELECT r.unit_id, r.code, r.rented_area, r.w,
         CASE WHEN r.rn = r.cnt THEN v_total - coalesce((SELECT sum(r2.amt) FROM r r2 WHERE r2.rn < r.cnt), 0) ELSE r.amt END,
         'Phân bổ báo cáo – không phải khoản thu'::text
    FROM r ORDER BY r.rn;
END $$;

-- Sơ đồ phòng as-of: mọi leaf còn hiệu lực tại ngày
CREATE FUNCTION public.lease_occupancy(p_property uuid, p_as_of date)
RETURNS TABLE (unit_id uuid, unit_code text, floor_id uuid, floor_name text, floor_level int, area numeric,
               state text, tenant_id uuid, tenant_name text, tenant_code text, tenant_color text,
               contract_id uuid, contract_no text, pricing_method text, in_package boolean, unit_rent numeric,
               package_rent numeric, next_commitment_from date)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v_org uuid;
BEGIN
  SELECT organization_id INTO v_org FROM properties WHERE id = p_property;
  PERFORM app.assert_access(v_org, p_property, 'lease.read');
  RETURN QUERY
  SELECT u.id, u.code, f.id, f.name, f.level, u.rentable_area,
         CASE WHEN cur.status = 'COMMITTED' THEN 'OCCUPIED'
              WHEN cur.status = 'RESERVED' THEN 'RESERVED'
              WHEN u.operational_status <> 'AVAILABLE' THEN 'MAINTENANCE'
              WHEN fut.status = 'COMMITTED' THEN 'COMMITTED_FUTURE'
              WHEN fut.status = 'RESERVED' THEN 'RESERVED_FUTURE'
              ELSE 'VACANT' END,
         t.id, t.name, t.code, t.display_color, ct.id, ct.contract_no, cv.pricing_method,
         cv.pricing_method <> 'PER_UNIT',
         (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1),
         CASE WHEN cv.pricing_method <> 'PER_UNIT' THEN cv.total_monthly_rent END,
         fut.starts_on
    FROM units u
    LEFT JOIN floors f ON f.id = u.floor_id
    LEFT JOIN LATERAL (SELECT * FROM occupancy_blocks ob WHERE ob.unit_id = u.id AND ob.status IN ('RESERVED','COMMITTED')
                        AND p_as_of >= ob.starts_on AND p_as_of < ob.ends_before LIMIT 1) cur ON true
    LEFT JOIN LATERAL (SELECT ob.starts_on, ob.status FROM occupancy_blocks ob WHERE ob.unit_id = u.id AND ob.status IN ('RESERVED','COMMITTED')
                        AND ob.starts_on > p_as_of ORDER BY ob.starts_on LIMIT 1) fut ON true
    LEFT JOIN contract_units cu ON cu.id = cur.contract_unit_id
    LEFT JOIN contract_versions cv ON cv.id = cu.contract_version_id
    LEFT JOIN contracts ct ON ct.id = cu.contract_id
    LEFT JOIN reservations rs ON rs.id = cur.reservation_id
    LEFT JOIN tenants t ON t.id = coalesce(ct.tenant_id, rs.tenant_id)
   WHERE u.property_id = p_property AND u.physical_leaf
     AND p_as_of >= u.valid_from AND (u.valid_to IS NULL OR p_as_of < u.valid_to)
   ORDER BY f.level NULLS LAST, u.code;
END $$;

-- Dashboard: khách distinct, hợp đồng distinct, phòng leaf distinct, diện tích không đếm cha/con hai lần
CREATE FUNCTION public.dashboard_kpis(p_org uuid, p_as_of date, p_property uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE res jsonb;
BEGIN
  PERFORM app.assert_access(p_org, p_property, 'lease.read');
  WITH occ AS (
    SELECT ob.unit_id, cu.contract_id, ct.tenant_id, u.rentable_area
      FROM occupancy_blocks ob JOIN contract_units cu ON cu.id = ob.contract_unit_id
      JOIN contracts ct ON ct.id = cu.contract_id JOIN units u ON u.id = ob.unit_id
     WHERE ob.organization_id = p_org AND ob.status = 'COMMITTED' AND p_as_of >= ob.starts_on AND p_as_of < ob.ends_before
       AND (p_property IS NULL OR ob.property_id = p_property) AND app.can_access_property(p_org, ob.property_id)),
  leaves AS (
    SELECT u.id, u.rentable_area FROM units u
     WHERE u.organization_id = p_org AND u.physical_leaf AND (p_property IS NULL OR u.property_id = p_property)
       AND p_as_of >= u.valid_from AND (u.valid_to IS NULL OR p_as_of < u.valid_to) AND app.can_access_property(p_org, u.property_id)),
  rent AS (
    SELECT DISTINCT ON (ct.id) ct.id, cv.total_monthly_rent
      FROM contracts ct JOIN contract_versions cv ON cv.id = app.version_as_of(ct.id, p_as_of)
     WHERE ct.id IN (SELECT contract_id FROM occ))
  SELECT jsonb_build_object(
    'as_of', p_as_of,
    'tenants', (SELECT count(DISTINCT tenant_id) FROM occ),
    'contracts', (SELECT count(DISTINCT contract_id) FROM occ),
    'leased_units', (SELECT count(DISTINCT unit_id) FROM occ),
    'leased_area', (SELECT coalesce(sum(rentable_area),0) FROM (SELECT DISTINCT unit_id, rentable_area FROM occ) z),
    'total_units', (SELECT count(*) FROM leaves),
    'total_area', (SELECT coalesce(sum(rentable_area),0) FROM leaves),
    'occupancy_rate_area', CASE WHEN (SELECT sum(rentable_area) FROM leaves) > 0 THEN
        round((SELECT coalesce(sum(rentable_area),0) FROM (SELECT DISTINCT unit_id, rentable_area FROM occ) z) * 100
              / (SELECT sum(rentable_area) FROM leaves), 2) END,
    'monthly_rent_contracted', (SELECT coalesce(sum(total_monthly_rent),0) FROM rent),
    'reserved_units', (SELECT count(DISTINCT ob.unit_id) FROM occupancy_blocks ob WHERE ob.organization_id = p_org
                        AND ob.status = 'RESERVED' AND p_as_of >= ob.starts_on AND p_as_of < ob.ends_before
                        AND (p_property IS NULL OR ob.property_id = p_property)),
    'future_committed_units', (SELECT count(DISTINCT ob.unit_id) FROM occupancy_blocks ob WHERE ob.organization_id = p_org
                        AND ob.status = 'COMMITTED' AND ob.starts_on > p_as_of
                        AND (p_property IS NULL OR ob.property_id = p_property))
  ) INTO res;
  RETURN res;
END $$;

-- Điều khoản hiện hành as-of (lịch sử phòng, diện tích, giá)
CREATE FUNCTION public.lease_contract_terms_as_of(p_contract uuid, p_as_of date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; v contract_versions;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.read');
  SELECT * INTO v FROM contract_versions WHERE id = app.version_as_of(p_contract, p_as_of);
  IF v.id IS NULL THEN RETURN jsonb_build_object('as_of', p_as_of, 'in_effect', false); END IF;
  RETURN jsonb_build_object('as_of', p_as_of, 'in_effect', true, 'version_no', v.version_no, 'amendment_no', v.amendment_no,
    'pricing_method', v.pricing_method, 'monthly_rent', v.total_monthly_rent, 'deposit_required', v.deposit_required,
    'units', (SELECT jsonb_agg(jsonb_build_object('unit', u.code, 'area', cu.rented_area,
                'rent', (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1))
                ORDER BY u.code)
              FROM contract_units cu JOIN units u ON u.id = cu.unit_id
             WHERE cu.contract_version_id = v.id AND p_as_of >= cu.start_date AND p_as_of < cu.ends_before),
    'total_area', (SELECT coalesce(sum(cu.rented_area),0) FROM contract_units cu
                    WHERE cu.contract_version_id = v.id AND p_as_of >= cu.start_date AND p_as_of < cu.ends_before));
END $$;

CREATE VIEW v_contract_history WITH (security_invoker = true) AS
SELECT cv.contract_id, ct.contract_no, ct.tenant_id, cv.id AS version_id, cv.version_no, cv.amendment_no, cv.amendment_type,
       cv.pricing_method, cv.total_monthly_rent, cv.deposit_required, cv.effective_date,
       coalesce(cv.effective_to, cv.contract_ends_before) - 1 AS effective_until, cv.status, cv.signed_at,
       (SELECT string_agg(u.code, ', ' ORDER BY u.code) FROM contract_units cu JOIN units u ON u.id = cu.unit_id
         WHERE cu.contract_version_id = cv.id) AS units,
       (SELECT sum(rented_area) FROM contract_units WHERE contract_version_id = cv.id) AS total_area,
       lc.id AS case_id, lc.type AS case_type, lc.status AS case_status, lc.reason
  FROM contract_versions cv JOIN contracts ct ON ct.id = cv.contract_id
  LEFT JOIN lease_change_cases lc ON lc.version_id = cv.id;

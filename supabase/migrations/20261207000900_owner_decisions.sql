-- PM360 V1.0.1 — Migration 0009: các quyết định chủ sở hữu ngày 07/12/2026
-- 1) Hạn thanh toán chứng từ điều chỉnh = ngày bàn giao phòng (ngày nhận mặt bằng; không có thì ngày hiệu lực).
-- 2) Giá tổng/thỏa thuận chỉ có sau khi hai bên thỏa thuận → nhập trong phụ lục (giữ nguyên cơ chế case DL).
-- 3) Giá mới áp từ thời điểm bàn giao mặt bằng thêm: phòng tiếp tục thuê giữ giá cũ đến ngày bàn giao.
-- 4) Tiền thu (thuê, cọc) ghi vào tài khoản thanh toán của công ty cho thuê (bank_accounts → ledger_account).

-- Cho phép giá gói cũ có thời hạn [hiệu lực, bàn giao) cùng tồn tại với giá gói mới trong 1 phiên bản
DROP INDEX contract_charges_one_package_rent;
CREATE UNIQUE INDEX contract_charges_one_package_rent ON contract_charges (contract_version_id)
  WHERE charge_type = 'RENT' AND contract_unit_id IS NULL AND effective_to IS NULL;

CREATE FUNCTION app.case_handover_date(p_case uuid) RETURNS date LANGUAGE sql STABLE AS $$
  SELECT coalesce(
    (SELECT min(x.h) FROM (
       SELECT (k.payload_json->>'handover_date')::date AS h
       UNION ALL SELECT (e->>'handover_date')::date FROM jsonb_array_elements(coalesce(k.payload_json->'units','[]'::jsonb)) e) x
     WHERE x.h IS NOT NULL),
    k.effective_date)
  FROM lease_change_cases k WHERE k.id = p_case
$$;

-- Tài khoản thanh toán mặc định của công ty cho thuê (tài khoản ngân hàng ACTIVE đầu tiên)
CREATE FUNCTION app.default_bank_account(p_org uuid) RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT id FROM bank_accounts WHERE organization_id = p_org AND status = 'ACTIVE' ORDER BY bank_name, id LIMIT 1
$$;
CREATE FUNCTION app.cash_ledger_code(p_org uuid, p_method text, p_bank uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p_method = 'CASH' THEN '1111'
              ELSE coalesce((SELECT la.code FROM bank_accounts ba JOIN ledger_accounts la ON la.id = ba.ledger_account_id
                              WHERE ba.id = coalesce(p_bank, app.default_bank_account(p_org)) AND ba.organization_id = p_org), '1121') END
$$;
REVOKE ALL ON FUNCTION app.case_handover_date(uuid), app.default_bank_account(uuid), app.cash_ledger_code(uuid, text, uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.build_version(p_contract uuid, p_type text, p_eff date, p_payload jsonb, p_base_id uuid)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  c contracts; b contract_versions; v_id uuid; v_no int; v_pm text; v_term date; v_total numeric := 0;
  v_dep numeric; v_pro text; v_terms jsonb; u jsonb; v_cu uuid; v_unit units; v_start date; v_end date;
  v_rent numeric; v_rent_from date; v_h date; bc record; v_ov jsonb; v_old numeric; r record; v_units jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF p_base_id IS NOT NULL THEN SELECT * INTO b FROM contract_versions WHERE id = p_base_id; END IF;
  v_pm   := coalesce(p_payload->>'pricing_method', b.pricing_method, 'PER_UNIT');
  v_term := coalesce((p_payload->>'contract_end_date')::date + 1, b.contract_ends_before, c.ends_before);
  v_dep  := coalesce((p_payload->>'deposit_required')::numeric, b.deposit_required, c.deposit_required, 0);
  v_pro  := coalesce(p_payload->>'proration_method', 'ACTUAL_DAYS');
  IF v_term <= p_eff THEN RAISE EXCEPTION 'Ngày kết thúc hợp đồng phải sau ngày hiệu lực' USING ERRCODE = 'PM422'; END IF;
  IF v_pm NOT IN ('PER_UNIT','PACKAGE','SPECIAL') THEN RAISE EXCEPTION 'pricing_method không hợp lệ' USING ERRCODE = 'PM422'; END IF;

  -- danh sách phòng của phiên bản mới
  IF p_payload ? 'units' THEN
    v_units := p_payload->'units';
  ELSIF b.id IS NOT NULL THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'unit_id', cu.unit_id,
             'start_date', greatest(cu.start_date, p_eff),
             'end_date', CASE WHEN cu.ends_before >= b.contract_ends_before THEN v_term - 1 ELSE least(cu.ends_before, v_term) - 1 END,
             'area', cu.rented_area,
             'rent', coalesce((p_payload->'unit_rents'->>(cu.unit_id::text))::numeric,
                              (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1)))
           ORDER BY cu.created_at), '[]'::jsonb)
      INTO v_units
      FROM contract_units cu
     WHERE cu.contract_version_id = b.id AND cu.status = 'ACTIVE' AND cu.ends_before > p_eff;
  END IF;
  IF jsonb_array_length(v_units) = 0 THEN RAISE EXCEPTION 'Hợp đồng phải có ít nhất 1 phòng' USING ERRCODE = 'PM422'; END IF;

  SELECT coalesce(max(version_no), 0) + 1 INTO v_no FROM contract_versions WHERE contract_id = p_contract;
  v_terms := coalesce(p_payload->'terms', '{}'::jsonb) || jsonb_build_object(
               'rounding', 'ROUND_HALF_UP_VND_PER_SEGMENT', 'proration_basis', 'ACTUAL_DAYS_OF_MONTH');
  IF p_payload ? 'transition_overrides' THEN
    v_terms := v_terms || jsonb_build_object('transition_overrides', p_payload->'transition_overrides');
  END IF;

  INSERT INTO contract_versions (organization_id, contract_id, version_no, amendment_no, amendment_type, pricing_method,
         total_monthly_rent, deposit_required, effective_date, contract_ends_before, proration_method, terms_json)
  VALUES (c.organization_id, c.id, v_no, CASE WHEN v_no > 1 THEN 'PL-' || lpad((v_no - 1)::text, 2, '0') END,
          p_type, v_pm, 0, v_dep, p_eff, v_term, v_pro, v_terms)
  RETURNING id INTO v_id;

  FOR u IN SELECT * FROM jsonb_array_elements(v_units) LOOP
    SELECT * INTO v_unit FROM units WHERE id = (u->>'unit_id')::uuid AND organization_id = c.organization_id;
    IF v_unit.id IS NULL OR v_unit.property_id <> c.property_id THEN
      RAISE EXCEPTION 'Phòng % không thuộc tài sản của hợp đồng', u->>'unit_id' USING ERRCODE = 'PM422';
    END IF;
    v_start := greatest(coalesce((u->>'start_date')::date, p_eff), p_eff);
    v_end   := least(coalesce((u->>'end_date')::date + 1, v_term), v_term);
    IF v_end <= v_start THEN RAISE EXCEPTION 'Khoảng thuê phòng % không hợp lệ', v_unit.code USING ERRCODE = 'PM422'; END IF;
    INSERT INTO contract_units (organization_id, contract_id, contract_version_id, property_id, unit_id, start_date, ends_before, rented_area)
    VALUES (c.organization_id, c.id, v_id, c.property_id, v_unit.id, v_start, v_end, coalesce((u->>'area')::numeric, v_unit.rentable_area))
    RETURNING id INTO v_cu;
    IF v_pm = 'PER_UNIT' THEN
      v_rent := (u->>'rent')::numeric;
      IF v_rent IS NULL OR v_rent < 0 THEN
        RAISE EXCEPTION 'Giá riêng: phải nhập giá thuê cho phòng % (không lấy giá chào)', v_unit.code USING ERRCODE = 'PM422';
      END IF;
      -- Quy tắc chủ sở hữu (07/12/2026): tiền thuê phòng tính từ ngày nhận/bàn giao mặt bằng
      v_rent_from := greatest(coalesce((u->>'rent_from')::date, (u->>'handover_date')::date, v_start), v_start);
      INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from)
      VALUES (c.organization_id, c.id, v_id, v_cu, 'RENT', v_rent, v_rent_from);
      v_total := v_total + v_rent;
    END IF;
  END LOOP;

  IF v_pm IN ('PACKAGE','SPECIAL') THEN
    v_total := (p_payload->>'total_monthly_rent')::numeric;
    IF v_total IS NULL OR v_total < 0 THEN
      RAISE EXCEPTION 'Giá trọn gói/thỏa thuận: phải nhập tổng giá thuê tháng' USING ERRCODE = 'PM422';
    END IF;
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount,
                                  effective_from, report_allocation_json)
    VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', v_total,
            greatest(coalesce((p_payload->>'package_rent_from')::date, (p_payload->>'handover_date')::date, p_eff), p_eff),
            p_payload->'package_allocation');
  ELSIF p_payload ? 'total_monthly_rent' AND (p_payload->>'total_monthly_rent')::numeric <> v_total THEN
    RAISE EXCEPTION 'Tổng giá riêng (%) khác tổng nhập (%)', v_total, p_payload->>'total_monthly_rent' USING ERRCODE = 'PM422';
  END IF;

  -- phí khác cấp hợp đồng (dịch vụ, gửi xe…)
  FOR u IN SELECT * FROM jsonb_array_elements(coalesce(p_payload->'other_charges', '[]'::jsonb)) LOOP
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    VALUES (c.organization_id, c.id, v_id, u->>'charge_type', (u->>'amount')::numeric, p_eff);
  END LOOP;

  UPDATE contract_versions SET total_monthly_rent = v_total WHERE id = v_id;

  -- Quy tắc chủ sở hữu: GIÁ MỚI áp từ ngày bàn giao mặt bằng thêm (H). Từ ngày hiệu lực đến trước H,
  -- các phòng tiếp tục thuê giữ đúng giá cũ (dòng charge [p_eff, H)); giá mới/gói bắt đầu từ H.
  IF b.id IS NOT NULL THEN
    SELECT min(x.h) INTO v_h FROM (
      SELECT (p_payload->>'handover_date')::date AS h
      UNION ALL
      SELECT coalesce((e->>'handover_date')::date, (e->>'rent_from')::date)
        FROM jsonb_array_elements(v_units) e
       WHERE (e->>'unit_id')::uuid NOT IN (SELECT unit_id FROM contract_units WHERE contract_version_id = b.id AND ends_before > p_eff)) x
     WHERE x.h IS NOT NULL;
    IF v_h IS NOT NULL AND v_h > p_eff THEN
      IF v_h >= v_term THEN RAISE EXCEPTION 'Ngày bàn giao phải trước ngày kết thúc hợp đồng' USING ERRCODE = 'PM422'; END IF;
      UPDATE contract_charges ch SET effective_from = greatest(ch.effective_from, v_h)
       WHERE ch.contract_version_id = v_id AND ch.charge_type = 'RENT';
      FOR bc IN SELECT ch.amount, ch.contract_unit_id, cu.unit_id FROM contract_charges ch
                  LEFT JOIN contract_units cu ON cu.id = ch.contract_unit_id
                 WHERE ch.contract_version_id = b.id AND ch.charge_type = 'RENT'
                   AND ch.effective_from <= p_eff AND coalesce(ch.effective_to, 'infinity'::date) > p_eff LOOP
        IF bc.contract_unit_id IS NULL THEN          -- giá gói cũ cho phạm vi cũ
          INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from, effective_to)
          VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', bc.amount, p_eff, v_h);
        ELSE
          INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from, effective_to)
          SELECT c.organization_id, c.id, v_id, ncu.id, 'RENT', bc.amount, p_eff, v_h
            FROM contract_units ncu WHERE ncu.contract_version_id = v_id AND ncu.unit_id = bc.unit_id;
        END IF;
      END LOOP;
      UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('new_price_from_handover', v_h) WHERE id = v_id;
    END IF;
  END IF;

  -- NEXT_PERIOD: phòng đang thuê giữ giá cũ đến hết tháng chuyển tiếp, giá mới từ kỳ sau;
  -- phòng MỚI thêm vẫn tính tiền từ ngày nhận mặt bằng (rent_from/handover_date) theo ngày thực tế.
  IF v_pro = 'NEXT_PERIOD' AND b.id IS NOT NULL AND p_eff <> app.month_start(p_eff) THEN
    SELECT coalesce(sum(o.amount), 0) INTO v_old
      FROM app.contract_obligations(p_contract, app.month_start(p_eff), app.add_months(app.month_start(p_eff), 1)) o
     WHERE o.charge_type = 'RENT';
    IF v_pm = 'PER_UNIT' THEN
      SELECT v_old + coalesce(sum(round(ch.amount * greatest(app.add_months(app.month_start(p_eff), 1)
                                   - greatest(ch.effective_from, cu.start_date), 0)
                                  / app.days_in_month(p_eff), 0)), 0)
        INTO v_old
        FROM contract_charges ch JOIN contract_units cu ON cu.id = ch.contract_unit_id
       WHERE ch.contract_version_id = v_id AND ch.charge_type = 'RENT'
         AND cu.unit_id NOT IN (SELECT unit_id FROM contract_units WHERE contract_version_id = b.id AND ends_before > p_eff);
    END IF;
    UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('transition_overrides',
           coalesce(terms_json->'transition_overrides', '[]'::jsonb) ||
           jsonb_build_array(jsonb_build_object('month', app.month_start(p_eff), 'charge_type', 'RENT', 'amount', v_old)))
     WHERE id = v_id;
  ELSIF v_pro = 'FIXED_AMOUNT' AND NOT (p_payload ? 'transition_overrides') THEN
    RAISE EXCEPTION 'FIXED_AMOUNT cần transition_overrides với số tiền thỏa thuận' USING ERRCODE = 'PM422';
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION app.apply_case_inner(p_case uuid, p_posting_date date) RETURNS jsonb LANGUAGE plpgsql AS $$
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
                d.month_start, app.case_handover_date(k.id), k.id) RETURNING id INTO v_adj;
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
                d.month_start, app.case_handover_date(k.id), k.id) RETURNING id INTO v_cn;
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

CREATE OR REPLACE FUNCTION public.fin_record_payment(p_org uuid, p jsonb) RETURNS uuid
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
    INSERT INTO payments (organization_id, tenant_id, payment_date, amount, method, transaction_ref, bank_account_id, status, recorded_by,
                          idempotency_key, payload_hash)
    VALUES (p_org, (p->>'tenant_id')::uuid, (p->>'payment_date')::date, (p->>'amount')::numeric,
            coalesce(p->>'method','BANK_TRANSFER'), p->>'transaction_ref',
            CASE WHEN coalesce(p->>'method','BANK_TRANSFER') <> 'CASH' THEN coalesce((p->>'bank_account_id')::uuid, app.default_bank_account(p_org)) END, 'PENDING', app.current_user_id(),
            p->>'idempotency_key', v_hash)
    RETURNING * INTO v;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Mã giao dịch % đã được ghi nhận', p->>'transaction_ref' USING ERRCODE = 'PM409';
  END;
  PERFORM app.audit(p_org, 'CREATE', 'payment', v.id, NULL, p);
  RETURN v.id;
END $$;

CREATE OR REPLACE FUNCTION public.fin_verify_payment(p_payment uuid, p_posting_date date DEFAULT NULL) RETURNS void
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
            app.pair(app.cash_ledger_code(v.organization_id, v.method, v.bank_account_id), '3388', v.amount,
                     'Thu tiền ' || coalesce(v.transaction_ref, ''), NULL));
  UPDATE payments SET status = 'VERIFIED', verified_by = app.current_user_id(), event_id = v_ev WHERE id = v.id;
END $$;

CREATE OR REPLACE FUNCTION public.fin_deposit_transaction(p_contract uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE d deposits; c contracts; t deposit_transactions; v_id uuid := gen_random_uuid(); v_ev uuid; v_held numeric;
        v_amt numeric := (p->>'amount')::numeric; v_type text := p->>'type'; ap approvals; v_out numeric; v_cash text;
BEGIN
  d := app.deposit_for_update(p_contract);
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  SELECT * INTO t FROM deposit_transactions WHERE organization_id = d.organization_id AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN RETURN t.id; END IF;
  SELECT held INTO v_held FROM v_deposit_balances WHERE deposit_id = d.id;
  v_cash := app.cash_ledger_code(d.organization_id, coalesce(p->>'method','BANK_TRANSFER'), (p->>'bank_account_id')::uuid);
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

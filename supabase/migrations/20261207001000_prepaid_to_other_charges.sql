-- PM360 V1.0.1 — Migration 0010: quyết định chủ sở hữu 07/12/2026 (tiếp)
-- * Làm tròn: đến đồng (giữ nguyên ROUND half-up VND từng đoạn).
-- * Khách trả dư (tiền trả trước chưa phân bổ) KHÔNG hoàn tiền mà được tự động trừ vào các khoản
--   phí ngoài tiền thuê hàng tháng (dịch vụ, gửi xe, quản lý, khác) của các khoản thu đã phát hành.
-- * Sửa: phụ lục không nêu lại phí ngoài tiền thuê thì giữ phí của phiên bản cũ.
-- * Cho phép người dùng đọc hàm as-of (STABLE, chạy với quyền người gọi → vẫn chịu RLS).

-- Bù trừ tiền trả trước vào phí ngoài tiền thuê. Phân bổ đánh dấu bằng key 'CREDIT-OTHER:' để chỉ trừ
-- tối đa phần phí ngoài tiền thuê của từng khoản thu; không bao giờ trừ vào tiền thuê.
CREATE FUNCTION app.apply_prepaid_to_other_charges(p_contract uuid, p_date date) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE c contracts; r record; p record; v_room numeric; v_take numeric; v_id uuid; v_ev uuid; v_total numeric := 0; v_n int;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  FOR r IN SELECT rb.*, rc.receivable_no,
                  (SELECT coalesce(sum(ri.amount),0) FROM receivable_items ri WHERE ri.receivable_id = rb.receivable_id AND ri.charge_type <> 'RENT')
                + coalesce((SELECT sum(ci.amount) FROM receivable_items ci JOIN receivables cn ON cn.id = ci.receivable_id AND cn.status = 'ISSUED'
                             JOIN receivable_items oi ON oi.id = ci.original_item_id
                            WHERE oi.receivable_id = rb.receivable_id AND oi.charge_type <> 'RENT'), 0)
                - coalesce((SELECT sum(a.amount) FROM payment_allocations a WHERE a.receivable_id = rb.receivable_id
                             AND a.reversed_at IS NULL AND a.idempotency_key LIKE 'CREDIT-OTHER:%'), 0) AS other_room
             FROM v_receivable_balances rb JOIN receivables rc ON rc.id = rb.receivable_id
            WHERE rb.contract_id = c.id AND rb.kind <> 'CREDIT_NOTE' AND rb.outstanding > 0
            ORDER BY rb.due_date, rb.receivable_id LOOP
    v_room := least(r.other_room, r.outstanding);
    CONTINUE WHEN v_room <= 0;
    PERFORM 1 FROM receivables WHERE id = r.receivable_id FOR UPDATE;
    FOR p IN SELECT pb.* FROM v_payment_balances pb WHERE pb.tenant_id = c.tenant_id AND pb.unallocated > 0
              ORDER BY pb.payment_date, pb.payment_id LOOP
      EXIT WHEN v_room <= 0;
      PERFORM 1 FROM payments WHERE id = p.payment_id FOR UPDATE;
      v_take := least(v_room, p.unallocated);
      v_id := gen_random_uuid();
      SELECT count(*) INTO v_n FROM payment_allocations WHERE payment_id = p.payment_id AND receivable_id = r.receivable_id;
      v_ev := app.post_event(c.organization_id, 'PAYMENT_ALLOCATION', v_id, 'PREPAID_APPLIED_TO_OTHER_CHARGES',
                'ALLOC:CREDIT-OTHER:' || p.payment_id || ':' || r.receivable_id || ':' || v_n, p_date,
                app.pair('3388', '131', v_take, 'Trừ tiền trả dư vào phí ngoài tiền thuê ' || r.receivable_no, c.property_id));
      INSERT INTO payment_allocations (id, organization_id, payment_id, receivable_id, amount, effective_date, event_id, idempotency_key)
      VALUES (v_id, c.organization_id, p.payment_id, r.receivable_id, v_take, p_date, v_ev,
              'CREDIT-OTHER:' || p.payment_id || ':' || r.receivable_id || ':' || v_n);
      v_room := v_room - v_take; v_total := v_total + v_take;
    END LOOP;
  END LOOP;
  RETURN v_total;
END $$;
REVOKE ALL ON FUNCTION app.apply_prepaid_to_other_charges(uuid, date) FROM PUBLIC;

CREATE FUNCTION public.fin_apply_prepaid_to_other_charges(p_contract uuid, p_date date) RETURNS numeric
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts;
BEGIN
  c := app.contract_for_update(p_contract, NULL);
  PERFORM app.assert_access(c.organization_id, c.property_id, 'finance.post');
  RETURN app.apply_prepaid_to_other_charges(p_contract, p_date);
END $$;
REVOKE ALL ON FUNCTION public.fin_apply_prepaid_to_other_charges(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fin_apply_prepaid_to_other_charges(uuid, date) TO authenticated;

GRANT EXECUTE ON FUNCTION app.version_as_of(uuid, date), app.latest_signed_version(uuid) TO authenticated;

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
  -- giữ nguyên phí ngoài tiền thuê của phiên bản cũ nếu phụ lục không nêu lại
  IF NOT (p_payload ? 'other_charges') AND b.id IS NOT NULL THEN
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    SELECT c.organization_id, c.id, v_id, ch.charge_type, ch.amount, p_eff
      FROM contract_charges ch WHERE ch.contract_version_id = b.id AND ch.charge_type <> 'RENT' AND ch.contract_unit_id IS NULL
       AND coalesce(ch.effective_to, 'infinity'::date) > p_eff;
  END IF;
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

CREATE OR REPLACE FUNCTION public.fin_generate_receivables(p_contract uuid, p_through date, p_issue boolean DEFAULT true,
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
    IF p_issue THEN PERFORM app.apply_prepaid_to_other_charges(c.id, p_posting_date); END IF;
  END LOOP;
  RETURN res;
END $$;

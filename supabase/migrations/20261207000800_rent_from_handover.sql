-- PM360 V1.0.1 — Migration 0008: quy tắc chủ sở hữu xác nhận 07/12/2026
-- "Tiền thuê kỳ tiếp theo sẽ tính từ thời điểm nhận mặt bằng":
--  * units[].handover_date (ngày bàn giao) là ngày bắt đầu tính tiền phòng nếu không nhập rent_from;
--    handover_date (cấp payload) cho giá gói/thỏa thuận;
--  * NEXT_PERIOD: phòng mới thêm vẫn tính từ ngày nhận mặt bằng, không miễn đến kỳ sau.
-- Thời gian chiếm dụng (block) vẫn theo start_date; thời gian tính tiền có thể muộn hơn (DATABASE.md DL).

CREATE OR REPLACE FUNCTION app.build_version(p_contract uuid, p_type text, p_eff date, p_payload jsonb, p_base_id uuid)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  c contracts; b contract_versions; v_id uuid; v_no int; v_pm text; v_term date; v_total numeric := 0;
  v_dep numeric; v_pro text; v_terms jsonb; u jsonb; v_cu uuid; v_unit units; v_start date; v_end date;
  v_rent numeric; v_rent_from date; v_ov jsonb; v_old numeric; r record; v_units jsonb := '[]'::jsonb;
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
    IF b.id IS NOT NULL AND coalesce((p_payload->>'handover_date')::date, p_eff) > p_eff THEN
      RAISE EXCEPTION 'Giá gói: đặt ngày hiệu lực phụ lục bằng ngày nhận mặt bằng (%) để phòng cũ không bị bỏ trống tiền thuê',
        p_payload->>'handover_date' USING ERRCODE = 'PM422';
    END IF;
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

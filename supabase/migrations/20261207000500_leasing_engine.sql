-- PM360 V1.0.1 — Migration 0005: engine tính nghĩa vụ + Dynamic Leasing RPC (transaction, khóa, idempotency)
-- Mã lỗi: PM403 cấm/không quyền · PM409 xung đột/stale/trùng · PM422 dữ liệu sai · PM423 kỳ khóa

-- ============================================================ tiện ích
CREATE FUNCTION app.month_start(d date) RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT date_trunc('month', d)::date $$;
CREATE FUNCTION app.add_months(d date, n int) RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT (d + make_interval(months => n))::date $$;
CREATE FUNCTION app.days_in_month(d date) RETURNS int LANGUAGE sql IMMUTABLE AS $$
  SELECT (app.add_months(app.month_start(d), 1) - app.month_start(d)) $$;
CREATE FUNCTION app.due_date_for(p_period_start date, p_due_day int) RETURNS date LANGUAGE sql IMMUTABLE AS $$
  SELECT make_date(extract(year FROM p_period_start)::int, extract(month FROM p_period_start)::int,
                   least(p_due_day, app.days_in_month(p_period_start))) $$;
CREATE FUNCTION app.fmt_vnd(n numeric) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT replace(to_char(n, 'FM999G999G999G999G990'), ',', '.') $$;

-- ============================================================ NGHĨA VỤ THEO KỲ
-- Tính tiền thuê/phí theo ngày thực tế của từng tháng, tách tại mọi mốc hiệu lực.
-- Nguồn: các phiên bản SIGNED; nếu truyền p_extra_version (bản nháp của case) thì mô phỏng
-- như phiên bản đó đã ký từ effective_date (dùng cho preview, KHÔNG ghi gì).
-- Làm tròn: ROUND half-up về đồng VND cho từng đoạn (charge × tháng). Ghi đè chuyển tiếp
-- (terms_json.transition_overrides) thay toàn bộ dòng cùng loại phí của tháng đó.
CREATE FUNCTION app.contract_obligations(p_contract uuid, p_from date, p_to date, p_extra_version uuid DEFAULT NULL)
RETURNS TABLE (month_start date, service_from date, service_ends_before date, charge_id uuid, charge_type text,
               contract_unit_id uuid, unit_id uuid, version_id uuid, amount numeric)
LANGUAGE sql STABLE AS $$
  WITH x AS (SELECT * FROM contract_versions WHERE id = p_extra_version),
  vers AS (
    SELECT v.id, v.terms_json, v.effective_date AS vfrom,
           CASE WHEN (SELECT id FROM x) IS NOT NULL
                THEN least(coalesce(v.effective_to, v.contract_ends_before), (SELECT effective_date FROM x))
                ELSE coalesce(v.effective_to, v.contract_ends_before) END AS vto
      FROM contract_versions v
     WHERE v.contract_id = p_contract AND v.status = 'SIGNED'
       AND ((SELECT id FROM x) IS NULL OR v.effective_date < (SELECT effective_date FROM x))
    UNION ALL
    SELECT x.id, x.terms_json, x.effective_date, coalesce(x.effective_to, x.contract_ends_before) FROM x
  ),
  months AS (
    SELECT m::date AS ms, (m + interval '1 month')::date AS me
      FROM generate_series(date_trunc('month', p_from), (p_to - 1)::timestamp, interval '1 month') m
     WHERE p_to > p_from
  ),
  raw AS (
    SELECT mo.ms, mo.me, ch.id AS charge_id, ch.charge_type, ch.contract_unit_id, cu.unit_id, vers.id AS version_id,
           greatest(mo.ms, vers.vfrom, p_from, ch.effective_from, coalesce(cu.start_date, '-infinity'::date)) AS sf,
           least(mo.me, vers.vto, p_to, coalesce(ch.effective_to, 'infinity'::date), coalesce(cu.ends_before, 'infinity'::date)) AS se,
           ch.amount AS monthly, (mo.me - mo.ms) AS dim
      FROM months mo
      CROSS JOIN vers
      JOIN contract_charges ch ON ch.contract_version_id = vers.id
      LEFT JOIN contract_units cu ON cu.id = ch.contract_unit_id
     WHERE vers.vto > vers.vfrom AND (cu.id IS NULL OR cu.status = 'ACTIVE')
  ),
  seg AS (
    SELECT ms, sf, se, charge_id, charge_type, contract_unit_id, unit_id, version_id,
           round(monthly * (se - sf) / dim, 0) AS amount
      FROM raw WHERE se > sf
  ),
  ov AS (  -- ghi đè chuyển tiếp của các phiên bản có hiệu lực trong tháng đó
    SELECT DISTINCT ON (ms, ct) (o->>'month')::date AS ms, o->>'charge_type' AS ct, (o->>'amount')::numeric AS amt, vers.id AS version_id
      FROM vers, jsonb_array_elements(coalesce(vers.terms_json->'transition_overrides', '[]'::jsonb)) o
     WHERE (o->>'month')::date IN (SELECT ms FROM months)
     ORDER BY ms, ct, vers.vfrom DESC
  ),
  ovr AS (
    SELECT ov.ms, greatest(ov.ms, p_from) AS sf, least(app.add_months(ov.ms, 1), p_to) AS se,
           (SELECT c.id FROM contract_charges c WHERE c.contract_version_id = ov.version_id AND c.charge_type = ov.ct
             ORDER BY c.contract_unit_id NULLS FIRST, c.created_at LIMIT 1) AS charge_id,
           ov.ct, NULL::uuid AS contract_unit_id, NULL::uuid AS unit_id, ov.version_id, ov.amt
      FROM ov
  )
  SELECT ms, sf, se, charge_id, charge_type, contract_unit_id, unit_id, version_id, amount
    FROM seg WHERE NOT EXISTS (SELECT 1 FROM ov WHERE ov.ms = seg.ms AND ov.ct = seg.charge_type)
  UNION ALL
  SELECT ms, sf, se, charge_id, ct, contract_unit_id, unit_id, version_id, amt FROM ovr
$$;

-- Phiên bản đã ký có hiệu lực tại ngày d
CREATE FUNCTION app.version_as_of(p_contract uuid, d date) RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT id FROM contract_versions
   WHERE contract_id = p_contract AND status = 'SIGNED'
     AND d >= effective_date AND d < coalesce(effective_to, contract_ends_before)
   ORDER BY effective_date DESC LIMIT 1
$$;

CREATE FUNCTION app.latest_signed_version(p_contract uuid) RETURNS contract_versions LANGUAGE sql STABLE AS $$
  SELECT * FROM contract_versions WHERE contract_id = p_contract AND status = 'SIGNED'
   ORDER BY effective_date DESC, version_no DESC LIMIT 1
$$;

-- ============================================================ DỰNG PHIÊN BẢN (snapshot phạm vi + giá)
-- payload:
--  pricing_method PER_UNIT|PACKAGE|SPECIAL, total_monthly_rent (gói/thỏa thuận),
--  units:[{unit_id, rent, start_date, end_date(bao gồm), rent_from, area}]  (bỏ qua = giữ phạm vi cũ),
--  unit_rents:{unit_id: rent} (đổi giá riêng khi giữ phạm vi), deposit_required, proration_method,
--  transition_overrides:[{month,charge_type,amount}], contract_end_date, other_charges:[{charge_type,amount}],
--  package_allocation:{unit_id: amount} (CHỈ báo cáo), terms:{...}
CREATE FUNCTION app.build_version(p_contract uuid, p_type text, p_eff date, p_payload jsonb, p_base_id uuid)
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
      v_rent_from := greatest(coalesce((u->>'rent_from')::date, v_start), v_start);   -- miễn thuê phòng mới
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
            greatest(coalesce((p_payload->>'package_rent_from')::date, p_eff), p_eff), p_payload->'package_allocation');
  ELSIF p_payload ? 'total_monthly_rent' AND (p_payload->>'total_monthly_rent')::numeric <> v_total THEN
    RAISE EXCEPTION 'Tổng giá riêng (%) khác tổng nhập (%)', v_total, p_payload->>'total_monthly_rent' USING ERRCODE = 'PM422';
  END IF;

  -- phí khác cấp hợp đồng (dịch vụ, gửi xe…)
  FOR u IN SELECT * FROM jsonb_array_elements(coalesce(p_payload->'other_charges', '[]'::jsonb)) LOOP
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    VALUES (c.organization_id, c.id, v_id, u->>'charge_type', (u->>'amount')::numeric, p_eff);
  END LOOP;

  UPDATE contract_versions SET total_monthly_rent = v_total WHERE id = v_id;

  -- NEXT_PERIOD: tháng chuyển tiếp giữ nguyên tiền thuê cũ, giá mới từ kỳ sau
  IF v_pro = 'NEXT_PERIOD' AND b.id IS NOT NULL AND p_eff <> app.month_start(p_eff) THEN
    SELECT coalesce(sum(o.amount), 0) INTO v_old
      FROM app.contract_obligations(p_contract, app.month_start(p_eff), app.add_months(app.month_start(p_eff), 1)) o
     WHERE o.charge_type = 'RENT';
    UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('transition_overrides',
           coalesce(terms_json->'transition_overrides', '[]'::jsonb) ||
           jsonb_build_array(jsonb_build_object('month', app.month_start(p_eff), 'charge_type', 'RENT', 'amount', v_old)))
     WHERE id = v_id;
  ELSIF v_pro = 'FIXED_AMOUNT' AND NOT (p_payload ? 'transition_overrides') THEN
    RAISE EXCEPTION 'FIXED_AMOUNT cần transition_overrides với số tiền thỏa thuận' USING ERRCODE = 'PM422';
  END IF;
  RETURN v_id;
END $$;

-- ============================================================ OCCUPANCY
CREATE FUNCTION app.lock_property(p_property uuid) RETURNS void LANGUAGE sql AS $$
  SELECT 1 FROM properties WHERE id = p_property FOR UPDATE $$;

CREATE FUNCTION app.expire_reservations(p_org uuid, p_now timestamptz DEFAULT now()) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  WITH e AS (UPDATE reservations SET status = 'EXPIRED'
              WHERE organization_id = p_org AND status = 'ACTIVE' AND expires_at <= p_now RETURNING id)
  UPDATE occupancy_blocks b SET status = 'RELEASED', released_reason = 'RESERVATION_EXPIRED'
    FROM e WHERE b.reservation_id = e.id AND b.status = 'RESERVED';
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- Tạo block COMMITTED cho mọi leaf của các contract_units trong phiên bản; xung đột → PM409
CREATE FUNCTION app.commit_version_blocks(p_version uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE rcu contract_units; leaf uuid; v_code text;
BEGIN
  FOR rcu IN SELECT * FROM contract_units WHERE contract_version_id = p_version AND status = 'ACTIVE' ORDER BY unit_id LOOP
    FOR leaf IN SELECT * FROM app.leaf_units(rcu.unit_id, rcu.start_date, rcu.ends_before) ORDER BY 1 LOOP
      BEGIN
        INSERT INTO occupancy_blocks (organization_id, property_id, unit_id, contract_unit_id, starts_on, ends_before, status)
        VALUES (rcu.organization_id, rcu.property_id, leaf, rcu.id,
                greatest(rcu.start_date, (SELECT valid_from FROM units WHERE id = leaf)),
                least(rcu.ends_before, coalesce((SELECT valid_to FROM units WHERE id = leaf), 'infinity'::date)), 'COMMITTED');
      EXCEPTION WHEN exclusion_violation THEN
        SELECT code INTO v_code FROM units WHERE id = leaf;
        RAISE EXCEPTION 'Phòng % đã được giữ chỗ/cho thuê trong khoảng [%, %)', v_code, rcu.start_date, rcu.ends_before
          USING ERRCODE = 'PM409';
      END;
    END LOOP;
  END LOOP;
END $$;

-- Chuyển giữ chỗ thành cam kết (cùng transaction): reservation phải cùng tenant, còn ACTIVE
CREATE FUNCTION app.convert_reservations(p_contract contracts, p_ids jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r reservations;
BEGIN
  FOR r IN SELECT * FROM reservations WHERE id IN (SELECT (jsonb_array_elements_text(coalesce(p_ids,'[]'::jsonb)))::uuid)
           ORDER BY id FOR UPDATE LOOP
    IF r.tenant_id IS DISTINCT FROM p_contract.tenant_id OR r.organization_id <> p_contract.organization_id THEN
      RAISE EXCEPTION 'Giữ chỗ % không thuộc khách thuê của hợp đồng', r.id USING ERRCODE = 'PM409';
    END IF;
    IF r.status <> 'ACTIVE' THEN
      RAISE EXCEPTION 'Giữ chỗ % không còn hiệu lực (%)', r.id, r.status USING ERRCODE = 'PM409';
    END IF;
    UPDATE reservations SET status = 'CONVERTED' WHERE id = r.id;
    UPDATE occupancy_blocks SET status = 'RELEASED', released_reason = 'CONVERTED_TO_CONTRACT'
     WHERE reservation_id = r.id AND status = 'RESERVED';
  END LOOP;
END $$;

-- ============================================================ RPC: tạo khách / tài sản (thin)
CREATE FUNCTION public.lease_create_tenant(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v uuid;
BEGIN
  PERFORM app.assert_access(p_org, NULL, 'lease.manage');
  -- không tạo lại hồ sơ khách: trùng mã số thuế → trả khách hiện hữu
  IF p->>'tax_code' IS NOT NULL THEN
    SELECT id INTO v FROM tenants WHERE organization_id = p_org AND tax_code = p->>'tax_code';
    IF v IS NOT NULL THEN RETURN v; END IF;
  END IF;
  INSERT INTO tenants (organization_id, code, type, name, representative, phone, email, tax_code, address, display_color, notes)
  VALUES (p_org, p->>'code', coalesce(p->>'type','COMPANY'), p->>'name', p->>'representative', p->>'phone', p->>'email',
          p->>'tax_code', p->>'address', p->>'display_color', p->>'notes')
  RETURNING id INTO v;
  PERFORM app.audit(p_org, 'CREATE', 'tenant', v, NULL, p);
  RETURN v;
END $$;

-- ============================================================ RPC: HỢP ĐỒNG
-- p: {contract_no, property_id, tenant_id, start_date, end_date(bao gồm), payment_cycle, due_day, + payload phiên bản}
CREATE FUNCTION public.lease_create_contract(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; v_ver uuid;
BEGIN
  PERFORM app.assert_access(p_org, (p->>'property_id')::uuid, 'lease.manage');
  IF EXISTS (SELECT 1 FROM contracts WHERE organization_id = p_org AND contract_no = p->>'contract_no') THEN
    RAISE EXCEPTION 'Số hợp đồng % đã tồn tại', p->>'contract_no' USING ERRCODE = 'PM409';
  END IF;
  INSERT INTO contracts (organization_id, contract_no, property_id, tenant_id, start_date, ends_before, payment_cycle, due_day,
                         deposit_required, rent_free_days, created_by)
  VALUES (p_org, p->>'contract_no', (p->>'property_id')::uuid, (p->>'tenant_id')::uuid, (p->>'start_date')::date,
          (p->>'end_date')::date + 1, coalesce((p->>'payment_cycle')::int, 1), coalesce((p->>'due_day')::int, 5),
          coalesce((p->>'deposit_required')::numeric, 0), coalesce((p->>'rent_free_days')::int, 0), app.current_user_id())
  RETURNING * INTO c;
  v_ver := app.build_version(c.id, 'INITIAL', c.start_date, p, NULL);
  UPDATE contracts SET monthly_rent = (SELECT total_monthly_rent FROM contract_versions WHERE id = v_ver) WHERE id = c.id;
  INSERT INTO deposits (organization_id, contract_id, required_amount) VALUES (p_org, c.id, c.deposit_required);
  PERFORM app.audit(p_org, 'CREATE', 'contract', c.id, NULL, p);
  RETURN c.id;
END $$;

CREATE FUNCTION app.contract_for_update(p_contract uuid, p_expected_row_version int) RETURNS contracts
LANGUAGE plpgsql AS $$
DECLARE c contracts;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF c.id IS NULL THEN RAISE EXCEPTION 'Không tìm thấy hợp đồng' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.lock_property(c.property_id);                 -- thứ tự khóa ổn định: property → contract
  SELECT * INTO c FROM contracts WHERE id = p_contract FOR UPDATE;
  IF p_expected_row_version IS NOT NULL AND c.row_version <> p_expected_row_version THEN
    RAISE EXCEPTION 'Hợp đồng đã bị thay đổi (version % ≠ %)', c.row_version, p_expected_row_version USING ERRCODE = 'PM409';
  END IF;
  RETURN c;
END $$;

-- action: submit | approve | reject | sign | activate | cancel
CREATE FUNCTION public.lease_contract_transition(p_contract uuid, p_action text, p_expected_row_version int DEFAULT NULL,
                                                 p_opts jsonb DEFAULT '{}'::jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; v contract_versions; v_new text; v_held numeric;
BEGIN
  c := app.contract_for_update(p_contract, p_expected_row_version);
  PERFORM app.assert_access(c.organization_id, c.property_id,
          CASE p_action WHEN 'approve' THEN 'lease.approve' WHEN 'reject' THEN 'lease.approve'
                        WHEN 'sign' THEN 'lease.sign' WHEN 'activate' THEN 'lease.sign' ELSE 'lease.manage' END);
  SELECT * INTO v FROM contract_versions WHERE contract_id = c.id AND version_no = 1;
  CASE p_action
    WHEN 'submit' THEN
      IF c.status <> 'DRAFT' THEN RAISE EXCEPTION 'Chỉ gửi duyệt từ Nháp' USING ERRCODE = 'PM409'; END IF;
      v_new := 'PENDING_APPROVAL';
    WHEN 'approve' THEN
      IF c.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Chỉ duyệt khi Chờ duyệt' USING ERRCODE = 'PM409'; END IF;
      IF c.created_by IS NOT NULL AND c.created_by = app.current_user_id() THEN
        RAISE EXCEPTION 'Người lập không tự duyệt' USING ERRCODE = 'PM403'; END IF;
      UPDATE contract_versions SET status = 'APPROVED', approved_by = app.current_user_id() WHERE id = v.id;
      UPDATE contracts SET approved_by = app.current_user_id() WHERE id = c.id;
      v_new := 'APPROVED';
    WHEN 'reject' THEN
      IF c.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Chỉ từ chối khi Chờ duyệt' USING ERRCODE = 'PM409'; END IF;
      v_new := 'DRAFT';
    WHEN 'sign' THEN
      IF c.status = 'SIGNED' OR c.status = 'ACTIVE' THEN RETURN c.status; END IF;   -- retry an toàn
      IF c.status <> 'APPROVED' THEN RAISE EXCEPTION 'Chỉ ký sau khi duyệt' USING ERRCODE = 'PM409'; END IF;
      PERFORM app.expire_reservations(c.organization_id);
      PERFORM app.convert_reservations(c, p_opts->'reservation_ids');
      UPDATE contract_versions SET status = 'SIGNED', signed_at = coalesce((p_opts->>'signed_at')::timestamptz, now()),
             signed_document_id = (p_opts->>'signed_document_id')::uuid WHERE id = v.id;
      PERFORM app.commit_version_blocks(v.id);
      UPDATE contracts SET signed_date = coalesce((p_opts->>'signed_at')::date, current_date) WHERE id = c.id;
      v_new := 'SIGNED';
    WHEN 'activate' THEN
      IF c.status = 'ACTIVE' THEN RETURN c.status; END IF;
      IF c.status <> 'SIGNED' THEN RAISE EXCEPTION 'Chỉ kích hoạt sau khi ký' USING ERRCODE = 'PM409'; END IF;
      SELECT held INTO v_held FROM v_deposit_balances WHERE contract_id = c.id;
      IF coalesce(v_held,0) < v.deposit_required AND NOT coalesce((p_opts->>'deposit_exception_approved')::boolean, false) THEN
        RAISE EXCEPTION 'Chưa nhận đủ cọc (%/%)', coalesce(v_held,0), v.deposit_required USING ERRCODE = 'PM409';
      END IF;
      v_new := 'ACTIVE';
    WHEN 'cancel' THEN
      IF c.status NOT IN ('DRAFT','PENDING_APPROVAL','APPROVED') THEN
        RAISE EXCEPTION 'Hợp đồng đã ký không được hủy trực tiếp; dùng thanh lý/phụ lục' USING ERRCODE = 'PM409'; END IF;
      UPDATE contract_versions SET status = 'CANCELLED' WHERE id = v.id;
      v_new := 'CANCELLED';
    ELSE RAISE EXCEPTION 'Hành động % không hợp lệ', p_action USING ERRCODE = 'PM422';
  END CASE;
  UPDATE contracts SET status = v_new, row_version = row_version + 1, updated_at = now() WHERE id = c.id;
  PERFORM app.audit(c.organization_id, upper(p_action), 'contract', c.id,
                    jsonb_build_object('status', c.status), jsonb_build_object('status', v_new), p_opts->>'reason');
  RETURN v_new;
END $$;

-- ============================================================ RPC: GIỮ CHỖ
CREATE FUNCTION public.lease_reserve(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r reservations; u units; leaf uuid;
BEGIN
  SELECT * INTO u FROM units WHERE id = (p->>'unit_id')::uuid AND organization_id = p_org;
  IF u.id IS NULL THEN RAISE EXCEPTION 'Phòng không tồn tại' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.assert_access(p_org, u.property_id, 'lease.manage');
  SELECT * INTO r FROM reservations WHERE organization_id = p_org AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN RETURN r.id; END IF;                                   -- retry
  PERFORM app.lock_property(u.property_id);
  PERFORM app.expire_reservations(p_org);
  INSERT INTO reservations (organization_id, property_id, unit_id, tenant_id, lead_id, start_date, ends_before, expires_at,
                            idempotency_key, created_by)
  VALUES (p_org, u.property_id, u.id, (p->>'tenant_id')::uuid, (p->>'lead_id')::uuid, (p->>'start_date')::date,
          (p->>'end_date')::date + 1, (p->>'expires_at')::timestamptz, p->>'idempotency_key', app.current_user_id())
  RETURNING * INTO r;
  FOR leaf IN SELECT * FROM app.leaf_units(u.id, r.start_date, r.ends_before) ORDER BY 1 LOOP
    BEGIN
      INSERT INTO occupancy_blocks (organization_id, property_id, unit_id, reservation_id, starts_on, ends_before, status)
      VALUES (p_org, u.property_id, leaf, r.id, r.start_date, r.ends_before, 'RESERVED');
    EXCEPTION WHEN exclusion_violation THEN
      RAISE EXCEPTION 'Phòng % (hoặc phòng con) đã có giữ chỗ/hợp đồng trong khoảng này', u.code USING ERRCODE = 'PM409';
    END;
  END LOOP;
  PERFORM app.audit(p_org, 'RESERVE', 'reservation', r.id, NULL, p);
  RETURN r.id;
END $$;

CREATE FUNCTION public.lease_cancel_reservation(p_reservation uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r reservations;
BEGIN
  SELECT * INTO r FROM reservations WHERE id = p_reservation FOR UPDATE;
  PERFORM app.assert_access(r.organization_id, r.property_id, 'lease.manage');
  IF r.status <> 'ACTIVE' THEN RETURN; END IF;
  UPDATE reservations SET status = 'CANCELLED' WHERE id = r.id;
  UPDATE occupancy_blocks SET status = 'RELEASED', released_reason = 'RESERVATION_CANCELLED'
   WHERE reservation_id = r.id AND status = 'RESERVED';
  PERFORM app.audit(r.organization_id, 'CANCEL', 'reservation', r.id, NULL, NULL, p_reason);
END $$;

-- ============================================================ RPC: CASE ĐIỀU CHỈNH (DL)
CREATE FUNCTION public.lease_change_create(p_contract uuid, p_type text, p_effective_date date,
                                           p_expected_version_id uuid, p_idempotency_key text, p_payload jsonb)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; b contract_versions; k lease_change_cases; v_hash text; v_ver uuid; v_case uuid;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF c.id IS NULL THEN RAISE EXCEPTION 'Không tìm thấy hợp đồng' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.manage');
  v_hash := md5(p_contract || '|' || p_type || '|' || p_effective_date || '|' || p_expected_version_id || '|' || p_payload::text);
  SELECT * INTO k FROM lease_change_cases WHERE organization_id = c.organization_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF k.payload_hash <> v_hash THEN
      RAISE EXCEPTION 'Idempotency key đã dùng với nội dung khác' USING ERRCODE = 'PM409'; END IF;
    RETURN k.id;
  END IF;
  c := app.contract_for_update(p_contract, NULL);
  IF c.status NOT IN ('SIGNED','ACTIVE') THEN
    RAISE EXCEPTION 'Chỉ điều chỉnh hợp đồng đã ký/hiệu lực (hiện %)', c.status USING ERRCODE = 'PM409'; END IF;
  b := app.latest_signed_version(c.id);
  IF b.id <> p_expected_version_id THEN
    RAISE EXCEPTION 'Phiên bản cơ sở đã cũ (hiện tại v%)', b.version_no USING ERRCODE = 'PM409'; END IF;
  IF p_effective_date <= b.effective_date OR p_effective_date >= coalesce(b.effective_to, b.contract_ends_before) THEN
    RAISE EXCEPTION 'Ngày hiệu lực % phải nằm trong phiên bản hiện hành [%, %)', p_effective_date, b.effective_date,
      coalesce(b.effective_to, b.contract_ends_before) USING ERRCODE = 'PM422'; END IF;
  v_ver := app.build_version(c.id, CASE WHEN p_type IN ('EXPAND','SHRINK','MOVE','REPRICE','TERM_CHANGE','DEPOSIT_CHANGE')
                                        THEN p_type ELSE 'COMBINED' END, p_effective_date, p_payload, b.id);
  INSERT INTO lease_change_cases (organization_id, contract_id, type, effective_date, base_version_id, version_id, reason,
                                  requested_by, idempotency_key, payload_json, payload_hash)
  VALUES (c.organization_id, c.id, p_type, p_effective_date, b.id, v_ver, p_payload->>'reason', app.current_user_id(),
          p_idempotency_key, p_payload, v_hash)
  RETURNING id INTO v_case;
  PERFORM app.audit(c.organization_id, 'CREATE', 'lease_change_case', v_case, NULL, p_payload, p_payload->>'reason');
  RETURN v_case;
END $$;

-- Chênh lệch theo tháng & loại phí cho các tháng ĐÃ PHÁT HÀNH (nghĩa vụ mới − đã phát hành ròng)
CREATE FUNCTION app.case_deltas(p_case uuid, p_simulate boolean)
RETURNS TABLE (month_start date, charge_type text, new_amount numeric, issued_amount numeric, delta numeric)
LANGUAGE sql STABLE AS $$
  WITH k AS (SELECT * FROM lease_change_cases WHERE id = p_case),
  c AS (SELECT ct.* FROM contracts ct JOIN k ON k.contract_id = ct.id),
  iss AS (
    SELECT app.month_start(ri.service_from) AS ms, ri.charge_type, sum(ri.amount) AS amt
      FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
     WHERE r.contract_id = (SELECT id FROM c) AND r.status = 'ISSUED' AND ri.service_from IS NOT NULL
       AND ri.service_from >= app.month_start((SELECT effective_date FROM k))
     GROUP BY 1, 2),
  months AS (SELECT DISTINCT ms FROM iss),
  horizon AS (SELECT min(ms) AS f, app.add_months(max(ms), 1) AS t FROM months),
  newo AS (
    SELECT o.month_start AS ms, o.charge_type, sum(o.amount) AS amt
      FROM horizon, app.contract_obligations((SELECT id FROM c), horizon.f, horizon.t,
                                             CASE WHEN p_simulate THEN (SELECT version_id FROM k) END) o
     WHERE horizon.f IS NOT NULL AND o.month_start IN (SELECT ms FROM months)
     GROUP BY 1, 2),
  keys AS (SELECT ms, charge_type FROM iss UNION SELECT ms, charge_type FROM newo)
  SELECT keys.ms, keys.charge_type, coalesce(newo.amt, 0), coalesce(iss.amt, 0), coalesce(newo.amt, 0) - coalesce(iss.amt, 0)
    FROM keys LEFT JOIN newo USING (ms, charge_type) LEFT JOIN iss USING (ms, charge_type)
   ORDER BY 1, 2
$$;

-- XEM TRƯỚC: không có side effect
CREATE FUNCTION public.lease_change_preview(p_case uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE k lease_change_cases; c contracts; b contract_versions; n contract_versions; v_sim boolean; res jsonb;
        v_from date; v_to date;
BEGIN
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case;
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.read');
  SELECT * INTO b FROM contract_versions WHERE id = k.base_version_id;
  SELECT * INTO n FROM contract_versions WHERE id = k.version_id;
  v_sim := n.status <> 'SIGNED';
  v_from := app.month_start(k.effective_date);
  v_to := app.add_months(v_from, 12);
  SELECT jsonb_build_object(
    'case_id', k.id, 'status', k.status, 'type', k.type, 'effective_date', k.effective_date,
    'tenant', (SELECT jsonb_build_object('id', t.id, 'name', t.name) FROM tenants t WHERE t.id = c.tenant_id),
    'old', jsonb_build_object('version_no', b.version_no, 'pricing_method', b.pricing_method,
             'monthly_rent', b.total_monthly_rent, 'deposit_required', b.deposit_required,
             'units', (SELECT jsonb_agg(jsonb_build_object('unit', u.code, 'area', cu.rented_area, 'from', cu.start_date,
                        'to', cu.ends_before - 1,
                        'rent', (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type='RENT' LIMIT 1))
                        ORDER BY u.code)
                       FROM contract_units cu JOIN units u ON u.id = cu.unit_id WHERE cu.contract_version_id = b.id),
             'total_area', (SELECT sum(rented_area) FROM contract_units WHERE contract_version_id = b.id)),
    'new', jsonb_build_object('version_no', n.version_no, 'pricing_method', n.pricing_method,
             'monthly_rent', n.total_monthly_rent, 'deposit_required', n.deposit_required,
             'contract_end_date', n.contract_ends_before - 1,
             'units', (SELECT jsonb_agg(jsonb_build_object('unit', u.code, 'area', cu.rented_area, 'from', cu.start_date,
                        'to', cu.ends_before - 1,
                        'rent', (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type='RENT' LIMIT 1),
                        'in_package', n.pricing_method <> 'PER_UNIT') ORDER BY u.code)
                       FROM contract_units cu JOIN units u ON u.id = cu.unit_id WHERE cu.contract_version_id = n.id),
             'total_area', (SELECT sum(rented_area) FROM contract_units WHERE contract_version_id = n.id)),
    'availability_conflicts', (
       SELECT coalesce(jsonb_agg(jsonb_build_object('unit', u.code, 'from', ob.starts_on, 'to', ob.ends_before - 1, 'status', ob.status)), '[]'::jsonb)
         FROM contract_units cu
         JOIN LATERAL app.leaf_units(cu.unit_id, cu.start_date, cu.ends_before) l(leaf) ON true
         JOIN occupancy_blocks ob ON ob.unit_id = l.leaf AND ob.status IN ('RESERVED','COMMITTED')
              AND daterange(ob.starts_on, ob.ends_before) && daterange(cu.start_date, cu.ends_before)
         JOIN units u ON u.id = l.leaf
         LEFT JOIN contract_units ocu ON ocu.id = ob.contract_unit_id
        WHERE cu.contract_version_id = n.id AND v_sim
          AND coalesce(ocu.contract_id, '00000000-0000-0000-0000-000000000000') <> c.id   -- không xung đột với chính mình
          AND NOT (ob.reservation_id IS NOT NULL AND ob.reservation_id IN
                   (SELECT (jsonb_array_elements_text(coalesce(k.payload_json->'reservation_ids','[]'::jsonb)))::uuid))),
    'schedule', (
       SELECT jsonb_agg(jsonb_build_object('month', m.ms, 'old', coalesce(o.amt,0), 'new', coalesce(nn.amt,0),
                        'difference', coalesce(nn.amt,0) - coalesce(o.amt,0)) ORDER BY m.ms)
         FROM (SELECT generate_series(v_from, v_to - 1, interval '1 month')::date AS ms) m
         LEFT JOIN (SELECT month_start, sum(amount) amt FROM app.contract_obligations(c.id, v_from, v_to, NULL)
                     GROUP BY 1) o ON v_sim AND o.month_start = m.ms
         LEFT JOIN (SELECT month_start, sum(amount) amt FROM app.contract_obligations(c.id, v_from, v_to,
                     CASE WHEN v_sim THEN n.id END) GROUP BY 1) nn ON nn.month_start = m.ms
        WHERE m.ms < n.contract_ends_before OR m.ms < b.contract_ends_before),
    'issued_adjustments', (
       SELECT coalesce(jsonb_agg(jsonb_build_object('month', d.month_start, 'charge_type', d.charge_type,
                 'new_obligation', d.new_amount, 'issued_net', d.issued_amount, 'delta', d.delta) ORDER BY d.month_start), '[]'::jsonb)
         FROM app.case_deltas(k.id, v_sim) d WHERE d.delta <> 0),
    'total_delta', (SELECT coalesce(sum(delta),0) FROM app.case_deltas(k.id, v_sim)),
    'paid', (SELECT jsonb_build_object(
               'issued_total', coalesce(sum(rb.total_effective),0), 'allocated', coalesce(sum(rb.allocated),0),
               'outstanding', coalesce(sum(rb.outstanding),0))
               FROM v_receivable_balances rb WHERE rb.contract_id = c.id),
    'unallocated_credit', (SELECT coalesce(sum(pb.unallocated),0) FROM v_payment_balances pb WHERE pb.tenant_id = c.tenant_id),
    'deposit', (SELECT jsonb_build_object('required_old', b.deposit_required, 'required_new', n.deposit_required,
                  'held', coalesce(db.held,0), 'shortfall_new', greatest(n.deposit_required - coalesce(db.held,0), 0))
                  FROM (SELECT 1) one LEFT JOIN v_deposit_balances db ON db.contract_id = c.id),
    'note', 'Xem trước không ghi sổ. Số liệu được tính lại phía server khi ký/áp dụng.'
  ) INTO res;
  RETURN res;
END $$;

CREATE FUNCTION app.case_for_update(p_case uuid, p_expected_row_version int) RETURNS lease_change_cases
LANGUAGE plpgsql AS $$
DECLARE k lease_change_cases;
BEGIN
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case;
  IF k.id IS NULL THEN RAISE EXCEPTION 'Không tìm thấy case' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.contract_for_update(k.contract_id, NULL);
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case FOR UPDATE;
  IF p_expected_row_version IS NOT NULL AND k.row_version <> p_expected_row_version THEN
    RAISE EXCEPTION 'Case đã bị thay đổi bởi người khác' USING ERRCODE = 'PM409'; END IF;
  RETURN k;
END $$;

-- action: submit | approve | return | reject | sign | cancel
CREATE FUNCTION public.lease_change_transition(p_case uuid, p_action text, p_expected_row_version int DEFAULT NULL,
                                               p_opts jsonb DEFAULT '{}'::jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE k lease_change_cases; c contracts; b contract_versions; n contract_versions; v_new text; v_prev date; rcu contract_units;
BEGIN
  k := app.case_for_update(p_case, p_expected_row_version);
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id,
          CASE WHEN p_action IN ('approve','return','reject') THEN 'lease.approve'
               WHEN p_action = 'sign' THEN 'lease.sign'
               WHEN p_action = 'cancel' AND k.status = 'SIGNED_SCHEDULED' THEN 'lease.approve'
               ELSE 'lease.manage' END);
  SELECT * INTO b FROM contract_versions WHERE id = k.base_version_id;
  SELECT * INTO n FROM contract_versions WHERE id = k.version_id;
  CASE p_action
    WHEN 'submit' THEN
      IF k.status NOT IN ('DRAFT','RETURNED') THEN RAISE EXCEPTION 'Chỉ gửi duyệt từ Nháp/Trả lại' USING ERRCODE = 'PM409'; END IF;
      UPDATE lease_change_cases SET preview_json = public.lease_change_preview(k.id) WHERE id = k.id;
      v_new := 'PENDING_APPROVAL';
    WHEN 'approve' THEN
      IF k.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Case không ở trạng thái chờ duyệt' USING ERRCODE = 'PM409'; END IF;
      IF k.requested_by IS NOT NULL AND k.requested_by = app.current_user_id() THEN
        RAISE EXCEPTION 'Người lập không tự duyệt' USING ERRCODE = 'PM403'; END IF;
      UPDATE contract_versions SET status = 'APPROVED', approved_by = app.current_user_id() WHERE id = n.id;
      UPDATE lease_change_cases SET approved_by = app.current_user_id() WHERE id = k.id;
      v_new := 'APPROVED';
    WHEN 'return' THEN
      IF k.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Không thể trả lại' USING ERRCODE = 'PM409'; END IF;
      v_new := 'RETURNED';
    WHEN 'reject' THEN
      IF k.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Không thể từ chối' USING ERRCODE = 'PM409'; END IF;
      UPDATE contract_versions SET status = 'CANCELLED' WHERE id = n.id;
      v_new := 'REJECTED';
    WHEN 'sign' THEN
      IF k.status IN ('SIGNED_SCHEDULED','APPLIED','FAILED_RETRYABLE') THEN RETURN k.status; END IF;  -- retry an toàn
      IF k.status <> 'APPROVED' THEN RAISE EXCEPTION 'Chỉ ký case đã duyệt (duyệt ≠ đã ký)' USING ERRCODE = 'PM409'; END IF;
      IF (app.latest_signed_version(c.id)).id <> b.id THEN
        RAISE EXCEPTION 'Phiên bản cơ sở đã bị thay thế bởi phụ lục khác; tạo điều chỉnh thay thế' USING ERRCODE = 'PM409'; END IF;
      PERFORM app.expire_reservations(c.organization_id);
      -- supersede: đóng phiên bản cũ tại mốc hiệu lực
      UPDATE contract_versions SET effective_to = k.effective_date WHERE id = b.id;
      -- cắt block của phạm vi cũ tại mốc hiệu lực
      UPDATE occupancy_blocks ob SET status = 'RELEASED', released_reason = 'SUPERSEDED:' || k.id
        FROM contract_units cu WHERE ob.contract_unit_id = cu.id AND cu.contract_version_id = b.id
         AND ob.status = 'COMMITTED' AND ob.starts_on >= k.effective_date;
      UPDATE occupancy_blocks ob SET ends_before = k.effective_date
        FROM contract_units cu WHERE ob.contract_unit_id = cu.id AND cu.contract_version_id = b.id
         AND ob.status = 'COMMITTED' AND ob.ends_before > k.effective_date;
      PERFORM app.convert_reservations(c, k.payload_json->'reservation_ids');
      UPDATE contract_versions SET status = 'SIGNED', signed_at = coalesce((p_opts->>'signed_at')::timestamptz, now()),
             signed_document_id = (p_opts->>'signed_document_id')::uuid WHERE id = n.id;
      PERFORM app.commit_version_blocks(n.id);
      UPDATE contracts SET ends_before = n.contract_ends_before WHERE id = c.id;
      v_new := 'SIGNED_SCHEDULED';
    WHEN 'cancel' THEN
      IF k.status IN ('DRAFT','PENDING_APPROVAL','APPROVED','RETURNED') THEN
        UPDATE contract_versions SET status = 'CANCELLED' WHERE id = n.id;
      ELSIF k.status = 'SIGNED_SCHEDULED' THEN
        IF coalesce(p_opts->>'reason','') = '' OR coalesce(p_opts->>'legal_basis','') = '' THEN
          RAISE EXCEPTION 'Hủy phụ lục đã ký cần lý do và căn cứ thỏa thuận' USING ERRCODE = 'PM422'; END IF;
        IF k.effective_date <= coalesce((p_opts->>'as_of')::date, current_date) THEN
          RAISE EXCEPTION 'Phụ lục đã có hiệu lực: dùng phụ lục thay thế/đảo nghiệp vụ' USING ERRCODE = 'PM409'; END IF;
        IF (app.latest_signed_version(c.id)).id <> n.id THEN
          RAISE EXCEPTION 'Đã có phụ lục sau phụ lục này' USING ERRCODE = 'PM409'; END IF;
        UPDATE occupancy_blocks ob SET status = 'RELEASED', released_reason = 'ADDENDUM_CANCELLED:' || k.id
          FROM contract_units x WHERE ob.contract_unit_id = x.id AND x.contract_version_id = n.id AND ob.status = 'COMMITTED';
        UPDATE contract_versions SET status = 'CANCELLED' WHERE id = n.id;
        UPDATE contract_versions SET effective_to = NULL WHERE id = b.id;
        -- khôi phục block phạm vi cũ (nếu phòng đã bị người khác giữ → PM409, rollback toàn bộ)
        FOR rcu IN SELECT * FROM contract_units WHERE contract_version_id = b.id AND status = 'ACTIVE' LOOP
          BEGIN
            UPDATE occupancy_blocks SET ends_before = least(rcu.ends_before, coalesce((SELECT valid_to FROM units WHERE id = unit_id), 'infinity'))
             WHERE contract_unit_id = rcu.id AND status = 'COMMITTED' AND ends_before = k.effective_date;
            UPDATE occupancy_blocks SET status = 'COMMITTED', released_reason = NULL
             WHERE contract_unit_id = rcu.id AND status = 'RELEASED' AND released_reason = 'SUPERSEDED:' || k.id;
          EXCEPTION WHEN exclusion_violation THEN
            RAISE EXCEPTION 'Không thể khôi phục phạm vi cũ: phòng đã được giữ/cho thuê' USING ERRCODE = 'PM409';
          END;
        END LOOP;
        UPDATE contracts SET ends_before = b.contract_ends_before WHERE id = c.id;
      ELSE
        RAISE EXCEPTION 'Không thể hủy case ở trạng thái %', k.status USING ERRCODE = 'PM409';
      END IF;
      v_new := 'CANCELLED';
    ELSE RAISE EXCEPTION 'Hành động % không hợp lệ', p_action USING ERRCODE = 'PM422';
  END CASE;
  UPDATE lease_change_cases SET status = v_new, row_version = row_version + 1, updated_at = now() WHERE id = k.id;
  UPDATE contracts SET row_version = row_version + 1, updated_at = now() WHERE id = c.id;
  PERFORM app.audit(c.organization_id, upper(p_action), 'lease_change_case', k.id,
                    jsonb_build_object('status', k.status), jsonb_build_object('status', v_new), p_opts->>'reason');
  RETURN v_new;
END $$;

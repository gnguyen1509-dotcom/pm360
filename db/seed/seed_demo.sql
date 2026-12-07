-- PM360 — DỮ LIỆU GIẢ LẬP cho môi trường dev/demo. KHÔNG phải dữ liệu thật. Không chạy trên production.
-- Chạy bằng tài khoản service (superuser local) sau khi migrate: ./scripts/db-reset.sh --seed
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE
  org uuid; hn uuid; dn uuid; f1 uuid; f2 uuid; t2 uuid; u jsonb := '{}'::jsonb; v uuid;
  tA uuid; tABC uuid; tXYZ uuid; tC uuid; cA uuid; cABC uuid; cXYZ uuid; cDN uuid; k uuid; inv uuid; p uuid;
  uOwner uuid; uMgr uuid; uAcc uuid; rOwner uuid; rMgr uuid; rAcc uuid; v_code text; v_area numeric;
BEGIN
  INSERT INTO organizations (id, name) VALUES ('00000000-0000-0000-0000-00000000a001', 'Công ty Quản lý BĐS Demo (giả lập)') RETURNING id INTO org;
  PERFORM app.seed_chart_of_accounts(org);
  -- tài khoản thanh toán của công ty cho thuê (quyết định chủ sở hữu 07/12/2026); số TK giả lập, không lưu plaintext
  INSERT INTO ledger_accounts (organization_id, code, name, account_type) VALUES (org, '11211', 'TGNH – TK thanh toán Công ty cho thuê', 'ASSET');
  INSERT INTO bank_accounts (organization_id, bank_name, account_holder, ledger_account_id)
  SELECT org, 'Ngân hàng giả lập', 'Công ty Quản lý BĐS Demo (giả lập)', id FROM ledger_accounts WHERE organization_id = org AND code = '11211';
  INSERT INTO accounting_periods (organization_id, start_date, end_date)
  SELECT org, m::date, (m + interval '1 month - 1 day')::date FROM generate_series('2026-09-01'::date, '2028-12-01'::date, interval '1 month') m;

  -- người dùng demo (auth_subject giả lập; khi dùng Supabase thay bằng auth.users.id thật)
  INSERT INTO users (auth_subject, email, display_name) VALUES
    ('11111111-1111-1111-1111-111111111111', 'owner@demo.local', 'Chủ sở hữu (demo)') RETURNING id INTO uOwner;
  INSERT INTO users (auth_subject, email, display_name) VALUES
    ('22222222-2222-2222-2222-222222222222', 'manager@demo.local', 'Quản lý tòa HN001 (demo)') RETURNING id INTO uMgr;
  INSERT INTO users (auth_subject, email, display_name) VALUES
    ('33333333-3333-3333-3333-333333333333', 'accountant@demo.local', 'Kế toán (demo)') RETURNING id INTO uAcc;
  INSERT INTO organization_memberships (organization_id, user_id) VALUES (org, uOwner), (org, uMgr), (org, uAcc);
  INSERT INTO roles (organization_id, code, name) VALUES (org, 'OWNER', 'Chủ sở hữu') RETURNING id INTO rOwner;
  INSERT INTO roles (organization_id, code, name) VALUES (org, 'MANAGER', 'Quản lý tòa') RETURNING id INTO rMgr;
  INSERT INTO roles (organization_id, code, name) VALUES (org, 'ACCOUNTANT', 'Kế toán') RETURNING id INTO rAcc;
  INSERT INTO role_permissions (organization_id, role_id, permission_id) SELECT org, rOwner, id FROM permissions;
  INSERT INTO role_permissions (organization_id, role_id, permission_id) SELECT org, rMgr, id FROM permissions
   WHERE code IN ('property.manage','lease.read','lease.manage','finance.read');
  INSERT INTO role_permissions (organization_id, role_id, permission_id) SELECT org, rAcc, id FROM permissions
   WHERE code IN ('property.all','lease.read','finance.read','finance.post');
  INSERT INTO user_roles (organization_id, user_id, role_id) VALUES (org, uOwner, rOwner), (org, uMgr, rMgr), (org, uAcc, rAcc);

  INSERT INTO properties (organization_id, code, name, address, city) VALUES
    (org, 'HN001', '27–29 Lãng Yên (giả lập)', '27–29 Lãng Yên', 'Hà Nội') RETURNING id INTO hn;
  INSERT INTO properties (organization_id, code, name, address, city, type) VALUES
    (org, 'DN001', 'Hoàng Văn Thụ (giả lập)', 'Hoàng Văn Thụ', 'Đà Nẵng', 'BUILDING') RETURNING id INTO dn;
  INSERT INTO user_scopes (organization_id, user_id, property_id) VALUES (org, uMgr, hn);

  INSERT INTO floors (organization_id, property_id, code, name, level) VALUES (org, hn, 'T1', 'Tầng 1 – mặt bằng', 1) RETURNING id INTO f1;
  INSERT INTO floors (organization_id, property_id, code, name, level) VALUES (org, hn, 'T2', 'Tầng 2 – văn phòng', 2) RETURNING id INTO f2;
  INSERT INTO units (organization_id, property_id, floor_id, code, name, type, rentable_area, asking_rent, physical_leaf)
  VALUES (org, hn, f2, 'T2-FULL', 'Nguyên tầng 2', 'FLOOR', 145, 32000000, false) RETURNING id INTO t2;
  INSERT INTO units (organization_id, property_id, floor_id, code, name, type, rentable_area, asking_rent)
  VALUES (org, hn, f1, '101', 'Mặt bằng 101', 'RETAIL', 80, 20000000) RETURNING id INTO v;
  u := u || jsonb_build_object('101', v);
  FOR v_code, v_area IN SELECT * FROM (VALUES ('201',20),('202',25),('203',25),('204',30),('205',20),('206',25)) x LOOP
    INSERT INTO units (organization_id, property_id, floor_id, parent_unit_id, code, name, type, rentable_area, asking_rent,
                       operational_status)
    VALUES (org, hn, f2, t2, v_code, 'Phòng ' || v_code, 'OFFICE', v_area, 6000000,
            CASE WHEN v_code = '205' THEN 'MAINTENANCE' ELSE 'AVAILABLE' END) RETURNING id INTO v;
    u := u || jsonb_build_object(v_code, v);
  END LOOP;
  INSERT INTO units (organization_id, property_id, code, name, type, rentable_area, asking_rent)
  VALUES (org, dn, 'DN-ALL', 'Nguyên tòa DN001', 'WHOLE_BUILDING', 900, 100000000) RETURNING id INTO v;
  u := u || jsonb_build_object('DN-ALL', v);

  tA   := lease_create_tenant(org, '{"code":"CTA","name":"Công ty A (giả lập)","type":"COMPANY","tax_code":"0100000001","display_color":"#2563EB"}');
  tABC := lease_create_tenant(org, '{"code":"ABC","name":"Công ty ABC (giả lập)","type":"COMPANY","tax_code":"0100000002","display_color":"#059669"}');
  tXYZ := lease_create_tenant(org, '{"code":"XYZ","name":"Công ty XYZ (giả lập)","type":"COMPANY","tax_code":"0100000003","display_color":"#D97706"}');
  tC   := lease_create_tenant(org, '{"code":"KC","name":"Khách C (giả lập)","type":"INDIVIDUAL","display_color":"#9333EA"}');

  -- Công ty A: 201, 5,5 triệu, trả 3 tháng/lần, cọc 11 triệu
  cA := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-001','property_id',hn,'tenant_id',tA,
          'start_date','2026-11-01','end_date','2027-10-31','payment_cycle',3,'due_day',5,'deposit_required',11000000,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'201','rent',5500000)),
          'other_charges', jsonb_build_array(jsonb_build_object('charge_type','SERVICE','amount',500000))));
  PERFORM lease_contract_transition(cA,'submit'); PERFORM lease_contract_transition(cA,'approve');
  PERFORM lease_contract_transition(cA,'sign', NULL, '{"signed_at":"2026-10-25T09:00:00+07"}');
  PERFORM fin_deposit_transaction(cA, '{"type":"RECEIVE","amount":11000000,"date":"2026-10-25","idempotency_key":"seed-dep-a"}');
  PERFORM lease_contract_transition(cA,'activate');
  PERFORM fin_generate_receivables(cA, '2026-11-01', true, '2026-11-01');
  SELECT id INTO inv FROM receivables WHERE contract_id = cA;
  p := fin_record_payment(org, jsonb_build_object('tenant_id',tA,'amount',10000000,'payment_date','2026-11-05',
         'method','BANK_TRANSFER','transaction_ref','VCB-DEMO-0001','idempotency_key','seed-pay-a'));
  PERFORM fin_verify_payment(p);
  PERFORM fin_allocate_payment(p, jsonb_build_array(jsonb_build_object('receivable_id',inv,'amount',10000000)), 'seed-alloc-a');

  -- Phụ lục: thuê thêm 202 từ 16/12/2026, giá trọn gói 10 triệu (đã ký, chưa áp dụng → xem trước chênh lệch)
  k := lease_change_create(cA, 'EXPAND', '2026-12-16', (app.latest_signed_version(cA)).id, 'seed-case-a-expand',
         jsonb_build_object('pricing_method','PACKAGE','total_monthly_rent',10000000,'reason','Mở rộng thêm phòng 202 (giả lập)',
           'units', jsonb_build_array(jsonb_build_object('unit_id',u->>'201'), jsonb_build_object('unit_id',u->>'202'))));
  PERFORM lease_change_transition(k,'submit'); PERFORM lease_change_transition(k,'approve');
  PERFORM lease_change_transition(k,'sign', NULL, '{"signed_at":"2026-12-05T10:00:00+07"}');

  -- Công ty ABC: mặt bằng 101
  cABC := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-002','property_id',hn,'tenant_id',tABC,
          'start_date','2026-09-01','end_date','2027-08-31','payment_cycle',1,'due_day',5,'deposit_required',40000000,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'101','rent',20000000))));
  PERFORM lease_contract_transition(cABC,'submit'); PERFORM lease_contract_transition(cABC,'approve');
  PERFORM lease_contract_transition(cABC,'sign', NULL, '{"signed_at":"2026-08-25T09:00:00+07"}');
  PERFORM lease_contract_transition(cABC,'activate', NULL, '{"deposit_exception_approved":true}');
  PERFORM fin_generate_receivables(cABC, '2026-11-01', true, '2026-11-01');

  -- Công ty XYZ: 203 + 204 giá riêng
  cXYZ := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-003','property_id',hn,'tenant_id',tXYZ,
          'start_date','2026-10-01','end_date','2027-09-30','payment_cycle',1,'due_day',10,'deposit_required',0,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'203','rent',6000000),
                                                                jsonb_build_object('unit_id',u->>'204','rent',7000000))));
  PERFORM lease_contract_transition(cXYZ,'submit'); PERFORM lease_contract_transition(cXYZ,'approve');
  PERFORM lease_contract_transition(cXYZ,'sign'); PERFORM lease_contract_transition(cXYZ,'activate');
  PERFORM fin_generate_receivables(cXYZ, '2026-11-01', true, '2026-11-01');

  -- DN001 nguyên tòa cho Công ty ABC (hợp đồng riêng, cùng khách thuê)
  cDN := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-004','property_id',dn,'tenant_id',tABC,
          'start_date','2026-07-01','end_date','2029-06-30','payment_cycle',3,'due_day',5,'deposit_required',0,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'DN-ALL','rent',100000000))));
  PERFORM lease_contract_transition(cDN,'submit'); PERFORM lease_contract_transition(cDN,'approve');
  PERFORM lease_contract_transition(cDN,'sign'); PERFORM lease_contract_transition(cDN,'activate');

  -- Khách C giữ chỗ phòng 206 từ 01/01/2027
  PERFORM lease_reserve(org, jsonb_build_object('unit_id',u->>'206','tenant_id',tC,'start_date','2027-01-01',
          'end_date','2027-12-31','expires_at','2027-01-15T00:00:00+07','idempotency_key','seed-res-c'));
END $$;
COMMIT;

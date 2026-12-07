// DL01–DL20 (BUSINESS_RULES.md, revision 1.0.1) + kiểm thử nền sổ/khóa — chạy trên PostgreSQL thật.
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { pool, q, one, val, expectError, makeOrg, contractA, change, apply, generate, pay, obligations,
         trialBalanced, accountBalance, depositTx, latestVersion, asUser } from './helpers.mjs';

after(() => pool.end());

const two = (o) => [{ unit_id: o.units['201'], rent: 5500000 }, { unit_id: o.units['202'], rent: 6000000 }];
const occ = async (o, d) => Object.fromEntries((await q(`SELECT unit_code, state, tenant_name, contract_no FROM lease_occupancy($1,$2)`, [o.prop, d])).map(r => [r.unit_code, r]));

test('DL01 thêm 202 giá riêng → 1 tenant, 1 HĐ, 2 phòng, 11,5 triệu', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  await change(c, 'EXPAND', '2026-12-01', { pricing_method: 'PER_UNIT', units: two(o) });
  const k = await val(`SELECT dashboard_kpis($1,'2026-12-15')`, [o.org]);
  assert.equal(k.tenants, 1); assert.equal(k.contracts, 1); assert.equal(k.leased_units, 2);
  assert.equal(Number(k.leased_area), 45); assert.equal(Number(k.monthly_rent_contracted), 11500000);
});

test('DL02 giá gói 10 triệu → không cộng giá phòng lần nữa', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { units: two(o) });
  await change(c, 'REPRICE', '2027-01-01', { pricing_method: 'PACKAGE', total_monthly_rent: 10000000 });
  assert.deepEqual((await obligations(c, '2027-01-01', '2027-03-01')).map(r => r.amt), [10000000, 10000000]);
  const k = await val(`SELECT dashboard_kpis($1,'2027-01-15')`, [o.org]);
  assert.equal(Number(k.monthly_rent_contracted), 10000000);
  const map = await occ(o, '2027-01-15');
  assert.equal(map['201'].state, 'OCCUPIED'); assert.equal(map['202'].contract_no, map['201'].contract_no);
});

test('DL03 HĐ riêng cho 202 → 1 tenant, 2 HĐ, 2 phòng; công nợ riêng và tổng hợp', async () => {
  const o = await makeOrg();
  const c1 = await contractA(o);
  const c2 = await contractA(o, { units: [{ unit_id: o.units['202'], rent: 6000000 }], deposit: 0 });
  await generate(c1, '2026-11-01'); await generate(c2, '2026-11-01');
  const k = await val(`SELECT dashboard_kpis($1,'2026-11-15')`, [o.org]);
  assert.equal(k.tenants, 1); assert.equal(k.contracts, 2); assert.equal(k.leased_units, 2);
  const per = await q(`SELECT contract_id, sum(outstanding) s FROM v_receivable_balances WHERE tenant_id=$1 GROUP BY 1`, [o.tA]);
  assert.equal(per.length, 2);
  assert.equal(await val(`SELECT sum(outstanding) FROM v_receivable_balances WHERE tenant_id=$1`, [o.tA]), 11500000);
});

test('DL04 ngày 16 tháng 30 ngày 5,5 → 10 triệu = 7,75 triệu; đã phát hành 5,5 → delta +2,25', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  await generate(c, '2026-11-01');
  const k = await change(c, 'REPRICE', '2026-11-16', { pricing_method: 'PACKAGE', total_monthly_rent: 10000000 });
  assert.equal((await obligations(c, '2026-11-01', '2026-12-01'))[0].amt, 7750000);
  const r = await apply(k, '2026-11-20', '2026-11-20');
  assert.equal(Number(r.net_delta), 2250000);
});

test('DL05 đã thu trước 3 tháng, đổi giá → delta từng kỳ, giữ giao dịch gốc', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { cycle: 3 });
  await generate(c, '2026-11-01');
  const inv = await val(`SELECT id FROM receivables WHERE contract_id=$1`, [c]);
  const p = await pay(o, 16500000, 'DL05-REF');
  await q(`SELECT fin_allocate_payment($1,$2,'dl05')`, [p, JSON.stringify([{ receivable_id: inv, amount: 16500000 }])]);
  const evBefore = await val(`SELECT count(*)::int FROM financial_events WHERE organization_id=$1 AND source_type IN ('PAYMENT','PAYMENT_ALLOCATION')`, [o.org]);
  const k = await change(c, 'REPRICE', '2026-12-01', { pricing_method: 'PER_UNIT', unit_rents: { [o.units['201']]: 6500000 } });
  const r = await apply(k);
  const items = await q(`SELECT to_char(service_from,'YYYY-MM') m, amount FROM receivable_items WHERE receivable_id=$1 ORDER BY 1`, [r.adjustment_receivable_id]);
  assert.deepEqual(items, [{ m: '2026-12', amount: 1000000 }, { m: '2027-01', amount: 1000000 }]);
  assert.equal(await val(`SELECT count(*)::int FROM financial_events WHERE organization_id=$1 AND source_type IN ('PAYMENT','PAYMENT_ALLOCATION')`, [o.org]), evBefore);
  assert.equal(await val(`SELECT amount FROM payments WHERE id=$1`, [p]), 16500000);
});

test('DL06 giảm giá đã trả đủ → credit đúng, thành dư trả trước, không sửa payment', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { cycle: 3 });
  await generate(c, '2026-11-01');
  const inv = await val(`SELECT id FROM receivables WHERE contract_id=$1`, [c]);
  const p = await pay(o, 16500000, 'DL06-REF');
  await q(`SELECT fin_allocate_payment($1,$2,'dl06')`, [p, JSON.stringify([{ receivable_id: inv, amount: 16500000 }])]);
  const k = await change(c, 'REPRICE', '2026-12-01', { pricing_method: 'PER_UNIT', unit_rents: { [o.units['201']]: 4500000 } });
  const r = await apply(k);
  assert.equal(Number(r.credit_total), -2000000);
  assert.equal(r.adjustment_receivable_id, null);
  const cn = await q(`SELECT amount, original_item_id IS NOT NULL has_orig FROM receivable_items WHERE receivable_id=$1`, [r.credit_note_id]);
  assert.equal(cn.length, 2); assert.ok(cn.every(x => x.amount === -1000000 && x.has_orig));
  assert.equal(await val(`SELECT amount FROM payments WHERE id=$1`, [p]), 16500000, 'payment không bị sửa');
  assert.equal(await val(`SELECT unallocated FROM v_payment_balances WHERE payment_id=$1`, [p]), 2000000, 'dư trả trước 2 triệu');
  const b = await one(`SELECT total_effective, allocated, outstanding FROM v_receivable_balances WHERE receivable_id=$1`, [inv]);
  assert.deepEqual(b, { total_effective: 14500000, allocated: 14500000, outstanding: 0 });
  assert.equal(await accountBalance(o.org, '3388'), -2000000, 'TK 3388 dư Có 2 triệu (khách trả trước)');
  assert.equal(await accountBalance(o.org, '131'), 0);
  await trialBalanced(o.org);
});

test('DL07 cọc giữ 11 triệu, tăng yêu cầu 20 triệu → cần thêm 9; thực giữ 11 đến khi nhận', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  const k = await change(c, 'DEPOSIT_CHANGE', '2026-12-01', { deposit_required: 20000000 });
  const pv = await val(`SELECT lease_change_preview($1)`, [k]);
  assert.equal(Number(pv.deposit.shortfall_new), 9000000);
  await apply(k);
  let d = await one(`SELECT required_amount, held, shortfall FROM v_deposit_balances WHERE contract_id=$1`, [c]);
  assert.deepEqual(d, { required_amount: 20000000, held: 11000000, shortfall: 9000000 });
  await depositTx(c, { type: 'RECEIVE', amount: 9000000, date: '2026-12-03' });
  d = await one(`SELECT held, shortfall FROM v_deposit_balances WHERE contract_id=$1`, [c]);
  assert.deepEqual(d, { held: 20000000, shortfall: 0 });
  assert.equal(await accountBalance(o.org, '5113'), 0, 'cọc không vào doanh thu');
  assert.equal(await accountBalance(o.org, '344'), -20000000);
});

test('DL08 trả một phòng → HĐ còn hiệu lực với phòng còn lại, giá theo phụ lục', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { pricing: 'PACKAGE', total: 10000000, units: [{ unit_id: o.units['201'] }, { unit_id: o.units['202'] }] });
  await change(c, 'SHRINK', '2027-02-01', { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['202'], rent: 6200000 }] });
  const m = await occ(o, '2027-02-01');
  assert.equal(m['201'].state, 'VACANT'); assert.equal(m['202'].state, 'OCCUPIED');
  assert.deepEqual((await obligations(c, '2027-01-01', '2027-03-01')).map(r => r.amt), [10000000, 6200000]);
});

test('DL09 chuyển phòng ngày X: phòng cũ kết thúc trước X, phòng mới bắt đầu X', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  await change(c, 'MOVE', '2027-01-10', { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['203'], rent: 6000000 }] });
  const blocks = await q(`SELECT u.code, ob.starts_on::text s, ob.ends_before::text e FROM occupancy_blocks ob JOIN units u ON u.id=ob.unit_id
                           WHERE ob.organization_id=$1 AND ob.status='COMMITTED' ORDER BY s`, [o.org]);
  assert.deepEqual(blocks, [{ code: '201', s: '2026-11-01', e: '2027-01-10' }, { code: '203', s: '2027-01-10', e: '2027-11-01' }]);
  const jan = (await obligations(c, '2027-01-01', '2027-02-01'))[0].amt;
  assert.equal(jan, Math.round(5500000 * 9 / 31) + Math.round(6000000 * 22 / 31));
});

test('DL10 hai người cùng chọn phòng trống → chỉ một thành công (đồng thời thật)', async () => {
  const o = await makeOrg();
  const attempt = async (tenant, key) => {
    const cl = await pool.connect();
    try {
      await cl.query('BEGIN');
      await cl.query(`SELECT lease_reserve($1,$2)`, [o.org, { unit_id: o.units['204'], tenant_id: tenant, start_date: '2027-01-01', end_date: '2027-12-31', expires_at: '2027-12-31T00:00:00Z', idempotency_key: key }]);
      await new Promise(r => setTimeout(r, 150));      // giữ transaction mở để chồng thời gian
      await cl.query('COMMIT');
      return 'ok';
    } catch (e) { await cl.query('ROLLBACK'); return e.code; } finally { cl.release(); }
  };
  const res = await Promise.all([attempt(o.tA, 'r-a'), attempt(o.tB, 'r-b')]);
  assert.deepEqual(res.sort(), ['PM409', 'ok']);
  assert.equal(await val(`SELECT count(*)::int FROM reservations WHERE organization_id=$1`, [o.org]), 1, 'bên thua rollback');
  // Ký 2 HĐ cùng phòng 205 đồng thời
  const mk = async (tenant) => {
    const id = await val(`SELECT lease_create_contract($1,$2)`, [o.org, { contract_no: `HD-${randomUUID().slice(0, 6)}`, property_id: o.prop, tenant_id: tenant, start_date: '2027-03-01', end_date: '2028-02-29', payment_cycle: 1, due_day: 5, pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['205'], rent: 7000000 }] }]);
    await q(`SELECT lease_contract_transition($1,'submit')`, [id]); await q(`SELECT lease_contract_transition($1,'approve')`, [id]);
    return id;
  };
  const [x, y] = [await mk(o.tA), await mk(o.tB)];
  const sign = async (id) => q(`SELECT lease_contract_transition($1,'sign')`, [id]).then(() => 'ok', e => e.code);
  const r2 = await Promise.all([sign(x), sign(y)]);
  assert.deepEqual(r2.sort(), ['PM409', 'ok']);
  assert.equal(await val(`SELECT count(*)::int FROM contracts WHERE id IN ($1,$2) AND status='SIGNED'`, [x, y]), 1);
});

test('DL11 thuê nguyên tầng (cha) → không chồng lấn leaf, kể cả giữ chỗ tương lai', async () => {
  const o = await makeOrg();
  await val(`SELECT lease_reserve($1,$2)`, [o.org, { unit_id: o.units['203'], tenant_id: o.tA, start_date: '2027-06-01', end_date: '2027-08-31', expires_at: '2027-12-31T00:00:00Z', idempotency_key: 'res-203' }]);
  const id = await val(`SELECT lease_create_contract($1,$2)`, [o.org, { contract_no: 'HD-FLOOR', property_id: o.prop, tenant_id: o.tB, start_date: '2027-01-01', end_date: '2027-12-31', payment_cycle: 1, due_day: 5, pricing_method: 'PACKAGE', total_monthly_rent: 30000000, units: [{ unit_id: o.parent }] }]);
  await q(`SELECT lease_contract_transition($1,'submit')`, [id]); await q(`SELECT lease_contract_transition($1,'approve')`, [id]);
  await expectError(q(`SELECT lease_contract_transition($1,'sign')`, [id]), 'PM409', 'Phòng 203');
  assert.equal(await val(`SELECT count(*)::int FROM occupancy_blocks WHERE organization_id=$1 AND status='COMMITTED'`, [o.org]), 0, 'rollback toàn bộ');
  await q(`SELECT lease_cancel_reservation((SELECT id FROM reservations WHERE organization_id=$1), 'khách hủy')`, [o.org]);
  await q(`SELECT lease_contract_transition($1,'sign')`, [id]);
  assert.equal(await val(`SELECT count(*)::int FROM occupancy_blocks WHERE organization_id=$1 AND status='COMMITTED'`, [o.org]), 5, '5 leaf');
  await expectError(val(`SELECT lease_reserve($1,$2)`, [o.org, { unit_id: o.units['201'], tenant_id: o.tA, start_date: '2027-03-01', end_date: '2027-03-31', expires_at: '2027-12-31T00:00:00Z', idempotency_key: 'res-201' }]), 'PM409');
  const k = await val(`SELECT dashboard_kpis($1,'2027-02-01')`, [o.org]);
  assert.equal(k.leased_units, 5); assert.equal(Number(k.leased_area), 125, 'không đếm cha + con hai lần');
});

test('DL12 phụ lục chưa ký / hiệu lực tương lai → không ghi doanh thu sớm, as-of đúng', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  const unsigned = await change(c, 'EXPAND', '2027-03-01', { pricing_method: 'PER_UNIT', units: two(o) }, { sign: false });
  assert.equal((await obligations(c, '2027-03-01', '2027-04-01'))[0].amt, 5500000, 'chưa ký → không tính');
  assert.equal((await occ(o, '2027-03-15'))['202'].state, 'VACANT');
  await q(`SELECT lease_change_transition($1,'sign')`, [unsigned]);
  assert.equal((await occ(o, '2026-12-15'))['202'].state, 'COMMITTED_FUTURE');
  assert.equal((await val(`SELECT dashboard_kpis($1,'2026-12-15')`, [o.org])).leased_units, 1, 'chưa tính phòng tương lai');
  assert.equal(Number((await val(`SELECT lease_contract_terms_as_of($1,'2027-02-28')`, [c])).monthly_rent), 5500000);
  assert.equal(Number((await val(`SELECT lease_contract_terms_as_of($1,'2027-03-01')`, [c])).monthly_rent), 11500000);
  await expectError(val(`SELECT lease_change_apply($1,'2026-12-15','2026-12-15')`, [unsigned]), 'PM409', 'Chưa đến ngày');
  await generate(c, '2026-11-01');
  await q(`SELECT fin_recognize_revenue($1,'2026-11-30','2026-11-30')`, [o.org]);
  assert.equal(await accountBalance(o.org, '5113'), -5500000, 'chỉ ghi nhận doanh thu tháng 11');
});

test('DL13 retry sign/apply/generate và stale version → không trùng; stale trả conflict', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { cycle: 1 });
  await generate(c, '2026-12-01'); await generate(c, '2026-12-01');
  assert.equal(await val(`SELECT count(*)::int FROM receivables WHERE contract_id=$1`, [c]), 2);
  const base = await latestVersion(c);
  const payload = { pricing_method: 'PACKAGE', total_monthly_rent: 10000000, units: [{ unit_id: o.units['201'] }, { unit_id: o.units['202'] }] };
  const k1 = await val(`SELECT lease_change_create($1,'EXPAND','2026-11-16',$2,'idem-1',$3)`, [c, base, payload]);
  assert.equal(await val(`SELECT lease_change_create($1,'EXPAND','2026-11-16',$2,'idem-1',$3)`, [c, base, payload]), k1);
  await expectError(val(`SELECT lease_change_create($1,'EXPAND','2026-11-16',$2,'idem-1',$3)`, [c, base, { ...payload, total_monthly_rent: 9000000 }]), 'PM409');
  // case thứ 2 cùng base, ký sau k1 → stale
  const k2 = await val(`SELECT lease_change_create($1,'REPRICE','2026-12-01',$2,'idem-2',$3)`, [c, base, { pricing_method: 'PER_UNIT', unit_rents: { [o.units['201']]: 6000000 } }]);
  for (const k of [k1, k2]) { await q(`SELECT lease_change_transition($1,'submit')`, [k]); await q(`SELECT lease_change_transition($1,'approve')`, [k]); }
  await q(`SELECT lease_change_transition($1,'sign')`, [k1]);
  assert.equal(await val(`SELECT lease_change_transition($1,'sign')`, [k1]), 'SIGNED_SCHEDULED');
  await expectError(q(`SELECT lease_change_transition($1,'sign')`, [k2]), 'PM409', 'thay thế');
  await expectError(val(`SELECT lease_change_create($1,'REPRICE','2027-01-01',$2,'idem-3','{}')`, [c, base]), 'PM409', 'cũ');
  // optimistic version
  await expectError(q(`SELECT lease_change_transition($1,'cancel', 1)`, [k2]), 'PM409');
  const counts = async () => one(`SELECT (SELECT count(*) FROM occupancy_blocks WHERE organization_id=$1)::int b,
     (SELECT count(*) FROM contract_charges WHERE organization_id=$1)::int ch, (SELECT count(*) FROM journal_entries WHERE organization_id=$1)::int j,
     (SELECT count(*) FROM receivables WHERE organization_id=$1)::int r`, [o.org]);
  const r1 = await apply(k1, '2026-12-01');
  const s1 = await counts();
  const r2 = await apply(k1, '2026-12-01');
  assert.equal(r2.idempotent_replay, true);
  assert.equal(r2.adjustment_receivable_id, r1.adjustment_receivable_id);
  assert.deepEqual(await counts(), s1);
  // Nov +2,25 ; Dec +4,5 (Dec đã phát hành 5,5)
  assert.equal(Number(r1.net_delta), 6750000);
  await trialBalanced(o.org);
});

test('DL14 kỳ đã khóa → không sửa sổ cũ; điều chỉnh ghi vào kỳ mở', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  await generate(c, '2026-11-01');
  const nov = await val(`SELECT id FROM accounting_periods WHERE organization_id=$1 AND start_date='2026-11-01'`, [o.org]);
  await q(`SELECT fin_set_period_status($1,'LOCKED')`, [nov]);
  const novLines = await val(`SELECT count(*)::int FROM journal_entries WHERE period_id=$1`, [nov]);
  const k = await change(c, 'REPRICE', '2026-11-16', { pricing_method: 'PACKAGE', total_monthly_rent: 10000000, units: two(o) });
  const fail = await apply(k, '2026-11-25', '2026-12-01');
  assert.equal(fail.status, 'FAILED_RETRYABLE'); assert.equal(fail.sqlstate, 'PM423');
  assert.equal(await val(`SELECT status FROM lease_change_cases WHERE id=$1`, [k]), 'FAILED_RETRYABLE');
  assert.equal(await val(`SELECT count(*)::int FROM receivables WHERE lease_change_case_id=$1`, [k]), 0, 'không ghi một nửa');
  const ok = await apply(k, '2026-12-01', '2026-12-01');
  assert.equal(ok.status, 'APPLIED');
  const e = await one(`SELECT je.entry_date::text d, ri.service_from::text s FROM receivables r JOIN journal_entries je ON je.event_id=r.issue_event_id
                       JOIN receivable_items ri ON ri.receivable_id=r.id WHERE r.id=$1`, [ok.adjustment_receivable_id]);
  assert.deepEqual(e, { d: '2026-12-01', s: '2026-11-16' }, 'ghi kỳ mở, giữ kỳ dịch vụ gốc');
  assert.equal(await val(`SELECT count(*)::int FROM journal_entries WHERE period_id=$1`, [nov]), novLines);
  await expectError(q(`SELECT app.post_event($1,'MANUAL',gen_random_uuid(),'X','x1','2026-11-20',$2)`, [o.org, JSON.stringify([{ account: '131', debit: 1, credit: 0 }, { account: '5113', debit: 0, credit: 1 }])]), 'PM423');
});

test('DL15 phân bổ giá gói 10 triệu theo tỷ lệ → tổng 10 triệu, không thêm phải thu/bút toán', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { pricing: 'PACKAGE', total: 10000000, units: [{ unit_id: o.units['201'] }, { unit_id: o.units['202'] }] });
  await generate(c, '2026-11-01');
  const before = await one(`SELECT (SELECT count(*) FROM receivables WHERE organization_id=$1)::int r, (SELECT count(*) FROM journal_lines WHERE organization_id=$1)::int j`, [o.org]);
  const v = await latestVersion(c);
  const byArea = await q(`SELECT unit_code, allocated_amount FROM report_package_allocation($1,'AREA')`, [v]);
  assert.deepEqual(byArea, [{ unit_code: '201', allocated_amount: 4444444 }, { unit_code: '202', allocated_amount: 5555556 }]);
  const byRatio = await q(`SELECT allocated_amount FROM report_package_allocation($1,'RATIO',$2)`, [v, { [o.units['201']]: 40, [o.units['202']]: 60 }]);
  assert.deepEqual(byRatio.map(r => r.allocated_amount), [4000000, 6000000]);
  const afterC = await one(`SELECT (SELECT count(*) FROM receivables WHERE organization_id=$1)::int r, (SELECT count(*) FROM journal_lines WHERE organization_id=$1)::int j`, [o.org]);
  assert.deepEqual(afterC, before);
  assert.equal(await val(`SELECT total_amount FROM receivables WHERE contract_id=$1`, [c]), 10000000, 'giá gói thu 1 lần');
});

test('DL16 nhân viên ngoài phạm vi / tổ chức khác → RLS và RPC từ chối', async () => {
  const o = await makeOrg(); const o2 = await makeOrg('Tổ chức khác');
  const c = await contractA(o);
  const mkUser = async (org, roleCode, perms, scopes = []) => {
    const sub = randomUUID();
    const u = await val(`INSERT INTO users(auth_subject, display_name) VALUES ($1,$2) RETURNING id`, [sub, `NV ${roleCode}`]);
    await q(`INSERT INTO organization_memberships(organization_id,user_id) VALUES ($1,$2)`, [org, u]);
    const r = await val(`INSERT INTO roles(organization_id,code,name) VALUES ($1,$2,$2) ON CONFLICT (organization_id,code) DO UPDATE SET name=EXCLUDED.name RETURNING id`, [org, roleCode]);
    await q(`INSERT INTO role_permissions(organization_id,role_id,permission_id) SELECT $1,$2,id FROM permissions WHERE code = ANY($3) ON CONFLICT DO NOTHING`, [org, r, perms]);
    await q(`INSERT INTO user_roles(organization_id,user_id,role_id) VALUES ($1,$2,$3)`, [org, u, r]);
    for (const p of scopes) await q(`INSERT INTO user_scopes(organization_id,user_id,property_id) VALUES ($1,$2,$3)`, [org, u, p]);
    return { sub, id: u };
  };
  const mgrOther = await mkUser(o.org, 'MANAGER', ['lease.read', 'lease.manage', 'finance.read'], [o.prop2]);
  const mgrHere = await mkUser(o.org, 'MANAGER2', ['lease.read', 'lease.manage', 'finance.read'], [o.prop]);
  const outsider = await mkUser(o2.org, 'OWNER', ['property.all', 'lease.read', 'lease.manage', 'lease.approve', 'finance.read']);
  await asUser(mgrOther.sub, async (cl) => {
    assert.equal((await cl.query(`SELECT count(*)::int n FROM contracts`)).rows[0].n, 0);
    assert.equal((await cl.query(`SELECT count(*)::int n FROM units WHERE organization_id=$1 AND property_id=$2`, [o.org, o.prop])).rows[0].n, 0);
    await expectError(cl.query(`SELECT lease_change_create($1,'REPRICE','2027-01-01',$2,'x','{}')`, [c, await latestVersion(c)]), 'PM403');
  });
  await asUser(outsider.sub, async (cl) => {
    assert.equal((await cl.query(`SELECT count(*)::int n FROM contracts`)).rows[0].n, 0);
    assert.equal((await cl.query(`SELECT count(*)::int n FROM tenants WHERE organization_id=$1`, [o.org])).rows[0].n, 0, 'không thấy khách tổ chức khác');
    assert.equal((await cl.query(`SELECT count(*)::int n FROM tenants`)).rows[0].n, 2, 'chỉ thấy khách tổ chức mình');
    await expectError(cl.query(`SELECT lease_occupancy($1,'2026-12-01')`, [o.prop]), 'PM403');
    await expectError(cl.query(`SELECT dashboard_kpis($1,'2026-12-01')`, [o.org]), 'PM403');
  });
  await asUser(mgrHere.sub, async (cl) => {
    assert.equal((await cl.query(`SELECT count(*)::int n FROM contracts`)).rows[0].n, 1);
    assert.equal((await cl.query(`SELECT count(*)::int n FROM journal_lines`)).rows[0].n, 0, 'không xem sổ cái');
    await expectError(cl.query(`INSERT INTO occupancy_blocks(organization_id,property_id,unit_id,reservation_id,starts_on,ends_before,status) VALUES ($1,$2,$3,gen_random_uuid(),'2027-01-01','2027-02-01','RESERVED')`, [o.org, o.prop, o.units['204']]), '42501');
  });
  await asUser(mgrHere.sub, async (cl) => {
    await expectError(cl.query(`UPDATE contracts SET monthly_rent=1`), '42501');
  });
  // người lập không tự duyệt
  const approver = await mkUser(o.org, 'APPROVER', ['lease.read', 'lease.manage', 'lease.approve', 'lease.sign'], [o.prop]);
  const cl = await pool.connect();
  try {
    await cl.query(`SELECT set_config('request.jwt.claim.sub',$1,false)`, [approver.sub]);
    await cl.query('SET ROLE authenticated');
    const base = (await cl.query(`SELECT (app.latest_signed_version($1)).id v`, [c]).catch(() => ({ rows: [{}] }))).rows[0].v ?? await latestVersion(c);
    const k = (await cl.query(`SELECT lease_change_create($1,'REPRICE','2027-01-01',$2,'self',$3) id`, [c, base, { pricing_method: 'PER_UNIT', unit_rents: { [o.units['201']]: 6000000 } }])).rows[0].id;
    await cl.query(`SELECT lease_change_transition($1,'submit')`, [k]);
    await expectError(cl.query(`SELECT lease_change_transition($1,'approve')`, [k]), 'PM403', 'không tự duyệt');
    await expectError(cl.query(`SELECT lease_change_apply($1)`, [k]), '42501', 'permission denied');
  } finally { await cl.query('RESET ROLE'); await cl.query(`SELECT set_config('request.jwt.claim.sub','',false)`); cl.release(); }
});

test('DL17 tra cứu trước/sau ngày hiệu lực → giữ lịch sử, đúng số khách distinct', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  await change(c, 'EXPAND', '2027-01-01', { pricing_method: 'PER_UNIT', units: two(o) });
  await change(c, 'MOVE', '2027-04-01', { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['202'], rent: 6000000 }, { unit_id: o.units['204'], rent: 7000000 }] });
  const t = async (d) => val(`SELECT lease_contract_terms_as_of($1,$2)`, [c, d]);
  assert.deepEqual([(await t('2026-12-01')).units.map(u => u.unit), (await t('2027-02-01')).units.map(u => u.unit), (await t('2027-05-01')).units.map(u => u.unit)],
    [['201'], ['201', '202'], ['202', '204']]);
  assert.deepEqual([Number((await t('2026-12-01')).total_area), Number((await t('2027-02-01')).total_area), Number((await t('2027-05-01')).total_area)], [20, 45, 55]);
  const hist = await q(`SELECT version_no, units, effective_date::text, effective_until::text FROM v_contract_history WHERE contract_id=$1 ORDER BY version_no`, [c]);
  assert.equal(hist.length, 3);
  assert.equal(hist[0].effective_until, '2026-12-31');
  for (const d of ['2026-12-01', '2027-02-01', '2027-05-01']) assert.equal((await val(`SELECT dashboard_kpis($1,$2)`, [o.org, d])).tenants, 1);
});

test('DL18 giữ chỗ hết hạn / lỗi khi áp dụng → giải phóng đúng, không mất block đã ký, retry được', async () => {
  const o = await makeOrg();
  const old = await val(`SELECT lease_reserve($1,$2)`, [o.org, { unit_id: o.units['204'], tenant_id: o.tB, start_date: '2027-01-01', end_date: '2027-06-30', expires_at: '2026-01-01T00:00:00Z', idempotency_key: 'expired' }]);
  // đã quá hạn → giữ chỗ mới cùng phòng thành công, giữ chỗ cũ chuyển EXPIRED trong cùng transaction
  const fresh = await val(`SELECT lease_reserve($1,$2)`, [o.org, { unit_id: o.units['204'], tenant_id: o.tA, start_date: '2027-01-01', end_date: '2027-06-30', expires_at: '2030-01-01T00:00:00Z', idempotency_key: 'fresh' }]);
  assert.equal(await val(`SELECT status FROM reservations WHERE id=$1`, [old]), 'EXPIRED');
  // HĐ dùng giữ chỗ đã hết hạn → từ chối, rollback toàn bộ
  const c = await contractA(o);
  await generate(c, '2027-01-01');                       // đã phát hành tới tháng 1/2027 → áp dụng sẽ cần ghi sổ
  const base = await latestVersion(c);
  const k = await val(`SELECT lease_change_create($1,'EXPAND','2027-01-01',$2,'k18',$3)`, [c, base, { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['201'], rent: 5500000 }, { unit_id: o.units['204'], rent: 7000000 }], reservation_ids: [old] }]);
  await q(`SELECT lease_change_transition($1,'submit')`, [k]); await q(`SELECT lease_change_transition($1,'approve')`, [k]);
  await expectError(q(`SELECT lease_change_transition($1,'sign')`, [k]), 'PM409');
  assert.equal(await val(`SELECT status FROM lease_change_cases WHERE id=$1`, [k]), 'APPROVED');
  assert.equal(await val(`SELECT effective_to FROM contract_versions WHERE id=$1`, [base]), null, 'phiên bản cũ không bị cắt');
  // case dùng giữ chỗ hợp lệ
  await q(`SELECT lease_change_transition($1,'cancel')`, [k]);
  const k2 = await val(`SELECT lease_change_create($1,'EXPAND','2027-01-01',$2,'k18b',$3)`, [c, base, { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['201'], rent: 5500000 }, { unit_id: o.units['204'], rent: 7000000 }], reservation_ids: [fresh] }]);
  await q(`SELECT lease_change_transition($1,'submit')`, [k2]); await q(`SELECT lease_change_transition($1,'approve')`, [k2]);
  await q(`SELECT lease_change_transition($1,'sign')`, [k2]);
  assert.equal(await val(`SELECT status FROM reservations WHERE id=$1`, [fresh]), 'CONVERTED');
  // lỗi áp dụng (kỳ chưa mở) → FAILED_RETRYABLE, block đã ký giữ nguyên
  const r = await apply(k2, '2031-01-01', '2027-01-01');
  assert.equal(r.status, 'FAILED_RETRYABLE');
  assert.equal(await val(`SELECT count(*)::int FROM occupancy_blocks ob JOIN contract_units cu ON cu.id=ob.contract_unit_id WHERE cu.contract_version_id=(SELECT version_id FROM lease_change_cases WHERE id=$1) AND ob.status='COMMITTED'`, [k2]), 2);
  assert.equal((await apply(k2, '2027-01-01', '2027-01-01')).status, 'APPLIED');
  // hủy phụ lục đã ký (tương lai) có căn cứ → giải phóng block, khôi phục phạm vi cũ
  const k3 = await change(c, 'SHRINK', '2027-05-01', { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['204'], rent: 7000000 }] });
  assert.equal((await occ(o, '2027-05-02'))['201'].state, 'VACANT');
  await expectError(q(`SELECT lease_change_transition($1,'cancel',NULL,'{"reason":"x"}')`, [k3]), 'PM422');
  await q(`SELECT lease_change_transition($1,'cancel',NULL,$2)`, [k3, { reason: 'Hai bên thỏa thuận hủy', legal_basis: 'Biên bản 01/2027', as_of: '2027-02-01' }]);
  assert.equal((await occ(o, '2027-05-02'))['201'].state, 'OCCUPIED');
});

test('DL19 miễn thuê phòng mới / giá chuyển tiếp cố định → đúng số thỏa thuận, không tự miễn gói', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  await change(c, 'EXPAND', '2026-12-01', { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['201'], rent: 5500000 }, { unit_id: o.units['202'], rent: 6000000, rent_from: '2026-12-16' }] });
  assert.equal((await obligations(c, '2026-12-01', '2027-01-01'))[0].amt, 5500000 + Math.round(6000000 * 16 / 31));
  assert.equal((await obligations(c, '2027-01-01', '2027-02-01'))[0].amt, 11500000);
  const o2 = await makeOrg();
  const c2 = await contractA(o2);
  await change(c2, 'EXPAND', '2026-11-16', { pricing_method: 'PACKAGE', total_monthly_rent: 10000000, proration_method: 'FIXED_AMOUNT',
    units: [{ unit_id: o2.units['201'] }, { unit_id: o2.units['202'] }], transition_overrides: [{ month: '2026-11-01', charge_type: 'RENT', amount: 7000000 }] });
  assert.deepEqual((await obligations(c2, '2026-11-01', '2027-01-01')).map(r => r.amt), [7000000, 10000000]);
  await expectError(change(c2, 'REPRICE', '2027-01-16', { pricing_method: 'PACKAGE', total_monthly_rent: 12000000, proration_method: 'FIXED_AMOUNT' }), 'PM422');
  // NEXT_PERIOD: tháng chuyển tiếp giữ giá cũ
  const o3 = await makeOrg();
  const c3 = await contractA(o3);
  await change(c3, 'REPRICE', '2026-12-10', { pricing_method: 'PER_UNIT', unit_rents: { [o3.units['201']]: 6500000 }, proration_method: 'NEXT_PERIOD' });
  assert.deepEqual((await obligations(c3, '2026-12-01', '2027-02-01')).map(r => r.amt), [5500000, 6500000]);
});

test('DL20 chia/gộp khi còn cam kết tương lai → chặn; giữ lịch sử mã phòng', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { units: [{ unit_id: o.units['203'], rent: 6000000 }] });
  const k = await val(`INSERT INTO unit_change_cases(organization_id,property_id,type,effective_date,status,payload_json) VALUES ($1,$2,'SPLIT','2027-03-01','APPROVED',$3) RETURNING id`,
    [o.org, o.prop, { old_unit_id: o.units['203'], new_units: [{ code: '203A', name: 'Phòng 203A', area: 12 }, { code: '203B', name: 'Phòng 203B', area: 13 }] }]);
  await expectError(q(`SELECT unit_apply_change($1)`, [k]), 'PM409', '203');
  // trả phòng 203 trước ngày chia → chuyển sang 205 từ 01/03/2027
  await change(c, 'MOVE', '2027-03-01', { pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['205'], rent: 6000000 }] });
  const r = await val(`SELECT unit_apply_change($1)`, [k]);
  assert.equal(r.new_units.length, 2);
  const codes = (d) => q(`SELECT unit_code FROM lease_occupancy($1,$2) ORDER BY 1`, [o.prop, d]).then(x => x.map(y => y.unit_code));
  assert.deepEqual(await codes('2027-02-01'), ['201', '202', '203', '204', '205']);
  assert.deepEqual(await codes('2027-03-01'), ['201', '202', '203A', '203B', '204', '205']);
  assert.equal(await val(`SELECT count(*)::int FROM unit_lineage WHERE case_id=$1`, [k]), 2);
  assert.equal(await val(`SELECT count(*)::int FROM contract_units cu JOIN units u ON u.id=cu.unit_id WHERE u.code='203' AND cu.contract_id=$1`, [c]), 1, 'lịch sử HĐ với mã 203 còn nguyên');
});

// ---------------------------------------------------------------- kiểm thử nền sổ / thanh toán
test('DB03/DB04 16,5 triệu nhận 10 triệu → còn 6,5; cọc riêng; retry & phân bổ đồng thời không vượt', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { cycle: 3 });
  await generate(c, '2026-11-01');
  const inv = await val(`SELECT id FROM receivables WHERE contract_id=$1`, [c]);
  const p = await pay(o, 10000000, 'VCB-001');
  await expectError(q(`SELECT fin_record_payment($1,$2)`, [o.org, { tenant_id: o.tA, amount: 5, payment_date: '2026-11-05', transaction_ref: 'VCB-001', idempotency_key: 'other' }]), 'PM409', 'đã được ghi nhận');
  const alloc = (key) => q(`SELECT fin_allocate_payment($1,$2,$3)`, [p, JSON.stringify([{ receivable_id: inv, amount: 10000000 }]), key]).then(() => 'ok', e => e.code);
  const res = await Promise.all([alloc('A1'), alloc('A2')]);
  assert.deepEqual([...res].sort(), ['PM422', 'ok']);
  const winner = res[0] === 'ok' ? 'A1' : 'A2';
  assert.equal(await alloc(winner), 'ok', 'retry cùng key không phân bổ lại');
  assert.equal(await val(`SELECT count(*)::int FROM payment_allocations WHERE payment_id=$1`, [p]), 1);
  assert.equal(await val(`SELECT outstanding FROM v_receivable_balances WHERE receivable_id=$1`, [inv]), 6500000);
  assert.equal(await val(`SELECT held FROM v_deposit_balances WHERE contract_id=$1`, [c]), 11000000);
  await trialBalanced(o.org);
});

test('DB11 sổ: cấm DML trực tiếp, mất cân bằng bị từ chối, bút toán bất biến', async () => {
  const o = await makeOrg();
  await expectError(q(`INSERT INTO financial_events(organization_id,source_type,source_id,event_type,idempotency_key,payload_hash,effective_date) VALUES ($1,'MANUAL',gen_random_uuid(),'X','k','h','2026-12-01')`, [o.org]), 'PM403');
  await expectError(q(`SELECT app.post_event($1,'MANUAL',gen_random_uuid(),'X','unbal','2026-12-01',$2)`, [o.org, JSON.stringify([{ account: '1121', debit: 100, credit: 0 }, { account: '5113', debit: 0, credit: 90 }])]), 'PM422', 'mất cân bằng');
  const c = await contractA(o);
  await expectError(q(`UPDATE journal_lines SET debit=debit+1 WHERE organization_id=$1`, [o.org]), 'PM403');
  await expectError(q(`DELETE FROM journal_entries WHERE organization_id=$1`, [o.org]), 'PM403');
  await expectError(q(`UPDATE contract_versions SET total_monthly_rent=1 WHERE contract_id=$1`, [c]), 'PM403');
  await generate(c, '2026-11-01');
  await expectError(q(`UPDATE receivable_items SET amount=1 WHERE receivable_id IN (SELECT id FROM receivables WHERE contract_id=$1)`, [c]), 'PM403');
});

test('Quy tắc chủ sở hữu: tiền thuê tính từ ngày nhận mặt bằng (kể cả NEXT_PERIOD)', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  // hiệu lực 10/12, phòng 202 bàn giao 16/12; 201 đổi giá từ kỳ sau
  await change(c, 'COMBINED', '2026-12-10', { pricing_method: 'PER_UNIT', proration_method: 'NEXT_PERIOD',
    units: [{ unit_id: o.units['201'], rent: 6500000 }, { unit_id: o.units['202'], rent: 6000000, handover_date: '2026-12-16' }] });
  assert.deepEqual((await obligations(c, '2026-12-01', '2027-02-01')).map(r => r.amt),
    [5500000 + Math.round(6000000 * 16 / 31), 12500000]);
  // Giá gói: ngày hiệu lực phải = ngày nhận mặt bằng; phòng cũ giữ giá cũ đến trước ngày đó
  const o2 = await makeOrg();
  const c2 = await contractA(o2);
  const pl = { pricing_method: 'PACKAGE', total_monthly_rent: 10000000, units: [{ unit_id: o2.units['201'] }, { unit_id: o2.units['202'] }] };
  await change(c2, 'EXPAND', '2026-12-01', { ...pl, handover_date: '2026-12-16' });  // giá gói áp từ ngày bàn giao
  assert.equal((await obligations(c2, '2026-12-01', '2027-01-01'))[0].amt, Math.round(5500000 * 15 / 31) + Math.round(10000000 * 16 / 31));
});

test('Quyết định chủ sở hữu: giá mới từ ngày bàn giao, hạn thanh toán = ngày bàn giao, tiền vào TK công ty', async () => {
  const o = await makeOrg();
  // tài khoản thanh toán của công ty cho thuê
  const la = await val(`INSERT INTO ledger_accounts(organization_id,code,name,account_type) VALUES ($1,'11211','TGNH – TK thanh toán Công ty cho thuê','ASSET') RETURNING id`, [o.org]);
  await q(`INSERT INTO bank_accounts(organization_id,bank_name,account_holder,ledger_account_id) VALUES ($1,'Ngân hàng giả lập','Công ty cho thuê (giả lập)',$2)`, [o.org, la]);
  const c = await contractA(o, { cycle: 1 });
  await generate(c, '2026-12-01');
  // hiệu lực 01/12, phòng 202 bàn giao 16/12; 201 tăng 6,5 triệu nhưng chỉ từ ngày bàn giao
  const k = await change(c, 'EXPAND', '2026-12-01', { pricing_method: 'PER_UNIT',
    units: [{ unit_id: o.units['201'], rent: 6500000 }, { unit_id: o.units['202'], rent: 6000000, handover_date: '2026-12-16' }] });
  const dec = Math.round(5500000 * 15 / 31) + Math.round(6500000 * 16 / 31) + Math.round(6000000 * 16 / 31);
  assert.equal((await obligations(c, '2026-12-01', '2027-01-01'))[0].amt, dec);
  assert.equal((await obligations(c, '2027-01-01', '2027-02-01'))[0].amt, 12500000);
  const r = await apply(k, '2026-12-20', '2026-12-20');
  assert.equal(Number(r.adjustment_total), dec - 5500000);
  assert.equal(await val(`SELECT due_date::text FROM receivables WHERE id=$1`, [r.adjustment_receivable_id]), '2026-12-16', 'hạn = ngày bàn giao');
  // thu tiền & cọc ghi vào TK thanh toán công ty cho thuê
  await pay(o, 1000000, 'BANK-X', '2026-12-20');
  assert.equal(await accountBalance(o.org, '11211'), 11000000 + 1000000);
  assert.equal(await accountBalance(o.org, '1121'), 0);
  await trialBalanced(o.org);
});

test('Quyết định chủ sở hữu: tiền trả dư tự trừ vào phí ngoài tiền thuê, không trừ tiền thuê, không hoàn', async () => {
  const o = await makeOrg();
  const id = await val(`SELECT lease_create_contract($1,$2)`, [o.org, { contract_no: 'HD-SVC', property_id: o.prop, tenant_id: o.tA,
    start_date: '2026-11-01', end_date: '2027-10-31', payment_cycle: 3, due_day: 5, pricing_method: 'PER_UNIT',
    units: [{ unit_id: o.units['201'], rent: 5500000 }], other_charges: [{ charge_type: 'SERVICE', amount: 500000 }] }]);
  for (const a of ['submit', 'approve', 'sign', 'activate']) await q(`SELECT lease_contract_transition($1,$2)`, [id, a]);
  await generate(id, '2026-11-01');
  const inv = await one(`SELECT id, total_amount FROM receivables WHERE contract_id=$1`, [id]);
  assert.equal(inv.total_amount, 18000000);
  const p = await pay(o, 18000000, 'SVC-1');
  await q(`SELECT fin_allocate_payment($1,$2,'svc')`, [p, JSON.stringify([{ receivable_id: inv.id, amount: 18000000 }])]);
  // giảm giá 1 triệu từ 01/12 → dư 2 triệu (tháng 12, tháng 1); phí dịch vụ được giữ ở phiên bản mới
  const k = await change(id, 'REPRICE', '2026-12-01', { pricing_method: 'PER_UNIT', unit_rents: { [o.units['201']]: 4500000 } });
  await apply(k);
  assert.equal(await val(`SELECT count(*)::int FROM contract_charges WHERE contract_version_id=(app.latest_signed_version($1)).id AND charge_type='SERVICE'`, [id]), 1);
  assert.equal(await val(`SELECT unallocated FROM v_payment_balances WHERE payment_id=$1`, [p]), 2000000);
  await generate(id, '2027-02-01', '2027-02-01');      // kỳ 02–04/2027: thuê 13,5 tr + dịch vụ 1,5 tr
  const feb = await one(`SELECT receivable_id, total_effective, allocated, outstanding FROM v_receivable_balances WHERE contract_id=$1 AND period_start='2027-02-01'`, [id]);
  assert.deepEqual([feb.total_effective, feb.allocated, feb.outstanding], [15000000, 1500000, 13500000], 'chỉ trừ 1,5 tr phí dịch vụ');
  assert.equal(await val(`SELECT unallocated FROM v_payment_balances WHERE payment_id=$1`, [p]), 500000, 'phần dư còn lại giữ cho kỳ sau');
  await generate(id, '2027-02-01', '2027-02-01');      // chạy lại không trừ thêm
  assert.equal(await val(`SELECT allocated FROM v_receivable_balances WHERE receivable_id=$1`, [feb.receivable_id]), 1500000);
  await trialBalanced(o.org);
});

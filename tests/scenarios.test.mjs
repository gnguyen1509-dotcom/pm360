// Kịch bản A–E (Nhiệm vụ 4) — Công ty A thuê 201 (20 m², 5,5 triệu); 202 (25 m²).
import { test, after } from 'node:test';
import assert from 'node:assert/strict';
import { pool, q, one, val, makeOrg, contractA, change, apply, generate, pay, obligations, trialBalanced, accountBalance } from './helpers.mjs';

after(() => pool.end());

test('A. Thuê thêm 202 giá 6.000.000 → 2 phòng, 45 m², 11.500.000/tháng', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  const k = await change(c, 'EXPAND', '2026-12-01', {
    pricing_method: 'PER_UNIT',
    units: [{ unit_id: o.units['201'], rent: 5500000 }, { unit_id: o.units['202'], rent: 6000000 }],
    reason: 'Mở rộng thêm phòng 202',
  });
  const t = await val(`SELECT lease_contract_terms_as_of($1,'2026-12-10')`, [c]);
  assert.equal(t.units.length, 2);
  assert.equal(Number(t.total_area), 45);
  assert.equal(Number(t.monthly_rent), 11500000);
  // không tạo lại khách, vẫn 1 hợp đồng
  assert.equal(await val(`SELECT count(*)::int FROM tenants WHERE organization_id=$1 AND name LIKE 'Công ty A%'`, [o.org]), 1);
  assert.equal(await val(`SELECT count(*)::int FROM contracts WHERE organization_id=$1`, [o.org]), 1);
  const ob = await obligations(c, '2026-12-01', '2027-01-01');
  assert.equal(ob[0].amt, 11500000);
  // phòng giữ mã riêng, không gộp vật lý
  assert.equal(await val(`SELECT count(*)::int FROM units WHERE organization_id=$1 AND code IN ('201','202') AND physical_leaf`, [o.org]), 2);
  assert.equal((await apply(k)).status, 'APPLIED');
});

test('B. Giá trọn gói 10.000.000 → tổng đúng 10.000.000, không cộng giá riêng', async () => {
  const o = await makeOrg();
  const c = await contractA(o);
  await change(c, 'EXPAND', '2026-12-01', {
    pricing_method: 'PACKAGE', total_monthly_rent: 10000000,
    units: [{ unit_id: o.units['201'], rent: 5500000 }, { unit_id: o.units['202'], rent: 6000000 }], // giá riêng bị bỏ qua
  });
  const ob = await obligations(c, '2026-12-01', '2027-01-01');
  assert.equal(ob[0].amt, 10000000);
  await generate(c, '2026-12-01');
  const items = await q(`SELECT ri.amount, ri.description FROM receivable_items ri JOIN receivables r ON r.id=ri.receivable_id
                         WHERE r.contract_id=$1 AND r.period_start='2026-12-01'`, [c]);
  assert.equal(items.length, 1, 'giá gói chỉ 1 dòng tiền thuê');
  assert.equal(items[0].amount, 10000000);
  const v = await one(`SELECT pricing_method, total_monthly_rent FROM contract_versions WHERE id=(app.latest_signed_version($1)).id`, [c]);
  assert.equal(v.pricing_method, 'PACKAGE');
  assert.equal(v.total_monthly_rent, 10000000);
  assert.equal(await val(`SELECT count(*)::int FROM contract_charges WHERE contract_version_id=(app.latest_signed_version($1)).id AND charge_type='RENT'`, [c]), 1);
});

test('C. Đổi từ 16/11 (tháng 30 ngày) → 7.750.000; đã phát hành 5.500.000 → chỉ tăng 2.250.000', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { cycle: 1 });
  await generate(c, '2026-11-01');                        // phát hành 5,5 triệu tháng 11
  const inv = await one(`SELECT id, total_amount FROM receivables WHERE contract_id=$1`, [c]);
  assert.equal(inv.total_amount, 5500000);
  const k = await change(c, 'EXPAND', '2026-11-16', {
    pricing_method: 'PACKAGE', total_monthly_rent: 10000000,
    units: [{ unit_id: o.units['201'] }, { unit_id: o.units['202'] }],
  });
  const nov = (await obligations(c, '2026-11-01', '2026-12-01'))[0];
  assert.equal(nov.amt, 7750000, '2.750.000 + 5.000.000');
  const pv = await val(`SELECT lease_change_preview($1)`, [k]);
  assert.equal(Number(pv.total_delta), 2250000);
  const res = await apply(k, '2026-11-16', '2026-11-16');
  assert.equal(res.status, 'APPLIED');
  assert.equal(Number(res.adjustment_total), 2250000);
  const adj = await one(`SELECT kind, total_amount FROM receivables WHERE id=$1`, [res.adjustment_receivable_id]);
  assert.deepEqual(adj, { kind: 'ADJUSTMENT', total_amount: 2250000 });
  // chứng từ gốc giữ nguyên
  assert.equal(await val(`SELECT total_amount FROM receivables WHERE id=$1`, [inv.id]), 5500000);
  assert.equal(await val(`SELECT sum(total_effective) FROM v_receivable_balances WHERE contract_id=$1`, [c]), 7750000);
  await trialBalanced(o.org);
});

test('D. Trả trước 3 tháng → điều chỉnh từng kỳ, không tạo lại khoản đã thanh toán', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { cycle: 3 });
  await generate(c, '2026-11-01');                                 // 11/2026–01/2027 = 16,5 triệu
  const inv = await one(`SELECT id, total_amount FROM receivables WHERE contract_id=$1`, [c]);
  assert.equal(inv.total_amount, 16500000);
  const p = await pay(o, 16500000, `VCB-D-${inv.id.slice(0, 8)}`);
  await q(`SELECT fin_allocate_payment($1,$2,$3)`, [p, JSON.stringify([{ receivable_id: inv.id, amount: 16500000 }]), `alloc-${p}`]);
  const before = await one(`SELECT (SELECT count(*) FROM payments WHERE organization_id=$1)::int pays,
                                   (SELECT count(*) FROM payment_allocations WHERE organization_id=$1)::int allocs`, [o.org]);
  const k = await change(c, 'EXPAND', '2026-11-16', {
    pricing_method: 'PACKAGE', total_monthly_rent: 10000000, units: [{ unit_id: o.units['201'] }, { unit_id: o.units['202'] }],
  });
  const res = await apply(k, '2026-11-16', '2026-11-16');
  const items = await q(`SELECT to_char(service_from,'YYYY-MM') m, amount FROM receivable_items WHERE receivable_id=$1 ORDER BY 1`, [res.adjustment_receivable_id]);
  assert.deepEqual(items, [{ m: '2026-11', amount: 2250000 }, { m: '2026-12', amount: 4500000 }, { m: '2027-01', amount: 4500000 }]);
  assert.equal(Number(res.adjustment_total), 11250000);
  const after = await one(`SELECT (SELECT count(*) FROM payments WHERE organization_id=$1)::int pays,
                                  (SELECT count(*) FROM payment_allocations WHERE organization_id=$1)::int allocs`, [o.org]);
  assert.deepEqual(after, before, 'không tạo/sửa thanh toán hoặc phân bổ');
  const bal = await one(`SELECT outstanding FROM v_receivable_balances WHERE receivable_id=$1`, [inv.id]);
  assert.equal(bal.outstanding, 0, 'khoản gốc vẫn đã thanh toán đủ');
  assert.equal(await val(`SELECT sum(outstanding) FROM v_receivable_balances WHERE contract_id=$1`, [c]), 11250000);
  // kỳ chưa phát hành sinh theo phiên bản mới đúng 1 lần
  await generate(c, '2027-02-01');
  await generate(c, '2027-02-01');
  const feb = await q(`SELECT total_amount FROM receivables WHERE contract_id=$1 AND period_start='2027-02-01'`, [c]);
  assert.equal(feb.length, 1);
  assert.equal(feb[0].total_amount, 30000000);
  await trialBalanced(o.org);
});

test('E. Trả lại một phòng → giải phóng đúng phòng, hợp đồng giữ phòng còn lại', async () => {
  const o = await makeOrg();
  const c = await contractA(o, { units: [{ unit_id: o.units['201'], rent: 5500000 }, { unit_id: o.units['202'], rent: 6000000 }] });
  const k = await change(c, 'SHRINK', '2027-01-01', {
    pricing_method: 'PER_UNIT', units: [{ unit_id: o.units['202'], rent: 6000000 }], reason: 'Trả phòng 201',
  });
  const occ = async (d) => Object.fromEntries((await q(`SELECT unit_code, state FROM lease_occupancy($1,$2)`, [o.prop, d])).map(r => [r.unit_code, r.state]));
  assert.equal((await occ('2026-12-31'))['201'], 'OCCUPIED');
  assert.equal((await occ('2027-01-01'))['201'], 'VACANT');
  assert.equal((await occ('2027-01-01'))['202'], 'OCCUPIED');
  assert.equal(await val(`SELECT status FROM contracts WHERE id=$1`, [c]), 'ACTIVE');
  assert.equal(Number((await val(`SELECT lease_contract_terms_as_of($1,'2027-01-15')`, [c])).monthly_rent), 6000000);
  // phòng 201 cho khách khác giữ chỗ từ 01/01/2027 được
  await val(`SELECT lease_reserve($1,$2)`, [o.org, { unit_id: o.units['201'], tenant_id: o.tB, start_date: '2027-01-01', end_date: '2027-06-30', expires_at: '2027-12-31T00:00:00Z', idempotency_key: `r-${k}` }]);
  await apply(k, '2027-01-01', '2027-01-01');
});

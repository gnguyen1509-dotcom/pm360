// Tiện ích kiểm thử: chạy trên PostgreSQL THẬT (DB cô lập pm360_test). Dữ liệu hoàn toàn giả lập.
import pg from 'pg';
import assert from 'node:assert/strict';

pg.types.setTypeParser(1700, (v) => (v === null ? null : Number(v))); // numeric → number (VND nguyên, an toàn < 2^53)
pg.types.setTypeParser(1082, (v) => v);                                  // date giữ dạng 'YYYY-MM-DD'

export const pool = new pg.Pool({
  host: process.env.PGHOST || '/tmp', port: +(process.env.PGPORT || 5432),
  user: process.env.PGUSER || 'postgres', database: process.env.PM360_DB || 'pm360_test', max: 10,
});

export async function q(sql, params = [], client = pool) {
  const r = await client.query(sql, params);
  return r.rows;
}
export async function one(sql, params = [], client = pool) {
  const rows = await q(sql, params, client);
  return rows[0];
}
export async function val(sql, params = [], client = pool) {
  const row = await one(sql, params, client);
  return row ? Object.values(row)[0] : undefined;
}

export async function expectError(promise, code, msgPart) {
  try {
    await promise;
  } catch (e) {
    if (code) assert.equal(e.code, code, `mã lỗi mong đợi ${code}, nhận ${e.code}: ${e.message}`);
    if (msgPart) assert.match(e.message, new RegExp(msgPart));
    return e;
  }
  assert.fail(`mong đợi lỗi ${code ?? ''} nhưng thành công`);
}

let seq = 0;
const uid = () => `${Date.now().toString(36)}${(seq++).toString(36)}`;

/** Tạo 1 tổ chức giả lập độc lập: tòa nhà, tầng 2 (phòng cha T2 + leaf 201–205), khách A và B, kỳ kế toán. */
export async function makeOrg(name = 'Tổ chức thử nghiệm') {
  const s = uid();
  const org = await val(`INSERT INTO organizations(name) VALUES ($1) RETURNING id`, [`${name} ${s}`]);
  await q(`SELECT app.seed_chart_of_accounts($1)`, [org]);
  await q(`INSERT INTO accounting_periods(organization_id, start_date, end_date)
           SELECT $1, m::date, (m + interval '1 month - 1 day')::date
             FROM generate_series('2026-09-01'::date, '2028-12-01'::date, interval '1 month') m`, [org]);
  const prop = await val(`INSERT INTO properties(organization_id, code, name, city) VALUES ($1,'HN001','Tòa nhà Thử nghiệm','Hà Nội') RETURNING id`, [org]);
  const prop2 = await val(`INSERT INTO properties(organization_id, code, name, city) VALUES ($1,'DN001','Tòa nhà Thử nghiệm 2','Đà Nẵng') RETURNING id`, [org]);
  const floor2 = await val(`INSERT INTO floors(organization_id, property_id, code, name, level) VALUES ($1,$2,'T2','Tầng 2',2) RETURNING id`, [org, prop]);
  const parent = await val(`INSERT INTO units(organization_id, property_id, floor_id, code, name, type, rentable_area, physical_leaf)
                            VALUES ($1,$2,$3,'T2-FULL','Nguyên tầng 2','FLOOR',125,false) RETURNING id`, [org, prop, floor2]);
  const units = {};
  for (const [code, area] of [['201', 20], ['202', 25], ['203', 25], ['204', 30], ['205', 25]]) {
    units[code] = await val(`INSERT INTO units(organization_id, property_id, floor_id, parent_unit_id, code, name, rentable_area, asking_rent)
                             VALUES ($1,$2,$3,$4,$5,$6,$7,7000000) RETURNING id`, [org, prop, floor2, parent, code, `Phòng ${code}`, area]);
  }
  const tA = await val(`SELECT lease_create_tenant($1, $2)`, [org, { code: 'CTA', name: 'Công ty A (giả lập)', type: 'COMPANY', tax_code: `0100${s}`, display_color: '#2563EB' }]);
  const tB = await val(`SELECT lease_create_tenant($1, $2)`, [org, { code: 'CTB', name: 'Công ty B (giả lập)', type: 'COMPANY', tax_code: `0200${s}`, display_color: '#DC2626' }]);
  return { org, prop, prop2, floor2, parent, units, tA, tB };
}

/** HĐ của Công ty A: phòng 201, 20 m², 5.500.000/tháng, 01/11/2026–31/10/2027, cọc 11 triệu. */
export async function contractA(o, { cycle = 1, units = null, pricing = 'PER_UNIT', total = null, no = null, tenant = null, start = '2026-11-01', end = '2027-10-31', deposit = 11000000 } = {}) {
  const payload = {
    contract_no: no || `HD-A-${uid()}`, property_id: o.prop, tenant_id: tenant || o.tA,
    start_date: start, end_date: end, payment_cycle: cycle, due_day: 5, deposit_required: deposit,
    pricing_method: pricing,
    units: units || [{ unit_id: o.units['201'], rent: 5500000 }],
  };
  if (total !== null) payload.total_monthly_rent = total;
  const id = await val(`SELECT lease_create_contract($1,$2)`, [o.org, payload]);
  await q(`SELECT lease_contract_transition($1,'submit')`, [id]);
  await q(`SELECT lease_contract_transition($1,'approve')`, [id]);
  await q(`SELECT lease_contract_transition($1,'sign', NULL, '{"signed_at":"2026-10-25T10:00:00+07"}')`, [id]);
  if (deposit > 0) await depositTx(id, { type: 'RECEIVE', amount: deposit, date: '2026-10-25' });
  await q(`SELECT lease_contract_transition($1,'activate')`, [id]);
  return id;
}

export async function depositTx(contract, p) {
  return val(`SELECT fin_deposit_transaction($1,$2)`, [contract, { idempotency_key: `dep-${uid()}`, method: 'BANK_TRANSFER', ...p }]);
}

export async function latestVersion(contract) {
  return val(`SELECT (app.latest_signed_version($1)).id`, [contract]);
}

/** Tạo case → gửi duyệt → duyệt → ký. Trả về id case. */
export async function change(contract, type, eff, payload, { sign = true, key = null } = {}) {
  const base = await latestVersion(contract);
  const id = await val(`SELECT lease_change_create($1,$2,$3,$4,$5,$6)`, [contract, type, eff, base, key || `case-${uid()}`, payload]);
  await q(`SELECT lease_change_transition($1,'submit')`, [id]);
  await q(`SELECT lease_change_transition($1,'approve')`, [id]);
  if (sign) await q(`SELECT lease_change_transition($1,'sign')`, [id]);
  return id;
}

export async function apply(caseId, posting = '2026-12-01', asOf = '2026-12-31') {
  return val(`SELECT lease_change_apply($1,$2,$3)`, [caseId, posting, asOf]);
}

export async function generate(contract, through, posting = null) {
  return val(`SELECT fin_generate_receivables($1,$2,true,$3)`, [contract, through, posting || through]);
}

export async function pay(o, amount, ref, date = '2026-11-05', tenant = null) {
  const id = await val(`SELECT fin_record_payment($1,$2)`, [o.org, { tenant_id: tenant || o.tA, amount, payment_date: date, method: 'BANK_TRANSFER', transaction_ref: ref, idempotency_key: `pay-${ref}` }]);
  await q(`SELECT fin_verify_payment($1)`, [id]);
  return id;
}

export async function obligations(contract, from, to) {
  return q(`SELECT month_start::text m, sum(amount)::numeric amt FROM app.contract_obligations($1,$2,$3) GROUP BY 1 ORDER BY 1`, [contract, from, to]);
}

export async function trialBalanced(org) {
  const r = await one(`SELECT coalesce(sum(debit),0) d, coalesce(sum(credit),0) c FROM journal_lines WHERE organization_id=$1`, [org]);
  assert.equal(r.d, r.c, 'Sổ cái phải cân bằng Nợ = Có');
  return r;
}

export async function accountBalance(org, code) {
  return val(`SELECT coalesce(sum(l.debit - l.credit),0) FROM journal_lines l JOIN ledger_accounts a ON a.id=l.account_id
              WHERE l.organization_id=$1 AND a.code=$2`, [org, code]);
}

/** Phiên người dùng (authenticated + JWT sub) trong 1 transaction riêng, rollback sau khi chạy. */
export async function asUser(authSub, fn) {
  const c = await pool.connect();
  try {
    await c.query('BEGIN');
    await c.query(`SELECT set_config('request.jwt.claim.sub', $1, true)`, [authSub]);
    await c.query('SET LOCAL ROLE authenticated');
    // mỗi câu lệnh trong savepoint để kiểm nhiều lỗi liên tiếp trong cùng phiên
    const wrapped = {
      query: async (sql, params) => {
        await c.query('SAVEPOINT s');
        try { const r = await c.query(sql, params); await c.query('RELEASE SAVEPOINT s'); return r; }
        catch (e) { await c.query('ROLLBACK TO SAVEPOINT s'); throw e; }
      },
    };
    return await fn(wrapped);
  } finally {
    await c.query('ROLLBACK').catch(() => {});
    c.release();
  }
}

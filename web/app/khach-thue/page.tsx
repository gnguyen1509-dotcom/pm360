import Link from 'next/link';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub, asOfDate } from '@/lib/demo';
import { vnd, num, dmy, PRICING, tenantColor } from '@/lib/format';

export default async function TenantRooms() {
  const asof = await asOfDate();
  let rows: any[] = [];
  try {
    rows = await withUser(await currentSub(), (q) => q(`
      SELECT t.id tenant_id, t.name tenant_name, t.code tenant_code, t.display_color,
             c.id contract_id, c.contract_no, p.code property_code, cv.version_no, cv.amendment_no, cv.pricing_method,
             cv.total_monthly_rent, u.code unit_code, cu.rented_area,
             (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type='RENT'
                AND $1 >= ch.effective_from AND $1 < coalesce(ch.effective_to,'infinity') LIMIT 1) unit_rent
        FROM tenants t
        JOIN contracts c ON c.tenant_id = t.id
        JOIN properties p ON p.id = c.property_id
        JOIN contract_versions cv ON cv.id = app.version_as_of(c.id, $1)
        JOIN contract_units cu ON cu.contract_version_id = cv.id AND $1 >= cu.start_date AND $1 < cu.ends_before
        JOIN units u ON u.id = cu.unit_id
       ORDER BY t.name, c.contract_no, u.code`, [asof]));
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  const tenants = new Map<string, any>();
  for (const r of rows) {
    const t = tenants.get(r.tenant_id) ?? { ...r, contracts: new Map<string, any>() };
    const c = t.contracts.get(r.contract_id) ?? { ...r, units: [] as any[] };
    c.units.push(r); t.contracts.set(r.contract_id, c); tenants.set(r.tenant_id, t);
  }
  return (
    <>
      <h1>Danh sách phòng theo khách thuê</h1>
      <div className="crumb">Tại ngày {dmy(asof)} · một khách có thể có nhiều hợp đồng; giá trọn gói hiển thị một lần ở cấp hợp đồng</div>
      {[...tenants.values()].map((t) => {
        const color = tenantColor(t.tenant_id, t.display_color);
        const contracts = [...t.contracts.values()];
        const area = contracts.reduce((s, c) => s + c.units.reduce((a: number, u: any) => a + Number(u.rented_area), 0), 0);
        const rent = contracts.reduce((s, c) => s + Number(c.total_monthly_rent), 0);
        return (
          <div className="panel" key={t.tenant_id} style={{ borderLeft: `6px solid ${color}` }}>
            <h2 style={{ marginTop: 0 }}><span className="swatch" style={{ background: color }} />{t.tenant_name} <span className="badge">{t.tenant_code}</span></h2>
            <div className="hint">{contracts.length} hợp đồng · {contracts.reduce((s, c) => s + c.units.length, 0)} phòng · {num(area)} m² · giá thuê hợp đồng {vnd(rent)}/tháng</div>
            <table style={{ marginTop: 10 }}>
              <thead><tr><th>Hợp đồng</th><th>Tài sản</th><th>Phiên bản</th><th>Phòng</th><th className="n">Diện tích</th><th className="n">Giá phòng</th><th className="n">Giá HĐ/tháng</th></tr></thead>
              <tbody>
                {contracts.map((c) => c.units.map((u: any, i: number) => (
                  <tr key={c.contract_id + u.unit_code}>
                    {i === 0 && <td rowSpan={c.units.length}><Link href={`/hop-dong/${c.contract_id}`}>{c.contract_no}</Link></td>}
                    {i === 0 && <td rowSpan={c.units.length}>{c.property_code}</td>}
                    {i === 0 && <td rowSpan={c.units.length}>v{c.version_no}{c.amendment_no ? ` (${c.amendment_no})` : ''}<div className="hint">{PRICING[c.pricing_method]}</div></td>}
                    <td>{u.unit_code}</td>
                    <td className="n">{num(u.rented_area)} m²</td>
                    <td className="n">{c.pricing_method === 'PER_UNIT' ? vnd(u.unit_rent) : <span className="badge">thuộc gói</span>}</td>
                    {i === 0 && <td className="n" rowSpan={c.units.length}><b>{vnd(c.total_monthly_rent)}</b></td>}
                  </tr>
                )))}
              </tbody>
            </table>
          </div>
        );
      })}
      {tenants.size === 0 && <div className="panel">Không có khách đang thuê trong phạm vi quyền tại ngày này.</div>}
    </>
  );
}

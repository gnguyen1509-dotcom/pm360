import Link from 'next/link';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub } from '@/lib/demo';
import { vnd, dmy, CONTRACT_STATUS } from '@/lib/format';

export default async function Contracts() {
  let rows: any[] = [];
  try {
    rows = await withUser(await currentSub(), (q) => q(`
      SELECT c.id, c.contract_no, c.status, c.start_date, c.end_date, c.monthly_rent, t.name tenant, p.code property,
             (SELECT count(*) FROM lease_change_cases k WHERE k.contract_id = c.id AND k.status NOT IN ('APPLIED','CANCELLED','REJECTED'))::int open_cases
        FROM contracts c JOIN tenants t ON t.id = c.tenant_id JOIN properties p ON p.id = c.property_id
       ORDER BY c.contract_no`));
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  return (
    <>
      <h1>Hợp đồng</h1>
      <div className="crumb">Danh sách hợp đồng trong phạm vi quyền</div>
      <div className="panel">
        <table>
          <thead><tr><th>Số HĐ</th><th>Khách thuê</th><th>Tài sản</th><th>Thời hạn</th><th>Trạng thái</th><th className="n">Giá thuê hiện hành</th><th>Phụ lục đang xử lý</th></tr></thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.id}>
                <td><Link href={`/hop-dong/${r.id}`}>{r.contract_no}</Link></td><td>{r.tenant}</td><td>{r.property}</td>
                <td>{dmy(r.start_date)} – {dmy(r.end_date)}</td><td><span className="badge">{CONTRACT_STATUS[r.status]}</span></td>
                <td className="n">{vnd(r.monthly_rent)}</td><td>{r.open_cases > 0 ? <span className="badge warn">{r.open_cases}</span> : '—'}</td>
              </tr>
            ))}
            {rows.length === 0 && <tr><td colSpan={7}>Chưa có hợp đồng.</td></tr>}
          </tbody>
        </table>
      </div>
    </>
  );
}

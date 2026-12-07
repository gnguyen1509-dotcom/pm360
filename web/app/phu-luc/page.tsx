import Link from 'next/link';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub } from '@/lib/demo';
import { dmy, CASE_STATUS, CASE_TYPE } from '@/lib/format';

export default async function Cases() {
  let rows: any[] = [];
  try {
    rows = await withUser(await currentSub(), (q) => q(`
      SELECT k.id, k.type, k.status, k.effective_date, k.reason, c.contract_no, t.name tenant
        FROM lease_change_cases k JOIN contracts c ON c.id=k.contract_id JOIN tenants t ON t.id=c.tenant_id
       ORDER BY CASE k.status WHEN 'PENDING_APPROVAL' THEN 0 WHEN 'APPROVED' THEN 1 WHEN 'SIGNED_SCHEDULED' THEN 2 WHEN 'FAILED_RETRYABLE' THEN 2 ELSE 3 END,
                k.created_at DESC`));
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  return (
    <>
      <h1>Phụ lục & phê duyệt</h1>
      <div className="crumb">Hàng đợi điều chỉnh hợp đồng. Tạo phụ lục mới từ hồ sơ hợp đồng.</div>
      <div className="panel">
        <table>
          <thead><tr><th>Hợp đồng</th><th>Khách thuê</th><th>Loại</th><th>Hiệu lực</th><th>Trạng thái</th><th>Lý do</th><th></th></tr></thead>
          <tbody>
            {rows.map((r) => (
              <tr key={r.id}><td>{r.contract_no}</td><td>{r.tenant}</td><td>{CASE_TYPE[r.type]}</td><td>{dmy(r.effective_date)}</td>
                <td><span className="badge">{CASE_STATUS[r.status]}</span></td><td>{r.reason}</td><td><Link href={`/phu-luc/${r.id}`}>Mở</Link></td></tr>
            ))}
            {rows.length === 0 && <tr><td colSpan={7}>Chưa có phụ lục.</td></tr>}
          </tbody>
        </table>
      </div>
    </>
  );
}

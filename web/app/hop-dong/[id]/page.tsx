import Link from 'next/link';
import { notFound } from 'next/navigation';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub, asOfDate } from '@/lib/demo';
import { vnd, num, dmy, PRICING, CASE_STATUS, CASE_TYPE, CONTRACT_STATUS, tenantColor } from '@/lib/format';
import { generateReceivables } from '../../actions';
import Flash from '@/components/Flash';

type P = { params: Promise<{ id: string }>; searchParams: Promise<Record<string, string | string[] | undefined>> };

export default async function ContractDetail({ params, searchParams }: P) {
  const { id } = await params;
  const sp = await searchParams;
  const asof = await asOfDate();
  let d: any;
  try {
    d = await withUser(await currentSub(), async (q) => {
      const c = (await q(`SELECT c.*, t.name tenant, t.code tenant_code, t.display_color, t.id tid, p.code property, p.name property_name
                           FROM contracts c JOIN tenants t ON t.id=c.tenant_id JOIN properties p ON p.id=c.property_id WHERE c.id=$1`, [id]))[0];
      if (!c) return null;
      return {
        c,
        terms: (await q(`SELECT lease_contract_terms_as_of($1,$2) t`, [id, asof]))[0].t,
        history: await q(`SELECT * FROM v_contract_history WHERE contract_id=$1 ORDER BY version_no`, [id]),
        cases: await q(`SELECT * FROM lease_change_cases WHERE contract_id=$1 ORDER BY created_at DESC`, [id]),
        deposit: (await q(`SELECT * FROM v_deposit_balances WHERE contract_id=$1`, [id]))[0],
        recv: await q(`SELECT * FROM v_receivable_balances WHERE contract_id=$1 ORDER BY period_start, receivable_no`, [id]),
        audit: await q(`SELECT action, entity_type, created_at, reason FROM audit_logs WHERE entity_id=$1 OR entity_id IN
                          (SELECT id FROM lease_change_cases WHERE contract_id=$1) ORDER BY created_at DESC LIMIT 30`, [id]),
      };
    });
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  if (!d) notFound();
  const { c, terms, history, cases, deposit, recv, audit } = d;
  const color = tenantColor(c.tid, c.display_color);
  return (
    <>
      <div className="crumb"><Link href="/hop-dong">Hợp đồng</Link> / {c.contract_no}</div>
      <Flash sp={sp} />
      <h1>Hồ sơ hợp đồng {c.contract_no} <span className="badge">{CONTRACT_STATUS[c.status]}</span></h1>
      <p><span className="swatch" style={{ background: color }} /><b>{c.tenant}</b> ({c.tenant_code}) · {c.property} – {c.property_name} · {dmy(c.start_date)} – {dmy(c.end_date)} · thu {c.payment_cycle} tháng/lần, hạn ngày {c.due_day}</p>
      <div className="actions" style={{ marginBottom: 16 }}>
        {['SIGNED', 'ACTIVE'].includes(c.status) && <Link className="btn" href={`/hop-dong/${id}/dieu-chinh`}>Điều chỉnh phạm vi thuê / giá / thời hạn / cọc</Link>}
        <form action={generateReceivables}><input type="hidden" name="contract_id" value={id} />
          <button className="secondary" type="submit" title="Tác vụ hệ thống, chạy lại không tạo trùng">Sinh khoản thu đến {dmy(asof)}</button></form>
      </div>

      <div className="cols">
        <div className="panel">
          <h2 style={{ marginTop: 0 }}>Điều khoản hiện hành ({dmy(asof)})</h2>
          {terms.in_effect ? (
            <>
              <p>Phiên bản v{terms.version_no}{terms.amendment_no ? ` – ${terms.amendment_no}` : ''} · {PRICING[terms.pricing_method]}</p>
              <table>
                <thead><tr><th>Phòng</th><th className="n">Diện tích</th><th className="n">Giá</th></tr></thead>
                <tbody>
                  {terms.units?.map((u: any) => <tr key={u.unit}><td>{u.unit}</td><td className="n">{num(u.area)} m²</td>
                    <td className="n">{terms.pricing_method === 'PER_UNIT' ? vnd(u.rent) : <span className="badge">thuộc gói</span>}</td></tr>)}
                  <tr><th>Tổng</th><th className="n">{num(terms.total_area)} m²</th><th className="n">{vnd(terms.monthly_rent)}/tháng</th></tr>
                </tbody>
              </table>
            </>
          ) : <p>Không có phiên bản hiệu lực tại ngày này.</p>}
        </div>
        <div className="panel">
          <h2 style={{ marginTop: 0 }}>Tiền đặt cọc (quản lý riêng)</h2>
          {deposit ? (
            <table><tbody>
              <tr><td>Cọc yêu cầu</td><td className="n">{vnd(deposit.required_amount)}</td></tr>
              <tr><td>Cọc thực giữ</td><td className="n">{vnd(deposit.held)}</td></tr>
              <tr><td>Còn thiếu</td><td className="n">{vnd(deposit.shortfall)}</td></tr>
            </tbody></table>
          ) : <p className="hint">Vai trò hiện tại không có quyền xem tài chính.</p>}
          <h2>Công nợ</h2>
          <table>
            <thead><tr><th>Chứng từ</th><th>Kỳ</th><th>Hạn</th><th className="n">Phải thu</th><th className="n">Đã phân bổ</th><th className="n">Còn lại</th></tr></thead>
            <tbody>
              {recv.map((r: any) => (
                <tr key={r.receivable_id}>
                  <td>{r.receivable_no}<div className="hint">{r.kind === 'INVOICE' ? 'Khoản thu kỳ' : r.kind === 'ADJUSTMENT' ? 'Điều chỉnh tăng' : 'Điều chỉnh giảm'}</div></td>
                  <td>{dmy(r.period_start)} – {dmy(r.period_end)}</td><td>{dmy(r.due_date)}</td>
                  <td className="n">{vnd(r.kind === 'CREDIT_NOTE' ? r.total_amount : r.total_effective)}</td>
                  <td className="n">{vnd(r.allocated)}</td><td className="n">{vnd(r.outstanding)}</td>
                </tr>
              ))}
              {recv.length === 0 && <tr><td colSpan={6}>Chưa có khoản thu (hoặc không có quyền xem).</td></tr>}
            </tbody>
          </table>
        </div>
      </div>

      <h2>Phụ lục / điều chỉnh</h2>
      <div className="panel">
        <table>
          <thead><tr><th>Loại</th><th>Ngày hiệu lực</th><th>Trạng thái</th><th>Lý do</th><th></th></tr></thead>
          <tbody>
            {cases.map((k: any) => (
              <tr key={k.id}><td>{CASE_TYPE[k.type]}</td><td>{dmy(k.effective_date)}</td><td><span className="badge">{CASE_STATUS[k.status]}</span></td>
                <td>{k.reason}</td><td><Link href={`/phu-luc/${k.id}`}>Mở</Link></td></tr>
            ))}
            {cases.length === 0 && <tr><td colSpan={5}>Chưa có điều chỉnh.</td></tr>}
          </tbody>
        </table>
      </div>

      <h2>Lịch sử thay đổi hợp đồng</h2>
      <div className="panel">
        <table>
          <thead><tr><th>Phiên bản</th><th>Loại</th><th>Hiệu lực</th><th>Phòng</th><th className="n">Diện tích</th><th>Phương thức giá</th><th className="n">Giá/tháng</th><th className="n">Cọc yêu cầu</th><th>Trạng thái</th></tr></thead>
          <tbody>
            {history.map((h: any) => (
              <tr key={h.version_id}>
                <td>v{h.version_no}{h.amendment_no ? ` (${h.amendment_no})` : ''}</td>
                <td>{h.case_type ? CASE_TYPE[h.case_type] : 'Hợp đồng gốc'}</td>
                <td>{dmy(h.effective_date)} – {dmy(h.effective_until)}</td>
                <td>{h.units}</td><td className="n">{num(h.total_area)} m²</td><td>{PRICING[h.pricing_method]}</td>
                <td className="n">{vnd(h.total_monthly_rent)}</td><td className="n">{vnd(h.deposit_required)}</td>
                <td><span className="badge">{h.status === 'SIGNED' ? 'Đã ký' : h.status === 'CANCELLED' ? 'Đã hủy' : h.status === 'APPROVED' ? 'Đã duyệt' : 'Nháp'}</span></td>
              </tr>
            ))}
          </tbody>
        </table>
        {audit.length > 0 && (
          <>
            <h3>Nhật ký thao tác</h3>
            <table><tbody>
              {audit.map((a: any, i: number) => <tr key={i}><td>{new Date(a.created_at).toLocaleString('vi-VN', { timeZone: 'Asia/Ho_Chi_Minh' })}</td><td>{a.entity_type === 'contract' ? 'Hợp đồng' : 'Phụ lục'}</td><td>{a.action}</td><td>{a.reason}</td></tr>)}
            </tbody></table>
          </>
        )}
      </div>
    </>
  );
}

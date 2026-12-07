import Link from 'next/link';
import { notFound } from 'next/navigation';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub, currentRole, DEMO_USERS } from '@/lib/demo';
import { vnd, num, dmy, monthLabel, PRICING, CASE_STATUS, CASE_TYPE } from '@/lib/format';
import { transitionCase, applyCase } from '../../actions';
import Flash from '@/components/Flash';

type P = { params: Promise<{ id: string }>; searchParams: Promise<Record<string, string | string[] | undefined>> };

/** Màn hình xem trước chênh lệch + tạo/phê duyệt phụ lục (SCR-DL01 bước 3–6). */
export default async function CasePage({ params, searchParams }: P) {
  const { id } = await params;
  const sp = await searchParams;
  const role = await currentRole();
  let d: any;
  try {
    d = await withUser(await currentSub(), async (q) => {
      const k = (await q(`SELECT k.*, c.contract_no, ru.display_name requester, au.display_name approver
                           FROM lease_change_cases k JOIN contracts c ON c.id=k.contract_id
                           LEFT JOIN users ru ON ru.id=k.requested_by LEFT JOIN users au ON au.id=k.approved_by WHERE k.id=$1`, [id]))[0];
      if (!k) return null;
      const pv = (await q(`SELECT lease_change_preview($1) p`, [id]))[0].p;
      const docs = await q(`SELECT receivable_no, kind, total_amount, due_date FROM receivables WHERE lease_change_case_id=$1`, [id]).catch(() => []);
      return { k, pv, docs };
    });
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  if (!d) notFound();
  const { k, pv, docs } = d;
  const Btn = ({ action, label, cls = '', needReason = false, needBasis = false }: { action: string; label: string; cls?: string; needReason?: boolean; needBasis?: boolean }) => (
    <form action={transitionCase} className="actions" style={{ marginTop: 0 }}>
      <input type="hidden" name="case_id" value={id} /><input type="hidden" name="action" value={action} />
      <input type="hidden" name="row_version" value={k.row_version} />
      {needReason && <input name="reason" placeholder="Lý do" required />}
      {needBasis && <input name="legal_basis" placeholder="Căn cứ thỏa thuận hủy" required />}
      <button className={cls} type="submit">{label}</button>
    </form>
  );
  return (
    <>
      <div className="crumb"><Link href="/phu-luc">Phụ lục</Link> / <Link href={`/hop-dong/${k.contract_id}`}>{k.contract_no}</Link> / {CASE_TYPE[k.type]}</div>
      <Flash sp={sp} />
      <h1>{CASE_TYPE[k.type]} – hiệu lực {dmy(k.effective_date)} <span className="badge">{CASE_STATUS[k.status]}</span></h1>
      <p className="hint">Người lập: {k.requester ?? 'hệ thống'} · Người duyệt: {k.approver ?? '—'} · Lý do: {k.reason || '—'} · Vai trò đang dùng: {DEMO_USERS[role].name}</p>
      {k.last_error && <div className="alert loi">Lỗi lần áp dụng trước: {k.last_error}</div>}

      <div className="panel">
        <h2 style={{ marginTop: 0 }}>Thao tác</h2>
        <div className="actions">
          {['DRAFT', 'RETURNED'].includes(k.status) && <Btn action="submit" label="Gửi duyệt" />}
          {k.status === 'PENDING_APPROVAL' && <><Btn action="approve" label="Duyệt" /><Btn action="return" label="Trả lại" cls="secondary" needReason /><Btn action="reject" label="Từ chối" cls="danger" needReason /></>}
          {k.status === 'APPROVED' && <Btn action="sign" label="Xác nhận đã ký và lên lịch áp dụng" />}
          {['SIGNED_SCHEDULED', 'FAILED_RETRYABLE'].includes(k.status) && (
            <form action={applyCase} className="actions" style={{ marginTop: 0 }}>
              <input type="hidden" name="case_id" value={id} />
              <button type="submit" title="Tác vụ hệ thống: phát hành chứng từ chênh lệch theo ngày báo cáo">Áp dụng (tác vụ hệ thống)</button>
            </form>)}
          {['DRAFT', 'PENDING_APPROVAL', 'APPROVED', 'RETURNED'].includes(k.status) && <Btn action="cancel" label="Hủy" cls="secondary" />}
          {k.status === 'SIGNED_SCHEDULED' && <Btn action="cancel" label="Hủy trước hiệu lực" cls="danger" needReason needBasis />}
        </div>
        <p className="hint">Duyệt không đồng nghĩa đã ký. Khi xác nhận ký, hệ thống kiểm tra lại phiên bản và khóa phòng trong 1 giao dịch. Người lập không được tự duyệt.</p>
      </div>

      {pv.availability_conflicts?.length > 0 && (
        <div className="alert loi">Xung đột phòng: {pv.availability_conflicts.map((x: any) => `${x.unit} (${dmy(x.from)}–${dmy(x.to)})`).join(', ')}. Không thể ký cho đến khi xử lý.</div>
      )}

      <h2>Xem trước: so sánh cũ / mới</h2>
      <div className="cols">
        {(['old', 'new'] as const).map((side) => (
          <div className="panel" key={side}>
            <h3 style={{ marginTop: 0 }}>{side === 'old' ? 'Hiện hành' : 'Sau điều chỉnh'} – v{pv[side].version_no}</h3>
            <p>{PRICING[pv[side].pricing_method]} · <b>{vnd(pv[side].monthly_rent)}/tháng</b> · {num(pv[side].total_area)} m² · cọc yêu cầu {vnd(pv[side].deposit_required)}</p>
            <table>
              <thead><tr><th>Phòng</th><th className="n">Diện tích</th><th>Từ – đến</th><th className="n">Giá</th></tr></thead>
              <tbody>{(pv[side].units ?? []).map((u: any) => (
                <tr key={u.unit + u.from}><td>{u.unit}</td><td className="n">{num(u.area)} m²</td><td>{dmy(u.from)} – {dmy(u.to)}</td>
                  <td className="n">{pv[side].pricing_method === 'PER_UNIT' ? vnd(u.rent) : <span className="badge">thuộc gói</span>}</td></tr>
              ))}</tbody>
            </table>
          </div>
        ))}
      </div>

      <h2>Chênh lệch cho các kỳ đã phát hành</h2>
      <div className="panel">
        <table>
          <thead><tr><th>Tháng</th><th>Loại phí</th><th className="n">Nghĩa vụ mới</th><th className="n">Đã phát hành (ròng)</th><th className="n">Chênh lệch</th></tr></thead>
          <tbody>
            {pv.issued_adjustments.map((r: any) => (
              <tr key={r.month + r.charge_type}><td>{monthLabel(r.month)}</td><td>{r.charge_type === 'RENT' ? 'Tiền thuê' : r.charge_type}</td>
                <td className="n">{vnd(r.new_obligation)}</td><td className="n">{vnd(r.issued_net)}</td>
                <td className={`n ${r.delta > 0 ? 'pos' : 'neg'}`}>{r.delta > 0 ? '+' : ''}{vnd(r.delta)}</td></tr>
            ))}
            {pv.issued_adjustments.length === 0 && <tr><td colSpan={5}>Không có kỳ đã phát hành bị ảnh hưởng. Các kỳ sau sẽ sinh theo phiên bản mới đúng một lần.</td></tr>}
            <tr><th colSpan={4}>Tổng chênh lệch (tăng: phát hành bổ sung; giảm: chứng từ giảm, phần đã trả thành tiền trả trước)</th>
              <th className="n">{vnd(pv.total_delta)}</th></tr>
          </tbody>
        </table>
        <p className="hint">Đã phát hành {vnd(pv.paid?.issued_total)} · đã phân bổ {vnd(pv.paid?.allocated)} · còn phải thu {vnd(pv.paid?.outstanding)} · tiền khách trả trước chưa phân bổ {vnd(pv.unallocated_credit)}.
          Chênh lệch tính trên nghĩa vụ đã phát hành, không dựa trên tiền đã trả. Hạn thanh toán chứng từ điều chỉnh = ngày bàn giao.</p>
        {docs.length > 0 && <p>Chứng từ đã phát hành: {docs.map((x: any) => `${x.receivable_no} (${vnd(x.total_amount)}, hạn ${dmy(x.due_date)})`).join('; ')}</p>}
      </div>

      <h2>Dự báo 12 tháng</h2>
      <div className="panel">
        <table>
          <thead><tr><th>Tháng</th><th className="n">Theo điều khoản hiện hành</th><th className="n">Theo phụ lục</th><th className="n">Chênh lệch</th></tr></thead>
          <tbody>{(pv.schedule ?? []).map((r: any) => (
            <tr key={r.month}><td>{monthLabel(r.month)}</td><td className="n">{vnd(r.old)}</td><td className="n">{vnd(r.new)}</td>
              <td className={`n ${r.difference > 0 ? 'pos' : r.difference < 0 ? 'neg' : ''}`}>{vnd(r.difference)}</td></tr>
          ))}</tbody>
        </table>
        <p className="hint">Sau khi ký, cột "hiện hành" không còn ý nghĩa so sánh (phụ lục đã là điều khoản chính thức).</p>
      </div>

      <h2>Tiền đặt cọc</h2>
      <div className="panel">
        Yêu cầu cũ {vnd(pv.deposit?.required_old)} → mới {vnd(pv.deposit?.required_new)} · thực giữ {vnd(pv.deposit?.held)} ·
        cần thu thêm {vnd(pv.deposit?.shortfall_new)}
      </div>
    </>
  );
}

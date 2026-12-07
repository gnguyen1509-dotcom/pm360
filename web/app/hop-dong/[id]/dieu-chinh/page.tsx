import Link from 'next/link';
import { notFound } from 'next/navigation';
import { randomUUID } from 'node:crypto';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub, asOfDate } from '@/lib/demo';
import { vnd, num, dmy, PRICING, CASE_TYPE } from '@/lib/format';
import { createLeaseChange } from '../../../actions';
import Flash from '@/components/Flash';

type P = { params: Promise<{ id: string }>; searchParams: Promise<Record<string, string | string[] | undefined>> };

/** SCR-DL01: Mở rộng / Thu hẹp / Chuyển phòng / Đổi giá / Gia hạn / Đổi cọc; nhập giá theo thỏa thuận. */
export default async function LeaseChangeForm({ params, searchParams }: P) {
  const { id } = await params;
  const sp = await searchParams;
  const asof = await asOfDate();
  let d: any;
  try {
    d = await withUser(await currentSub(), async (q) => {
      const c = (await q(`SELECT c.*, t.name tenant FROM contracts c JOIN tenants t ON t.id=c.tenant_id WHERE c.id=$1`, [id]))[0];
      if (!c) return null;
      const v = (await q(`SELECT * FROM contract_versions WHERE contract_id=$1 AND status='SIGNED' ORDER BY effective_date DESC LIMIT 1`, [id]))[0];
      const cur = await q(`SELECT cu.unit_id, (SELECT amount FROM contract_charges ch WHERE ch.contract_unit_id=cu.id AND ch.charge_type='RENT'
                             ORDER BY effective_from DESC LIMIT 1) rent FROM contract_units cu WHERE cu.contract_version_id=$1 AND cu.ends_before > $2`, [v.id, asof]);
      // khả dụng theo cả khoảng [ngày báo cáo, hết hợp đồng), không chỉ hôm nay; bỏ qua block của chính hợp đồng
      const units = await q(`
        SELECT u.id, u.code, u.rentable_area, u.asking_rent, u.operational_status, f.name floor,
               (SELECT string_agg(coalesce(t.name, 'giữ chỗ') || ' ' || to_char(ob.starts_on,'DD/MM/YYYY') || '–' || to_char(ob.ends_before - 1,'DD/MM/YYYY'), '; ')
                  FROM occupancy_blocks ob
                  LEFT JOIN contract_units ocu ON ocu.id = ob.contract_unit_id LEFT JOIN contracts oc ON oc.id = ocu.contract_id
                  LEFT JOIN reservations r ON r.id = ob.reservation_id
                  LEFT JOIN tenants t ON t.id = coalesce(oc.tenant_id, r.tenant_id)
                 WHERE ob.unit_id = u.id AND ob.status IN ('RESERVED','COMMITTED') AND coalesce(oc.id,'00000000-0000-0000-0000-000000000000') <> $1
                   AND daterange(ob.starts_on, ob.ends_before) && daterange($2::date, $3::date)) conflicts
          FROM units u LEFT JOIN floors f ON f.id = u.floor_id
         WHERE u.property_id = $4 AND u.physical_leaf AND (u.valid_to IS NULL OR u.valid_to > $2)
         ORDER BY f.level NULLS LAST, u.code`, [id, asof, c.ends_before, c.property_id]);
      const deposit = (await q(`SELECT * FROM v_deposit_balances WHERE contract_id=$1`, [id]))[0];
      return { c, v, cur, units, deposit };
    });
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  if (!d) notFound();
  const { c, v, cur, units, deposit } = d;
  const curMap = new Map(cur.map((x: any) => [x.unit_id, x.rent]));
  const nextDay = new Date(Date.parse(asof) + 86400000).toISOString().slice(0, 10);
  return (
    <>
      <div className="crumb"><Link href="/hop-dong">Hợp đồng</Link> / <Link href={`/hop-dong/${id}`}>{c.contract_no}</Link> / Điều chỉnh</div>
      <Flash sp={sp} />
      <h1>Điều chỉnh hợp đồng {c.contract_no}</h1>
      <div className="panel">
        <b>{c.tenant}</b> · phiên bản hiện hành v{v.version_no} ({PRICING[v.pricing_method]}) · giá {vnd(v.total_monthly_rent)}/tháng ·
        cọc yêu cầu {vnd(v.deposit_required)} · cọc thực giữ {deposit ? vnd(deposit.held) : '—'} · hết hạn {dmy(c.end_date)}
        <div className="hint">Phiên bản đã ký không bị sửa. Mọi thay đổi tạo phụ lục mới, phải duyệt và ký trước khi có hiệu lực. Xem trước không ghi sổ.</div>
      </div>
      <form action={createLeaseChange}>
        <input type="hidden" name="contract_id" value={id} />
        <input type="hidden" name="expected_version_id" value={v.id} />
        <input type="hidden" name="idempotency_key" value={randomUUID()} />
        <div className="panel">
          <h2 style={{ marginTop: 0 }}>1. Loại điều chỉnh và ngày hiệu lực</h2>
          <div className="form-grid">
            <label>Loại điều chỉnh
              <select name="type" defaultValue="EXPAND">{Object.entries(CASE_TYPE).map(([k, l]) => <option key={k} value={k}>{l}</option>)}</select>
            </label>
            <label>Ngày hiệu lực<input type="date" name="effective_date" required defaultValue={nextDay} min={nextDay} />
              <span className="hint">Phòng được giữ từ ngày này. Giá mới áp từ ngày bàn giao mặt bằng thêm.</span></label>
            <label>Ngày kết thúc hợp đồng mới (gia hạn)<input type="date" name="contract_end_date" />
              <span className="hint">Bỏ trống nếu giữ nguyên {dmy(c.end_date)}</span></label>
            <label>Lý do / căn cứ<input name="reason" required placeholder="VD: Khách thuê thêm phòng 202" /></label>
          </div>
        </div>

        <div className="panel">
          <h2 style={{ marginTop: 0 }}>2. Phòng trong phạm vi thuê mới</h2>
          <p className="hint">Đánh dấu toàn bộ phòng sau điều chỉnh (bỏ dấu = trả phòng; chọn phòng khác = chuyển phòng). Khả dụng kiểm tra theo cả khoảng ngày; phòng đang thuê bởi chính hợp đồng không tính là xung đột.</p>
          <table>
            <thead><tr><th>Chọn</th><th>Phòng</th><th>Tầng</th><th className="n">Diện tích</th><th>Khả dụng</th><th>Giá riêng/tháng</th><th>Ngày nhận mặt bằng (phòng mới)</th></tr></thead>
            <tbody>
              {units.map((u: any) => {
                const mine = curMap.has(u.id);
                const blocked = !!u.conflicts || u.operational_status !== 'AVAILABLE';
                return (
                  <tr key={u.id}>
                    <td><input type="checkbox" name="unit" value={u.id} defaultChecked={mine} disabled={blocked && !mine} /></td>
                    <td><b>{u.code}</b>{mine && <span className="badge teal" style={{ marginLeft: 6 }}>đang thuê</span>}</td>
                    <td>{u.floor}</td><td className="n">{num(u.rentable_area)} m²</td>
                    <td>{u.operational_status !== 'AVAILABLE' ? <span className="badge warn">Bảo trì</span>
                      : u.conflicts ? <span className="badge err" title={u.conflicts}>Bận: {u.conflicts}</span> : <span className="badge teal">Trống</span>}</td>
                    <td><input name={`rent_${u.id}`} inputMode="numeric" defaultValue={mine ? String(curMap.get(u.id) ?? '') : ''} placeholder={`chào ${num(u.asking_rent)}`} style={{ width: 130 }} /></td>
                    <td>{!mine && <input type="date" name={`handover_${u.id}`} />}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>

        <div className="panel">
          <h2 style={{ marginTop: 0 }}>3. Phương thức giá (theo thỏa thuận hai bên)</h2>
          <div className="form-grid">
            <label>Phương thức
              <select name="pricing_method" defaultValue={v.pricing_method}>{Object.entries(PRICING).map(([k, l]) => <option key={k} value={k}>{l}</option>)}</select>
              <span className="hint">Giá riêng: dùng cột giá từng phòng. Trọn gói / thỏa thuận: dùng tổng bên phải, giá từng phòng bị bỏ qua.</span></label>
            <label>Tổng giá trọn gói / thỏa thuận (đ/tháng)<input name="total_monthly_rent" inputMode="numeric" placeholder="VD: 10000000" /></label>
            <label>Ghi chú thỏa thuận đặc biệt<input name="special_note" placeholder="Điều khoản đặc biệt (nếu có)" /></label>
            <label>Tính kỳ chuyển tiếp
              <select name="proration_method" defaultValue="ACTUAL_DAYS">
                <option value="ACTUAL_DAYS">Theo ngày thực tế (mặc định)</option>
                <option value="NEXT_PERIOD">Giá mới từ kỳ sau (phòng mới vẫn tính từ ngày nhận)</option>
                <option value="FIXED_AMOUNT">Số tiền cố định cho tháng chuyển tiếp</option>
              </select></label>
            <label>Số tiền tháng chuyển tiếp (nếu cố định)<input name="fixed_amount" inputMode="numeric" /></label>
            <label>Tiền cọc yêu cầu mới (đ)<input name="deposit_required" inputMode="numeric" placeholder={`hiện ${num(v.deposit_required)}`} />
              <span className="hint">Chỉ đổi số yêu cầu; nhận/hoàn cọc là giao dịch riêng.</span></label>
          </div>
        </div>
        <div className="actions"><button type="submit">Lưu nháp và xem trước chênh lệch</button>
          <Link className="btn secondary" href={`/hop-dong/${id}`}>Hủy</Link></div>
      </form>
    </>
  );
}

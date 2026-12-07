import Link from 'next/link';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub, asOfDate, ORG_ID } from '@/lib/demo';
import { vnd, num, dmy } from '@/lib/format';

export default async function Dashboard() {
  const asof = await asOfDate();
  let data: any;
  try {
    data = await withUser(await currentSub(), async (q) => {
      const kpi = (await q(`SELECT dashboard_kpis($1,$2) k`, [ORG_ID, asof]))[0].k;
      const props = await q(`SELECT id, code, name, city FROM properties ORDER BY code`);
      const perProp = [];
      for (const p of props) perProp.push({ ...p, k: (await q(`SELECT dashboard_kpis($1,$2,$3) k`, [ORG_ID, asof, p.id]))[0].k });
      const debt = await q(`SELECT coalesce(sum(outstanding),0)::numeric s, count(*) FILTER (WHERE outstanding > 0 AND due_date < $1)::int overdue
                            FROM v_receivable_balances`, [asof]);
      return { kpi, perProp, debt: debt[0] };
    });
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  const k = data.kpi;
  return (
    <>
      <h1>Tổng quan</h1>
      <div className="crumb">Số liệu tại ngày {dmy(asof)} · trong phạm vi quyền của vai trò hiện tại</div>
      <div className="cards">
        <div className="card"><div className="k">Khách thuê đang thuê</div><div className="v">{num(k.tenants)}</div><div className="s">Đếm khách distinct</div></div>
        <div className="card"><div className="k">Hợp đồng đang chiếm dụng</div><div className="v">{num(k.contracts)}</div><div className="s">Đếm hợp đồng distinct</div></div>
        <div className="card"><div className="k">Phòng đang cho thuê</div><div className="v">{num(k.leased_units)} / {num(k.total_units)}</div><div className="s">Phòng vật lý (leaf)</div></div>
        <div className="card"><div className="k">Diện tích đang cho thuê</div><div className="v">{num(k.leased_area)} m²</div><div className="s">/ {num(k.total_area)} m² · không đếm cha/con 2 lần</div></div>
        <div className="card"><div className="k">Tỷ lệ lấp đầy (diện tích)</div><div className="v">{k.occupancy_rate_area ?? '—'}%</div></div>
        <div className="card"><div className="k">Giá thuê theo hợp đồng / tháng</div><div className="v" style={{ fontSize: 20 }}>{vnd(k.monthly_rent_contracted)}</div><div className="s">Giá gói tính 1 lần; khác số phải thu và tiền thực nhận</div></div>
        <div className="card"><div className="k">Giữ chỗ / cam kết tương lai</div><div className="v">{num(k.reserved_units)} / {num(k.future_committed_units)}</div><div className="s">Chưa tính vào đang thuê</div></div>
        <div className="card"><div className="k">Công nợ còn phải thu</div><div className="v" style={{ fontSize: 20 }}>{vnd(data.debt.s)}</div><div className="s">{data.debt.overdue} khoản quá hạn</div></div>
      </div>
      <h2>Theo tài sản</h2>
      <div className="panel">
        <table>
          <thead><tr><th>Tài sản</th><th className="n">Khách</th><th className="n">Hợp đồng</th><th className="n">Phòng thuê</th><th className="n">Diện tích thuê</th><th className="n">Lấp đầy</th><th className="n">Giá thuê/tháng</th><th></th></tr></thead>
          <tbody>
            {data.perProp.map((p: any) => (
              <tr key={p.id}>
                <td><b>{p.code}</b> – {p.name}<div className="hint">{p.city}</div></td>
                <td className="n">{p.k.tenants}</td><td className="n">{p.k.contracts}</td>
                <td className="n">{p.k.leased_units}/{p.k.total_units}</td><td className="n">{num(p.k.leased_area)} m²</td>
                <td className="n">{p.k.occupancy_rate_area ?? '—'}%</td><td className="n">{vnd(p.k.monthly_rent_contracted)}</td>
                <td><Link href={`/so-do?p=${p.id}`}>Sơ đồ</Link></td>
              </tr>
            ))}
            {data.perProp.length === 0 && <tr><td colSpan={8}>Không có tài sản trong phạm vi quyền.</td></tr>}
          </tbody>
        </table>
      </div>
    </>
  );
}

import Link from 'next/link';
import { withUser, errorMessage } from '@/lib/db';
import { currentSub, asOfDate } from '@/lib/demo';
import { vnd, num, dmy, STATE_LABEL, tenantColor } from '@/lib/format';

type SP = Promise<Record<string, string | string[] | undefined>>;

export default async function FloorMap({ searchParams }: { searchParams: SP }) {
  const sp = await searchParams;
  const asof = await asOfDate();
  let props: any[] = [], rows: any[] = [], pid = '';
  try {
    ({ props, rows, pid } = await withUser(await currentSub(), async (q) => {
      const props = await q(`SELECT id, code, name FROM properties ORDER BY code`);
      const pid = (typeof sp.p === 'string' && props.find((p) => p.id === sp.p)?.id) || props[0]?.id;
      const rows = pid ? await q(`SELECT * FROM lease_occupancy($1,$2)`, [pid, asof]) : [];
      return { props, rows, pid };
    }));
  } catch (e) {
    return <div className="alert loi">{errorMessage(e)}</div>;
  }
  const floors = new Map<string, { name: string; rooms: any[] }>();
  for (const r of rows) {
    const key = r.floor_name ?? 'Không thuộc tầng';
    if (!floors.has(key)) floors.set(key, { name: key, rooms: [] });
    floors.get(key)!.rooms.push(r);
  }
  const tenants = new Map<string, { name: string; code: string; color: string; n: number; area: number }>();
  for (const r of rows) if (r.tenant_id) {
    const t = tenants.get(r.tenant_id) ?? { name: r.tenant_name, code: r.tenant_code, color: tenantColor(r.tenant_id, r.tenant_color), n: 0, area: 0 };
    t.n++; t.area += Number(r.area); tenants.set(r.tenant_id, t);
  }
  return (
    <>
      <h1>Sơ đồ phòng theo tầng</h1>
      <div className="crumb">Tại ngày {dmy(asof)} · đổi ngày ở thanh trên để xem lịch sử hoặc cam kết tương lai</div>
      <form className="actions" style={{ marginTop: 0, marginBottom: 14 }}>
        <label className="field">Tài sản
          <select name="p" defaultValue={pid}>{props.map((p) => <option key={p.id} value={p.id}>{p.code} – {p.name}</option>)}</select>
        </label>
        <button className="secondary" type="submit">Xem</button>
      </form>
      <div className="legend">
        {[...tenants.entries()].map(([id, t]) => (
          <span key={id}><span className="swatch" style={{ background: t.color }} />{t.name} ({t.code}) · {t.n} phòng · {num(t.area)} m²</span>
        ))}
        <span><span className="swatch" style={{ border: '2px dashed #94a3b8' }} />Trống</span>
        <span><span className="swatch" style={{ background: '#e2e8f0' }} />Bảo trì</span>
      </div>
      {[...floors.values()].map((f) => (
        <section className="floor" key={f.name}>
          <h3>{f.name}</h3>
          <div className="rooms">
            {f.rooms.map((r) => {
              const color = r.tenant_id ? tenantColor(r.tenant_id, r.tenant_color) : undefined;
              const style = color ? { borderColor: color, background: `color-mix(in srgb, ${color} 12%, white)` } : {};
              const body = (
                <>
                  <div className="code">{r.unit_code} <span className="badge">{STATE_LABEL[r.state] ?? r.state}</span></div>
                  <div className="meta">{num(r.area)} m²</div>
                  {r.tenant_name && <div className="tenant" style={{ color }}>{r.tenant_name}</div>}
                  {r.contract_no && <div className="meta">HĐ {r.contract_no} · {r.in_package ? 'thuộc gói' : vnd(r.unit_rent)}</div>}
                  {r.next_commitment_from && r.state !== 'OCCUPIED' && <div className="meta">Cam kết từ {dmy(r.next_commitment_from)}</div>}
                </>
              );
              return r.contract_id
                ? <Link key={r.unit_id} href={`/hop-dong/${r.contract_id}`} className={`room ${r.state}`} style={style}>{body}</Link>
                : <div key={r.unit_id} className={`room ${r.state}`} style={style}>{body}</div>;
            })}
          </div>
        </section>
      ))}
      {rows.length === 0 && <div className="panel">Không có phòng trong phạm vi quyền.</div>}
    </>
  );
}

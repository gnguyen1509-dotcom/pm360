import './globals.css';
import Link from 'next/link';
import type { ReactNode } from 'react';
import { switchRole, signOut } from './actions';
import { currentRole, asOfDate, currentUser, DEMO_USERS, IS_DEMO } from '@/lib/demo';

export const metadata = { title: 'PM360 – Quản lý cho thuê', description: 'Property Manager 360' };
export const dynamic = 'force-dynamic';

const NAV = [
  ['/', 'Tổng quan'],
  ['/so-do', 'Sơ đồ phòng theo tầng'],
  ['/khach-thue', 'Phòng theo khách thuê'],
  ['/hop-dong', 'Hợp đồng'],
  ['/phu-luc', 'Phụ lục & phê duyệt'],
];

export default async function RootLayout({ children }: { children: ReactNode }) {
  const user = await currentUser();
  if (!user) {
    // Chưa đăng nhập: chỉ hiện trang đăng nhập, không có menu
    return <html lang="vi"><body><main className="login-wrap">{children}</main></body></html>;
  }
  const role = await currentRole();
  const asof = await asOfDate();
  return (
    <html lang="vi">
      <body>
        <aside className="sidebar">
          <div className="brand">PM360<small>Quản lý cho thuê</small></div>
          <nav>{NAV.map(([href, label]) => <Link key={href} href={href}>{label}</Link>)}</nav>
          <p className="demo-note">{IS_DEMO ? 'Dữ liệu giả lập. Chế độ demo, không dùng cho vận hành thật.' : 'Dữ liệu giả lập.'}</p>
        </aside>
        <div className="main">
          <header className="topbar">
            <form action={switchRole} className="role-form">
              <input type="hidden" name="back" value="/" />
              <label>Ngày báo cáo <input type="date" name="asof" defaultValue={asof} /></label>
              {IS_DEMO && <label>Vai trò demo
                <select name="role" defaultValue={role}>
                  {Object.entries(DEMO_USERS).map(([k, u]) => <option key={k} value={k}>{u.name} – {u.note}</option>)}
                </select>
              </label>}
              <button type="submit">Áp dụng</button>
              {!IS_DEMO && <span className="user-box">
                <span>{user.name}{user.email ? ` (${user.email})` : ''}</span>
                <button type="submit" formAction={signOut} formNoValidate>Đăng xuất</button>
              </span>}
            </form>
          </header>
          <main className="content">{children}</main>
        </div>
      </body>
    </html>
  );
}

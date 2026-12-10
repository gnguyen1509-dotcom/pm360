import 'server-only';
import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { cache } from 'react';
import { supabaseServer } from './supabase';
import { asSystem } from './db';

/**
 * Chế độ demo (PM360_DEMO=1): chuyển vai trò ở topbar, KHÔNG phải xác thực an toàn (SRS §8).
 * Không bật PM360_DEMO: đăng nhập thật bằng Supabase Auth, sub = auth.users.id = users.auth_subject.
 */
export const IS_DEMO = process.env.PM360_DEMO === '1';

export const DEMO_USERS = {
  owner: { sub: '11111111-1111-1111-1111-111111111111', name: 'Chủ sở hữu', note: 'Duyệt, ký, xem sổ' },
  manager: { sub: '22222222-2222-2222-2222-222222222222', name: 'Quản lý tòa HN001', note: 'Lập điều chỉnh, chỉ HN001' },
  accountant: { sub: '33333333-3333-3333-3333-333333333333', name: 'Kế toán', note: 'Thu tiền, xem công nợ' },
} as const;
export type DemoRole = keyof typeof DEMO_USERS;

export const ORG_ID = '00000000-0000-0000-0000-00000000a001';
export const DEMO_DATE = '2026-11-30'; // ngày báo cáo mặc định của demo (SRS §3)

export async function currentRole(): Promise<DemoRole> {
  const v = (await cookies()).get('pm360_role')?.value as DemoRole | undefined;
  return v && v in DEMO_USERS ? v : 'owner';
}

/** sub đã xác minh của người đang đăng nhập (null nếu chưa đăng nhập). Chỉ gọi Supabase 1 lần/request. */
export const sessionSub = cache(async (): Promise<string | null> => {
  if (IS_DEMO) return DEMO_USERS[await currentRole()].sub;
  try {
    const { data } = await (await supabaseServer()).auth.getClaims();
    return (data?.claims?.sub as string | undefined) ?? null;
  } catch {
    return null;
  }
});

/** sub dùng cho RLS; chưa đăng nhập → chuyển sang trang đăng nhập. */
export async function currentSub(): Promise<string> {
  const sub = await sessionSub();
  if (!sub) redirect('/dang-nhap');
  return sub;
}

/** Tên hiển thị người đang dùng (null nếu chưa đăng nhập). */
export const currentUser = cache(async (): Promise<{ sub: string; name: string; email: string | null } | null> => {
  const sub = await sessionSub();
  if (!sub) return null;
  const u = (await asSystem((q) => q<{ display_name: string; email: string | null }>(
    `SELECT display_name, email FROM users WHERE auth_subject=$1 AND status='ACTIVE'`, [sub])))[0];
  return { sub, name: u?.display_name ?? 'Chưa được cấp quyền', email: u?.email ?? null };
});

export async function asOfDate(): Promise<string> {
  const v = (await cookies()).get('pm360_asof')?.value;
  return v && /^\d{4}-\d{2}-\d{2}$/.test(v) ? v : DEMO_DATE;
}

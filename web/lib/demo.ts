import 'server-only';
import { cookies } from 'next/headers';

// Chế độ demo: chuyển vai trò ở topbar KHÔNG phải xác thực an toàn (SRS §8). Khi triển khai thật
// thay bằng Supabase Auth (JWT thật) và bỏ cookie này.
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
export async function currentSub(): Promise<string> {
  return DEMO_USERS[await currentRole()].sub;
}
export async function asOfDate(): Promise<string> {
  const v = (await cookies()).get('pm360_asof')?.value;
  return v && /^\d{4}-\d{2}-\d{2}$/.test(v) ? v : DEMO_DATE;
}

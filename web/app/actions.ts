'use server';
import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { randomUUID } from 'node:crypto';
import { withUser, asSystem, errorMessage } from '@/lib/db';
import { currentSub, asOfDate, DEMO_USERS, IS_DEMO } from '@/lib/demo';
import { supabaseServer } from '@/lib/supabase';

const back = (path: string, msg: string, kind: 'loi' | 'ok') =>
  `${path}${path.includes('?') ? '&' : '?'}${kind}=${encodeURIComponent(msg)}`;

export async function switchRole(fd: FormData) {
  const role = String(fd.get('role'));
  const c = await cookies();
  if (IS_DEMO && role in DEMO_USERS) c.set('pm360_role', role, { httpOnly: true, sameSite: 'lax', path: '/' });
  const d = String(fd.get('asof') || '');
  if (/^\d{4}-\d{2}-\d{2}$/.test(d)) c.set('pm360_asof', d, { httpOnly: true, sameSite: 'lax', path: '/' });
  redirect(String(fd.get('back') || '/'));
}

/**
 * Đăng nhập bằng Supabase Auth. Lần đầu đăng nhập, tài khoản Auth được nối với người dùng PM360 có cùng email
 * (users.auth_subject = auth.users.id). Email phải đã xác nhận; email không có trong PM360 thì bị từ chối.
 */
export async function signIn(fd: FormData) {
  const email = String(fd.get('email') || '').trim().toLowerCase();
  const password = String(fd.get('password') || '');
  const nxt = String(fd.get('next') || '/');
  const safeNext = nxt.startsWith('/') && !nxt.startsWith('//') ? nxt : '/';
  const fail = (m: string) => redirect(back('/dang-nhap' + (safeNext !== '/' ? `?next=${encodeURIComponent(safeNext)}` : ''), m, 'loi'));
  if (IS_DEMO) redirect('/');
  const sb = await supabaseServer();
  const { data, error } = await sb.auth.signInWithPassword({ email, password });
  if (error || !data.user) fail('Email hoặc mật khẩu không đúng');
  const u = data.user!;
  if (!u.email_confirmed_at) { await sb.auth.signOut(); fail('Email chưa được xác nhận'); }
  const linked = await asSystem(async (q) => {
    await q(`UPDATE users SET auth_subject=$1, updated_at=now()
              WHERE lower(email)=lower($2) AND status='ACTIVE' AND auth_subject IS DISTINCT FROM $1
                AND NOT EXISTS (SELECT 1 FROM users x WHERE x.auth_subject=$1)`, [u.id, u.email]);
    return (await q(`SELECT 1 FROM users WHERE auth_subject=$1 AND status='ACTIVE'`, [u.id])).length > 0;
  });
  if (!linked) { await sb.auth.signOut(); fail('Tài khoản chưa được cấp quyền trong PM360'); }
  redirect(safeNext);
}

export async function signOut() {
  if (!IS_DEMO) await (await supabaseServer()).auth.signOut();
  redirect('/dang-nhap');
}

/** Tạo case điều chỉnh (nháp). Server tự dựng payload, không tin số tính từ trình duyệt. */
export async function createLeaseChange(fd: FormData) {
  const contractId = String(fd.get('contract_id'));
  const path = `/hop-dong/${contractId}/dieu-chinh`;
  let caseId = '';
  try {
    const type = String(fd.get('type'));
    const eff = String(fd.get('effective_date'));
    const pricing = String(fd.get('pricing_method'));
    const unitIds = fd.getAll('unit').map(String);
    const units = unitIds.map((id) => {
      const u: Record<string, unknown> = { unit_id: id };
      const rent = String(fd.get(`rent_${id}`) || '').replace(/\D/g, '');
      if (pricing === 'PER_UNIT') u.rent = rent === '' ? null : Number(rent);
      const hd = String(fd.get(`handover_${id}`) || '');
      if (hd) u.handover_date = hd;               // tiền thuê tính từ ngày nhận mặt bằng
      return u;
    });
    const payload: Record<string, unknown> = {
      pricing_method: pricing, units, reason: String(fd.get('reason') || ''),
      proration_method: String(fd.get('proration_method') || 'ACTUAL_DAYS'),
    };
    const total = String(fd.get('total_monthly_rent') || '').replace(/\D/g, '');
    if (pricing !== 'PER_UNIT') {
      payload.total_monthly_rent = total === '' ? null : Number(total);
      payload.handover_date = eff;                // giá gói: hiệu lực = ngày nhận mặt bằng
    }
    const dep = String(fd.get('deposit_required') || '').replace(/\D/g, '');
    if (dep !== '') payload.deposit_required = Number(dep);
    const end = String(fd.get('contract_end_date') || '');
    if (end) payload.contract_end_date = end;
    const fixed = String(fd.get('fixed_amount') || '').replace(/\D/g, '');
    if (payload.proration_method === 'FIXED_AMOUNT' && fixed !== '') {
      payload.transition_overrides = [{ month: eff.slice(0, 8) + '01', charge_type: 'RENT', amount: Number(fixed) }];
    }
    if (pricing === 'SPECIAL') payload.terms = { special_note: String(fd.get('special_note') || '') };
    const sub = await currentSub();
    caseId = await withUser(sub, async (q) => {
      const base = (await q(`SELECT id FROM contract_versions WHERE contract_id=$1 AND status='SIGNED' ORDER BY effective_date DESC LIMIT 1`, [contractId]))[0]?.id;
      if (String(fd.get('expected_version_id')) !== base) throw Object.assign(new Error('Hợp đồng vừa có phụ lục mới, vui lòng tải lại'), { code: 'PM409' });
      const r = await q(`SELECT lease_change_create($1,$2,$3,$4,$5,$6) id`,
        [contractId, type, eff, base, String(fd.get('idempotency_key') || randomUUID()), payload]);
      return r[0].id as string;
    });
  } catch (e) {
    redirect(back(path, errorMessage(e), 'loi'));
  }
  revalidatePath('/', 'layout');
  redirect(`/phu-luc/${caseId}?ok=${encodeURIComponent('Đã lưu nháp điều chỉnh. Kiểm tra bảng xem trước rồi gửi duyệt.')}`);
}

const ACTION_OK: Record<string, string> = {
  submit: 'Đã gửi duyệt', approve: 'Đã duyệt (chưa ký)', return: 'Đã trả lại', reject: 'Đã từ chối',
  sign: 'Đã xác nhận ký và khóa phòng', cancel: 'Đã hủy',
};

export async function transitionCase(fd: FormData) {
  const id = String(fd.get('case_id'));
  const action = String(fd.get('action'));
  const path = `/phu-luc/${id}`;
  try {
    const opts: Record<string, unknown> = { reason: String(fd.get('reason') || '') || undefined };
    if (action === 'cancel') { opts.legal_basis = String(fd.get('legal_basis') || ''); opts.as_of = await asOfDate(); }
    await withUser(await currentSub(), (q) =>
      q(`SELECT lease_change_transition($1,$2,$3,$4)`, [id, action, Number(fd.get('row_version')), opts]));
  } catch (e) {
    redirect(back(path, errorMessage(e), 'loi'));
  }
  revalidatePath('/', 'layout');
  redirect(back(path, ACTION_OK[action] || 'Đã cập nhật', 'ok'));
}

/** Áp dụng phụ lục: tác vụ hệ thống (job), ghi sổ theo ngày báo cáo demo. */
export async function applyCase(fd: FormData) {
  const id = String(fd.get('case_id'));
  const path = `/phu-luc/${id}`;
  let res: any;
  try {
    const d = await asOfDate();
    res = await asSystem(async (q) => (await q(`SELECT lease_change_apply($1,$2,$2) r`, [id, d]))[0].r);
  } catch (e) {
    redirect(back(path, errorMessage(e), 'loi'));
  }
  revalidatePath('/', 'layout');
  if (res.status !== 'APPLIED') redirect(back(path, `Áp dụng lỗi, có thể thử lại: ${res.error}`, 'loi'));
  redirect(back(path, 'Đã áp dụng phụ lục và phát hành chứng từ chênh lệch (nếu có)', 'ok'));
}

/** Sinh khoản thu định kỳ đến ngày báo cáo (tác vụ hệ thống, chạy lại không trùng). */
export async function generateReceivables(fd: FormData) {
  const id = String(fd.get('contract_id'));
  const path = `/hop-dong/${id}`;
  try {
    const d = await asOfDate();
    await asSystem((q) => q(`SELECT fin_generate_receivables($1,$2,true,$2)`, [id, d]));
  } catch (e) {
    redirect(back(path, errorMessage(e), 'loi'));
  }
  revalidatePath('/', 'layout');
  redirect(back(path, 'Đã sinh/phát hành khoản thu đến ngày báo cáo', 'ok'));
}

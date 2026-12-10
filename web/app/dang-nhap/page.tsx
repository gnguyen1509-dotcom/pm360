import { redirect } from 'next/navigation';
import { IS_DEMO, sessionSub } from '@/lib/demo';
import { signIn } from '../actions';
import Flash from '@/components/Flash';

type P = { searchParams: Promise<Record<string, string | string[] | undefined>> };

export default async function LoginPage({ searchParams }: P) {
  const sp = await searchParams;
  if (IS_DEMO || (await sessionSub())) redirect('/');
  const next = typeof sp.next === 'string' && sp.next.startsWith('/') && !sp.next.startsWith('//') ? sp.next : '/';
  return (
    <div className="login-box">
      <h1>Đăng nhập PM360</h1>
      <p className="hint">Dùng email và mật khẩu được cấp. Chưa có tài khoản? Liên hệ chủ sở hữu.</p>
      <Flash sp={sp} />
      <form action={signIn} className="login-form">
        <input type="hidden" name="next" value={next} />
        <label>Email <input type="email" name="email" required autoComplete="username" autoFocus /></label>
        <label>Mật khẩu <input type="password" name="password" required autoComplete="current-password" /></label>
        <button type="submit">Đăng nhập</button>
      </form>
    </div>
  );
}

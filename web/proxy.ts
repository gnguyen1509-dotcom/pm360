import { NextResponse, type NextRequest } from 'next/server';
import { createServerClient } from '@supabase/ssr';

/**
 * Làm mới phiên Supabase Auth trên mỗi request và chặn người chưa đăng nhập.
 * Chế độ demo (PM360_DEMO=1) bỏ qua bước này.
 */
export async function proxy(request: NextRequest) {
  if (process.env.PM360_DEMO === '1') return NextResponse.next();
  const url = process.env.SUPABASE_URL || process.env.NEXT_PUBLIC_SUPABASE_URL || '';
  const key = process.env.SUPABASE_PUBLISHABLE_KEY || process.env.SUPABASE_ANON_KEY
    || process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY || process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY || '';
  const isLogin = request.nextUrl.pathname.startsWith('/dang-nhap');
  if (!url || !key) return isLogin ? NextResponse.next() : NextResponse.redirect(new URL('/dang-nhap', request.url));

  let response = NextResponse.next({ request });
  const supabase = createServerClient(url, key, {
    cookies: {
      getAll: () => request.cookies.getAll(),
      setAll: (list) => {
        list.forEach(({ name, value }) => request.cookies.set(name, value));
        response = NextResponse.next({ request });
        list.forEach(({ name, value, options }) => response.cookies.set(name, value, options));
      },
    },
  });
  const { data } = await supabase.auth.getClaims();
  if (!data?.claims?.sub && !isLogin) {
    const to = new URL('/dang-nhap', request.url);
    if (request.method === 'GET' && request.nextUrl.pathname !== '/') to.searchParams.set('next', request.nextUrl.pathname + request.nextUrl.search);
    const r = NextResponse.redirect(to);
    response.cookies.getAll().forEach((c) => r.cookies.set(c));
    return r;
  }
  return response;
}

export const config = {
  matcher: ['/((?!_next/static|_next/image|favicon.ico|.*\\.(?:png|jpg|svg|ico|css|js)$).*)'],
};

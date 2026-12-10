import 'server-only';
import { cookies } from 'next/headers';
import { createServerClient } from '@supabase/ssr';

/** Cấu hình Supabase Auth (URL + publishable/anon key là khóa công khai, không phải service role). */
export function supabaseEnv() {
  const url = process.env.SUPABASE_URL || process.env.NEXT_PUBLIC_SUPABASE_URL || '';
  const key = process.env.SUPABASE_PUBLISHABLE_KEY || process.env.SUPABASE_ANON_KEY
    || process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY || process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY || '';
  return { url, key };
}

/** Client Supabase phía server, đọc/ghi phiên đăng nhập qua cookie. */
export async function supabaseServer() {
  const { url, key } = supabaseEnv();
  if (!url || !key) throw new Error('Chưa cấu hình SUPABASE_URL / SUPABASE_PUBLISHABLE_KEY');
  const store = await cookies();
  return createServerClient(url, key, {
    cookies: {
      getAll: () => store.getAll(),
      setAll: (list) => {
        try { list.forEach(({ name, value, options }) => store.set(name, value, options)); }
        catch { /* Server Component không ghi được cookie; proxy.ts đã làm mới phiên */ }
      },
    },
  });
}

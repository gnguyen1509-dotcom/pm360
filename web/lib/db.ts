import 'server-only';
import pg from 'pg';

pg.types.setTypeParser(1700, (v) => (v === null ? null : Number(v))); // numeric(20,0) VND → number
pg.types.setTypeParser(1082, (v) => v);                                  // date → 'YYYY-MM-DD'

const g = globalThis as unknown as { __pm360pool?: pg.Pool };
export const pool =
  g.__pm360pool ??
  new pg.Pool({ connectionString: process.env.DATABASE_URL || 'postgres://postgres@%2Ftmp/pm360_dev', max: 5 });
g.__pm360pool = pool;

export type Q = <T = any>(sql: string, params?: unknown[]) => Promise<T[]>;

/**
 * Chạy truy vấn dưới danh nghĩa người dùng: role `authenticated` + JWT sub → RLS và kiểm quyền RPC
 * hoạt động y như trên Supabase. Toàn bộ fn nằm trong 1 transaction.
 */
export async function withUser<T>(authSub: string, fn: (q: Q) => Promise<T>): Promise<T> {
  const c = await pool.connect();
  try {
    await c.query('BEGIN');
    await c.query(`SELECT set_config('request.jwt.claim.sub', $1, true)`, [authSub]);
    await c.query('SET LOCAL ROLE authenticated');
    const res = await fn(async (sql, params) => (await c.query(sql, params as any[])).rows);
    await c.query('COMMIT');
    return res;
  } catch (e) {
    await c.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    c.release();
  }
}

/** Tác vụ hệ thống phía server (tương đương service role/job): sinh khoản thu, áp dụng phụ lục. */
export async function asSystem<T>(fn: (q: Q) => Promise<T>): Promise<T> {
  const c = await pool.connect();
  try {
    await c.query('BEGIN');
    const res = await fn(async (sql, params) => (await c.query(sql, params as any[])).rows);
    await c.query('COMMIT');
    return res;
  } catch (e) {
    await c.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    c.release();
  }
}

export function errorMessage(e: unknown): string {
  const err = e as { code?: string; message?: string };
  const prefix: Record<string, string> = {
    PM403: 'Không có quyền', PM409: 'Xung đột', PM422: 'Dữ liệu không hợp lệ', PM423: 'Kỳ kế toán',
    '42501': 'Không có quyền',
  };
  const p = err.code && prefix[err.code] ? `${prefix[err.code]}: ` : '';
  return p + (err.message || 'Lỗi không xác định');
}

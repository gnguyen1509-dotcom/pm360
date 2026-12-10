// Giả lập tối thiểu Supabase Auth (GoTrue) để kiểm thử cục bộ.
import http from 'node:http';
import crypto from 'node:crypto';
const SECRET = 'local-test-secret';
const USERS = {
  'owner@demo.local': { id: 'aaaaaaaa-0000-4000-8000-000000000001', pw: 'Matkhau#1', confirmed: true },
  'manager@demo.local': { id: 'aaaaaaaa-0000-4000-8000-000000000002', pw: 'Matkhau#2', confirmed: true },
  'accountant@demo.local': { id: 'aaaaaaaa-0000-4000-8000-000000000003', pw: 'Matkhau#3', confirmed: false },
  'la@ngoai.com': { id: 'aaaaaaaa-0000-4000-8000-000000000009', pw: 'Matkhau#9', confirmed: true },
};
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');
const sign = (p) => { const h = b64({ alg: 'HS256', typ: 'JWT' }) + '.' + b64(p); return h + '.' + crypto.createHmac('sha256', SECRET).update(h).digest('base64url'); };
const verify = (t) => { const [h, p, s] = (t || '').split('.'); if (!s || crypto.createHmac('sha256', SECRET).update(h + '.' + p).digest('base64url') !== s) return null; const c = JSON.parse(Buffer.from(p, 'base64url')); return c.exp > Date.now() / 1000 ? c : null; };
const userObj = (email) => { const u = USERS[email]; return { id: u.id, aud: 'authenticated', role: 'authenticated', email, email_confirmed_at: u.confirmed ? '2026-12-01T00:00:00Z' : null, app_metadata: {}, user_metadata: {}, created_at: '2026-12-01T00:00:00Z' }; };
const refresh = new Map();
const session = (email) => { const now = Math.floor(Date.now() / 1000); const rt = crypto.randomUUID(); refresh.set(rt, email);
  return { access_token: sign({ sub: USERS[email].id, email, role: 'authenticated', aud: 'authenticated', iat: now, exp: now + 3600, session_id: crypto.randomUUID() }), token_type: 'bearer', expires_in: 3600, expires_at: now + 3600, refresh_token: rt, user: userObj(email) }; };
http.createServer((req, res) => {
  let body = ''; req.on('data', (d) => body += d); req.on('end', () => {
    const url = new URL(req.url, 'http://x'); const send = (code, o) => { res.writeHead(code, { 'content-type': 'application/json' }); res.end(o === undefined ? '' : JSON.stringify(o)); };
    console.log(req.method, url.pathname + url.search);
    if (url.pathname === '/auth/v1/token') {
      const b = JSON.parse(body || '{}');
      if (url.searchParams.get('grant_type') === 'password') { const u = USERS[b.email]; return u && u.pw === b.password ? send(200, session(b.email)) : send(400, { code: 400, error_code: 'invalid_credentials', msg: 'Invalid login credentials' }); }
      const e = refresh.get(b.refresh_token); return e ? send(200, session(e)) : send(400, { error_code: 'refresh_token_not_found', msg: 'bad' });
    }
    if (url.pathname === '/auth/v1/user') { const c = verify((req.headers.authorization || '').slice(7)); return c ? send(200, userObj(c.email)) : send(401, { code: 401, error_code: 'bad_jwt', msg: 'invalid JWT' }); }
    if (url.pathname === '/auth/v1/logout') return send(204);
    if (url.pathname.endsWith('jwks.json')) return send(200, { keys: [] });
    send(404, { msg: 'not found' });
  });
}).listen(54321, () => console.log('mock auth :54321'));

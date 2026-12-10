// Kiểm thử đăng nhập thật (Supabase Auth) với máy chủ Auth giả lập e2e/mock-auth.mjs (cổng 54321).
// Chạy web KHÔNG có PM360_DEMO, với SUPABASE_URL=http://localhost:54321 SUPABASE_PUBLISHABLE_KEY=test.
import { chromium } from 'playwright';
import { execSync } from 'node:child_process';
const BASE = 'http://localhost:3000';
const OUT = process.argv[2] || '/tmp';
const sql = (s) => execSync(`psql -h /tmp -U postgres -d pm360_dev -tAc "${s}"`).toString().trim();
const browser = await chromium.launch({ executablePath: '/usr/bin/google-chrome', args: ['--no-sandbox'] });
const ctx = await browser.newContext(); const page = await ctx.newPage();
let fails = 0; const step = (ok, m) => { console.log(`${ok ? 'PASS' : 'FAIL'} ${m}`); if (!ok) fails++; };
const login = async (email, pw, path = '/dang-nhap') => {
  await page.goto(BASE + path); await page.fill('input[name=email]', email); await page.fill('input[name=password]', pw);
  await Promise.all([page.waitForNavigation(), page.click('button[type=submit]')]); await page.waitForLoadState('networkidle');
};
const alert = async () => (await page.locator('.alert').allInnerTexts()).join(' | ');
const contracts = async () => { await page.goto(BASE + '/hop-dong'); return page.locator('table tbody tr').count(); };

await page.goto(BASE + '/so-do'); step(page.url().startsWith(BASE + '/dang-nhap'), `Chưa đăng nhập → ${page.url()}`);
await login('owner@demo.local', 'sai'); step(/không đúng/.test(await alert()), 'Sai mật khẩu: ' + await alert());
await login('la@ngoai.com', 'Matkhau#9'); step(/chưa được cấp quyền/.test(await alert()) && page.url().includes('/dang-nhap'), 'Email ngoài PM360: ' + await alert());
await page.goto(BASE + '/'); step(page.url().includes('/dang-nhap'), 'Email ngoài PM360 không giữ được phiên');
await login('accountant@demo.local', 'Matkhau#3'); step(/chưa được xác nhận/.test(await alert()), 'Email chưa xác nhận: ' + await alert());
step(sql("select auth_subject from users where email='accountant@demo.local'") === '33333333-3333-3333-3333-333333333333', 'Email chưa xác nhận: không nối tài khoản');

await login('manager@demo.local', 'Matkhau#2', '/dang-nhap?next=%2Fphu-luc');
step(page.url() === BASE + '/phu-luc', 'Quản lý đăng nhập, quay lại trang đang mở: ' + page.url());
step(/Quản lý tòa HN001/.test(await page.locator('.user-box').innerText()), 'Topbar hiện tên: ' + await page.locator('.user-box').innerText());
step(sql("select auth_subject from users where email='manager@demo.local'") === 'aaaaaaaa-0000-4000-8000-000000000002', 'users.auth_subject = auth.users.id');
step(await page.locator('select[name=role]').count() === 0, 'Không còn ô chọn vai trò demo');
const nMgr = await contracts();
await ctx.addCookies([{ name: 'pm360_role', value: 'owner', url: BASE }]);
const nMgr2 = await contracts();
step(nMgr2 === nMgr, `Cookie pm360_role=owner giả mạo không đổi quyền (${nMgr} → ${nMgr2})`);
await Promise.all([page.waitForNavigation(), page.getByRole('button', { name: 'Đăng xuất' }).click()]);
step(page.url().includes('/dang-nhap'), 'Đăng xuất → ' + page.url());
await page.goto(BASE + '/hop-dong'); step(page.url().includes('/dang-nhap'), 'Sau đăng xuất bị chặn');

await login('owner@demo.local', 'Matkhau#1');
const nOwner = await contracts();
step(nOwner > nMgr, `RLS: chủ sở hữu thấy ${nOwner} hợp đồng, quản lý HN001 thấy ${nMgr}`);
await page.screenshot({ path: `${OUT}/09-dang-nhap-chu-so-huu.png`, fullPage: true });
await page.context().clearCookies(); await page.goto(BASE + '/dang-nhap'); await page.screenshot({ path: `${OUT}/10-trang-dang-nhap.png` });
await browser.close(); console.log(fails ? `${fails} FAIL` : 'ALL PASS'); process.exitCode = fails ? 1 : 0;

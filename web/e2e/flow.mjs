// Kiểm thử luồng giao diện thật (Chrome headless) trên DB demo giả lập.
import { chromium } from 'playwright';
import { execSync } from 'node:child_process';
const BASE = 'http://localhost:3000';
const OUT = process.argv[2];
const sql = (s) => execSync(`psql -h /tmp -U postgres -d pm360_dev -tAc "${s}"`).toString().trim();
const xyz = sql("select id from contracts where contract_no='HD-2026-003'");
const browser = await chromium.launch({ executablePath: '/usr/bin/google-chrome', args: ['--no-sandbox'] });
const page = await browser.newPage({ viewport: { width: 1400, height: 1000 } });
const log = [];
const step = (ok, msg) => { log.push(`${ok ? 'PASS' : 'FAIL'} ${msg}`); if (!ok) process.exitCode = 1; };
const setRole = async (role, asof = '2026-12-01') => {
  await page.goto(BASE + '/');
  await page.selectOption('select[name=role]', role);
  await page.fill('input[name=asof]', asof);
  await Promise.all([page.waitForLoadState('networkidle'), page.click('form.role-form button')]);
};
const click = async (name) => {
  const before = page.url();
  await page.getByRole('button', { name, exact: true }).click();
  await page.waitForURL((u) => u.href !== before, { timeout: 15000 }).catch(() => {});
  await page.waitForLoadState('networkidle');
};
const flash = async () => (await page.locator('.alert').allInnerTexts()).join(' | ');

await setRole('owner', '2026-11-30');
await page.goto(BASE + '/'); await page.screenshot({ path: `${OUT}/01-tong-quan.png`, fullPage: true });
const kpi = await page.locator('.card').first().innerText();
step(/3/.test(kpi), `Dashboard: khách thuê distinct = ${kpi.replace(/\n/g, ' ')}`);
await page.goto(BASE + '/so-do?p=' + sql("select id from properties where code='HN001'"));
await page.screenshot({ path: `${OUT}/02-so-do-tang.png`, fullPage: true });
const rooms = await page.locator('.room').count();
step(rooms === 7, `Sơ đồ HN001 hiển thị ${rooms} phòng leaf (kỳ vọng 7)`);
const r201 = await page.locator('.room').filter({ has: page.locator('.code', { hasText: /^201/ }) }).first().innerText();
step(/Công ty A/.test(r201), `Phòng 201 ghi tên công ty: ${r201.replace(/\n/g, ' · ')}`);
await setRole('owner', '2026-12-20');
await page.goto(BASE + '/so-do?p=' + sql("select id from properties where code='HN001'"));
const r202 = await page.locator('.room').filter({ has: page.locator('.code', { hasText: /^202/ }) }).first().innerText();
step(/Công ty A/.test(r202) && /thuộc gói/.test(r202), `20/12: phòng 202 cùng Công ty A, thuộc gói: ${r202.replace(/\n/g, ' · ')}`);
await page.screenshot({ path: `${OUT}/03-so-do-sau-mo-rong.png`, fullPage: true });
await page.goto(BASE + '/khach-thue'); await page.screenshot({ path: `${OUT}/04-phong-theo-khach.png`, fullPage: true });
const abc = await page.locator('.panel', { hasText: 'Công ty ABC' }).first().innerText();
step(/2 hợp đồng/.test(abc), 'Công ty ABC: 1 khách, 2 hợp đồng (HN001 + DN001)');

// Quản lý lập điều chỉnh giá XYZ
await setRole('manager', '2026-12-01');
await page.goto(`${BASE}/hop-dong/${xyz}/dieu-chinh`);
await page.screenshot({ path: `${OUT}/05-man-hinh-dieu-chinh.png`, fullPage: true });
await page.selectOption('select[name=type]', 'REPRICE');
await page.fill('input[name=effective_date]', '2026-12-16');
await page.fill('input[name=reason]', 'Điều chỉnh giá phòng 203 (giả lập)');
const u203 = sql("select id from units where code='203'");
await page.fill(`input[name=rent_${u203}]`, '6500000');
await Promise.all([page.waitForURL(/\/phu-luc\//), page.click('button:has-text("Lưu nháp")')]);
step(/Đã lưu nháp/.test(await flash()), 'Quản lý lưu nháp phụ lục → chuyển sang màn xem trước');
const caseUrl = page.url();
await page.screenshot({ path: `${OUT}/06-xem-truoc-chenh-lech.png`, fullPage: true });
const sched = await page.locator('.panel', { hasText: 'Theo điều khoản hiện hành' }).innerText();
const decRow = sched.split('\n').find((l) => l.startsWith('12/2026')) || '';
step(/258\.065/.test(decRow), `Xem trước 12/2026 (giá mới từ 16/12): ${decRow.replace(/\t/g, ' | ')}`);
await click('Gửi duyệt');
step(/Đã gửi duyệt/.test(await flash()), 'Gửi duyệt');
await click('Duyệt');
step(/Không có quyền/.test(await flash()), `Quản lý không được duyệt: ${await flash()}`);
// Chủ sở hữu duyệt + ký + áp dụng
await setRole('owner', '2026-12-16');
await page.goto(caseUrl);
await click('Duyệt');
step(/Đã duyệt/.test(await flash()), 'Chủ sở hữu duyệt');
await click('Xác nhận đã ký và lên lịch áp dụng');
step(/Đã xác nhận ký/.test(await flash()), 'Xác nhận ký');
await click('Áp dụng (tác vụ hệ thống)');
step(/Đã áp dụng/.test(await flash()), `Áp dụng: ${await flash()}`);
await page.screenshot({ path: `${OUT}/07-phu-luc-da-ap-dung.png`, fullPage: true });
await page.goto(`${BASE}/hop-dong/${xyz}`);
await page.screenshot({ path: `${OUT}/08-ho-so-va-lich-su.png`, fullPage: true });
const hist = await page.locator('.panel', { hasText: 'Hợp đồng gốc' }).innerText();
step(/v2/.test(hist) && /Điều chỉnh giá thuê/.test(hist), 'Lịch sử hợp đồng có v1 và v2 (PL-01)');
// Phụ lục seed của Công ty A hiệu lực 16/12: áp dụng trước ngày → báo lỗi, không ghi
await setRole('owner', '2026-12-10');
const caseA = sql("select id from lease_change_cases where idempotency_key='seed-case-a-expand'");
await page.goto(`${BASE}/phu-luc/${caseA}`);
await click('Áp dụng (tác vụ hệ thống)');
step(/Chưa đến ngày hiệu lực/.test(await flash()), `Áp dụng trước ngày hiệu lực bị chặn: ${await flash()}`);
await browser.close();
console.log(log.join('\n'));

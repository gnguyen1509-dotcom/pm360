# Triển khai demo PM360: Supabase (DB) + Vercel (web)

Dữ liệu là GIẢ LẬP. Chế độ demo cho phép chọn vai trò ở thanh trên, không phải đăng nhập an toàn: ai có link đều xem được dữ liệu demo.

## 1. Supabase
1. New project → Region: Southeast Asia (Singapore). Ghi lại Database Password.
2. SQL Editor → New query → dán toàn bộ `deploy/pm360_supabase_setup.sql` → Run. Kết quả cuối: `PM360: cài đặt xong | 38`.
3. Nút **Connect** → tab Connection string → chọn **Transaction pooler** (cổng 6543) → copy URI, thay `[YOUR-PASSWORD]` bằng mật khẩu DB.

## 2. Vercel
1. Add New → Project → Import repo `pm360` từ GitHub.
2. Root Directory: `web`. Framework: Next.js.
3. Environment Variables: `DATABASE_URL` = URI ở bước 1.3; `PM360_DEMO` = `1`.
4. Deploy.

Ghi chú kỹ thuật: Supabase không cấp superuser, nên tác vụ hệ thống (`asSystem`) và file seed đặt claim `service_role` trong transaction. Đã chạy thử toàn bộ migration + seed + e2e 14/14 bằng role không phải superuser (mô phỏng Supabase).

## 3. Bật đăng nhập thật (Supabase Auth), tắt chế độ demo
Cách nối tài khoản: người dùng PM360 (bảng `users`) được nối với tài khoản Supabase Auth **cùng email** ở lần đăng nhập đầu tiên (`users.auth_subject` = `auth.users.id`). Email không có trong bảng `users` (hoặc chưa xác nhận) sẽ bị từ chối. Quyền xem/sửa vẫn do RLS + vai trò trong PM360 quyết định.

1. Supabase → Authentication → Sign In / Providers: tắt **Allow new users to sign up** (chỉ chủ sở hữu tạo tài khoản).
2. Supabase → SQL Editor: đặt email thật cho người dùng PM360, ví dụ:
   ```sql
   UPDATE users SET email = 'email-cua-ban@gmail.com', display_name = 'Tên của bạn' WHERE email = 'owner@demo.local';
   -- quản lý tòa: WHERE email = 'manager@demo.local'; kế toán: WHERE email = 'accountant@demo.local'
   ```
3. Supabase → Authentication → Users → **Add user → Create new user**: nhập cùng email + mật khẩu, tick **Auto Confirm User**.
4. Supabase → Project Settings → API Keys: copy **Publishable key** (hoặc anon key). URL dự án: `https://<project-ref>.supabase.co`.
5. Vercel → Project → Settings → Environment Variables: thêm `SUPABASE_URL`, `SUPABASE_PUBLISHABLE_KEY`; **xóa** `PM360_DEMO`. Deployments → Redeploy.
6. Mở trang web → tự chuyển sang `/dang-nhap`.

Kiểm thử cục bộ: `node web/e2e/mock-auth.mjs` (Auth giả lập cổng 54321), chạy web không có `PM360_DEMO` với `SUPABASE_URL=http://localhost:54321 SUPABASE_PUBLISHABLE_KEY=test`, rồi `node web/e2e/auth.mjs` (15/15).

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

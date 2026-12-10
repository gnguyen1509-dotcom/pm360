# PM360 Web (Next.js 16, tiếng Việt)

Giao diện chạy trên các RPC/RLS đã kiểm thử của giai đoạn 1. Dữ liệu demo hoàn toàn giả lập.

## Chạy trên máy (miễn phí)
```bash
# 1. Tạo DB demo (từ thư mục gốc repo, cần PostgreSQL 15+ local)
npm run db:seed                       # tạo pm360_dev + dữ liệu giả lập
# 2. Web
cd web && cp .env.example .env.local  # sửa DATABASE_URL nếu cần
npm install && npm run build && npm start   # http://localhost:3000
# 3. Kiểm thử luồng giao diện (Chrome headless; sửa executablePath trong e2e/flow.mjs nếu cần)
npm run e2e
```

## Cách hoạt động
- Mỗi request chạy trong 1 transaction với `SET LOCAL ROLE authenticated` + JWT sub của người dùng → RLS và kiểm quyền RPC giống hệt Supabase.
- Đăng nhập thật bằng Supabase Auth (`/dang-nhap`, `proxy.ts` làm mới phiên). Tài khoản Auth nối với `users` theo email ở lần đăng nhập đầu (`auth_subject = auth.users.id`). Xem deploy/DEPLOY.md mục 3.
- `PM360_DEMO=1`: bỏ đăng nhập, chọn **vai trò demo** ở thanh trên (không an toàn, chỉ để trình diễn).
- "Áp dụng phụ lục" và "Sinh khoản thu" là tác vụ hệ thống (service role phía server), không chạy từ trình duyệt.

## Màn hình
| Đường dẫn | Màn hình |
|---|---|
| `/` | Tổng quan: khách / hợp đồng / phòng / diện tích tách riêng, lấp đầy, công nợ |
| `/so-do` | Sơ đồ phòng theo tầng, cùng màu + tên công ty cho phòng cùng khách |
| `/khach-thue` | Danh sách phòng theo khách thuê (nhiều hợp đồng, giá gói hiện 1 lần) |
| `/hop-dong/[id]` | Hồ sơ hợp đồng, công nợ, cọc, lịch sử thay đổi, nhật ký |
| `/hop-dong/[id]/dieu-chinh` | Mở rộng / thu hẹp / chuyển phòng / đổi giá / gia hạn / đổi cọc; nhập giá thỏa thuận; ngày nhận mặt bằng |
| `/phu-luc/[id]` | Xem trước chênh lệch, gửi duyệt / duyệt / trả lại / từ chối / ký / áp dụng / hủy |
| `/phu-luc` | Hàng đợi phụ lục & phê duyệt |

## Triển khai miễn phí (khi chủ sở hữu duyệt, môi trường dev/staging riêng)
Supabase Free (DB + Auth) + Vercel Hobby (Next.js). Chạy `supabase db push` với các migration, không chạy file shim local. Không đưa service role key ra trình duyệt.

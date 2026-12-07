# Property Manager 360 — V1.0.1 (Dynamic Leasing)

Phần mềm quản lý cho thuê. Giai đoạn 1: PostgreSQL schema, migration, RLS và nghiệp vụ Dynamic Leasing đã kiểm thử trên PostgreSQL thật.
Toàn bộ dữ liệu trong repo là **giả lập**. Không triển khai production, không nhập dữ liệu thật.

## Yêu cầu (miễn phí)
- PostgreSQL 15+ có `btree_gist`, `pgcrypto` (hoặc Supabase gói Free — migration đặt ở `supabase/migrations`)
- Node.js 20+

## Chạy kiểm thử
```bash
npm install
# PostgreSQL local (socket /tmp, user postgres). Đổi bằng PGHOST/PGPORT/PGUSER.
npm test            # migrate sạch → rollback → migrate lại, rồi chạy DL01–DL20 + kịch bản A–E
npm run db:seed     # tạo DB pm360_dev với dữ liệu demo giả lập
```

## Cấu trúc
- `supabase/migrations/` — migration theo thứ tự phụ thuộc (identity → tài sản → cho thuê → sổ → engine → RLS)
- `db/local/00_supabase_shim.sql` — chỉ cho Postgres local (Supabase đã có sẵn `auth.uid()` và các role)
- `db/seed/seed_demo.sql` — dữ liệu demo; `db/rollback/down_all.sql` — rollback (DB cô lập)
- `tests/` — kiểm thử Node `node:test` + `pg`
- `docs/PHASE1_REPORT.md` — báo cáo giai đoạn 1, quyết định cần chủ sở hữu duyệt

## Dùng với Supabase (khi chủ sở hữu duyệt)
1. Tạo project Supabase (dev riêng, không dùng production), `supabase link`, `supabase db push` (KHÔNG chạy file shim).
2. Map `users.auth_subject` = `auth.users.id`. Browser chỉ dùng anon key + JWT người dùng; RPC kiểm quyền và RLS.
3. Service role chỉ dùng phía server/job (sinh khoản thu, áp dụng phụ lục, ghi nhận doanh thu). Không đưa key vào Git.

## Mã lỗi RPC
`PM403` không có quyền/cấm sửa · `PM409` xung đột (trùng phòng, stale version, idempotency) · `PM422` dữ liệu sai · `PM423` kỳ kế toán khóa/chưa mở.

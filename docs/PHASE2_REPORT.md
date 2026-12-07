# PM360 V1.0.1 — Báo cáo giai đoạn 2: giao diện tiếng Việt

Ngày 07/12/2026 · Next.js 16.5 + React 19 · chạy trên DB demo giả lập `pm360_dev`.

## File đã thay đổi / tạo
- `web/` (mới): `app/layout.tsx`, `app/page.tsx`, `app/so-do`, `app/khach-thue`, `app/hop-dong`, `app/hop-dong/[id]`, `app/hop-dong/[id]/dieu-chinh`, `app/phu-luc`, `app/phu-luc/[id]`, `app/actions.ts`, `lib/db.ts`, `lib/demo.ts`, `lib/format.ts`, `components/Flash.tsx`, `e2e/flow.mjs`, `README.md`, `.env.example`.
- Migration bổ sung trong giai đoạn này (theo quyết định của chủ sở hữu): `0008` tính tiền từ ngày nhận mặt bằng, `0009` giá mới & hạn thanh toán theo ngày bàn giao + tiền vào TK công ty, `0010` tiền trả dư trừ vào phí ngoài tiền thuê, giữ phí khác khi lập phụ lục, cấp quyền đọc hàm as-of.
- `db/seed/seed_demo.sql`: thêm TK thanh toán công ty cho thuê, phí dịch vụ.

## Bảng dữ liệu cập nhật
Không thêm bảng. Đổi index `contract_charges_one_package_rent` (cho phép giá gói cũ có thời hạn đến ngày bàn giao). Thêm hàm: `app.case_handover_date`, `app.default_bank_account`, `app.cash_ledger_code`, `app.apply_prepaid_to_other_charges`, `fin_apply_prepaid_to_other_charges`.

## Chức năng hoàn thành (8 màn hình Nhiệm vụ 5)
1. Sơ đồ phòng theo tầng, as-of, trạng thái bằng chữ + màu (không chỉ dựa vào màu), phòng cùng khách cùng màu + tên công ty, click mở đúng hợp đồng.
2. Danh sách phòng theo khách thuê (1 khách nhiều hợp đồng; giá gói hiển thị 1 lần, phòng ghi "thuộc gói").
3. Hồ sơ hợp đồng (điều khoản as-of, cọc yêu cầu/thực giữ, công nợ từng chứng từ).
4–5. Màn hình điều chỉnh: mở rộng/thu hẹp/chuyển phòng/đổi giá/gia hạn/đổi cọc; kiểm tra phòng khả dụng theo cả khoảng ngày; giá riêng / trọn gói / thỏa thuận; ngày nhận mặt bằng; cách tính kỳ chuyển tiếp.
6. Xem trước: so sánh cũ/mới, chênh lệch các kỳ đã phát hành, dự báo 12 tháng, cọc.
7. Tạo và phê duyệt phụ lục: gửi duyệt, duyệt, trả lại, từ chối, xác nhận ký, áp dụng (tác vụ hệ thống), hủy trước hiệu lực có căn cứ.
8. Lịch sử thay đổi hợp đồng (mọi phiên bản, phòng, diện tích, giá, cọc) + nhật ký thao tác.
Dashboard tách: số khách distinct, số hợp đồng, số phòng leaf, diện tích đang thuê.

## Kết quả kiểm thử thực tế
- DB: `npm test` → migration rollback PASS, **30/30** test nghiệp vụ pass (`docs/test-output-phase1.txt`).
- Web: `tsc --noEmit` OK; `next build` OK (9 route).
- Luồng giao diện thật bằng Chrome headless (`web/e2e/flow.mjs`): **14/14 PASS** (`docs/test-output-phase2-ui.txt`), gồm: quản lý lập phụ lục → xem trước tháng 12 +258.065 ₫ (giá mới từ 16/12) → gửi duyệt → quản lý bấm duyệt bị từ chối (không có quyền) → chủ sở hữu duyệt → ký → áp dụng; áp dụng trước ngày hiệu lực bị chặn; sơ đồ 20/12 hiển thị 201 và 202 cùng Công ty A "thuộc gói". Ảnh chụp: `docs/screenshots/`.

## Chưa xử lý
- Chưa có đăng nhập thật (Supabase Auth); vai trò demo chuyển ở thanh trên.
- Chưa có màn hình tạo hợp đồng mới, khách thuê, thu tiền/phân bổ, nhận/hoàn cọc, khóa kỳ trên giao diện (đã có RPC + test ở DB).
- Chưa đính kèm chứng từ ký (documents/Storage), chưa xuất file phụ lục.
- Chưa triển khai lên Supabase/Vercel (không triển khai production theo yêu cầu).
- Các module V1.0 khác (HRM, chi phí, ngân sách/thuế, đầu tư, nhập liệu) chưa làm.

## Cần chủ sở hữu xác nhận
- Danh sách cột bổ sung so với từ điển dữ liệu (PHASE1_REPORT §7).
- Có tạo môi trường thử nghiệm miễn phí trên Supabase + Vercel (dữ liệu giả lập) để xem trên trình duyệt không, và có GitHub repo để đẩy mã không.

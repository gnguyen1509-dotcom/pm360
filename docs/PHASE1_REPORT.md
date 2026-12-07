# PM360 V1.0.1 — Báo cáo giai đoạn 1: PostgreSQL schema + Dynamic Leasing

Ngày: 07/12/2026 · Môi trường: PostgreSQL 16.15 local (DB cô lập `pm360_test`), dữ liệu giả lập 100%.

## 1. Rà soát hiện trạng
- Không có mã nguồn, repo, schema hay migration hiện hữu (project chưa gắn repo; SRS §14 ghi "Chưa có mã nguồn"). Vì vậy dựng mới theo thứ tự phụ thuộc trong CLAUDE.md, stack baseline: PostgreSQL/Supabase (migrations tương thích `supabase/migrations`), Next.js cho giao diện.
- Phạm vi giai đoạn này: nhóm identity/org/RLS, tài sản–mặt bằng, cho thuê (DL), và phần lõi sổ tài chính/thu tiền/cọc mà DL phụ thuộc. Các nhóm HRM, ngân sách/thuế/vốn, đầu tư/dữ liệu (≈96 bảng logic còn lại trong 134) **chưa làm**, không bị loại khỏi V1.0.

## 2. File đã tạo
| File | Nội dung |
|---|---|
| `supabase/migrations/20261207000100_identity_org.sql` | organizations, users, memberships, roles, permissions, user_roles, documents, approvals, audit_logs (append-only), helper quyền |
| `…000200_property_space.sql` | properties, user_scopes, floors, units (cây cha/con, leaf, hiệu lực, mã không trùng theo thời gian), unit_change_cases, unit_lineage |
| `…000300_leasing.sql` | tenants, leads, contracts, contract_versions, contract_units, contract_charges, reservations, occupancy_blocks (GiST exclusion), lease_change_cases, deposits, trigger bất biến phiên bản đã ký |
| `…000400_finance_ledger.sql` | ledger_accounts, accounting_periods, bank/cash_accounts, financial_events, journal_entries, journal_lines, receivables, receivable_items, payments, payment_allocations, deposit_transactions, posting engine |
| `…000500_leasing_engine.sql` | Engine tính nghĩa vụ theo ngày thực tế, dựng phiên bản, RPC hợp đồng/giữ chỗ/case DL, preview |
| `…000600_finance_engine.sql` | Phát hành, thanh toán, phân bổ, giải phân bổ, cọc, ghi nhận doanh thu, áp dụng phụ lục (delta), chia/gộp, báo cáo, sơ đồ as-of, dashboard |
| `…000700_rls.sql` | RLS default-deny, policy SELECT theo tổ chức/phạm vi, quyền EXECUTE |
| `db/local/00_supabase_shim.sql` | Chỉ cho local: role anon/authenticated/service_role + `auth.uid()` |
| `db/seed/seed_demo.sql` | Dữ liệu giả lập demo |
| `db/rollback/down_all.sql` | Rollback toàn bộ (chỉ DB cô lập) |
| `tests/*.test.mjs`, `scripts/*.sh` | Kiểm thử DL01–DL20, A–E, DB03/04/11, migration rollback |

38 bảng vật lý đã tạo (18 bảng trọng tâm của Nhiệm vụ 1 + bảng nền bắt buộc).

## 3. Ràng buộc chính đã thiết lập
- **FK ghép cùng tổ chức** `(organization_id, x_id)` mọi bảng nghiệp vụ; FK `(org, contract, version)` và `(org, property, unit)` để phòng/charge/case không tham chiếu chéo hợp đồng hoặc tài sản. ON DELETE RESTRICT.
- **Chống cho thuê trùng**: `occupancy_blocks` là nguồn duy nhất; `EXCLUDE USING gist (organization_id =, unit_id =, daterange [) &&) WHERE status IN (RESERVED, COMMITTED)`; chỉ đặt trên leaf vật lý (thuê cha → block mọi leaf); khóa `properties FOR UPDATE` theo thứ tự property → contract; hết hạn giữ chỗ được chuyển trạng thái trong transaction trước khi kiểm tra (không dùng now() trong index).
- **Phiên bản**: exclusion không chồng lấn các phiên bản SIGNED; trigger cấm sửa nội dung đã ký (chỉ đóng `effective_to` khi supersede/hủy có căn cứ); contract_units/charges của bản đã ký bất biến; tối đa 1 dòng RENT cấp hợp đồng cho giá gói.
- **Sổ**: financial_events/journal append-only, INSERT chỉ qua `app.post_event` (cờ phiên), kiểm tra cân bằng deferred, idempotency key + payload hash (retry trả kết quả cũ, payload khác → PM409), kỳ khóa → PM423.
- **Khoản thu**: generation_key duy nhất, dòng đã phát hành bất biến, tổng = tổng dòng (deferred), adjustment_key duy nhất, credit phải tham chiếu dòng gốc.
- **Thanh toán**: amount > 0 (không số âm), mã giao dịch ngân hàng duy nhất, khóa payment + receivable theo thứ tự id khi phân bổ, không vượt số dư hai bên, cùng khách/org/tiền tệ.
- **RLS**: bật trên toàn bộ 38 bảng; client chỉ SELECT theo membership + `user_scopes`/`property.all`; không có policy ghi → mọi ghi đi qua RPC SECURITY DEFINER có kiểm quyền; sổ cái chỉ người có `finance.read` + `property.all`.

## 4. Chức năng nghiệp vụ hoàn thành (SQL/RPC)
- Hợp đồng: tạo (version 1 + phòng + giá + hồ sơ cọc), gửi duyệt, duyệt (không tự duyệt), từ chối, ký (chuyển giữ chỗ → block cam kết cùng transaction), kích hoạt (kiểm cọc), hủy trước hiệu lực.
- Ba phương thức giá: `PER_UNIT` (giá riêng từng phòng), `PACKAGE` (1 dòng rent cấp hợp đồng), `SPECIAL` (thỏa thuận đặc biệt, cùng cơ chế gói + `terms_json`, `transition_overrides`).
- Case DL: mở rộng, thu hẹp, chuyển phòng, đổi giá, đổi thời hạn, đổi cọc, kết hợp; lên lịch tương lai; preview không side effect; DRAFT → PENDING_APPROVAL → APPROVED → SIGNED_SCHEDULED → APPLIED, nhánh RETURNED/REJECTED/CANCELLED/FAILED_RETRYABLE; optimistic version, idempotency, stale base → 409.
- Tài chính chuyển tiếp: tính theo ngày thực tế từng tháng, tách tại mọi mốc; NEXT_PERIOD; FIXED_AMOUNT; miễn thuê phòng mới (`rent_from`). Delta = nghĩa vụ mới − đã phát hành ròng theo tháng/loại phí; chứng từ điều chỉnh tăng (ADJUSTMENT) / giảm (CREDIT_NOTE, tham chiếu dòng gốc); phần đã phân bổ vượt → giải phân bổ thành tiền trả trước (không tự hoàn, không sửa payment); kỳ khóa → ghi vào kỳ mở, giữ kỳ dịch vụ gốc.
- Hạch toán: phát hành Nợ 131/Có 3387; ghi nhận theo kỳ Nợ 3387/Có 5113; thu tiền Nợ 112/Có 3388; phân bổ Nợ 3388/Có 131; cọc Nợ 112/Có 344 (không vào doanh thu); hoàn/khấu trừ cọc cần phê duyệt.
- Báo cáo: phân bổ giá gói theo diện tích/tỷ lệ (chỉ báo cáo, dư làm tròn dồn dòng cuối), sơ đồ phòng as-of, dashboard (khách / hợp đồng / phòng leaf distinct / diện tích không đếm cha-con 2 lần), điều khoản as-of, lịch sử phiên bản.
- Chia/gộp phòng: chặn khi còn cam kết/giữ chỗ tương lai; giữ mã cũ bằng `valid_to`, lineage.

## 5. Kết quả kiểm thử thực tế
Lệnh: `npm test` (= `scripts/test-migrations.sh` + `node --test tests/*.test.mjs`) trên PostgreSQL 16.15 thật. Đầu ra đầy đủ: `docs/test-output-phase1.txt`.
- Migration clean → rollback → migrate lại: **PASS** (38 → 0 → 38 bảng).
- **27/27 test pass**: DL01–DL20, kịch bản A–E, DB03/DB04 (phân bổ đồng thời), DB11 (sổ). Chạy lặp 3 lần đều pass.
- Có test đồng thời thật (2 kết nối song song): giữ chỗ cùng phòng, ký 2 HĐ cùng phòng, 2 phân bổ cùng payment → đúng một bên thành công, bên thua rollback.
- Có test cross-org và ngoài phạm vi bằng role `authenticated` + JWT sub giả lập (RLS + RPC từ chối, DML trực tiếp bị `42501`).

| Kịch bản | Kết quả đo được |
|---|---|
| A | 2 phòng, 45 m², 11.500.000/tháng, 1 khách, 1 HĐ |
| B | Tổng 10.000.000, đúng 1 dòng tiền thuê |
| C | Tháng 11: 7.750.000; chứng từ điều chỉnh +2.250.000; khoản 5.500.000 giữ nguyên |
| D | Điều chỉnh 11/2026 +2.250.000, 12/2026 +4.500.000, 01/2027 +4.500.000; số payment/allocation không đổi; kỳ 02–04/2027 sinh 30.000.000 đúng 1 lần |
| E | 201 trống từ 01/01/2027, 202 vẫn thuê, HĐ ACTIVE, giá 6.000.000; khách khác giữ chỗ 201 được |

## 6. Lỗi/hạn chế chưa xử lý
- Chưa có giao diện (giai đoạn 2) và API HTTP; RPC đã sẵn để gọi từ Next.js/Supabase.
- Chưa chạy trên Supabase thật (chỉ PostgreSQL local + shim `auth.uid()`); cần xác minh role `postgres` của Supabase có BYPASSRLS cho các hàm SECURITY DEFINER.
- Chưa làm: đảo thanh toán (reverse payment), hoàn tiền dư trả trước, thanh lý/đóng hợp đồng, cổng khách thuê (V2), RLS cho Storage, kiểm tra quyền theo từng tài liệu.
- Doanh thu ghi nhận khi đoạn dịch vụ (tháng) kết thúc; chưa ghi nhận theo ngày giữa tháng.
- `cash_accounts.custodian_employee_id`, `journal_lines.cost_center_id` chưa có FK (bảng employees/cost_centers thuộc migration HRM/ngân sách).
- Bảng logic còn lại (HRM, ngân sách/thuế/vốn, đầu tư/dữ liệu, chi phí/phải trả…) chưa tạo.

## 7. Đề xuất bổ sung so với từ điển logic (cần chủ sở hữu duyệt)
- `contracts.ends_before` (nửa mở) + `end_date` sinh tự động; `contracts.row_version`; `tenants.code`, `tenants.display_color`.
- `contract_versions.contract_ends_before` (thời hạn theo phiên bản để đổi thời hạn bằng phụ lục).
- `contract_units.property_id`, `receivables.property_id/kind/lease_change_case_id/issue_event_id` (để FK ghép, RLS và credit có dấu).
- `reservations.property_id/ends_before/idempotency_key`; `occupancy_blocks.released_reason`.
- `lease_change_cases.payload_json/payload_hash/last_error/row_version`.
- `payments.idempotency_key/payload_hash`; `payment_allocations.reversal_event_id/replaces_allocation_id/idempotency_key`; `deposit_transactions.event_id/idempotency_key`.

## 8. Quyết định chủ sở hữu (Kai, 07/12/2026) và trạng thái
| # | Điểm | Quyết định | Triển khai |
|---|---|---|---|
| 1 | Làm tròn kỳ chuyển tiếp | Làm tròn đến đồng | Giữ ROUND half-up về đồng cho từng đoạn ngày |
| 2 | Hạn thanh toán chứng từ điều chỉnh | Ngay thời điểm bàn giao phòng | Migration 0009: due_date = ngày bàn giao (không có thì ngày hiệu lực) |
| 3 | Giá tổng/thỏa thuận | Bổ sung sau khi hai bên thỏa thuận | Nhập trong phụ lục (case DL), chỉ có hiệu lực sau duyệt + ký |
| 4 | Tiền thuê kỳ tiếp theo / giá mới | Tính từ thời điểm nhận (bàn giao) mặt bằng thêm | Migration 0008/0009: phòng mới tính tiền từ handover_date; phòng đang thuê giữ giá cũ đến ngày bàn giao, giá mới/giá gói từ ngày bàn giao |
| 5 | Tài khoản kế toán | Vào tài khoản thanh toán của công ty cho thuê | Migration 0009: thu tiền thuê và cọc ghi Nợ TK ngân hàng của công ty (bank_accounts → ledger_account); seed TK 11211 |
| 6 | Khách trả dư | Trừ vào chi phí ngoài tiền thuê hàng tháng | Migration 0010: tiền dư (TK 3388) tự phân bổ vào phần phí dịch vụ/gửi xe/quản lý/khác của khoản thu đã phát hành khi sinh khoản thu; không trừ tiền thuê, không hoàn tiền |
| 7 | Cột bổ sung so với từ điển (mục 7) | Chưa trả lời | Cần xác nhận |

Kiểm thử sau thay đổi: 30/30 pass, migration rollback PASS (`docs/test-output-phase1.txt`).

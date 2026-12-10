-- PM360 V1.0.1 — cài đặt toàn bộ trên Supabase (SQL Editor). Dữ liệu demo là GIẢ LẬP.
-- Chạy 1 lần trên project Supabase MỚI. Gồm: 10 migration + dữ liệu demo.

-- ===== 20261207000100_identity_org.sql =====
-- PM360 V1.0.1 — Migration 0001: nền tảng identity / tổ chức / phân quyền / RLS helpers
-- Thứ tự theo CLAUDE.md: identity/org/RLS → property/lease/block → ledger/payment → ...
-- Quy ước: mọi bảng nghiệp vụ có organization_id NOT NULL + UNIQUE(organization_id,id)
-- để FK ghép (organization_id, x_id) chặn tham chiếu chéo tổ chức.

CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE SCHEMA IF NOT EXISTS app;   -- hàm nội bộ (helper, posting, nghiệp vụ)
GRANT USAGE ON SCHEMA app TO authenticated, service_role;

-- ---------------------------------------------------------------- danh mục toàn cục
CREATE TABLE organizations (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name        text NOT NULL CHECK (length(trim(name)) > 0),
  timezone    text NOT NULL DEFAULT 'Asia/Ho_Chi_Minh',
  currency    text NOT NULL DEFAULT 'VND' CHECK (currency = 'VND'),
  status      text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','SUSPENDED','CLOSED')),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE users (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  auth_subject  text NOT NULL UNIQUE,          -- = auth.users.id (Supabase Auth giữ mật khẩu/MFA)
  email         text,
  display_name  text NOT NULL,
  status        text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','DISABLED')),
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX users_email_uq ON users (lower(email)) WHERE email IS NOT NULL;

CREATE TABLE permissions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code        text NOT NULL UNIQUE,
  description text NOT NULL
);

-- ---------------------------------------------------------------- theo tổ chức
CREATE TABLE organization_memberships (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  user_id         uuid NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  status          text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','REVOKED')),
  joined_at       timestamptz NOT NULL DEFAULT now(),
  ended_at        timestamptz,
  UNIQUE (organization_id, user_id),
  UNIQUE (organization_id, id),
  CHECK (ended_at IS NULL OR ended_at >= joined_at)
);

CREATE TABLE roles (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  code            text NOT NULL,
  name            text NOT NULL,
  UNIQUE (organization_id, code),
  UNIQUE (organization_id, id)
);

CREATE TABLE role_permissions (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  role_id         uuid NOT NULL,
  permission_id   uuid NOT NULL REFERENCES permissions(id) ON DELETE RESTRICT,
  UNIQUE (role_id, permission_id),
  FOREIGN KEY (organization_id, role_id) REFERENCES roles(organization_id, id) ON DELETE RESTRICT
);

CREATE TABLE user_roles (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  user_id         uuid NOT NULL,
  role_id         uuid NOT NULL,
  UNIQUE (organization_id, user_id, role_id),
  FOREIGN KEY (organization_id, user_id) REFERENCES organization_memberships(organization_id, user_id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, role_id) REFERENCES roles(organization_id, id) ON DELETE RESTRICT
);

-- user_scopes cần properties → tạo ở migration 0002.

CREATE TABLE documents (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  entity_type     text NOT NULL,
  entity_id       uuid NOT NULL,
  file_name       text NOT NULL,
  storage_key     text NOT NULL,             -- khóa trong bucket private, không phải URL công khai
  mime_type       text NOT NULL,
  size            bigint NOT NULL CHECK (size >= 0),
  uploaded_by     uuid REFERENCES users(id) ON DELETE RESTRICT,
  version         integer NOT NULL DEFAULT 1 CHECK (version >= 1),
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  UNIQUE (organization_id, storage_key)
);

CREATE TABLE approvals (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  entity_type     text NOT NULL,
  entity_id       uuid NOT NULL,
  requested_by    uuid REFERENCES users(id) ON DELETE RESTRICT,
  approver_id     uuid REFERENCES users(id) ON DELETE RESTRICT,
  amount          numeric(20,0),
  status          text NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING','APPROVED','REJECTED','RETURNED')),
  reason          text,
  decided_at      timestamptz,
  entity_version  integer,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  CHECK (approver_id IS NULL OR requested_by IS NULL OR approver_id <> requested_by)  -- không tự duyệt
);

CREATE TABLE audit_logs (
  id              bigserial PRIMARY KEY,
  organization_id uuid REFERENCES organizations(id) ON DELETE RESTRICT,
  user_id         uuid REFERENCES users(id) ON DELETE RESTRICT,
  action          text NOT NULL,
  entity_type     text NOT NULL,
  entity_id       uuid,
  old_value_json  jsonb,
  new_value_json  jsonb,
  reason          text,
  ip_address      inet,
  created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audit_logs_entity_idx ON audit_logs (organization_id, entity_type, entity_id, created_at);

-- audit_logs append-only
CREATE FUNCTION app.forbid_mutation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'Bảng % là append-only / bất biến, không được % ', TG_TABLE_NAME, TG_OP
    USING ERRCODE = 'PM403';
END $$;
CREATE TRIGGER audit_logs_append_only BEFORE UPDATE OR DELETE ON audit_logs
  FOR EACH ROW EXECUTE FUNCTION app.forbid_mutation();

-- ---------------------------------------------------------------- helpers phân quyền
-- Ngữ cảnh "service": job/seed chạy phía server (superuser hoặc JWT role service_role, không có sub).
-- Browser KHÔNG BAO GIỜ được cấp service role.
CREATE FUNCTION app.is_service() RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT coalesce(
           (nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role') = 'service_role', false)
      OR coalesce(current_setting('request.jwt.claim.role', true) = 'service_role', false)
      OR (auth.uid() IS NULL AND (SELECT rolsuper FROM pg_roles WHERE rolname = session_user))
$$;

CREATE FUNCTION app.current_user_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT u.id FROM users u WHERE u.auth_subject = auth.uid()::text AND u.status = 'ACTIVE'
$$;

CREATE FUNCTION app.is_member(p_org uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM organization_memberships m
                 WHERE m.organization_id = p_org AND m.user_id = app.current_user_id() AND m.status = 'ACTIVE')
$$;

CREATE FUNCTION app.has_permission(p_org uuid, p_code text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT app.is_service() OR EXISTS (
    SELECT 1 FROM user_roles ur
    JOIN organization_memberships m ON m.organization_id = ur.organization_id AND m.user_id = ur.user_id AND m.status = 'ACTIVE'
    JOIN role_permissions rp ON rp.role_id = ur.role_id
    JOIN permissions p ON p.id = rp.permission_id
    WHERE ur.organization_id = p_org AND ur.user_id = app.current_user_id() AND p.code = p_code)
$$;

CREATE FUNCTION app.audit(p_org uuid, p_action text, p_entity_type text, p_entity_id uuid,
                          p_old jsonb, p_new jsonb, p_reason text DEFAULT NULL) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  INSERT INTO audit_logs (organization_id, user_id, action, entity_type, entity_id, old_value_json, new_value_json, reason)
  VALUES (p_org, app.current_user_id(), p_action, p_entity_type, p_entity_id, p_old, p_new, p_reason)
$$;

-- Danh mục quyền chuẩn (toàn cục)
INSERT INTO permissions (code, description) VALUES
  ('property.all',     'Truy cập mọi tài sản của tổ chức (chủ sở hữu)'),
  ('property.manage',  'Tạo/sửa tài sản, tầng, mặt bằng trong phạm vi'),
  ('lease.read',       'Xem khách thuê, hợp đồng, sơ đồ phòng trong phạm vi'),
  ('lease.manage',     'Lập hợp đồng, giữ chỗ, lập case điều chỉnh'),
  ('lease.approve',    'Duyệt hợp đồng / phụ lục (không tự duyệt)'),
  ('lease.sign',       'Xác nhận đã ký, lên lịch áp dụng'),
  ('finance.read',     'Xem khoản thu, thanh toán, công nợ, cọc, sổ'),
  ('finance.post',     'Phát hành khoản thu, ghi nhận/xác nhận/phân bổ thanh toán, cọc'),
  ('finance.approve',  'Duyệt hoàn cọc/khấu trừ, khóa kỳ'),
  ('admin.users',      'Quản trị người dùng và phân quyền');

-- ===== 20261207000200_property_space.sql =====
-- PM360 V1.0.1 — Migration 0002: tài sản / tầng / mặt bằng / phạm vi quyền / chia-gộp

CREATE TABLE properties (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id        uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  code                   text NOT NULL,
  name                   text NOT NULL,
  address                text,
  city                   text,
  type                   text NOT NULL DEFAULT 'BUILDING'
                         CHECK (type IN ('BUILDING','HOUSE','OFFICE','RETAIL','PROJECT','LAND','OTHER')),
  land_area              numeric(12,2) CHECK (land_area >= 0),
  floor_area             numeric(12,2) CHECK (floor_area >= 0),
  land_value             numeric(20,0) CHECK (land_value >= 0),
  investment_cost        numeric(20,0) CHECK (investment_cost >= 0),
  status                 text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('DRAFT','ACTIVE','SUSPENDED','EXITING','CLOSED','ARCHIVED')),
  ownership_status       text NOT NULL DEFAULT 'OWNED' CHECK (ownership_status IN ('OWNED','CO_OWNED','LEASED_IN','MANAGED_FOR_OTHERS','SOLD')),
  operational_status     text NOT NULL DEFAULT 'OPERATING' CHECK (operational_status IN ('PLANNING','CONSTRUCTION','OPERATING','SUSPENDED','CLOSED')),
  management_status      text NOT NULL DEFAULT 'MANAGING' CHECK (management_status IN ('MANAGING','EXITING','ENDED')),
  management_start_date  date,
  management_end_date    date,
  exit_reason            text,
  sale_price             numeric(20,0),
  archived_at            timestamptz,
  archived_by            uuid REFERENCES users(id) ON DELETE RESTRICT,
  deleted_at             timestamptz,
  deleted_by             uuid REFERENCES users(id) ON DELETE RESTRICT,
  row_version            integer NOT NULL DEFAULT 1,
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, code),
  UNIQUE (organization_id, id),
  CHECK (management_end_date IS NULL OR management_start_date IS NULL OR management_end_date >= management_start_date)
);

CREATE TABLE user_scopes (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  user_id         uuid NOT NULL,
  property_id     uuid NOT NULL,
  UNIQUE (organization_id, user_id, property_id),
  FOREIGN KEY (organization_id, user_id) REFERENCES organization_memberships(organization_id, user_id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, property_id) REFERENCES properties(organization_id, id) ON DELETE RESTRICT
);

-- Quyền truy cập 1 tài sản: thành viên active + (property.all hoặc có scope)
CREATE FUNCTION app.can_access_property(p_org uuid, p_property uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT app.is_service() OR (app.is_member(p_org) AND (
           app.has_permission(p_org, 'property.all')
        OR EXISTS (SELECT 1 FROM user_scopes s WHERE s.organization_id = p_org
                   AND s.user_id = app.current_user_id() AND s.property_id = p_property)))
$$;

-- Kiểm tra quyền + phạm vi; dùng trong mọi RPC ghi
CREATE FUNCTION app.assert_access(p_org uuid, p_property uuid, p_perm text) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF app.is_service() THEN RETURN; END IF;
  IF NOT app.is_member(p_org) OR NOT app.has_permission(p_org, p_perm)
     OR (p_property IS NOT NULL AND NOT app.can_access_property(p_org, p_property)) THEN
    RAISE EXCEPTION 'Không có quyền % trên tài sản/tổ chức này', p_perm USING ERRCODE = 'PM403';
  END IF;
END $$;

CREATE TABLE floors (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  property_id     uuid NOT NULL,
  code            text NOT NULL,
  name            text NOT NULL,
  level           integer NOT NULL,                 -- hầm dùng số âm
  area            numeric(12,2) CHECK (area >= 0),
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (property_id, code),
  UNIQUE (organization_id, id),
  UNIQUE (organization_id, property_id, id),
  FOREIGN KEY (organization_id, property_id) REFERENCES properties(organization_id, id) ON DELETE RESTRICT
);

CREATE TABLE units (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  uuid NOT NULL,
  property_id      uuid NOT NULL,
  floor_id         uuid,
  parent_unit_id   uuid,
  code             text NOT NULL,
  name             text NOT NULL,
  type             text NOT NULL DEFAULT 'ROOM'
                   CHECK (type IN ('WHOLE_BUILDING','FLOOR','APARTMENT','OFFICE','ROOM','RETAIL','PARKING','OTHER')),
  rentable_area    numeric(12,2) NOT NULL CHECK (rentable_area >= 0),
  asking_rent      numeric(20,0) CHECK (asking_rent >= 0),      -- giá chào, KHÔNG dùng để thu tiền
  operational_status text NOT NULL DEFAULT 'AVAILABLE'
                   CHECK (operational_status IN ('AVAILABLE','MAINTENANCE','OUT_OF_SERVICE')),
  description      text,
  valid_from       date NOT NULL DEFAULT DATE '2000-01-01',
  valid_to         date,                                         -- nửa mở: hết hiệu lực từ ngày này
  physical_leaf    boolean NOT NULL DEFAULT true,               -- chỉ leaf mới có occupancy_blocks
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  UNIQUE (organization_id, property_id, id),
  CHECK (valid_to IS NULL OR valid_to > valid_from),
  CHECK (parent_unit_id IS NULL OR parent_unit_id <> id),
  FOREIGN KEY (organization_id, property_id) REFERENCES properties(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, property_id, floor_id) REFERENCES floors(organization_id, property_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, property_id, parent_unit_id) REFERENCES units(organization_id, property_id, id) ON DELETE RESTRICT,
  -- Mã phòng không trùng trong cùng tài sản ở cùng thời điểm hiệu lực (giữ lịch sử mã khi chia/gộp)
  EXCLUDE USING gist (property_id WITH =, code WITH =, daterange(valid_from, valid_to, '[)') WITH &&)
);
CREATE INDEX units_floor_idx ON units (floor_id);
CREATE INDEX units_parent_idx ON units (parent_unit_id);

-- Cha phải là non-leaf; không vòng
CREATE FUNCTION app.units_tree_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_cycle boolean;
BEGIN
  IF NEW.parent_unit_id IS NOT NULL THEN
    IF (SELECT physical_leaf FROM units WHERE id = NEW.parent_unit_id) THEN
      RAISE EXCEPTION 'Đơn vị cha % đang là leaf vật lý; đặt physical_leaf=false trước', NEW.parent_unit_id USING ERRCODE = 'PM422';
    END IF;
    WITH RECURSIVE anc AS (
      SELECT parent_unit_id AS id FROM units WHERE id = NEW.parent_unit_id
      UNION SELECT u.parent_unit_id FROM units u JOIN anc ON u.id = anc.id WHERE u.parent_unit_id IS NOT NULL)
    SELECT EXISTS (SELECT 1 FROM anc WHERE id = NEW.id) INTO v_cycle;
    IF v_cycle THEN RAISE EXCEPTION 'Cây mặt bằng bị vòng' USING ERRCODE = 'PM422'; END IF;
  END IF;
  IF NEW.physical_leaf AND TG_OP = 'UPDATE' AND EXISTS (SELECT 1 FROM units c WHERE c.parent_unit_id = NEW.id) THEN
    RAISE EXCEPTION 'Đơn vị có đơn vị con không thể là leaf' USING ERRCODE = 'PM422';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER units_tree_check BEFORE INSERT OR UPDATE OF parent_unit_id, physical_leaf ON units
  FOR EACH ROW EXECUTE FUNCTION app.units_tree_check();

-- Các leaf vật lý thuộc 1 đơn vị (chính nó nếu là leaf), có hiệu lực giao với khoảng [from,to)
CREATE FUNCTION app.leaf_units(p_unit uuid, p_from date, p_to date) RETURNS SETOF uuid
LANGUAGE sql STABLE AS $$
  WITH RECURSIVE t AS (
    SELECT id, physical_leaf, valid_from, valid_to FROM units WHERE id = p_unit
    UNION ALL
    SELECT u.id, u.physical_leaf, u.valid_from, u.valid_to FROM units u JOIN t ON u.parent_unit_id = t.id)
  SELECT id FROM t
  WHERE physical_leaf AND daterange(valid_from, valid_to, '[)') && daterange(p_from, p_to, '[)')
$$;

CREATE TABLE unit_change_cases (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  property_id     uuid NOT NULL,
  type            text NOT NULL CHECK (type IN ('SPLIT','MERGE')),
  effective_date  date NOT NULL,
  status          text NOT NULL DEFAULT 'DRAFT' CHECK (status IN ('DRAFT','APPROVED','APPLIED','REJECTED','CANCELLED')),
  reason          text,
  payload_json    jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  FOREIGN KEY (organization_id, property_id) REFERENCES properties(organization_id, id) ON DELETE RESTRICT
);

CREATE TABLE unit_lineage (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  uuid NOT NULL,
  case_id          uuid NOT NULL,
  old_unit_id      uuid NOT NULL,
  new_unit_id      uuid NOT NULL,
  transferred_area numeric(12,2) NOT NULL CHECK (transferred_area >= 0),
  UNIQUE (case_id, old_unit_id, new_unit_id),
  CHECK (old_unit_id <> new_unit_id),
  FOREIGN KEY (organization_id, case_id) REFERENCES unit_change_cases(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, old_unit_id) REFERENCES units(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, new_unit_id) REFERENCES units(organization_id, id) ON DELETE RESTRICT
);

-- ===== 20261207000300_leasing.sql =====
-- PM360 V1.0.1 — Migration 0003: khách thuê / hợp đồng / phiên bản / phạm vi / giá / giữ chỗ / block / case DL

CREATE TABLE tenants (
  id                          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id             uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  code                        text NOT NULL,
  type                        text NOT NULL CHECK (type IN ('INDIVIDUAL','COMPANY')),
  name                        text NOT NULL CHECK (length(trim(name)) > 0),
  representative              text,
  phone                       text,
  email                       text,
  tax_code                    text,
  identification_no_encrypted bytea,             -- mã hóa phía server, không lưu plaintext
  address                     text,
  status                      text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','INACTIVE','BLACKLISTED')),
  display_color               text CHECK (display_color ~ '^#[0-9A-Fa-f]{6}$'),  -- màu nhận diện trên sơ đồ
  notes                       text,
  created_at                  timestamptz NOT NULL DEFAULT now(),
  updated_at                  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, code),
  UNIQUE (organization_id, id)
);
-- Không tạo trùng khách doanh nghiệp theo mã số thuế trong 1 tổ chức
CREATE UNIQUE INDEX tenants_tax_code_uq ON tenants (organization_id, tax_code) WHERE tax_code IS NOT NULL;

CREATE TABLE leads (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  name            text NOT NULL,
  phone           text,
  email           text,
  source          text,
  desired_unit_id uuid,
  budget          numeric(20,0),
  status          text NOT NULL DEFAULT 'NEW' CHECK (status IN ('NEW','CONTACTED','VIEWING','NEGOTIATING','WON','LOST')),
  assigned_to     uuid REFERENCES users(id) ON DELETE RESTRICT,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  FOREIGN KEY (organization_id, desired_unit_id) REFERENCES units(organization_id, id) ON DELETE RESTRICT
);

CREATE TABLE contracts (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  uuid NOT NULL,
  contract_no      text NOT NULL,
  property_id      uuid NOT NULL,
  tenant_id        uuid NOT NULL,
  signed_date      date,
  start_date       date NOT NULL,
  ends_before      date NOT NULL,                                   -- nửa mở
  end_date         date GENERATED ALWAYS AS (ends_before - 1) STORED, -- ngày cuối hiển thị (bao gồm)
  monthly_rent     numeric(20,0) NOT NULL DEFAULT 0 CHECK (monthly_rent >= 0),      -- CACHE, nguồn chuẩn = version
  deposit_required numeric(20,0) NOT NULL DEFAULT 0 CHECK (deposit_required >= 0),  -- CACHE
  currency         text NOT NULL DEFAULT 'VND' CHECK (currency = 'VND'),
  payment_cycle    integer NOT NULL CHECK (payment_cycle IN (1,3,6,12)),
  due_day          integer NOT NULL CHECK (due_day BETWEEN 1 AND 31),
  rent_free_days   integer NOT NULL DEFAULT 0 CHECK (rent_free_days >= 0),
  status           text NOT NULL DEFAULT 'DRAFT'
                   CHECK (status IN ('DRAFT','PENDING_APPROVAL','APPROVED','SIGNED','ACTIVE','TERMINATING','CLOSED','CANCELLED')),
  created_by       uuid REFERENCES users(id) ON DELETE RESTRICT,
  approved_by      uuid REFERENCES users(id) ON DELETE RESTRICT,
  row_version      integer NOT NULL DEFAULT 1,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, contract_no),
  UNIQUE (organization_id, id),
  UNIQUE (organization_id, id, property_id),
  CHECK (ends_before > start_date),
  CHECK (approved_by IS NULL OR created_by IS NULL OR approved_by <> created_by),
  FOREIGN KEY (organization_id, property_id) REFERENCES properties(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, tenant_id) REFERENCES tenants(organization_id, id) ON DELETE RESTRICT
);
CREATE INDEX contracts_tenant_idx ON contracts (organization_id, tenant_id);
CREATE INDEX contracts_property_idx ON contracts (organization_id, property_id);

CREATE TABLE contract_versions (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    uuid NOT NULL,
  contract_id        uuid NOT NULL,
  version_no         integer NOT NULL CHECK (version_no >= 1),
  amendment_no       text,
  amendment_type     text NOT NULL CHECK (amendment_type IN
                     ('INITIAL','EXPAND','SHRINK','MOVE','REPRICE','TERM_CHANGE','DEPOSIT_CHANGE','COMBINED')),
  pricing_method     text NOT NULL CHECK (pricing_method IN ('PER_UNIT','PACKAGE','SPECIAL')),
  total_monthly_rent numeric(20,0) NOT NULL CHECK (total_monthly_rent >= 0),
  deposit_required   numeric(20,0) NOT NULL CHECK (deposit_required >= 0),
  effective_date     date NOT NULL,
  effective_to       date,                       -- nửa mở; NULL = đến hết hợp đồng
  contract_ends_before date NOT NULL,            -- thời hạn HĐ theo phiên bản (đổi thời hạn = phiên bản mới)
  proration_method   text NOT NULL DEFAULT 'ACTUAL_DAYS' CHECK (proration_method IN ('ACTUAL_DAYS','NEXT_PERIOD','FIXED_AMOUNT')),
  terms_json         jsonb NOT NULL DEFAULT '{}'::jsonb,
  status             text NOT NULL DEFAULT 'DRAFT' CHECK (status IN ('DRAFT','APPROVED','SIGNED','CANCELLED')),
  approved_by        uuid REFERENCES users(id) ON DELETE RESTRICT,
  signed_document_id uuid,
  signed_at          timestamptz,
  created_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (contract_id, version_no),
  UNIQUE (organization_id, id),
  UNIQUE (organization_id, contract_id, id),
  CHECK (effective_to IS NULL OR effective_to > effective_date),
  CHECK (contract_ends_before > effective_date),
  CHECK (status <> 'SIGNED' OR signed_at IS NOT NULL),
  CHECK (jsonb_typeof(terms_json) = 'object'),
  FOREIGN KEY (organization_id, contract_id) REFERENCES contracts(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, signed_document_id) REFERENCES documents(organization_id, id) ON DELETE RESTRICT,
  -- khoảng hiệu lực các phiên bản đã ký không chồng lấn
  EXCLUDE USING gist (contract_id WITH =, daterange(effective_date, effective_to, '[)') WITH &&) WHERE (status = 'SIGNED')
);

CREATE TABLE contract_units (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id     uuid NOT NULL,
  contract_id         uuid NOT NULL,
  contract_version_id uuid NOT NULL,
  property_id         uuid NOT NULL,
  unit_id             uuid NOT NULL,
  start_date          date NOT NULL,
  ends_before         date NOT NULL,
  rented_area         numeric(12,2) NOT NULL CHECK (rented_area >= 0),
  status              text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','CANCELLED')),
  created_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (contract_version_id, unit_id, start_date),
  UNIQUE (organization_id, id),
  UNIQUE (organization_id, contract_version_id, id),
  CHECK (ends_before > start_date),
  FOREIGN KEY (organization_id, contract_id, contract_version_id) REFERENCES contract_versions(organization_id, contract_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, contract_id, property_id) REFERENCES contracts(organization_id, id, property_id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, property_id, unit_id) REFERENCES units(organization_id, property_id, id) ON DELETE RESTRICT,
  -- cùng phòng không xuất hiện 2 lần chồng lấn trong 1 snapshot
  EXCLUDE USING gist (contract_version_id WITH =, unit_id WITH =, daterange(start_date, ends_before, '[)') WITH &&)
);
CREATE INDEX contract_units_unit_idx ON contract_units (unit_id);

CREATE TABLE contract_charges (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id      uuid NOT NULL,
  contract_id          uuid NOT NULL,
  contract_version_id  uuid NOT NULL,
  contract_unit_id     uuid,                    -- NULL = cấp hợp đồng (giá gói / thỏa thuận)
  charge_type          text NOT NULL CHECK (charge_type IN ('RENT','SERVICE','PARKING','MANAGEMENT','OTHER')),
  amount               numeric(20,0) NOT NULL CHECK (amount >= 0),     -- số tiền/tháng
  calculation_method   text NOT NULL DEFAULT 'FIXED_MONTHLY' CHECK (calculation_method IN ('FIXED_MONTHLY')),
  frequency            text NOT NULL DEFAULT 'MONTHLY' CHECK (frequency IN ('MONTHLY')),
  effective_from       date NOT NULL,
  effective_to         date,
  report_allocation_json jsonb,                 -- CHỈ phục vụ báo cáo, không sinh phải thu
  created_at           timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  CHECK (effective_to IS NULL OR effective_to > effective_from),
  FOREIGN KEY (organization_id, contract_id, contract_version_id) REFERENCES contract_versions(organization_id, contract_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, contract_version_id, contract_unit_id) REFERENCES contract_units(organization_id, contract_version_id, id) ON DELETE RESTRICT
);
-- Giá gói: tối đa 1 dòng RENT cấp hợp đồng mỗi phiên bản
CREATE UNIQUE INDEX contract_charges_one_package_rent ON contract_charges (contract_version_id)
  WHERE charge_type = 'RENT' AND contract_unit_id IS NULL;
CREATE INDEX contract_charges_version_idx ON contract_charges (contract_version_id);

CREATE TABLE reservations (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  property_id     uuid NOT NULL,
  unit_id         uuid NOT NULL,
  tenant_id       uuid,
  lead_id         uuid,
  start_date      date NOT NULL,
  ends_before     date NOT NULL,
  expires_at      timestamptz NOT NULL,
  status          text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','CONVERTED','EXPIRED','CANCELLED')),
  idempotency_key text NOT NULL,
  created_by      uuid REFERENCES users(id) ON DELETE RESTRICT,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (organization_id, id),
  CHECK (ends_before > start_date),
  CHECK ((tenant_id IS NOT NULL)::int + (lead_id IS NOT NULL)::int = 1),
  FOREIGN KEY (organization_id, property_id, unit_id) REFERENCES units(organization_id, property_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, tenant_id) REFERENCES tenants(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, lead_id) REFERENCES leads(organization_id, id) ON DELETE RESTRICT
);
CREATE INDEX reservations_active_idx ON reservations (organization_id, status, expires_at) WHERE status = 'ACTIVE';

-- NGUỒN DUY NHẤT chống trùng chiếm dụng: block trên leaf vật lý, khoảng [starts_on, ends_before)
CREATE TABLE occupancy_blocks (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  uuid NOT NULL,
  property_id      uuid NOT NULL,
  unit_id          uuid NOT NULL,
  contract_unit_id uuid,
  reservation_id   uuid,
  starts_on        date NOT NULL,
  ends_before      date NOT NULL,
  status           text NOT NULL CHECK (status IN ('RESERVED','COMMITTED','RELEASED')),
  released_reason  text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  CHECK (ends_before > starts_on),
  CHECK ((contract_unit_id IS NOT NULL)::int + (reservation_id IS NOT NULL)::int = 1),   -- đúng 1 nguồn
  CHECK (status <> 'RESERVED' OR reservation_id IS NOT NULL),
  CHECK (status <> 'COMMITTED' OR contract_unit_id IS NOT NULL),
  FOREIGN KEY (organization_id, property_id, unit_id) REFERENCES units(organization_id, property_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, contract_unit_id) REFERENCES contract_units(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, reservation_id) REFERENCES reservations(organization_id, id) ON DELETE RESTRICT,
  CONSTRAINT occupancy_no_overlap EXCLUDE USING gist
    (organization_id WITH =, unit_id WITH =, daterange(starts_on, ends_before, '[)') WITH &&)
    WHERE (status IN ('RESERVED','COMMITTED'))
);
CREATE INDEX occupancy_blocks_cu_idx ON occupancy_blocks (contract_unit_id);
CREATE INDEX occupancy_blocks_res_idx ON occupancy_blocks (reservation_id);
CREATE INDEX occupancy_blocks_prop_idx ON occupancy_blocks (organization_id, property_id, status);

-- Block chỉ trên leaf vật lý còn hiệu lực trong toàn khoảng
CREATE FUNCTION app.occupancy_leaf_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE u units;
BEGIN
  IF NEW.status = 'RELEASED' THEN RETURN NEW; END IF;
  SELECT * INTO u FROM units WHERE id = NEW.unit_id;
  IF NOT u.physical_leaf THEN
    RAISE EXCEPTION 'Block chỉ được đặt trên đơn vị leaf vật lý (%).', u.code USING ERRCODE = 'PM422';
  END IF;
  IF NEW.starts_on < u.valid_from OR (u.valid_to IS NOT NULL AND NEW.ends_before > u.valid_to) THEN
    RAISE EXCEPTION 'Phòng % không còn hiệu lực vật lý trong khoảng [%, %)', u.code, NEW.starts_on, NEW.ends_before USING ERRCODE = 'PM409';
  END IF;
  IF u.operational_status <> 'AVAILABLE' AND TG_OP = 'INSERT' THEN
    RAISE EXCEPTION 'Phòng % đang ở trạng thái vận hành %', u.code, u.operational_status USING ERRCODE = 'PM409';
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END $$;
CREATE TRIGGER occupancy_leaf_check BEFORE INSERT OR UPDATE ON occupancy_blocks
  FOR EACH ROW EXECUTE FUNCTION app.occupancy_leaf_check();

CREATE TABLE lease_change_cases (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  contract_id     uuid NOT NULL,
  type            text NOT NULL CHECK (type IN ('EXPAND','SHRINK','MOVE','REPRICE','TERM_CHANGE','DEPOSIT_CHANGE','COMBINED')),
  effective_date  date NOT NULL,
  base_version_id uuid NOT NULL,
  version_id      uuid,
  status          text NOT NULL DEFAULT 'DRAFT' CHECK (status IN
                  ('DRAFT','PENDING_APPROVAL','APPROVED','SIGNED_SCHEDULED','APPLIED','RETURNED','REJECTED','CANCELLED','FAILED_RETRYABLE')),
  reason          text,
  requested_by    uuid REFERENCES users(id) ON DELETE RESTRICT,
  approved_by     uuid REFERENCES users(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL,
  payload_json    jsonb NOT NULL,
  payload_hash    text NOT NULL,
  preview_json    jsonb,                          -- ảnh chụp lúc gửi duyệt; KHÔNG phải nguồn ghi sổ
  last_error      text,
  applied_at      timestamptz,
  row_version     integer NOT NULL DEFAULT 1,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (organization_id, id),
  CHECK (approved_by IS NULL OR requested_by IS NULL OR approved_by <> requested_by),
  FOREIGN KEY (organization_id, contract_id) REFERENCES contracts(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, contract_id, base_version_id) REFERENCES contract_versions(organization_id, contract_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, contract_id, version_id) REFERENCES contract_versions(organization_id, contract_id, id) ON DELETE RESTRICT
);
CREATE INDEX lease_change_cases_contract_idx ON lease_change_cases (contract_id, status);

CREATE TABLE deposits (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  contract_id     uuid NOT NULL,
  required_amount numeric(20,0) NOT NULL DEFAULT 0 CHECK (required_amount >= 0),  -- CACHE theo phiên bản hiệu lực
  currency        text NOT NULL DEFAULT 'VND' CHECK (currency = 'VND'),
  status          text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','SETTLED','CLOSED')),
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (contract_id),                        -- 1 hồ sơ cọc / hợp đồng
  UNIQUE (organization_id, id),
  FOREIGN KEY (organization_id, contract_id) REFERENCES contracts(organization_id, id) ON DELETE RESTRICT
);

-- ------------------------------------------------ bất biến phiên bản đã ký
CREATE FUNCTION app.contract_version_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status IN ('SIGNED') THEN RAISE EXCEPTION 'Không xóa phiên bản đã ký' USING ERRCODE = 'PM403'; END IF;
    RETURN OLD;
  END IF;
  IF OLD.status = 'SIGNED' THEN
    -- chỉ được: đóng effective_to (supersede) hoặc hủy trước hiệu lực (qua RPC có lý do)
    IF (to_jsonb(NEW) - 'effective_to' - 'status') <> (to_jsonb(OLD) - 'effective_to' - 'status') THEN
      RAISE EXCEPTION 'Nội dung phiên bản đã ký là bất biến' USING ERRCODE = 'PM403';
    END IF;
    IF NEW.status NOT IN ('SIGNED','CANCELLED') THEN
      RAISE EXCEPTION 'Chuyển trạng thái phiên bản đã ký không hợp lệ' USING ERRCODE = 'PM422';
    END IF;
  END IF;
  IF OLD.status = 'CANCELLED' THEN RAISE EXCEPTION 'Phiên bản đã hủy là bất biến' USING ERRCODE = 'PM403'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER contract_versions_guard BEFORE UPDATE OR DELETE ON contract_versions
  FOR EACH ROW EXECUTE FUNCTION app.contract_version_guard();

CREATE FUNCTION app.version_child_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_status text;
BEGIN
  SELECT status INTO v_status FROM contract_versions
   WHERE id = CASE WHEN TG_OP = 'DELETE' THEN OLD.contract_version_id ELSE NEW.contract_version_id END;
  IF v_status IN ('SIGNED','CANCELLED') THEN
    RAISE EXCEPTION 'Không sửa % của phiên bản đã ký/hủy', TG_TABLE_NAME USING ERRCODE = 'PM403';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER contract_units_guard BEFORE INSERT OR UPDATE OR DELETE ON contract_units
  FOR EACH ROW EXECUTE FUNCTION app.version_child_guard();
CREATE TRIGGER contract_charges_guard BEFORE INSERT OR UPDATE OR DELETE ON contract_charges
  FOR EACH ROW EXECUTE FUNCTION app.version_child_guard();

-- ===== 20261207000400_finance_ledger.sql =====
-- PM360 V1.0.1 — Migration 0004: sổ tài chính tập trung + khoản thu + thanh toán + phân bổ + cọc

CREATE TABLE ledger_accounts (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  code            text NOT NULL,
  name            text NOT NULL,
  account_type    text NOT NULL CHECK (account_type IN ('ASSET','LIABILITY','EQUITY','REVENUE','EXPENSE')),
  currency        text NOT NULL DEFAULT 'VND' CHECK (currency = 'VND'),
  active          boolean NOT NULL DEFAULT true,
  UNIQUE (organization_id, code),
  UNIQUE (organization_id, id)
);

CREATE TABLE accounting_periods (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  start_date      date NOT NULL,
  end_date        date NOT NULL,                       -- bao gồm
  status          text NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','LOCKED')),
  locked_by       uuid REFERENCES users(id) ON DELETE RESTRICT,
  locked_at       timestamptz,
  UNIQUE (organization_id, id),
  CHECK (end_date >= start_date),
  CHECK (status = 'OPEN' OR locked_at IS NOT NULL),
  EXCLUDE USING gist (organization_id WITH =, daterange(start_date, end_date, '[]') WITH &&)
);

CREATE TABLE bank_accounts (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id      uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bank_name            text NOT NULL,
  account_no_encrypted bytea,
  account_holder       text NOT NULL,
  currency             text NOT NULL DEFAULT 'VND',
  status               text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','CLOSED')),
  ledger_account_id    uuid NOT NULL,
  UNIQUE (organization_id, id),
  FOREIGN KEY (organization_id, ledger_account_id) REFERENCES ledger_accounts(organization_id, id) ON DELETE RESTRICT
);

-- cash_accounts.custodian_employee_id → employees: FK bổ sung ở migration HRM (chưa có bảng employees)
CREATE TABLE cash_accounts (
  id                    uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id       uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  property_id           uuid,
  ledger_account_id     uuid NOT NULL,
  custodian_employee_id uuid,
  code                  text NOT NULL,
  currency              text NOT NULL DEFAULT 'VND',
  status                text NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','CLOSED')),
  UNIQUE (organization_id, code),
  UNIQUE (organization_id, id),
  FOREIGN KEY (organization_id, property_id) REFERENCES properties(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, ledger_account_id) REFERENCES ledger_accounts(organization_id, id) ON DELETE RESTRICT
);

CREATE TABLE financial_events (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  source_type     text NOT NULL CHECK (source_type IN
                  ('RECEIVABLE','RECEIVABLE_ITEM','PAYMENT','PAYMENT_ALLOCATION','DEPOSIT_TRANSACTION','LEASE_CHANGE_CASE','REVENUE_RECOGNITION','MANUAL')),
  source_id       uuid NOT NULL,
  event_type      text NOT NULL,
  idempotency_key text NOT NULL,
  payload_hash    text NOT NULL,
  effective_date  date NOT NULL,
  status          text NOT NULL DEFAULT 'POSTED' CHECK (status IN ('POSTED')),
  created_by      uuid REFERENCES users(id) ON DELETE RESTRICT,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (organization_id, id)
);
CREATE INDEX financial_events_source_idx ON financial_events (organization_id, source_type, source_id);

CREATE TABLE journal_entries (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  event_id        uuid NOT NULL,
  period_id       uuid NOT NULL,
  entry_date      date NOT NULL,
  currency        text NOT NULL DEFAULT 'VND',
  status          text NOT NULL DEFAULT 'POSTED' CHECK (status IN ('POSTED')),
  reversal_of_id  uuid,
  posted_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (event_id, currency),                         -- 1 bút toán / sự kiện / tiền tệ
  UNIQUE (organization_id, id),
  FOREIGN KEY (organization_id, event_id) REFERENCES financial_events(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, period_id) REFERENCES accounting_periods(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, reversal_of_id) REFERENCES journal_entries(organization_id, id) ON DELETE RESTRICT
);

-- cost_center_id → cost_centers: FK bổ sung ở migration ngân sách (chưa có bảng cost_centers)
CREATE TABLE journal_lines (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  entry_id        uuid NOT NULL,
  account_id      uuid NOT NULL,
  cost_center_id  uuid,
  debit           numeric(20,0) NOT NULL DEFAULT 0 CHECK (debit >= 0),
  credit          numeric(20,0) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  description     text,
  property_id     uuid,
  CHECK ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0)),   -- đúng 1 vế dương
  FOREIGN KEY (organization_id, entry_id) REFERENCES journal_entries(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, account_id) REFERENCES ledger_accounts(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, property_id) REFERENCES properties(organization_id, id) ON DELETE RESTRICT
);
CREATE INDEX journal_lines_entry_idx ON journal_lines (entry_id);
CREATE INDEX journal_lines_account_idx ON journal_lines (organization_id, account_id);

-- ---------------------------------------------------------------- khoản phải thu
-- Bổ sung so với từ điển logic (đề xuất, cần chủ sở hữu duyệt): cột kind, lease_change_case_id,
-- tenant_id/property_id (denormalize có FK ghép) và issue_event_id để hỗ trợ credit có dấu.
CREATE TABLE receivables (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id      uuid NOT NULL,
  contract_id          uuid NOT NULL,
  property_id          uuid NOT NULL,
  kind                 text NOT NULL DEFAULT 'INVOICE' CHECK (kind IN ('INVOICE','ADJUSTMENT','CREDIT_NOTE')),
  receivable_no        text NOT NULL,
  period_start         date NOT NULL,
  period_end           date NOT NULL,              -- bao gồm
  due_date             date NOT NULL,
  total_amount         numeric(20,0) NOT NULL DEFAULT 0,
  currency             text NOT NULL DEFAULT 'VND' CHECK (currency = 'VND'),
  status               text NOT NULL DEFAULT 'DRAFT' CHECK (status IN ('DRAFT','ISSUED','CANCELLED')),
  issued_at            timestamptz,
  generation_key       text,                       -- khoản thu định kỳ
  lease_change_case_id uuid,                       -- chứng từ điều chỉnh từ case DL
  issue_event_id       uuid,
  created_at           timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, receivable_no),
  UNIQUE (organization_id, generation_key),
  UNIQUE (organization_id, lease_change_case_id, kind),
  UNIQUE (organization_id, id),
  CHECK (period_end >= period_start),
  CHECK (kind <> 'INVOICE' OR total_amount >= 0),
  CHECK (kind <> 'ADJUSTMENT' OR total_amount >= 0),
  CHECK (kind <> 'CREDIT_NOTE' OR total_amount <= 0),
  CHECK (kind = 'INVOICE' OR lease_change_case_id IS NOT NULL),
  CHECK (status <> 'ISSUED' OR (issued_at IS NOT NULL AND issue_event_id IS NOT NULL)),
  FOREIGN KEY (organization_id, contract_id, property_id) REFERENCES contracts(organization_id, id, property_id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, lease_change_case_id) REFERENCES lease_change_cases(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, issue_event_id) REFERENCES financial_events(organization_id, id) ON DELETE RESTRICT
);
CREATE INDEX receivables_contract_idx ON receivables (contract_id, period_start);

CREATE TABLE receivable_items (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id      uuid NOT NULL,
  receivable_id        uuid NOT NULL,
  charge_type          text NOT NULL,
  description          text NOT NULL,
  quantity             numeric(12,4) NOT NULL DEFAULT 1,
  unit_price           numeric(20,0) NOT NULL,
  amount               numeric(20,0) NOT NULL,       -- có dấu: âm = giảm nghĩa vụ (credit)
  source_id            uuid,
  contract_charge_id   uuid,
  lease_change_case_id uuid,
  original_item_id     uuid,
  service_from         date,
  service_ends_before  date,
  adjustment_key       text,
  created_at           timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, id),
  CHECK (service_ends_before IS NULL OR service_from IS NULL OR service_ends_before > service_from),
  CHECK (amount >= 0 OR original_item_id IS NOT NULL),            -- credit phải tham chiếu dòng gốc
  CHECK (lease_change_case_id IS NULL OR adjustment_key IS NOT NULL),
  FOREIGN KEY (organization_id, receivable_id) REFERENCES receivables(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, contract_charge_id) REFERENCES contract_charges(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, lease_change_case_id) REFERENCES lease_change_cases(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, original_item_id) REFERENCES receivable_items(organization_id, id) ON DELETE RESTRICT
);
CREATE UNIQUE INDEX receivable_items_adjkey_uq ON receivable_items (organization_id, adjustment_key) WHERE adjustment_key IS NOT NULL;
CREATE INDEX receivable_items_rcv_idx ON receivable_items (receivable_id);
CREATE INDEX receivable_items_orig_idx ON receivable_items (original_item_id);

-- ---------------------------------------------------------------- thanh toán
CREATE TABLE payments (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  tenant_id       uuid NOT NULL,
  payment_date    date NOT NULL,
  amount          numeric(20,0) NOT NULL CHECK (amount > 0),     -- không dùng số âm trong payments
  currency        text NOT NULL DEFAULT 'VND' CHECK (currency = 'VND'),
  method          text NOT NULL CHECK (method IN ('BANK_TRANSFER','CASH','OTHER')),
  transaction_ref text,
  bank_account_id uuid,
  cash_account_id uuid,
  status          text NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING','VERIFIED','REJECTED','REVERSED')),
  recorded_by     uuid REFERENCES users(id) ON DELETE RESTRICT,
  verified_by     uuid REFERENCES users(id) ON DELETE RESTRICT,
  reversal_of_id  uuid,
  event_id        uuid,
  idempotency_key text NOT NULL,
  payload_hash    text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (organization_id, id),
  CHECK (status <> 'VERIFIED' OR event_id IS NOT NULL),
  FOREIGN KEY (organization_id, tenant_id) REFERENCES tenants(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, bank_account_id) REFERENCES bank_accounts(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, cash_account_id) REFERENCES cash_accounts(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, reversal_of_id) REFERENCES payments(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, event_id) REFERENCES financial_events(organization_id, id) ON DELETE RESTRICT
);
-- Một mã giao dịch ngân hàng chỉ ghi nhận một lần (BR05)
CREATE UNIQUE INDEX payments_txref_uq ON payments (organization_id, transaction_ref)
  WHERE transaction_ref IS NOT NULL AND status <> 'REJECTED';
CREATE INDEX payments_tenant_idx ON payments (organization_id, tenant_id);

CREATE TABLE payment_allocations (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id        uuid NOT NULL,
  payment_id             uuid NOT NULL,
  receivable_id          uuid NOT NULL,
  amount                 numeric(20,0) NOT NULL CHECK (amount > 0),
  effective_date         date NOT NULL,
  event_id               uuid NOT NULL,
  reversed_at            timestamptz,
  reversal_event_id      uuid,
  replaces_allocation_id uuid,                     -- giải phân bổ một phần: dòng mới thay dòng cũ
  idempotency_key        text NOT NULL,
  created_at             timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (organization_id, id),
  CHECK ((reversed_at IS NULL) = (reversal_event_id IS NULL)),
  FOREIGN KEY (organization_id, payment_id) REFERENCES payments(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, receivable_id) REFERENCES receivables(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, event_id) REFERENCES financial_events(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, reversal_event_id) REFERENCES financial_events(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, replaces_allocation_id) REFERENCES payment_allocations(organization_id, id) ON DELETE RESTRICT
);
CREATE INDEX payment_allocations_rcv_idx ON payment_allocations (receivable_id) WHERE reversed_at IS NULL;
CREATE INDEX payment_allocations_pay_idx ON payment_allocations (payment_id) WHERE reversed_at IS NULL;

-- ---------------------------------------------------------------- cọc (subledger riêng)
CREATE TABLE deposit_transactions (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  deposit_id      uuid NOT NULL,
  type            text NOT NULL CHECK (type IN ('RECEIVE','REFUND','DEDUCT')),
  amount          numeric(20,0) NOT NULL CHECK (amount > 0),
  date            date NOT NULL,
  payment_id      uuid,
  receivable_id   uuid,
  approval_id     uuid,
  document_id     uuid,
  event_id        uuid NOT NULL,
  idempotency_key text NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (organization_id, id),
  CHECK (type <> 'DEDUCT' OR receivable_id IS NOT NULL),
  CHECK (type = 'RECEIVE' OR approval_id IS NOT NULL),        -- hoàn/khấu trừ phải có duyệt
  FOREIGN KEY (organization_id, deposit_id) REFERENCES deposits(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, payment_id) REFERENCES payments(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, receivable_id) REFERENCES receivables(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, approval_id) REFERENCES approvals(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, document_id) REFERENCES documents(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, event_id) REFERENCES financial_events(organization_id, id) ON DELETE RESTRICT
);

-- ================================================================ POSTING ENGINE
-- Sổ append-only: cấm UPDATE/DELETE; INSERT chỉ qua app.post_event (cờ phiên app.posting)
CREATE TRIGGER financial_events_immutable BEFORE UPDATE OR DELETE ON financial_events
  FOR EACH ROW EXECUTE FUNCTION app.forbid_mutation();
CREATE TRIGGER journal_entries_immutable BEFORE UPDATE OR DELETE ON journal_entries
  FOR EACH ROW EXECUTE FUNCTION app.forbid_mutation();
CREATE TRIGGER journal_lines_immutable BEFORE UPDATE OR DELETE ON journal_lines
  FOR EACH ROW EXECUTE FUNCTION app.forbid_mutation();

CREATE FUNCTION app.ledger_insert_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF coalesce(current_setting('app.posting', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Cấm DML trực tiếp vào %: dùng app.post_event', TG_TABLE_NAME USING ERRCODE = 'PM403';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER financial_events_insert_guard BEFORE INSERT ON financial_events FOR EACH ROW EXECUTE FUNCTION app.ledger_insert_guard();
CREATE TRIGGER journal_entries_insert_guard  BEFORE INSERT ON journal_entries  FOR EACH ROW EXECUTE FUNCTION app.ledger_insert_guard();
CREATE TRIGGER journal_lines_insert_guard    BEFORE INSERT ON journal_lines    FOR EACH ROW EXECUTE FUNCTION app.ledger_insert_guard();

-- Cân bằng Nợ/Có kiểm tra deferred tại commit
CREATE FUNCTION app.journal_balance_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE d numeric; c numeric;
BEGIN
  SELECT coalesce(sum(debit),0), coalesce(sum(credit),0) INTO d, c FROM journal_lines WHERE entry_id = NEW.entry_id;
  IF d <> c OR d = 0 THEN
    RAISE EXCEPTION 'Bút toán % mất cân bằng (Nợ %, Có %)', NEW.entry_id, d, c USING ERRCODE = 'PM422';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER journal_lines_balanced AFTER INSERT ON journal_lines
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION app.journal_balance_check();

CREATE FUNCTION app.account_id(p_org uuid, p_code text) RETURNS uuid LANGUAGE plpgsql STABLE AS $$
DECLARE v uuid;
BEGIN
  SELECT id INTO v FROM ledger_accounts WHERE organization_id = p_org AND code = p_code AND active;
  IF v IS NULL THEN RAISE EXCEPTION 'Thiếu tài khoản sổ % cho tổ chức', p_code USING ERRCODE = 'PM422'; END IF;
  RETURN v;
END $$;

CREATE FUNCTION app.open_period_id(p_org uuid, p_date date) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v accounting_periods;
BEGIN
  SELECT * INTO v FROM accounting_periods
   WHERE organization_id = p_org AND p_date BETWEEN start_date AND end_date FOR SHARE;
  IF v.id IS NULL THEN RAISE EXCEPTION 'Chưa mở kỳ kế toán cho ngày %', p_date USING ERRCODE = 'PM423'; END IF;
  IF v.status <> 'OPEN' THEN RAISE EXCEPTION 'Kỳ kế toán chứa ngày % đã khóa', p_date USING ERRCODE = 'PM423'; END IF;
  RETURN v.id;
END $$;

-- Ghi 1 sự kiện tài chính đúng 1 lần.
-- p_lines: [{"account":"131","debit":..,"credit":..,"description":..,"property_id":..}]
-- Retry cùng key + cùng payload → trả event cũ; khác payload → PM409.
CREATE FUNCTION app.post_event(p_org uuid, p_source_type text, p_source_id uuid, p_event_type text,
                               p_key text, p_date date, p_lines jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_hash text; v_ev financial_events; v_entry uuid; v_period uuid; l jsonb;
BEGIN
  v_hash := md5(p_source_type || '|' || p_source_id || '|' || p_event_type || '|' || p_date || '|' || p_lines::text);
  SELECT * INTO v_ev FROM financial_events WHERE organization_id = p_org AND idempotency_key = p_key;
  IF FOUND THEN
    IF v_ev.payload_hash <> v_hash THEN
      RAISE EXCEPTION 'Idempotency key % đã dùng với payload khác', p_key USING ERRCODE = 'PM409';
    END IF;
    RETURN v_ev.id;
  END IF;
  v_period := app.open_period_id(p_org, p_date);
  PERFORM set_config('app.posting', 'on', true);
  INSERT INTO financial_events (organization_id, source_type, source_id, event_type, idempotency_key, payload_hash, effective_date, created_by)
  VALUES (p_org, p_source_type, p_source_id, p_event_type, p_key, v_hash, p_date, app.current_user_id())
  RETURNING * INTO v_ev;
  INSERT INTO journal_entries (organization_id, event_id, period_id, entry_date)
  VALUES (p_org, v_ev.id, v_period, p_date) RETURNING id INTO v_entry;
  FOR l IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    IF coalesce((l->>'debit')::numeric,0) = 0 AND coalesce((l->>'credit')::numeric,0) = 0 THEN CONTINUE; END IF;
    INSERT INTO journal_lines (organization_id, entry_id, account_id, debit, credit, description, property_id)
    VALUES (p_org, v_entry, app.account_id(p_org, l->>'account'),
            coalesce((l->>'debit')::numeric,0), coalesce((l->>'credit')::numeric,0),
            l->>'description', nullif(l->>'property_id','')::uuid);
  END LOOP;
  PERFORM set_config('app.posting', 'off', true);
  RETURN v_ev.id;
END $$;

-- 2 dòng đối ứng; số âm tự đảo vế
CREATE FUNCTION app.pair(p_dr text, p_cr text, p_amount numeric, p_desc text, p_property uuid) RETURNS jsonb
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN p_amount >= 0 THEN
    jsonb_build_array(
      jsonb_build_object('account', p_dr, 'debit', p_amount, 'credit', 0, 'description', p_desc, 'property_id', p_property),
      jsonb_build_object('account', p_cr, 'debit', 0, 'credit', p_amount, 'description', p_desc, 'property_id', p_property))
  ELSE
    jsonb_build_array(
      jsonb_build_object('account', p_cr, 'debit', -p_amount, 'credit', 0, 'description', p_desc, 'property_id', p_property),
      jsonb_build_object('account', p_dr, 'debit', 0, 'credit', -p_amount, 'description', p_desc, 'property_id', p_property))
  END
$$;

-- Khoản thu đã phát hành: không sửa dòng, không sửa số tiền
CREATE FUNCTION app.receivable_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status <> 'DRAFT' THEN RAISE EXCEPTION 'Không xóa khoản thu đã phát hành' USING ERRCODE = 'PM403'; END IF;
    RETURN OLD;
  END IF;
  IF OLD.status = 'ISSUED' AND (to_jsonb(NEW) - 'status') <> (to_jsonb(OLD) - 'status') THEN
    RAISE EXCEPTION 'Khoản thu đã phát hành là bất biến; dùng chứng từ điều chỉnh' USING ERRCODE = 'PM403';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER receivables_guard BEFORE UPDATE OR DELETE ON receivables FOR EACH ROW EXECUTE FUNCTION app.receivable_guard();

CREATE FUNCTION app.receivable_item_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_status text;
BEGIN
  SELECT status INTO v_status FROM receivables
   WHERE id = CASE WHEN TG_OP = 'DELETE' THEN OLD.receivable_id ELSE NEW.receivable_id END;
  IF v_status <> 'DRAFT' THEN
    RAISE EXCEPTION 'Không sửa dòng của khoản thu đã phát hành' USING ERRCODE = 'PM403';
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END $$;
CREATE TRIGGER receivable_items_guard BEFORE INSERT OR UPDATE OR DELETE ON receivable_items
  FOR EACH ROW EXECUTE FUNCTION app.receivable_item_guard();

-- Tổng khoản thu = tổng dòng (kiểm tra khi phát hành, deferred)
CREATE FUNCTION app.receivable_total_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE s numeric;
BEGIN
  IF NEW.status = 'ISSUED' THEN
    SELECT coalesce(sum(amount),0) INTO s FROM receivable_items WHERE receivable_id = NEW.id;
    IF s <> NEW.total_amount THEN
      RAISE EXCEPTION 'Tổng khoản thu % (%) khác tổng dòng (%)', NEW.receivable_no, NEW.total_amount, s USING ERRCODE = 'PM422';
    END IF;
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER receivables_total_check AFTER INSERT OR UPDATE ON receivables
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION app.receivable_total_check();

-- Allocation: chỉ được đánh dấu reversed, không sửa gì khác
CREATE FUNCTION app.allocation_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN RAISE EXCEPTION 'Không xóa phân bổ; dùng đảo phân bổ' USING ERRCODE = 'PM403'; END IF;
  IF OLD.reversed_at IS NOT NULL
     OR (to_jsonb(NEW) - 'reversed_at' - 'reversal_event_id') <> (to_jsonb(OLD) - 'reversed_at' - 'reversal_event_id') THEN
    RAISE EXCEPTION 'Phân bổ đã ghi sổ là bất biến' USING ERRCODE = 'PM403';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER payment_allocations_guard BEFORE UPDATE OR DELETE ON payment_allocations
  FOR EACH ROW EXECUTE FUNCTION app.allocation_guard();
CREATE TRIGGER deposit_transactions_immutable BEFORE UPDATE OR DELETE ON deposit_transactions
  FOR EACH ROW EXECUTE FUNCTION app.forbid_mutation();

-- ===== 20261207000500_leasing_engine.sql =====
-- PM360 V1.0.1 — Migration 0005: engine tính nghĩa vụ + Dynamic Leasing RPC (transaction, khóa, idempotency)
-- Mã lỗi: PM403 cấm/không quyền · PM409 xung đột/stale/trùng · PM422 dữ liệu sai · PM423 kỳ khóa

-- ============================================================ tiện ích
CREATE FUNCTION app.month_start(d date) RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT date_trunc('month', d)::date $$;
CREATE FUNCTION app.add_months(d date, n int) RETURNS date LANGUAGE sql IMMUTABLE AS $$ SELECT (d + make_interval(months => n))::date $$;
CREATE FUNCTION app.days_in_month(d date) RETURNS int LANGUAGE sql IMMUTABLE AS $$
  SELECT (app.add_months(app.month_start(d), 1) - app.month_start(d)) $$;
CREATE FUNCTION app.due_date_for(p_period_start date, p_due_day int) RETURNS date LANGUAGE sql IMMUTABLE AS $$
  SELECT make_date(extract(year FROM p_period_start)::int, extract(month FROM p_period_start)::int,
                   least(p_due_day, app.days_in_month(p_period_start))) $$;
CREATE FUNCTION app.fmt_vnd(n numeric) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT replace(to_char(n, 'FM999G999G999G999G990'), ',', '.') $$;

-- ============================================================ NGHĨA VỤ THEO KỲ
-- Tính tiền thuê/phí theo ngày thực tế của từng tháng, tách tại mọi mốc hiệu lực.
-- Nguồn: các phiên bản SIGNED; nếu truyền p_extra_version (bản nháp của case) thì mô phỏng
-- như phiên bản đó đã ký từ effective_date (dùng cho preview, KHÔNG ghi gì).
-- Làm tròn: ROUND half-up về đồng VND cho từng đoạn (charge × tháng). Ghi đè chuyển tiếp
-- (terms_json.transition_overrides) thay toàn bộ dòng cùng loại phí của tháng đó.
CREATE FUNCTION app.contract_obligations(p_contract uuid, p_from date, p_to date, p_extra_version uuid DEFAULT NULL)
RETURNS TABLE (month_start date, service_from date, service_ends_before date, charge_id uuid, charge_type text,
               contract_unit_id uuid, unit_id uuid, version_id uuid, amount numeric)
LANGUAGE sql STABLE AS $$
  WITH x AS (SELECT * FROM contract_versions WHERE id = p_extra_version),
  vers AS (
    SELECT v.id, v.terms_json, v.effective_date AS vfrom,
           CASE WHEN (SELECT id FROM x) IS NOT NULL
                THEN least(coalesce(v.effective_to, v.contract_ends_before), (SELECT effective_date FROM x))
                ELSE coalesce(v.effective_to, v.contract_ends_before) END AS vto
      FROM contract_versions v
     WHERE v.contract_id = p_contract AND v.status = 'SIGNED'
       AND ((SELECT id FROM x) IS NULL OR v.effective_date < (SELECT effective_date FROM x))
    UNION ALL
    SELECT x.id, x.terms_json, x.effective_date, coalesce(x.effective_to, x.contract_ends_before) FROM x
  ),
  months AS (
    SELECT m::date AS ms, (m + interval '1 month')::date AS me
      FROM generate_series(date_trunc('month', p_from), (p_to - 1)::timestamp, interval '1 month') m
     WHERE p_to > p_from
  ),
  raw AS (
    SELECT mo.ms, mo.me, ch.id AS charge_id, ch.charge_type, ch.contract_unit_id, cu.unit_id, vers.id AS version_id,
           greatest(mo.ms, vers.vfrom, p_from, ch.effective_from, coalesce(cu.start_date, '-infinity'::date)) AS sf,
           least(mo.me, vers.vto, p_to, coalesce(ch.effective_to, 'infinity'::date), coalesce(cu.ends_before, 'infinity'::date)) AS se,
           ch.amount AS monthly, (mo.me - mo.ms) AS dim
      FROM months mo
      CROSS JOIN vers
      JOIN contract_charges ch ON ch.contract_version_id = vers.id
      LEFT JOIN contract_units cu ON cu.id = ch.contract_unit_id
     WHERE vers.vto > vers.vfrom AND (cu.id IS NULL OR cu.status = 'ACTIVE')
  ),
  seg AS (
    SELECT ms, sf, se, charge_id, charge_type, contract_unit_id, unit_id, version_id,
           round(monthly * (se - sf) / dim, 0) AS amount
      FROM raw WHERE se > sf
  ),
  ov AS (  -- ghi đè chuyển tiếp của các phiên bản có hiệu lực trong tháng đó
    SELECT DISTINCT ON (ms, ct) (o->>'month')::date AS ms, o->>'charge_type' AS ct, (o->>'amount')::numeric AS amt, vers.id AS version_id
      FROM vers, jsonb_array_elements(coalesce(vers.terms_json->'transition_overrides', '[]'::jsonb)) o
     WHERE (o->>'month')::date IN (SELECT ms FROM months)
     ORDER BY ms, ct, vers.vfrom DESC
  ),
  ovr AS (
    SELECT ov.ms, greatest(ov.ms, p_from) AS sf, least(app.add_months(ov.ms, 1), p_to) AS se,
           (SELECT c.id FROM contract_charges c WHERE c.contract_version_id = ov.version_id AND c.charge_type = ov.ct
             ORDER BY c.contract_unit_id NULLS FIRST, c.created_at LIMIT 1) AS charge_id,
           ov.ct, NULL::uuid AS contract_unit_id, NULL::uuid AS unit_id, ov.version_id, ov.amt
      FROM ov
  )
  SELECT ms, sf, se, charge_id, charge_type, contract_unit_id, unit_id, version_id, amount
    FROM seg WHERE NOT EXISTS (SELECT 1 FROM ov WHERE ov.ms = seg.ms AND ov.ct = seg.charge_type)
  UNION ALL
  SELECT ms, sf, se, charge_id, ct, contract_unit_id, unit_id, version_id, amt FROM ovr
$$;

-- Phiên bản đã ký có hiệu lực tại ngày d
CREATE FUNCTION app.version_as_of(p_contract uuid, d date) RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT id FROM contract_versions
   WHERE contract_id = p_contract AND status = 'SIGNED'
     AND d >= effective_date AND d < coalesce(effective_to, contract_ends_before)
   ORDER BY effective_date DESC LIMIT 1
$$;

CREATE FUNCTION app.latest_signed_version(p_contract uuid) RETURNS contract_versions LANGUAGE sql STABLE AS $$
  SELECT * FROM contract_versions WHERE contract_id = p_contract AND status = 'SIGNED'
   ORDER BY effective_date DESC, version_no DESC LIMIT 1
$$;

-- ============================================================ DỰNG PHIÊN BẢN (snapshot phạm vi + giá)
-- payload:
--  pricing_method PER_UNIT|PACKAGE|SPECIAL, total_monthly_rent (gói/thỏa thuận),
--  units:[{unit_id, rent, start_date, end_date(bao gồm), rent_from, area}]  (bỏ qua = giữ phạm vi cũ),
--  unit_rents:{unit_id: rent} (đổi giá riêng khi giữ phạm vi), deposit_required, proration_method,
--  transition_overrides:[{month,charge_type,amount}], contract_end_date, other_charges:[{charge_type,amount}],
--  package_allocation:{unit_id: amount} (CHỈ báo cáo), terms:{...}
CREATE FUNCTION app.build_version(p_contract uuid, p_type text, p_eff date, p_payload jsonb, p_base_id uuid)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  c contracts; b contract_versions; v_id uuid; v_no int; v_pm text; v_term date; v_total numeric := 0;
  v_dep numeric; v_pro text; v_terms jsonb; u jsonb; v_cu uuid; v_unit units; v_start date; v_end date;
  v_rent numeric; v_rent_from date; v_ov jsonb; v_old numeric; r record; v_units jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF p_base_id IS NOT NULL THEN SELECT * INTO b FROM contract_versions WHERE id = p_base_id; END IF;
  v_pm   := coalesce(p_payload->>'pricing_method', b.pricing_method, 'PER_UNIT');
  v_term := coalesce((p_payload->>'contract_end_date')::date + 1, b.contract_ends_before, c.ends_before);
  v_dep  := coalesce((p_payload->>'deposit_required')::numeric, b.deposit_required, c.deposit_required, 0);
  v_pro  := coalesce(p_payload->>'proration_method', 'ACTUAL_DAYS');
  IF v_term <= p_eff THEN RAISE EXCEPTION 'Ngày kết thúc hợp đồng phải sau ngày hiệu lực' USING ERRCODE = 'PM422'; END IF;
  IF v_pm NOT IN ('PER_UNIT','PACKAGE','SPECIAL') THEN RAISE EXCEPTION 'pricing_method không hợp lệ' USING ERRCODE = 'PM422'; END IF;

  -- danh sách phòng của phiên bản mới
  IF p_payload ? 'units' THEN
    v_units := p_payload->'units';
  ELSIF b.id IS NOT NULL THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'unit_id', cu.unit_id,
             'start_date', greatest(cu.start_date, p_eff),
             'end_date', CASE WHEN cu.ends_before >= b.contract_ends_before THEN v_term - 1 ELSE least(cu.ends_before, v_term) - 1 END,
             'area', cu.rented_area,
             'rent', coalesce((p_payload->'unit_rents'->>(cu.unit_id::text))::numeric,
                              (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1)))
           ORDER BY cu.created_at), '[]'::jsonb)
      INTO v_units
      FROM contract_units cu
     WHERE cu.contract_version_id = b.id AND cu.status = 'ACTIVE' AND cu.ends_before > p_eff;
  END IF;
  IF jsonb_array_length(v_units) = 0 THEN RAISE EXCEPTION 'Hợp đồng phải có ít nhất 1 phòng' USING ERRCODE = 'PM422'; END IF;

  SELECT coalesce(max(version_no), 0) + 1 INTO v_no FROM contract_versions WHERE contract_id = p_contract;
  v_terms := coalesce(p_payload->'terms', '{}'::jsonb) || jsonb_build_object(
               'rounding', 'ROUND_HALF_UP_VND_PER_SEGMENT', 'proration_basis', 'ACTUAL_DAYS_OF_MONTH');
  IF p_payload ? 'transition_overrides' THEN
    v_terms := v_terms || jsonb_build_object('transition_overrides', p_payload->'transition_overrides');
  END IF;

  INSERT INTO contract_versions (organization_id, contract_id, version_no, amendment_no, amendment_type, pricing_method,
         total_monthly_rent, deposit_required, effective_date, contract_ends_before, proration_method, terms_json)
  VALUES (c.organization_id, c.id, v_no, CASE WHEN v_no > 1 THEN 'PL-' || lpad((v_no - 1)::text, 2, '0') END,
          p_type, v_pm, 0, v_dep, p_eff, v_term, v_pro, v_terms)
  RETURNING id INTO v_id;

  FOR u IN SELECT * FROM jsonb_array_elements(v_units) LOOP
    SELECT * INTO v_unit FROM units WHERE id = (u->>'unit_id')::uuid AND organization_id = c.organization_id;
    IF v_unit.id IS NULL OR v_unit.property_id <> c.property_id THEN
      RAISE EXCEPTION 'Phòng % không thuộc tài sản của hợp đồng', u->>'unit_id' USING ERRCODE = 'PM422';
    END IF;
    v_start := greatest(coalesce((u->>'start_date')::date, p_eff), p_eff);
    v_end   := least(coalesce((u->>'end_date')::date + 1, v_term), v_term);
    IF v_end <= v_start THEN RAISE EXCEPTION 'Khoảng thuê phòng % không hợp lệ', v_unit.code USING ERRCODE = 'PM422'; END IF;
    INSERT INTO contract_units (organization_id, contract_id, contract_version_id, property_id, unit_id, start_date, ends_before, rented_area)
    VALUES (c.organization_id, c.id, v_id, c.property_id, v_unit.id, v_start, v_end, coalesce((u->>'area')::numeric, v_unit.rentable_area))
    RETURNING id INTO v_cu;
    IF v_pm = 'PER_UNIT' THEN
      v_rent := (u->>'rent')::numeric;
      IF v_rent IS NULL OR v_rent < 0 THEN
        RAISE EXCEPTION 'Giá riêng: phải nhập giá thuê cho phòng % (không lấy giá chào)', v_unit.code USING ERRCODE = 'PM422';
      END IF;
      v_rent_from := greatest(coalesce((u->>'rent_from')::date, v_start), v_start);   -- miễn thuê phòng mới
      INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from)
      VALUES (c.organization_id, c.id, v_id, v_cu, 'RENT', v_rent, v_rent_from);
      v_total := v_total + v_rent;
    END IF;
  END LOOP;

  IF v_pm IN ('PACKAGE','SPECIAL') THEN
    v_total := (p_payload->>'total_monthly_rent')::numeric;
    IF v_total IS NULL OR v_total < 0 THEN
      RAISE EXCEPTION 'Giá trọn gói/thỏa thuận: phải nhập tổng giá thuê tháng' USING ERRCODE = 'PM422';
    END IF;
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount,
                                  effective_from, report_allocation_json)
    VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', v_total,
            greatest(coalesce((p_payload->>'package_rent_from')::date, p_eff), p_eff), p_payload->'package_allocation');
  ELSIF p_payload ? 'total_monthly_rent' AND (p_payload->>'total_monthly_rent')::numeric <> v_total THEN
    RAISE EXCEPTION 'Tổng giá riêng (%) khác tổng nhập (%)', v_total, p_payload->>'total_monthly_rent' USING ERRCODE = 'PM422';
  END IF;

  -- phí khác cấp hợp đồng (dịch vụ, gửi xe…)
  FOR u IN SELECT * FROM jsonb_array_elements(coalesce(p_payload->'other_charges', '[]'::jsonb)) LOOP
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    VALUES (c.organization_id, c.id, v_id, u->>'charge_type', (u->>'amount')::numeric, p_eff);
  END LOOP;

  UPDATE contract_versions SET total_monthly_rent = v_total WHERE id = v_id;

  -- NEXT_PERIOD: tháng chuyển tiếp giữ nguyên tiền thuê cũ, giá mới từ kỳ sau
  IF v_pro = 'NEXT_PERIOD' AND b.id IS NOT NULL AND p_eff <> app.month_start(p_eff) THEN
    SELECT coalesce(sum(o.amount), 0) INTO v_old
      FROM app.contract_obligations(p_contract, app.month_start(p_eff), app.add_months(app.month_start(p_eff), 1)) o
     WHERE o.charge_type = 'RENT';
    UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('transition_overrides',
           coalesce(terms_json->'transition_overrides', '[]'::jsonb) ||
           jsonb_build_array(jsonb_build_object('month', app.month_start(p_eff), 'charge_type', 'RENT', 'amount', v_old)))
     WHERE id = v_id;
  ELSIF v_pro = 'FIXED_AMOUNT' AND NOT (p_payload ? 'transition_overrides') THEN
    RAISE EXCEPTION 'FIXED_AMOUNT cần transition_overrides với số tiền thỏa thuận' USING ERRCODE = 'PM422';
  END IF;
  RETURN v_id;
END $$;

-- ============================================================ OCCUPANCY
CREATE FUNCTION app.lock_property(p_property uuid) RETURNS void LANGUAGE sql AS $$
  SELECT 1 FROM properties WHERE id = p_property FOR UPDATE $$;

CREATE FUNCTION app.expire_reservations(p_org uuid, p_now timestamptz DEFAULT now()) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE n int;
BEGIN
  WITH e AS (UPDATE reservations SET status = 'EXPIRED'
              WHERE organization_id = p_org AND status = 'ACTIVE' AND expires_at <= p_now RETURNING id)
  UPDATE occupancy_blocks b SET status = 'RELEASED', released_reason = 'RESERVATION_EXPIRED'
    FROM e WHERE b.reservation_id = e.id AND b.status = 'RESERVED';
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

-- Tạo block COMMITTED cho mọi leaf của các contract_units trong phiên bản; xung đột → PM409
CREATE FUNCTION app.commit_version_blocks(p_version uuid) RETURNS void LANGUAGE plpgsql AS $$
DECLARE rcu contract_units; leaf uuid; v_code text;
BEGIN
  FOR rcu IN SELECT * FROM contract_units WHERE contract_version_id = p_version AND status = 'ACTIVE' ORDER BY unit_id LOOP
    FOR leaf IN SELECT * FROM app.leaf_units(rcu.unit_id, rcu.start_date, rcu.ends_before) ORDER BY 1 LOOP
      BEGIN
        INSERT INTO occupancy_blocks (organization_id, property_id, unit_id, contract_unit_id, starts_on, ends_before, status)
        VALUES (rcu.organization_id, rcu.property_id, leaf, rcu.id,
                greatest(rcu.start_date, (SELECT valid_from FROM units WHERE id = leaf)),
                least(rcu.ends_before, coalesce((SELECT valid_to FROM units WHERE id = leaf), 'infinity'::date)), 'COMMITTED');
      EXCEPTION WHEN exclusion_violation THEN
        SELECT code INTO v_code FROM units WHERE id = leaf;
        RAISE EXCEPTION 'Phòng % đã được giữ chỗ/cho thuê trong khoảng [%, %)', v_code, rcu.start_date, rcu.ends_before
          USING ERRCODE = 'PM409';
      END;
    END LOOP;
  END LOOP;
END $$;

-- Chuyển giữ chỗ thành cam kết (cùng transaction): reservation phải cùng tenant, còn ACTIVE
CREATE FUNCTION app.convert_reservations(p_contract contracts, p_ids jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r reservations;
BEGIN
  FOR r IN SELECT * FROM reservations WHERE id IN (SELECT (jsonb_array_elements_text(coalesce(p_ids,'[]'::jsonb)))::uuid)
           ORDER BY id FOR UPDATE LOOP
    IF r.tenant_id IS DISTINCT FROM p_contract.tenant_id OR r.organization_id <> p_contract.organization_id THEN
      RAISE EXCEPTION 'Giữ chỗ % không thuộc khách thuê của hợp đồng', r.id USING ERRCODE = 'PM409';
    END IF;
    IF r.status <> 'ACTIVE' THEN
      RAISE EXCEPTION 'Giữ chỗ % không còn hiệu lực (%)', r.id, r.status USING ERRCODE = 'PM409';
    END IF;
    UPDATE reservations SET status = 'CONVERTED' WHERE id = r.id;
    UPDATE occupancy_blocks SET status = 'RELEASED', released_reason = 'CONVERTED_TO_CONTRACT'
     WHERE reservation_id = r.id AND status = 'RESERVED';
  END LOOP;
END $$;

-- ============================================================ RPC: tạo khách / tài sản (thin)
CREATE FUNCTION public.lease_create_tenant(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v uuid;
BEGIN
  PERFORM app.assert_access(p_org, NULL, 'lease.manage');
  -- không tạo lại hồ sơ khách: trùng mã số thuế → trả khách hiện hữu
  IF p->>'tax_code' IS NOT NULL THEN
    SELECT id INTO v FROM tenants WHERE organization_id = p_org AND tax_code = p->>'tax_code';
    IF v IS NOT NULL THEN RETURN v; END IF;
  END IF;
  INSERT INTO tenants (organization_id, code, type, name, representative, phone, email, tax_code, address, display_color, notes)
  VALUES (p_org, p->>'code', coalesce(p->>'type','COMPANY'), p->>'name', p->>'representative', p->>'phone', p->>'email',
          p->>'tax_code', p->>'address', p->>'display_color', p->>'notes')
  RETURNING id INTO v;
  PERFORM app.audit(p_org, 'CREATE', 'tenant', v, NULL, p);
  RETURN v;
END $$;

-- ============================================================ RPC: HỢP ĐỒNG
-- p: {contract_no, property_id, tenant_id, start_date, end_date(bao gồm), payment_cycle, due_day, + payload phiên bản}
CREATE FUNCTION public.lease_create_contract(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; v_ver uuid;
BEGIN
  PERFORM app.assert_access(p_org, (p->>'property_id')::uuid, 'lease.manage');
  IF EXISTS (SELECT 1 FROM contracts WHERE organization_id = p_org AND contract_no = p->>'contract_no') THEN
    RAISE EXCEPTION 'Số hợp đồng % đã tồn tại', p->>'contract_no' USING ERRCODE = 'PM409';
  END IF;
  INSERT INTO contracts (organization_id, contract_no, property_id, tenant_id, start_date, ends_before, payment_cycle, due_day,
                         deposit_required, rent_free_days, created_by)
  VALUES (p_org, p->>'contract_no', (p->>'property_id')::uuid, (p->>'tenant_id')::uuid, (p->>'start_date')::date,
          (p->>'end_date')::date + 1, coalesce((p->>'payment_cycle')::int, 1), coalesce((p->>'due_day')::int, 5),
          coalesce((p->>'deposit_required')::numeric, 0), coalesce((p->>'rent_free_days')::int, 0), app.current_user_id())
  RETURNING * INTO c;
  v_ver := app.build_version(c.id, 'INITIAL', c.start_date, p, NULL);
  UPDATE contracts SET monthly_rent = (SELECT total_monthly_rent FROM contract_versions WHERE id = v_ver) WHERE id = c.id;
  INSERT INTO deposits (organization_id, contract_id, required_amount) VALUES (p_org, c.id, c.deposit_required);
  PERFORM app.audit(p_org, 'CREATE', 'contract', c.id, NULL, p);
  RETURN c.id;
END $$;

CREATE FUNCTION app.contract_for_update(p_contract uuid, p_expected_row_version int) RETURNS contracts
LANGUAGE plpgsql AS $$
DECLARE c contracts;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF c.id IS NULL THEN RAISE EXCEPTION 'Không tìm thấy hợp đồng' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.lock_property(c.property_id);                 -- thứ tự khóa ổn định: property → contract
  SELECT * INTO c FROM contracts WHERE id = p_contract FOR UPDATE;
  IF p_expected_row_version IS NOT NULL AND c.row_version <> p_expected_row_version THEN
    RAISE EXCEPTION 'Hợp đồng đã bị thay đổi (version % ≠ %)', c.row_version, p_expected_row_version USING ERRCODE = 'PM409';
  END IF;
  RETURN c;
END $$;

-- action: submit | approve | reject | sign | activate | cancel
CREATE FUNCTION public.lease_contract_transition(p_contract uuid, p_action text, p_expected_row_version int DEFAULT NULL,
                                                 p_opts jsonb DEFAULT '{}'::jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; v contract_versions; v_new text; v_held numeric;
BEGIN
  c := app.contract_for_update(p_contract, p_expected_row_version);
  PERFORM app.assert_access(c.organization_id, c.property_id,
          CASE p_action WHEN 'approve' THEN 'lease.approve' WHEN 'reject' THEN 'lease.approve'
                        WHEN 'sign' THEN 'lease.sign' WHEN 'activate' THEN 'lease.sign' ELSE 'lease.manage' END);
  SELECT * INTO v FROM contract_versions WHERE contract_id = c.id AND version_no = 1;
  CASE p_action
    WHEN 'submit' THEN
      IF c.status <> 'DRAFT' THEN RAISE EXCEPTION 'Chỉ gửi duyệt từ Nháp' USING ERRCODE = 'PM409'; END IF;
      v_new := 'PENDING_APPROVAL';
    WHEN 'approve' THEN
      IF c.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Chỉ duyệt khi Chờ duyệt' USING ERRCODE = 'PM409'; END IF;
      IF c.created_by IS NOT NULL AND c.created_by = app.current_user_id() THEN
        RAISE EXCEPTION 'Người lập không tự duyệt' USING ERRCODE = 'PM403'; END IF;
      UPDATE contract_versions SET status = 'APPROVED', approved_by = app.current_user_id() WHERE id = v.id;
      UPDATE contracts SET approved_by = app.current_user_id() WHERE id = c.id;
      v_new := 'APPROVED';
    WHEN 'reject' THEN
      IF c.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Chỉ từ chối khi Chờ duyệt' USING ERRCODE = 'PM409'; END IF;
      v_new := 'DRAFT';
    WHEN 'sign' THEN
      IF c.status = 'SIGNED' OR c.status = 'ACTIVE' THEN RETURN c.status; END IF;   -- retry an toàn
      IF c.status <> 'APPROVED' THEN RAISE EXCEPTION 'Chỉ ký sau khi duyệt' USING ERRCODE = 'PM409'; END IF;
      PERFORM app.expire_reservations(c.organization_id);
      PERFORM app.convert_reservations(c, p_opts->'reservation_ids');
      UPDATE contract_versions SET status = 'SIGNED', signed_at = coalesce((p_opts->>'signed_at')::timestamptz, now()),
             signed_document_id = (p_opts->>'signed_document_id')::uuid WHERE id = v.id;
      PERFORM app.commit_version_blocks(v.id);
      UPDATE contracts SET signed_date = coalesce((p_opts->>'signed_at')::date, current_date) WHERE id = c.id;
      v_new := 'SIGNED';
    WHEN 'activate' THEN
      IF c.status = 'ACTIVE' THEN RETURN c.status; END IF;
      IF c.status <> 'SIGNED' THEN RAISE EXCEPTION 'Chỉ kích hoạt sau khi ký' USING ERRCODE = 'PM409'; END IF;
      SELECT held INTO v_held FROM v_deposit_balances WHERE contract_id = c.id;
      IF coalesce(v_held,0) < v.deposit_required AND NOT coalesce((p_opts->>'deposit_exception_approved')::boolean, false) THEN
        RAISE EXCEPTION 'Chưa nhận đủ cọc (%/%)', coalesce(v_held,0), v.deposit_required USING ERRCODE = 'PM409';
      END IF;
      v_new := 'ACTIVE';
    WHEN 'cancel' THEN
      IF c.status NOT IN ('DRAFT','PENDING_APPROVAL','APPROVED') THEN
        RAISE EXCEPTION 'Hợp đồng đã ký không được hủy trực tiếp; dùng thanh lý/phụ lục' USING ERRCODE = 'PM409'; END IF;
      UPDATE contract_versions SET status = 'CANCELLED' WHERE id = v.id;
      v_new := 'CANCELLED';
    ELSE RAISE EXCEPTION 'Hành động % không hợp lệ', p_action USING ERRCODE = 'PM422';
  END CASE;
  UPDATE contracts SET status = v_new, row_version = row_version + 1, updated_at = now() WHERE id = c.id;
  PERFORM app.audit(c.organization_id, upper(p_action), 'contract', c.id,
                    jsonb_build_object('status', c.status), jsonb_build_object('status', v_new), p_opts->>'reason');
  RETURN v_new;
END $$;

-- ============================================================ RPC: GIỮ CHỖ
CREATE FUNCTION public.lease_reserve(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r reservations; u units; leaf uuid;
BEGIN
  SELECT * INTO u FROM units WHERE id = (p->>'unit_id')::uuid AND organization_id = p_org;
  IF u.id IS NULL THEN RAISE EXCEPTION 'Phòng không tồn tại' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.assert_access(p_org, u.property_id, 'lease.manage');
  SELECT * INTO r FROM reservations WHERE organization_id = p_org AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN RETURN r.id; END IF;                                   -- retry
  PERFORM app.lock_property(u.property_id);
  PERFORM app.expire_reservations(p_org);
  INSERT INTO reservations (organization_id, property_id, unit_id, tenant_id, lead_id, start_date, ends_before, expires_at,
                            idempotency_key, created_by)
  VALUES (p_org, u.property_id, u.id, (p->>'tenant_id')::uuid, (p->>'lead_id')::uuid, (p->>'start_date')::date,
          (p->>'end_date')::date + 1, (p->>'expires_at')::timestamptz, p->>'idempotency_key', app.current_user_id())
  RETURNING * INTO r;
  FOR leaf IN SELECT * FROM app.leaf_units(u.id, r.start_date, r.ends_before) ORDER BY 1 LOOP
    BEGIN
      INSERT INTO occupancy_blocks (organization_id, property_id, unit_id, reservation_id, starts_on, ends_before, status)
      VALUES (p_org, u.property_id, leaf, r.id, r.start_date, r.ends_before, 'RESERVED');
    EXCEPTION WHEN exclusion_violation THEN
      RAISE EXCEPTION 'Phòng % (hoặc phòng con) đã có giữ chỗ/hợp đồng trong khoảng này', u.code USING ERRCODE = 'PM409';
    END;
  END LOOP;
  PERFORM app.audit(p_org, 'RESERVE', 'reservation', r.id, NULL, p);
  RETURN r.id;
END $$;

CREATE FUNCTION public.lease_cancel_reservation(p_reservation uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r reservations;
BEGIN
  SELECT * INTO r FROM reservations WHERE id = p_reservation FOR UPDATE;
  PERFORM app.assert_access(r.organization_id, r.property_id, 'lease.manage');
  IF r.status <> 'ACTIVE' THEN RETURN; END IF;
  UPDATE reservations SET status = 'CANCELLED' WHERE id = r.id;
  UPDATE occupancy_blocks SET status = 'RELEASED', released_reason = 'RESERVATION_CANCELLED'
   WHERE reservation_id = r.id AND status = 'RESERVED';
  PERFORM app.audit(r.organization_id, 'CANCEL', 'reservation', r.id, NULL, NULL, p_reason);
END $$;

-- ============================================================ RPC: CASE ĐIỀU CHỈNH (DL)
CREATE FUNCTION public.lease_change_create(p_contract uuid, p_type text, p_effective_date date,
                                           p_expected_version_id uuid, p_idempotency_key text, p_payload jsonb)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; b contract_versions; k lease_change_cases; v_hash text; v_ver uuid; v_case uuid;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF c.id IS NULL THEN RAISE EXCEPTION 'Không tìm thấy hợp đồng' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.manage');
  v_hash := md5(p_contract || '|' || p_type || '|' || p_effective_date || '|' || p_expected_version_id || '|' || p_payload::text);
  SELECT * INTO k FROM lease_change_cases WHERE organization_id = c.organization_id AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF k.payload_hash <> v_hash THEN
      RAISE EXCEPTION 'Idempotency key đã dùng với nội dung khác' USING ERRCODE = 'PM409'; END IF;
    RETURN k.id;
  END IF;
  c := app.contract_for_update(p_contract, NULL);
  IF c.status NOT IN ('SIGNED','ACTIVE') THEN
    RAISE EXCEPTION 'Chỉ điều chỉnh hợp đồng đã ký/hiệu lực (hiện %)', c.status USING ERRCODE = 'PM409'; END IF;
  b := app.latest_signed_version(c.id);
  IF b.id <> p_expected_version_id THEN
    RAISE EXCEPTION 'Phiên bản cơ sở đã cũ (hiện tại v%)', b.version_no USING ERRCODE = 'PM409'; END IF;
  IF p_effective_date <= b.effective_date OR p_effective_date >= coalesce(b.effective_to, b.contract_ends_before) THEN
    RAISE EXCEPTION 'Ngày hiệu lực % phải nằm trong phiên bản hiện hành [%, %)', p_effective_date, b.effective_date,
      coalesce(b.effective_to, b.contract_ends_before) USING ERRCODE = 'PM422'; END IF;
  v_ver := app.build_version(c.id, CASE WHEN p_type IN ('EXPAND','SHRINK','MOVE','REPRICE','TERM_CHANGE','DEPOSIT_CHANGE')
                                        THEN p_type ELSE 'COMBINED' END, p_effective_date, p_payload, b.id);
  INSERT INTO lease_change_cases (organization_id, contract_id, type, effective_date, base_version_id, version_id, reason,
                                  requested_by, idempotency_key, payload_json, payload_hash)
  VALUES (c.organization_id, c.id, p_type, p_effective_date, b.id, v_ver, p_payload->>'reason', app.current_user_id(),
          p_idempotency_key, p_payload, v_hash)
  RETURNING id INTO v_case;
  PERFORM app.audit(c.organization_id, 'CREATE', 'lease_change_case', v_case, NULL, p_payload, p_payload->>'reason');
  RETURN v_case;
END $$;

-- Chênh lệch theo tháng & loại phí cho các tháng ĐÃ PHÁT HÀNH (nghĩa vụ mới − đã phát hành ròng)
CREATE FUNCTION app.case_deltas(p_case uuid, p_simulate boolean)
RETURNS TABLE (month_start date, charge_type text, new_amount numeric, issued_amount numeric, delta numeric)
LANGUAGE sql STABLE AS $$
  WITH k AS (SELECT * FROM lease_change_cases WHERE id = p_case),
  c AS (SELECT ct.* FROM contracts ct JOIN k ON k.contract_id = ct.id),
  iss AS (
    SELECT app.month_start(ri.service_from) AS ms, ri.charge_type, sum(ri.amount) AS amt
      FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
     WHERE r.contract_id = (SELECT id FROM c) AND r.status = 'ISSUED' AND ri.service_from IS NOT NULL
       AND ri.service_from >= app.month_start((SELECT effective_date FROM k))
     GROUP BY 1, 2),
  months AS (SELECT DISTINCT ms FROM iss),
  horizon AS (SELECT min(ms) AS f, app.add_months(max(ms), 1) AS t FROM months),
  newo AS (
    SELECT o.month_start AS ms, o.charge_type, sum(o.amount) AS amt
      FROM horizon, app.contract_obligations((SELECT id FROM c), horizon.f, horizon.t,
                                             CASE WHEN p_simulate THEN (SELECT version_id FROM k) END) o
     WHERE horizon.f IS NOT NULL AND o.month_start IN (SELECT ms FROM months)
     GROUP BY 1, 2),
  keys AS (SELECT ms, charge_type FROM iss UNION SELECT ms, charge_type FROM newo)
  SELECT keys.ms, keys.charge_type, coalesce(newo.amt, 0), coalesce(iss.amt, 0), coalesce(newo.amt, 0) - coalesce(iss.amt, 0)
    FROM keys LEFT JOIN newo USING (ms, charge_type) LEFT JOIN iss USING (ms, charge_type)
   ORDER BY 1, 2
$$;

-- XEM TRƯỚC: không có side effect
CREATE FUNCTION public.lease_change_preview(p_case uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE k lease_change_cases; c contracts; b contract_versions; n contract_versions; v_sim boolean; res jsonb;
        v_from date; v_to date;
BEGIN
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case;
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.read');
  SELECT * INTO b FROM contract_versions WHERE id = k.base_version_id;
  SELECT * INTO n FROM contract_versions WHERE id = k.version_id;
  v_sim := n.status <> 'SIGNED';
  v_from := app.month_start(k.effective_date);
  v_to := app.add_months(v_from, 12);
  SELECT jsonb_build_object(
    'case_id', k.id, 'status', k.status, 'type', k.type, 'effective_date', k.effective_date,
    'tenant', (SELECT jsonb_build_object('id', t.id, 'name', t.name) FROM tenants t WHERE t.id = c.tenant_id),
    'old', jsonb_build_object('version_no', b.version_no, 'pricing_method', b.pricing_method,
             'monthly_rent', b.total_monthly_rent, 'deposit_required', b.deposit_required,
             'units', (SELECT jsonb_agg(jsonb_build_object('unit', u.code, 'area', cu.rented_area, 'from', cu.start_date,
                        'to', cu.ends_before - 1,
                        'rent', (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type='RENT' LIMIT 1))
                        ORDER BY u.code)
                       FROM contract_units cu JOIN units u ON u.id = cu.unit_id WHERE cu.contract_version_id = b.id),
             'total_area', (SELECT sum(rented_area) FROM contract_units WHERE contract_version_id = b.id)),
    'new', jsonb_build_object('version_no', n.version_no, 'pricing_method', n.pricing_method,
             'monthly_rent', n.total_monthly_rent, 'deposit_required', n.deposit_required,
             'contract_end_date', n.contract_ends_before - 1,
             'units', (SELECT jsonb_agg(jsonb_build_object('unit', u.code, 'area', cu.rented_area, 'from', cu.start_date,
                        'to', cu.ends_before - 1,
                        'rent', (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type='RENT' LIMIT 1),
                        'in_package', n.pricing_method <> 'PER_UNIT') ORDER BY u.code)
                       FROM contract_units cu JOIN units u ON u.id = cu.unit_id WHERE cu.contract_version_id = n.id),
             'total_area', (SELECT sum(rented_area) FROM contract_units WHERE contract_version_id = n.id)),
    'availability_conflicts', (
       SELECT coalesce(jsonb_agg(jsonb_build_object('unit', u.code, 'from', ob.starts_on, 'to', ob.ends_before - 1, 'status', ob.status)), '[]'::jsonb)
         FROM contract_units cu
         JOIN LATERAL app.leaf_units(cu.unit_id, cu.start_date, cu.ends_before) l(leaf) ON true
         JOIN occupancy_blocks ob ON ob.unit_id = l.leaf AND ob.status IN ('RESERVED','COMMITTED')
              AND daterange(ob.starts_on, ob.ends_before) && daterange(cu.start_date, cu.ends_before)
         JOIN units u ON u.id = l.leaf
         LEFT JOIN contract_units ocu ON ocu.id = ob.contract_unit_id
        WHERE cu.contract_version_id = n.id AND v_sim
          AND coalesce(ocu.contract_id, '00000000-0000-0000-0000-000000000000') <> c.id   -- không xung đột với chính mình
          AND NOT (ob.reservation_id IS NOT NULL AND ob.reservation_id IN
                   (SELECT (jsonb_array_elements_text(coalesce(k.payload_json->'reservation_ids','[]'::jsonb)))::uuid))),
    'schedule', (
       SELECT jsonb_agg(jsonb_build_object('month', m.ms, 'old', coalesce(o.amt,0), 'new', coalesce(nn.amt,0),
                        'difference', coalesce(nn.amt,0) - coalesce(o.amt,0)) ORDER BY m.ms)
         FROM (SELECT generate_series(v_from, v_to - 1, interval '1 month')::date AS ms) m
         LEFT JOIN (SELECT month_start, sum(amount) amt FROM app.contract_obligations(c.id, v_from, v_to, NULL)
                     GROUP BY 1) o ON v_sim AND o.month_start = m.ms
         LEFT JOIN (SELECT month_start, sum(amount) amt FROM app.contract_obligations(c.id, v_from, v_to,
                     CASE WHEN v_sim THEN n.id END) GROUP BY 1) nn ON nn.month_start = m.ms
        WHERE m.ms < n.contract_ends_before OR m.ms < b.contract_ends_before),
    'issued_adjustments', (
       SELECT coalesce(jsonb_agg(jsonb_build_object('month', d.month_start, 'charge_type', d.charge_type,
                 'new_obligation', d.new_amount, 'issued_net', d.issued_amount, 'delta', d.delta) ORDER BY d.month_start), '[]'::jsonb)
         FROM app.case_deltas(k.id, v_sim) d WHERE d.delta <> 0),
    'total_delta', (SELECT coalesce(sum(delta),0) FROM app.case_deltas(k.id, v_sim)),
    'paid', (SELECT jsonb_build_object(
               'issued_total', coalesce(sum(rb.total_effective),0), 'allocated', coalesce(sum(rb.allocated),0),
               'outstanding', coalesce(sum(rb.outstanding),0))
               FROM v_receivable_balances rb WHERE rb.contract_id = c.id),
    'unallocated_credit', (SELECT coalesce(sum(pb.unallocated),0) FROM v_payment_balances pb WHERE pb.tenant_id = c.tenant_id),
    'deposit', (SELECT jsonb_build_object('required_old', b.deposit_required, 'required_new', n.deposit_required,
                  'held', coalesce(db.held,0), 'shortfall_new', greatest(n.deposit_required - coalesce(db.held,0), 0))
                  FROM (SELECT 1) one LEFT JOIN v_deposit_balances db ON db.contract_id = c.id),
    'note', 'Xem trước không ghi sổ. Số liệu được tính lại phía server khi ký/áp dụng.'
  ) INTO res;
  RETURN res;
END $$;

CREATE FUNCTION app.case_for_update(p_case uuid, p_expected_row_version int) RETURNS lease_change_cases
LANGUAGE plpgsql AS $$
DECLARE k lease_change_cases;
BEGIN
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case;
  IF k.id IS NULL THEN RAISE EXCEPTION 'Không tìm thấy case' USING ERRCODE = 'PM422'; END IF;
  PERFORM app.contract_for_update(k.contract_id, NULL);
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case FOR UPDATE;
  IF p_expected_row_version IS NOT NULL AND k.row_version <> p_expected_row_version THEN
    RAISE EXCEPTION 'Case đã bị thay đổi bởi người khác' USING ERRCODE = 'PM409'; END IF;
  RETURN k;
END $$;

-- action: submit | approve | return | reject | sign | cancel
CREATE FUNCTION public.lease_change_transition(p_case uuid, p_action text, p_expected_row_version int DEFAULT NULL,
                                               p_opts jsonb DEFAULT '{}'::jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE k lease_change_cases; c contracts; b contract_versions; n contract_versions; v_new text; v_prev date; rcu contract_units;
BEGIN
  k := app.case_for_update(p_case, p_expected_row_version);
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id,
          CASE WHEN p_action IN ('approve','return','reject') THEN 'lease.approve'
               WHEN p_action = 'sign' THEN 'lease.sign'
               WHEN p_action = 'cancel' AND k.status = 'SIGNED_SCHEDULED' THEN 'lease.approve'
               ELSE 'lease.manage' END);
  SELECT * INTO b FROM contract_versions WHERE id = k.base_version_id;
  SELECT * INTO n FROM contract_versions WHERE id = k.version_id;
  CASE p_action
    WHEN 'submit' THEN
      IF k.status NOT IN ('DRAFT','RETURNED') THEN RAISE EXCEPTION 'Chỉ gửi duyệt từ Nháp/Trả lại' USING ERRCODE = 'PM409'; END IF;
      UPDATE lease_change_cases SET preview_json = public.lease_change_preview(k.id) WHERE id = k.id;
      v_new := 'PENDING_APPROVAL';
    WHEN 'approve' THEN
      IF k.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Case không ở trạng thái chờ duyệt' USING ERRCODE = 'PM409'; END IF;
      IF k.requested_by IS NOT NULL AND k.requested_by = app.current_user_id() THEN
        RAISE EXCEPTION 'Người lập không tự duyệt' USING ERRCODE = 'PM403'; END IF;
      UPDATE contract_versions SET status = 'APPROVED', approved_by = app.current_user_id() WHERE id = n.id;
      UPDATE lease_change_cases SET approved_by = app.current_user_id() WHERE id = k.id;
      v_new := 'APPROVED';
    WHEN 'return' THEN
      IF k.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Không thể trả lại' USING ERRCODE = 'PM409'; END IF;
      v_new := 'RETURNED';
    WHEN 'reject' THEN
      IF k.status <> 'PENDING_APPROVAL' THEN RAISE EXCEPTION 'Không thể từ chối' USING ERRCODE = 'PM409'; END IF;
      UPDATE contract_versions SET status = 'CANCELLED' WHERE id = n.id;
      v_new := 'REJECTED';
    WHEN 'sign' THEN
      IF k.status IN ('SIGNED_SCHEDULED','APPLIED','FAILED_RETRYABLE') THEN RETURN k.status; END IF;  -- retry an toàn
      IF k.status <> 'APPROVED' THEN RAISE EXCEPTION 'Chỉ ký case đã duyệt (duyệt ≠ đã ký)' USING ERRCODE = 'PM409'; END IF;
      IF (app.latest_signed_version(c.id)).id <> b.id THEN
        RAISE EXCEPTION 'Phiên bản cơ sở đã bị thay thế bởi phụ lục khác; tạo điều chỉnh thay thế' USING ERRCODE = 'PM409'; END IF;
      PERFORM app.expire_reservations(c.organization_id);
      -- supersede: đóng phiên bản cũ tại mốc hiệu lực
      UPDATE contract_versions SET effective_to = k.effective_date WHERE id = b.id;
      -- cắt block của phạm vi cũ tại mốc hiệu lực
      UPDATE occupancy_blocks ob SET status = 'RELEASED', released_reason = 'SUPERSEDED:' || k.id
        FROM contract_units cu WHERE ob.contract_unit_id = cu.id AND cu.contract_version_id = b.id
         AND ob.status = 'COMMITTED' AND ob.starts_on >= k.effective_date;
      UPDATE occupancy_blocks ob SET ends_before = k.effective_date
        FROM contract_units cu WHERE ob.contract_unit_id = cu.id AND cu.contract_version_id = b.id
         AND ob.status = 'COMMITTED' AND ob.ends_before > k.effective_date;
      PERFORM app.convert_reservations(c, k.payload_json->'reservation_ids');
      UPDATE contract_versions SET status = 'SIGNED', signed_at = coalesce((p_opts->>'signed_at')::timestamptz, now()),
             signed_document_id = (p_opts->>'signed_document_id')::uuid WHERE id = n.id;
      PERFORM app.commit_version_blocks(n.id);
      UPDATE contracts SET ends_before = n.contract_ends_before WHERE id = c.id;
      v_new := 'SIGNED_SCHEDULED';
    WHEN 'cancel' THEN
      IF k.status IN ('DRAFT','PENDING_APPROVAL','APPROVED','RETURNED') THEN
        UPDATE contract_versions SET status = 'CANCELLED' WHERE id = n.id;
      ELSIF k.status = 'SIGNED_SCHEDULED' THEN
        IF coalesce(p_opts->>'reason','') = '' OR coalesce(p_opts->>'legal_basis','') = '' THEN
          RAISE EXCEPTION 'Hủy phụ lục đã ký cần lý do và căn cứ thỏa thuận' USING ERRCODE = 'PM422'; END IF;
        IF k.effective_date <= coalesce((p_opts->>'as_of')::date, current_date) THEN
          RAISE EXCEPTION 'Phụ lục đã có hiệu lực: dùng phụ lục thay thế/đảo nghiệp vụ' USING ERRCODE = 'PM409'; END IF;
        IF (app.latest_signed_version(c.id)).id <> n.id THEN
          RAISE EXCEPTION 'Đã có phụ lục sau phụ lục này' USING ERRCODE = 'PM409'; END IF;
        UPDATE occupancy_blocks ob SET status = 'RELEASED', released_reason = 'ADDENDUM_CANCELLED:' || k.id
          FROM contract_units x WHERE ob.contract_unit_id = x.id AND x.contract_version_id = n.id AND ob.status = 'COMMITTED';
        UPDATE contract_versions SET status = 'CANCELLED' WHERE id = n.id;
        UPDATE contract_versions SET effective_to = NULL WHERE id = b.id;
        -- khôi phục block phạm vi cũ (nếu phòng đã bị người khác giữ → PM409, rollback toàn bộ)
        FOR rcu IN SELECT * FROM contract_units WHERE contract_version_id = b.id AND status = 'ACTIVE' LOOP
          BEGIN
            UPDATE occupancy_blocks SET ends_before = least(rcu.ends_before, coalesce((SELECT valid_to FROM units WHERE id = unit_id), 'infinity'))
             WHERE contract_unit_id = rcu.id AND status = 'COMMITTED' AND ends_before = k.effective_date;
            UPDATE occupancy_blocks SET status = 'COMMITTED', released_reason = NULL
             WHERE contract_unit_id = rcu.id AND status = 'RELEASED' AND released_reason = 'SUPERSEDED:' || k.id;
          EXCEPTION WHEN exclusion_violation THEN
            RAISE EXCEPTION 'Không thể khôi phục phạm vi cũ: phòng đã được giữ/cho thuê' USING ERRCODE = 'PM409';
          END;
        END LOOP;
        UPDATE contracts SET ends_before = b.contract_ends_before WHERE id = c.id;
      ELSE
        RAISE EXCEPTION 'Không thể hủy case ở trạng thái %', k.status USING ERRCODE = 'PM409';
      END IF;
      v_new := 'CANCELLED';
    ELSE RAISE EXCEPTION 'Hành động % không hợp lệ', p_action USING ERRCODE = 'PM422';
  END CASE;
  UPDATE lease_change_cases SET status = v_new, row_version = row_version + 1, updated_at = now() WHERE id = k.id;
  UPDATE contracts SET row_version = row_version + 1, updated_at = now() WHERE id = c.id;
  PERFORM app.audit(c.organization_id, upper(p_action), 'lease_change_case', k.id,
                    jsonb_build_object('status', k.status), jsonb_build_object('status', v_new), p_opts->>'reason');
  RETURN v_new;
END $$;

-- ===== 20261207000600_finance_engine.sql =====
-- PM360 V1.0.1 — Migration 0006: phát hành khoản thu, thanh toán, phân bổ, cọc, ghi nhận doanh thu,
-- áp dụng phụ lục (delta theo kỳ), báo cáo phân bổ giá gói, sơ đồ phòng as-of, dashboard.

-- ============================================================ hệ thống tài khoản (nội bộ, cần kế toán duyệt)
CREATE FUNCTION app.seed_chart_of_accounts(p_org uuid) RETURNS void LANGUAGE sql AS $$
  INSERT INTO ledger_accounts (organization_id, code, name, account_type) VALUES
    (p_org, '1111', 'Tiền mặt', 'ASSET'),
    (p_org, '1121', 'Tiền gửi ngân hàng', 'ASSET'),
    (p_org, '131',  'Phải thu khách thuê', 'ASSET'),
    (p_org, '3387', 'Doanh thu chưa thực hiện', 'LIABILITY'),
    (p_org, '3388', 'Tiền khách trả trước / chưa phân bổ', 'LIABILITY'),
    (p_org, '344',  'Nhận ký quỹ, ký cược (tiền cọc thuê)', 'LIABILITY'),
    (p_org, '5113', 'Doanh thu cho thuê', 'REVENUE')
  ON CONFLICT (organization_id, code) DO NOTHING
$$;

-- ============================================================ VIEWS số dư (security_invoker → tôn trọng RLS)
CREATE VIEW v_receivable_balances WITH (security_invoker = true) AS
SELECT r.id AS receivable_id, r.organization_id, r.contract_id, r.property_id, c.tenant_id, r.kind, r.receivable_no,
       r.period_start, r.period_end, r.due_date, r.status, r.total_amount,
       CASE WHEN r.kind = 'CREDIT_NOTE' THEN 0 ELSE r.total_amount + coalesce(cr.credits, 0) END AS total_effective,
       coalesce(al.allocated, 0) AS allocated,
       coalesce(dd.deducted, 0) AS deducted,
       CASE WHEN r.kind = 'CREDIT_NOTE' THEN 0
            ELSE r.total_amount + coalesce(cr.credits, 0) - coalesce(al.allocated, 0) - coalesce(dd.deducted, 0) END AS outstanding
  FROM receivables r
  JOIN contracts c ON c.id = r.contract_id
  LEFT JOIN LATERAL (SELECT sum(ci.amount) AS credits FROM receivable_items ci
                       JOIN receivables cn ON cn.id = ci.receivable_id AND cn.status = 'ISSUED' AND cn.kind = 'CREDIT_NOTE'
                       JOIN receivable_items oi ON oi.id = ci.original_item_id
                      WHERE oi.receivable_id = r.id) cr ON true
  LEFT JOIN LATERAL (SELECT sum(a.amount) AS allocated FROM payment_allocations a
                      WHERE a.receivable_id = r.id AND a.reversed_at IS NULL) al ON true
  LEFT JOIN LATERAL (SELECT sum(d.amount) AS deducted FROM deposit_transactions d
                      WHERE d.receivable_id = r.id AND d.type = 'DEDUCT') dd ON true
 WHERE r.status = 'ISSUED';

CREATE VIEW v_payment_balances WITH (security_invoker = true) AS
SELECT p.id AS payment_id, p.organization_id, p.tenant_id, p.payment_date, p.amount, p.status,
       coalesce(sum(a.amount) FILTER (WHERE a.reversed_at IS NULL), 0) AS allocated,
       p.amount - coalesce(sum(a.amount) FILTER (WHERE a.reversed_at IS NULL), 0) AS unallocated
  FROM payments p LEFT JOIN payment_allocations a ON a.payment_id = p.id
 WHERE p.status = 'VERIFIED'
 GROUP BY p.id;

CREATE VIEW v_deposit_balances WITH (security_invoker = true) AS
SELECT d.id AS deposit_id, d.organization_id, d.contract_id, d.required_amount,
       coalesce(sum(t.amount) FILTER (WHERE t.type = 'RECEIVE'), 0)
     - coalesce(sum(t.amount) FILTER (WHERE t.type IN ('REFUND','DEDUCT')), 0) AS held,
       greatest(d.required_amount - (coalesce(sum(t.amount) FILTER (WHERE t.type = 'RECEIVE'), 0)
     - coalesce(sum(t.amount) FILTER (WHERE t.type IN ('REFUND','DEDUCT')), 0)), 0) AS shortfall
  FROM deposits d LEFT JOIN deposit_transactions t ON t.deposit_id = d.id
 GROUP BY d.id;

CREATE VIEW v_trial_balance WITH (security_invoker = true) AS
SELECT l.organization_id, a.code, a.name, a.account_type, sum(l.debit) AS debit, sum(l.credit) AS credit,
       sum(l.debit) - sum(l.credit) AS balance_dr
  FROM journal_lines l JOIN ledger_accounts a ON a.id = l.account_id
 GROUP BY l.organization_id, a.code, a.name, a.account_type;

-- ============================================================ PHÁT HÀNH
CREATE FUNCTION app.issue_receivable(p_rcv uuid, p_posting_date date) RETURNS void LANGUAGE plpgsql AS $$
DECLARE r receivables; v_total numeric; v_ev uuid;
BEGIN
  SELECT * INTO r FROM receivables WHERE id = p_rcv FOR UPDATE;
  IF r.status = 'ISSUED' THEN RETURN; END IF;
  SELECT coalesce(sum(amount), 0) INTO v_total FROM receivable_items WHERE receivable_id = r.id;
  v_ev := app.post_event(r.organization_id, 'RECEIVABLE', r.id,
            CASE r.kind WHEN 'CREDIT_NOTE' THEN 'CREDIT_NOTE_ISSUED' WHEN 'ADJUSTMENT' THEN 'ADJUSTMENT_ISSUED' ELSE 'RECEIVABLE_ISSUED' END,
            'RCV-ISSUE:' || r.id, p_posting_date,
            app.pair('131', '3387', v_total, r.receivable_no, r.property_id));
  UPDATE receivables SET total_amount = v_total, status = 'ISSUED', issued_at = now(), issue_event_id = v_ev WHERE id = r.id;
END $$;

-- Sinh khoản thu định kỳ (generation_key duy nhất; chạy lại không trùng)
CREATE FUNCTION public.fin_generate_receivables(p_contract uuid, p_through date, p_issue boolean DEFAULT true,
                                                p_posting_date date DEFAULT current_date) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; k int := 0; ps date; pe date; v_key text; r receivables; o record; res jsonb := '[]'::jsonb;
BEGIN
  c := app.contract_for_update(p_contract, NULL);
  PERFORM app.assert_access(c.organization_id, c.property_id, 'finance.post');
  IF c.status NOT IN ('SIGNED','ACTIVE','TERMINATING') THEN
    RAISE EXCEPTION 'Hợp đồng chưa ký, không sinh khoản thu' USING ERRCODE = 'PM409'; END IF;
  LOOP
    ps := app.add_months(c.start_date, k * c.payment_cycle);
    EXIT WHEN ps > p_through OR ps >= c.ends_before;
    pe := least(app.add_months(c.start_date, (k + 1) * c.payment_cycle), c.ends_before);
    k := k + 1;
    v_key := 'RENT:' || c.id || ':' || ps;
    SELECT * INTO r FROM receivables WHERE organization_id = c.organization_id AND generation_key = v_key FOR UPDATE;
    IF r.status = 'ISSUED' THEN CONTINUE; END IF;
    IF r.id IS NULL THEN
      INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                               due_date, generation_key)
      VALUES (c.organization_id, c.id, c.property_id, 'INVOICE', c.contract_no || '-' || to_char(ps, 'YYYYMMDD'), ps, pe - 1,
              app.due_date_for(ps, c.due_day), v_key)
      RETURNING * INTO r;
    ELSE
      DELETE FROM receivable_items WHERE receivable_id = r.id;    -- nháp: tính lại theo phiên bản hiện hành
    END IF;
    FOR o IN SELECT month_start, charge_id, charge_type, contract_unit_id, unit_id, min(service_from) sf,
                    max(service_ends_before) se, sum(amount) amt
               FROM app.contract_obligations(c.id, ps, pe) GROUP BY 1,2,3,4,5 ORDER BY 1, 5 NULLS FIRST LOOP
      CONTINUE WHEN o.amt = 0;
      INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                    contract_charge_id, service_from, service_ends_before)
      VALUES (c.organization_id, r.id, o.charge_type,
              CASE o.charge_type WHEN 'RENT' THEN 'Tiền thuê ' ELSE o.charge_type || ' ' END || to_char(o.month_start, 'MM/YYYY') ||
              CASE WHEN o.unit_id IS NULL THEN ' – trọn gói/cấp hợp đồng'
                   ELSE ' – phòng ' || (SELECT code FROM units WHERE id = o.unit_id) END,
              1, o.amt, o.amt, o.charge_id, o.sf, o.se);
    END LOOP;
    UPDATE receivables SET total_amount = (SELECT coalesce(sum(amount),0) FROM receivable_items WHERE receivable_id = r.id)
     WHERE id = r.id;
    IF p_issue THEN PERFORM app.issue_receivable(r.id, p_posting_date); END IF;
    res := res || jsonb_build_array(r.id);
  END LOOP;
  RETURN res;
END $$;

-- ============================================================ THANH TOÁN
CREATE FUNCTION public.fin_record_payment(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; v_hash text;
BEGIN
  PERFORM app.assert_access(p_org, NULL, 'finance.post');
  v_hash := md5((p - 'idempotency_key')::text);
  SELECT * INTO v FROM payments WHERE organization_id = p_org AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN
    IF v.payload_hash <> v_hash THEN RAISE EXCEPTION 'Idempotency key đã dùng với nội dung khác' USING ERRCODE = 'PM409'; END IF;
    RETURN v.id;
  END IF;
  BEGIN
    INSERT INTO payments (organization_id, tenant_id, payment_date, amount, method, transaction_ref, status, recorded_by,
                          idempotency_key, payload_hash)
    VALUES (p_org, (p->>'tenant_id')::uuid, (p->>'payment_date')::date, (p->>'amount')::numeric,
            coalesce(p->>'method','BANK_TRANSFER'), p->>'transaction_ref', 'PENDING', app.current_user_id(),
            p->>'idempotency_key', v_hash)
    RETURNING * INTO v;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Mã giao dịch % đã được ghi nhận', p->>'transaction_ref' USING ERRCODE = 'PM409';
  END;
  PERFORM app.audit(p_org, 'CREATE', 'payment', v.id, NULL, p);
  RETURN v.id;
END $$;

CREATE FUNCTION public.fin_verify_payment(p_payment uuid, p_posting_date date DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; v_ev uuid;
BEGIN
  SELECT * INTO v FROM payments WHERE id = p_payment FOR UPDATE;
  PERFORM app.assert_access(v.organization_id, NULL, 'finance.post');
  IF v.status = 'VERIFIED' THEN RETURN; END IF;
  IF v.status <> 'PENDING' THEN RAISE EXCEPTION 'Thanh toán không ở trạng thái chờ xác nhận' USING ERRCODE = 'PM409'; END IF;
  IF v.recorded_by IS NOT NULL AND v.recorded_by = app.current_user_id() THEN
    RAISE EXCEPTION 'Người ghi nhận không tự xác nhận thanh toán' USING ERRCODE = 'PM403'; END IF;
  v_ev := app.post_event(v.organization_id, 'PAYMENT', v.id, 'PAYMENT_RECEIVED', 'PAY-VERIFY:' || v.id,
            coalesce(p_posting_date, v.payment_date),
            app.pair(CASE v.method WHEN 'CASH' THEN '1111' ELSE '1121' END, '3388', v.amount,
                     'Thu tiền ' || coalesce(v.transaction_ref, ''), NULL));
  UPDATE payments SET status = 'VERIFIED', verified_by = app.current_user_id(), event_id = v_ev WHERE id = v.id;
END $$;

-- p_allocs: [{"receivable_id":..,"amount":..}]
CREATE FUNCTION public.fin_allocate_payment(p_payment uuid, p_allocs jsonb, p_key text, p_date date DEFAULT NULL) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; a jsonb; i int := 0; r receivables; v_tenant uuid; v_unalloc numeric; v_out numeric; v_amt numeric;
        v_id uuid; v_ev uuid; v_k text; n int := 0;
BEGIN
  SELECT * INTO v FROM payments WHERE id = p_payment FOR UPDATE;          -- khóa payment
  PERFORM app.assert_access(v.organization_id, NULL, 'finance.post');
  IF v.status <> 'VERIFIED' THEN RAISE EXCEPTION 'Chỉ phân bổ thanh toán đã xác nhận' USING ERRCODE = 'PM409'; END IF;
  -- khóa các khoản thu theo thứ tự id ổn định
  PERFORM 1 FROM receivables WHERE id IN (SELECT (e->>'receivable_id')::uuid FROM jsonb_array_elements(p_allocs) e)
    ORDER BY id FOR UPDATE;
  FOR a IN SELECT * FROM jsonb_array_elements(p_allocs) LOOP
    i := i + 1;
    v_k := p_key || ':' || i;
    IF EXISTS (SELECT 1 FROM payment_allocations WHERE organization_id = v.organization_id AND idempotency_key = v_k) THEN
      CONTINUE;                                                           -- retry
    END IF;
    v_amt := (a->>'amount')::numeric;
    SELECT * INTO r FROM receivables WHERE id = (a->>'receivable_id')::uuid;
    SELECT tenant_id INTO v_tenant FROM contracts WHERE id = r.contract_id;
    IF r.organization_id <> v.organization_id OR v_tenant <> v.tenant_id OR r.currency <> v.currency THEN
      RAISE EXCEPTION 'Khoản thu không cùng khách/tổ chức/tiền tệ với thanh toán' USING ERRCODE = 'PM422'; END IF;
    IF r.status <> 'ISSUED' OR r.kind = 'CREDIT_NOTE' THEN
      RAISE EXCEPTION 'Khoản thu chưa phát hành hoặc là chứng từ giảm' USING ERRCODE = 'PM422'; END IF;
    IF v_amt IS NULL OR v_amt <= 0 THEN RAISE EXCEPTION 'Số phân bổ phải > 0' USING ERRCODE = 'PM422'; END IF;
    SELECT unallocated INTO v_unalloc FROM v_payment_balances WHERE payment_id = v.id;
    SELECT outstanding INTO v_out FROM v_receivable_balances WHERE receivable_id = r.id;
    IF v_amt > v_unalloc THEN RAISE EXCEPTION 'Vượt số tiền chưa phân bổ (%)', v_unalloc USING ERRCODE = 'PM422'; END IF;
    IF v_amt > v_out THEN RAISE EXCEPTION 'Vượt số còn phải thu của % (%)', r.receivable_no, v_out USING ERRCODE = 'PM422'; END IF;
    v_id := gen_random_uuid();
    v_ev := app.post_event(v.organization_id, 'PAYMENT_ALLOCATION', v_id, 'PAYMENT_ALLOCATED', 'ALLOC:' || v_k,
              coalesce(p_date, v.payment_date), app.pair('3388', '131', v_amt, 'Phân bổ ' || r.receivable_no, r.property_id));
    INSERT INTO payment_allocations (id, organization_id, payment_id, receivable_id, amount, effective_date, event_id, idempotency_key)
    VALUES (v_id, v.organization_id, v.id, r.id, v_amt, coalesce(p_date, v.payment_date), v_ev, v_k);
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

-- Giải phân bổ phần vượt nghĩa vụ (sau credit): đánh dấu reversed + tạo dòng thay thế; tiền trở thành dư trả trước
CREATE FUNCTION app.unallocate_excess(p_rcv uuid, p_excess numeric, p_date date, p_ref text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE a payment_allocations; v_take numeric; v_ev uuid; v_ev2 uuid; v_rem numeric := p_excess; r receivables;
BEGIN
  SELECT * INTO r FROM receivables WHERE id = p_rcv;
  FOR a IN SELECT * FROM payment_allocations WHERE receivable_id = p_rcv AND reversed_at IS NULL
           ORDER BY created_at DESC, id FOR UPDATE LOOP
    EXIT WHEN v_rem <= 0;
    v_take := least(a.amount, v_rem);
    v_ev := app.post_event(a.organization_id, 'PAYMENT_ALLOCATION', a.id, 'ALLOCATION_REVERSED', 'ALLOC-REV:' || a.id || ':' || p_ref,
              p_date, app.pair('131', '3388', a.amount, 'Giải phân bổ ' || r.receivable_no, r.property_id));
    UPDATE payment_allocations SET reversed_at = now(), reversal_event_id = v_ev WHERE id = a.id;
    IF a.amount - v_take > 0 THEN
      v_ev2 := app.post_event(a.organization_id, 'PAYMENT_ALLOCATION', a.id, 'PAYMENT_ALLOCATED', 'ALLOC-REPL:' || a.id || ':' || p_ref,
                p_date, app.pair('3388', '131', a.amount - v_take, 'Phân bổ lại ' || r.receivable_no, r.property_id));
      INSERT INTO payment_allocations (organization_id, payment_id, receivable_id, amount, effective_date, event_id,
                                       replaces_allocation_id, idempotency_key)
      VALUES (a.organization_id, a.payment_id, a.receivable_id, a.amount - v_take, p_date, v_ev2, a.id, 'REPL:' || a.id || ':' || p_ref);
    END IF;
    v_rem := v_rem - v_take;
  END LOOP;
END $$;

-- ============================================================ CỌC (subledger riêng, không vào doanh thu)
CREATE FUNCTION app.deposit_for_update(p_contract uuid) RETURNS deposits LANGUAGE plpgsql AS $$
DECLARE d deposits; c contracts;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'finance.post');
  SELECT * INTO d FROM deposits WHERE contract_id = p_contract FOR UPDATE;
  RETURN d;
END $$;

-- p: {type RECEIVE|REFUND|DEDUCT, amount, date, method, receivable_id, approval_id, idempotency_key}
CREATE FUNCTION public.fin_deposit_transaction(p_contract uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE d deposits; c contracts; t deposit_transactions; v_id uuid := gen_random_uuid(); v_ev uuid; v_held numeric;
        v_amt numeric := (p->>'amount')::numeric; v_type text := p->>'type'; ap approvals; v_out numeric; v_cash text;
BEGIN
  d := app.deposit_for_update(p_contract);
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  SELECT * INTO t FROM deposit_transactions WHERE organization_id = d.organization_id AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN RETURN t.id; END IF;
  SELECT held INTO v_held FROM v_deposit_balances WHERE deposit_id = d.id;
  v_cash := CASE p->>'method' WHEN 'CASH' THEN '1111' ELSE '1121' END;
  IF v_type IN ('REFUND','DEDUCT') THEN
    SELECT * INTO ap FROM approvals WHERE id = (p->>'approval_id')::uuid AND organization_id = d.organization_id;
    IF ap.id IS NULL OR ap.status <> 'APPROVED' OR ap.entity_id <> d.id THEN
      RAISE EXCEPTION 'Hoàn/khấu trừ cọc cần phê duyệt hợp lệ' USING ERRCODE = 'PM403'; END IF;
    IF v_amt > v_held THEN RAISE EXCEPTION 'Vượt số cọc thực giữ (%)', v_held USING ERRCODE = 'PM422'; END IF;
  END IF;
  IF v_type = 'RECEIVE' THEN
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_RECEIVED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair(v_cash, '344', v_amt, 'Nhận cọc ' || c.contract_no, c.property_id));
  ELSIF v_type = 'REFUND' THEN
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_REFUNDED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair('344', v_cash, v_amt, 'Hoàn cọc ' || c.contract_no, c.property_id));
  ELSIF v_type = 'DEDUCT' THEN
    SELECT outstanding INTO v_out FROM v_receivable_balances
     WHERE receivable_id = (p->>'receivable_id')::uuid AND contract_id = c.id;
    IF v_out IS NULL OR v_amt > v_out THEN RAISE EXCEPTION 'Khấu trừ vượt công nợ khoản thu' USING ERRCODE = 'PM422'; END IF;
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_DEDUCTED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair('344', '131', v_amt, 'Khấu trừ cọc ' || c.contract_no, c.property_id));
  ELSE RAISE EXCEPTION 'Loại giao dịch cọc không hợp lệ' USING ERRCODE = 'PM422';
  END IF;
  INSERT INTO deposit_transactions (id, organization_id, deposit_id, type, amount, date, receivable_id, approval_id, event_id, idempotency_key)
  VALUES (v_id, d.organization_id, d.id, v_type, v_amt, (p->>'date')::date, (p->>'receivable_id')::uuid,
          (p->>'approval_id')::uuid, v_ev, p->>'idempotency_key');
  PERFORM app.audit(d.organization_id, v_type, 'deposit', d.id, NULL, p);
  RETURN v_id;
END $$;

-- ============================================================ GHI NHẬN DOANH THU THEO KỲ DỊCH VỤ
CREATE FUNCTION public.fin_recognize_revenue(p_org uuid, p_through date, p_posting_date date) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE it record; n int := 0;
BEGIN
  PERFORM app.assert_access(p_org, NULL, 'finance.post');
  FOR it IN SELECT ri.*, r.property_id FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
             WHERE r.organization_id = p_org AND r.status = 'ISSUED' AND ri.service_ends_before <= p_through + 1
               AND ri.amount <> 0
               AND NOT EXISTS (SELECT 1 FROM financial_events e WHERE e.organization_id = p_org
                                AND e.idempotency_key = 'REVREC:' || ri.id)
             ORDER BY ri.service_from, ri.id LOOP
    PERFORM app.post_event(p_org, 'REVENUE_RECOGNITION', it.id, 'REVENUE_RECOGNIZED', 'REVREC:' || it.id, p_posting_date,
              app.pair('3387', '5113', it.amount, it.description, it.property_id));
    n := n + 1;
  END LOOP;
  RETURN n;
END $$;

CREATE FUNCTION public.fin_set_period_status(p_period uuid, p_status text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE pr accounting_periods;
BEGIN
  SELECT * INTO pr FROM accounting_periods WHERE id = p_period FOR UPDATE;
  PERFORM app.assert_access(pr.organization_id, NULL, 'finance.approve');
  UPDATE accounting_periods SET status = p_status,
         locked_at = CASE WHEN p_status = 'LOCKED' THEN now() END,
         locked_by = CASE WHEN p_status = 'LOCKED' THEN app.current_user_id() END WHERE id = pr.id;
  PERFORM app.audit(pr.organization_id, 'PERIOD_' || p_status, 'accounting_period', pr.id, NULL, NULL);
END $$;

-- ============================================================ ÁP DỤNG PHỤ LỤC: delta theo kỳ đã phát hành
CREATE FUNCTION app.apply_case_inner(p_case uuid, p_posting_date date) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE k lease_change_cases; c contracts; n contract_versions; d record; v_adj uuid; v_cn uuid; oi record;
        v_rem numeric; v_take numeric; v_orig uuid; v_tag text; rb record; v_adj_total numeric := 0; v_cn_total numeric := 0;
BEGIN
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case;
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  SELECT * INTO n FROM contract_versions WHERE id = k.version_id;
  v_tag := coalesce(n.amendment_no, 'v' || n.version_no);
  FOR d IN SELECT * FROM app.case_deltas(k.id, false) WHERE delta <> 0 ORDER BY month_start, charge_type LOOP
    IF d.delta > 0 THEN
      IF v_adj IS NULL THEN
        INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                                 due_date, lease_change_case_id)
        VALUES (c.organization_id, c.id, c.property_id, 'ADJUSTMENT', c.contract_no || '-' || v_tag || '-DC', d.month_start,
                d.month_start, p_posting_date, k.id) RETURNING id INTO v_adj;
      END IF;
      SELECT ri.id INTO v_orig FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
       WHERE r.contract_id = c.id AND r.status = 'ISSUED' AND ri.amount > 0 AND ri.charge_type = d.charge_type
         AND app.month_start(ri.service_from) = d.month_start ORDER BY r.kind = 'INVOICE' DESC, ri.created_at LIMIT 1;
      INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                    lease_change_case_id, original_item_id, service_from, service_ends_before, adjustment_key)
      VALUES (c.organization_id, v_adj, d.charge_type,
              'Điều chỉnh tăng ' || to_char(d.month_start, 'MM/YYYY') || ' theo ' || v_tag || ': nghĩa vụ mới ' ||
              app.fmt_vnd(d.new_amount) || ' − đã phát hành ' || app.fmt_vnd(d.issued_amount),
              1, d.delta, d.delta, k.id, v_orig, greatest(d.month_start, k.effective_date), app.add_months(d.month_start, 1),
              k.id || ':' || d.month_start || ':' || d.charge_type);
      v_adj_total := v_adj_total + d.delta;
    ELSE
      IF v_cn IS NULL THEN
        INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                                 due_date, lease_change_case_id)
        VALUES (c.organization_id, c.id, c.property_id, 'CREDIT_NOTE', c.contract_no || '-' || v_tag || '-GG', d.month_start,
                d.month_start, p_posting_date, k.id) RETURNING id INTO v_cn;
      END IF;
      v_rem := -d.delta;
      -- tách credit theo các dòng gốc dương của tháng, mới nhất trước, không vượt giá trị còn lại của dòng gốc
      FOR oi IN SELECT ri.id, ri.amount + coalesce((SELECT sum(x.amount) FROM receivable_items x JOIN receivables xr ON xr.id = x.receivable_id
                                                      WHERE x.original_item_id = ri.id AND x.amount < 0 AND xr.status = 'ISSUED'), 0) AS cap
                  FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
                 WHERE r.contract_id = c.id AND r.status = 'ISSUED' AND ri.amount > 0 AND ri.charge_type = d.charge_type
                   AND app.month_start(ri.service_from) = d.month_start
                 ORDER BY ri.created_at DESC, ri.id LOOP
        EXIT WHEN v_rem <= 0;
        v_take := least(v_rem, oi.cap);
        CONTINUE WHEN v_take <= 0;
        INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                      lease_change_case_id, original_item_id, service_from, service_ends_before, adjustment_key)
        VALUES (c.organization_id, v_cn, d.charge_type,
                'Điều chỉnh giảm ' || to_char(d.month_start, 'MM/YYYY') || ' theo ' || v_tag || ': nghĩa vụ mới ' ||
                app.fmt_vnd(d.new_amount) || ' − đã phát hành ' || app.fmt_vnd(d.issued_amount),
                1, -v_take, -v_take, k.id, oi.id, greatest(d.month_start, k.effective_date), app.add_months(d.month_start, 1),
                k.id || ':' || d.month_start || ':' || d.charge_type || ':' || oi.id);
        v_rem := v_rem - v_take;
        v_cn_total := v_cn_total - v_take;
      END LOOP;
      IF v_rem > 0 THEN RAISE EXCEPTION 'Không tìm đủ dòng gốc để giảm % tháng %', v_rem, d.month_start USING ERRCODE = 'PM422'; END IF;
    END IF;
  END LOOP;
  IF v_adj IS NOT NULL THEN
    UPDATE receivables SET period_end = (SELECT max(service_ends_before) - 1 FROM receivable_items WHERE receivable_id = v_adj)
     WHERE id = v_adj;
    PERFORM app.issue_receivable(v_adj, p_posting_date);
  END IF;
  IF v_cn IS NOT NULL THEN
    UPDATE receivables SET period_end = (SELECT max(service_ends_before) - 1 FROM receivable_items WHERE receivable_id = v_cn)
     WHERE id = v_cn;
    PERFORM app.issue_receivable(v_cn, p_posting_date);
    -- phần đã phân bổ vượt nghĩa vụ mới → giải phân bổ thành tiền trả trước (không tự hoàn tiền, không sửa payment)
    FOR rb IN SELECT * FROM v_receivable_balances WHERE contract_id = c.id AND outstanding < 0 LOOP
      PERFORM app.unallocate_excess(rb.receivable_id, -rb.outstanding, p_posting_date, k.id::text);
    END LOOP;
  END IF;
  UPDATE deposits SET required_amount = n.deposit_required WHERE contract_id = c.id;
  UPDATE contracts SET monthly_rent = n.total_monthly_rent, deposit_required = n.deposit_required WHERE id = c.id;
  RETURN jsonb_build_object('adjustment_receivable_id', v_adj, 'adjustment_total', v_adj_total,
                            'credit_note_id', v_cn, 'credit_total', v_cn_total, 'net_delta', v_adj_total + v_cn_total);
END $$;

CREATE FUNCTION public.lease_change_apply(p_case uuid, p_posting_date date DEFAULT current_date,
                                          p_as_of date DEFAULT current_date) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE k lease_change_cases; c contracts; res jsonb;
BEGIN
  k := app.case_for_update(p_case, NULL);
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.sign');
  IF k.status = 'APPLIED' THEN
    RETURN jsonb_build_object('status', 'APPLIED', 'idempotent_replay', true,
      'adjustment_receivable_id', (SELECT id FROM receivables WHERE lease_change_case_id = k.id AND kind = 'ADJUSTMENT'),
      'credit_note_id', (SELECT id FROM receivables WHERE lease_change_case_id = k.id AND kind = 'CREDIT_NOTE'));
  END IF;
  IF k.status NOT IN ('SIGNED_SCHEDULED','FAILED_RETRYABLE') THEN
    RAISE EXCEPTION 'Chỉ áp dụng phụ lục đã ký (hiện %)', k.status USING ERRCODE = 'PM409'; END IF;
  IF k.effective_date > p_as_of THEN
    RAISE EXCEPTION 'Chưa đến ngày hiệu lực %', k.effective_date USING ERRCODE = 'PM409'; END IF;
  BEGIN
    res := app.apply_case_inner(k.id, p_posting_date);
    UPDATE lease_change_cases SET status = 'APPLIED', applied_at = now(), last_error = NULL,
           row_version = row_version + 1, updated_at = now() WHERE id = k.id;
    PERFORM app.audit(c.organization_id, 'APPLY', 'lease_change_case', k.id, NULL, res);
    RETURN res || jsonb_build_object('status', 'APPLIED');
  EXCEPTION WHEN OTHERS THEN
    -- không ghi một nửa: subtransaction đã rollback; chỉ đánh dấu lỗi để retry
    UPDATE lease_change_cases SET status = 'FAILED_RETRYABLE', last_error = SQLERRM, row_version = row_version + 1,
           updated_at = now() WHERE id = k.id;
    RETURN jsonb_build_object('status', 'FAILED_RETRYABLE', 'error', SQLERRM, 'sqlstate', SQLSTATE);
  END;
END $$;

-- ============================================================ CHIA/GỘP VẬT LÝ (DL20)
-- payload SPLIT: {old_unit_id, new_units:[{code,name,area}]}; MERGE: {old_unit_ids:[..], new_unit:{code,name,area}}
CREATE FUNCTION public.unit_apply_change(p_case uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE k unit_change_cases; olds uuid[]; o units; nu jsonb; v_new uuid; v_conf text; res jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO k FROM unit_change_cases WHERE id = p_case;
  PERFORM app.assert_access(k.organization_id, k.property_id, 'property.manage');
  PERFORM app.lock_property(k.property_id);
  SELECT * INTO k FROM unit_change_cases WHERE id = p_case FOR UPDATE;
  IF k.status = 'APPLIED' THEN RETURN jsonb_build_object('status','APPLIED'); END IF;
  IF k.status <> 'APPROVED' THEN RAISE EXCEPTION 'Case chia/gộp chưa duyệt' USING ERRCODE = 'PM409'; END IF;
  PERFORM app.expire_reservations(k.organization_id);
  olds := CASE k.type WHEN 'SPLIT' THEN ARRAY[(k.payload_json->>'old_unit_id')::uuid]
          ELSE ARRAY(SELECT jsonb_array_elements_text(k.payload_json->'old_unit_ids')::uuid) END;
  -- chặn nếu còn giữ chỗ/cam kết từ ngày hiệu lực trở đi
  SELECT string_agg(DISTINCT u.code || ' [' || ob.starts_on || ',' || ob.ends_before || ')', ', ') INTO v_conf
    FROM occupancy_blocks ob JOIN units u ON u.id = ob.unit_id
   WHERE ob.unit_id = ANY (olds) AND ob.status IN ('RESERVED','COMMITTED') AND ob.ends_before > k.effective_date;
  IF v_conf IS NOT NULL THEN
    RAISE EXCEPTION 'Còn cam kết/giữ chỗ tương lai trên phòng: %. Xử lý (chuyển phòng/thu hẹp) trước khi chia/gộp.', v_conf
      USING ERRCODE = 'PM409';
  END IF;
  FOR o IN SELECT * FROM units WHERE id = ANY (olds) FOR UPDATE LOOP
    UPDATE units SET valid_to = k.effective_date, updated_at = now() WHERE id = o.id;   -- giữ lịch sử mã cũ
  END LOOP;
  SELECT * INTO o FROM units WHERE id = olds[1];
  FOR nu IN SELECT * FROM jsonb_array_elements(CASE k.type WHEN 'SPLIT' THEN k.payload_json->'new_units'
                                                ELSE jsonb_build_array(k.payload_json->'new_unit') END) LOOP
    INSERT INTO units (organization_id, property_id, floor_id, parent_unit_id, code, name, type, rentable_area, valid_from)
    VALUES (k.organization_id, k.property_id, o.floor_id, o.parent_unit_id, nu->>'code', nu->>'name', o.type,
            (nu->>'area')::numeric, k.effective_date) RETURNING id INTO v_new;
    INSERT INTO unit_lineage (organization_id, case_id, old_unit_id, new_unit_id, transferred_area)
    SELECT k.organization_id, k.id, x, v_new, CASE k.type WHEN 'SPLIT' THEN (nu->>'area')::numeric
                                                ELSE (SELECT rentable_area FROM units WHERE id = x) END
      FROM unnest(olds) x;
    res := res || jsonb_build_array(v_new);
  END LOOP;
  UPDATE unit_change_cases SET status = 'APPLIED' WHERE id = k.id;
  PERFORM app.audit(k.organization_id, 'APPLY', 'unit_change_case', k.id, NULL, res);
  RETURN jsonb_build_object('status','APPLIED','new_units', res);
END $$;

-- ============================================================ BÁO CÁO
-- Phân bổ giá gói CHỈ để báo cáo: tổng đúng bằng giá gói, phần dư làm tròn dồn dòng cuối; không ghi gì.
CREATE FUNCTION public.report_package_allocation(p_version uuid, p_basis text DEFAULT 'AREA', p_weights jsonb DEFAULT NULL)
RETURNS TABLE (unit_id uuid, unit_code text, area numeric, weight numeric, allocated_amount numeric, label text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v contract_versions; c contracts; v_total numeric; v_wsum numeric;
BEGIN
  SELECT * INTO v FROM contract_versions WHERE id = p_version;
  SELECT * INTO c FROM contracts WHERE id = v.contract_id;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.read');
  IF v.pricing_method = 'PER_UNIT' THEN RAISE EXCEPTION 'Phiên bản giá riêng không cần phân bổ' USING ERRCODE = 'PM422'; END IF;
  v_total := v.total_monthly_rent;
  RETURN QUERY
  WITH b AS (
    SELECT cu.unit_id, u.code, cu.rented_area,
           CASE WHEN p_basis = 'AREA' THEN cu.rented_area ELSE (p_weights->>(cu.unit_id::text))::numeric END AS w
      FROM contract_units cu JOIN units u ON u.id = cu.unit_id
     WHERE cu.contract_version_id = v.id AND cu.status = 'ACTIVE'),
  s AS (SELECT sum(w) AS ws FROM b),
  r AS (SELECT b.*, row_number() OVER (ORDER BY b.code) AS rn, count(*) OVER () AS cnt,
               round(v_total * b.w / s.ws, 0) AS amt FROM b, s)
  SELECT r.unit_id, r.code, r.rented_area, r.w,
         CASE WHEN r.rn = r.cnt THEN v_total - coalesce((SELECT sum(r2.amt) FROM r r2 WHERE r2.rn < r.cnt), 0) ELSE r.amt END,
         'Phân bổ báo cáo – không phải khoản thu'::text
    FROM r ORDER BY r.rn;
END $$;

-- Sơ đồ phòng as-of: mọi leaf còn hiệu lực tại ngày
CREATE FUNCTION public.lease_occupancy(p_property uuid, p_as_of date)
RETURNS TABLE (unit_id uuid, unit_code text, floor_id uuid, floor_name text, floor_level int, area numeric,
               state text, tenant_id uuid, tenant_name text, tenant_code text, tenant_color text,
               contract_id uuid, contract_no text, pricing_method text, in_package boolean, unit_rent numeric,
               package_rent numeric, next_commitment_from date)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v_org uuid;
BEGIN
  SELECT organization_id INTO v_org FROM properties WHERE id = p_property;
  PERFORM app.assert_access(v_org, p_property, 'lease.read');
  RETURN QUERY
  SELECT u.id, u.code, f.id, f.name, f.level, u.rentable_area,
         CASE WHEN cur.status = 'COMMITTED' THEN 'OCCUPIED'
              WHEN cur.status = 'RESERVED' THEN 'RESERVED'
              WHEN u.operational_status <> 'AVAILABLE' THEN 'MAINTENANCE'
              WHEN fut.status = 'COMMITTED' THEN 'COMMITTED_FUTURE'
              WHEN fut.status = 'RESERVED' THEN 'RESERVED_FUTURE'
              ELSE 'VACANT' END,
         t.id, t.name, t.code, t.display_color, ct.id, ct.contract_no, cv.pricing_method,
         cv.pricing_method <> 'PER_UNIT',
         (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1),
         CASE WHEN cv.pricing_method <> 'PER_UNIT' THEN cv.total_monthly_rent END,
         fut.starts_on
    FROM units u
    LEFT JOIN floors f ON f.id = u.floor_id
    LEFT JOIN LATERAL (SELECT * FROM occupancy_blocks ob WHERE ob.unit_id = u.id AND ob.status IN ('RESERVED','COMMITTED')
                        AND p_as_of >= ob.starts_on AND p_as_of < ob.ends_before LIMIT 1) cur ON true
    LEFT JOIN LATERAL (SELECT ob.starts_on, ob.status FROM occupancy_blocks ob WHERE ob.unit_id = u.id AND ob.status IN ('RESERVED','COMMITTED')
                        AND ob.starts_on > p_as_of ORDER BY ob.starts_on LIMIT 1) fut ON true
    LEFT JOIN contract_units cu ON cu.id = cur.contract_unit_id
    LEFT JOIN contract_versions cv ON cv.id = cu.contract_version_id
    LEFT JOIN contracts ct ON ct.id = cu.contract_id
    LEFT JOIN reservations rs ON rs.id = cur.reservation_id
    LEFT JOIN tenants t ON t.id = coalesce(ct.tenant_id, rs.tenant_id)
   WHERE u.property_id = p_property AND u.physical_leaf
     AND p_as_of >= u.valid_from AND (u.valid_to IS NULL OR p_as_of < u.valid_to)
   ORDER BY f.level NULLS LAST, u.code;
END $$;

-- Dashboard: khách distinct, hợp đồng distinct, phòng leaf distinct, diện tích không đếm cha/con hai lần
CREATE FUNCTION public.dashboard_kpis(p_org uuid, p_as_of date, p_property uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE res jsonb;
BEGIN
  PERFORM app.assert_access(p_org, p_property, 'lease.read');
  WITH occ AS (
    SELECT ob.unit_id, cu.contract_id, ct.tenant_id, u.rentable_area
      FROM occupancy_blocks ob JOIN contract_units cu ON cu.id = ob.contract_unit_id
      JOIN contracts ct ON ct.id = cu.contract_id JOIN units u ON u.id = ob.unit_id
     WHERE ob.organization_id = p_org AND ob.status = 'COMMITTED' AND p_as_of >= ob.starts_on AND p_as_of < ob.ends_before
       AND (p_property IS NULL OR ob.property_id = p_property) AND app.can_access_property(p_org, ob.property_id)),
  leaves AS (
    SELECT u.id, u.rentable_area FROM units u
     WHERE u.organization_id = p_org AND u.physical_leaf AND (p_property IS NULL OR u.property_id = p_property)
       AND p_as_of >= u.valid_from AND (u.valid_to IS NULL OR p_as_of < u.valid_to) AND app.can_access_property(p_org, u.property_id)),
  rent AS (
    SELECT DISTINCT ON (ct.id) ct.id, cv.total_monthly_rent
      FROM contracts ct JOIN contract_versions cv ON cv.id = app.version_as_of(ct.id, p_as_of)
     WHERE ct.id IN (SELECT contract_id FROM occ))
  SELECT jsonb_build_object(
    'as_of', p_as_of,
    'tenants', (SELECT count(DISTINCT tenant_id) FROM occ),
    'contracts', (SELECT count(DISTINCT contract_id) FROM occ),
    'leased_units', (SELECT count(DISTINCT unit_id) FROM occ),
    'leased_area', (SELECT coalesce(sum(rentable_area),0) FROM (SELECT DISTINCT unit_id, rentable_area FROM occ) z),
    'total_units', (SELECT count(*) FROM leaves),
    'total_area', (SELECT coalesce(sum(rentable_area),0) FROM leaves),
    'occupancy_rate_area', CASE WHEN (SELECT sum(rentable_area) FROM leaves) > 0 THEN
        round((SELECT coalesce(sum(rentable_area),0) FROM (SELECT DISTINCT unit_id, rentable_area FROM occ) z) * 100
              / (SELECT sum(rentable_area) FROM leaves), 2) END,
    'monthly_rent_contracted', (SELECT coalesce(sum(total_monthly_rent),0) FROM rent),
    'reserved_units', (SELECT count(DISTINCT ob.unit_id) FROM occupancy_blocks ob WHERE ob.organization_id = p_org
                        AND ob.status = 'RESERVED' AND p_as_of >= ob.starts_on AND p_as_of < ob.ends_before
                        AND (p_property IS NULL OR ob.property_id = p_property)),
    'future_committed_units', (SELECT count(DISTINCT ob.unit_id) FROM occupancy_blocks ob WHERE ob.organization_id = p_org
                        AND ob.status = 'COMMITTED' AND ob.starts_on > p_as_of
                        AND (p_property IS NULL OR ob.property_id = p_property))
  ) INTO res;
  RETURN res;
END $$;

-- Điều khoản hiện hành as-of (lịch sử phòng, diện tích, giá)
CREATE FUNCTION public.lease_contract_terms_as_of(p_contract uuid, p_as_of date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; v contract_versions;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  PERFORM app.assert_access(c.organization_id, c.property_id, 'lease.read');
  SELECT * INTO v FROM contract_versions WHERE id = app.version_as_of(p_contract, p_as_of);
  IF v.id IS NULL THEN RETURN jsonb_build_object('as_of', p_as_of, 'in_effect', false); END IF;
  RETURN jsonb_build_object('as_of', p_as_of, 'in_effect', true, 'version_no', v.version_no, 'amendment_no', v.amendment_no,
    'pricing_method', v.pricing_method, 'monthly_rent', v.total_monthly_rent, 'deposit_required', v.deposit_required,
    'units', (SELECT jsonb_agg(jsonb_build_object('unit', u.code, 'area', cu.rented_area,
                'rent', (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1))
                ORDER BY u.code)
              FROM contract_units cu JOIN units u ON u.id = cu.unit_id
             WHERE cu.contract_version_id = v.id AND p_as_of >= cu.start_date AND p_as_of < cu.ends_before),
    'total_area', (SELECT coalesce(sum(cu.rented_area),0) FROM contract_units cu
                    WHERE cu.contract_version_id = v.id AND p_as_of >= cu.start_date AND p_as_of < cu.ends_before));
END $$;

CREATE VIEW v_contract_history WITH (security_invoker = true) AS
SELECT cv.contract_id, ct.contract_no, ct.tenant_id, cv.id AS version_id, cv.version_no, cv.amendment_no, cv.amendment_type,
       cv.pricing_method, cv.total_monthly_rent, cv.deposit_required, cv.effective_date,
       coalesce(cv.effective_to, cv.contract_ends_before) - 1 AS effective_until, cv.status, cv.signed_at,
       (SELECT string_agg(u.code, ', ' ORDER BY u.code) FROM contract_units cu JOIN units u ON u.id = cu.unit_id
         WHERE cu.contract_version_id = cv.id) AS units,
       (SELECT sum(rented_area) FROM contract_units WHERE contract_version_id = cv.id) AS total_area,
       lc.id AS case_id, lc.type AS case_type, lc.status AS case_status, lc.reason
  FROM contract_versions cv JOIN contracts ct ON ct.id = cv.contract_id
  LEFT JOIN lease_change_cases lc ON lc.version_id = cv.id;

-- ===== 20261207000700_rls.sql =====
-- PM360 V1.0.1 — Migration 0007: Row Level Security (default deny) + quyền thực thi
-- Client (authenticated) CHỈ được SELECT theo tổ chức/phạm vi tài sản; mọi ghi đi qua RPC SECURITY DEFINER
-- có kiểm quyền. Không có policy INSERT/UPDATE/DELETE → bị từ chối mặc định.

DO $$
DECLARE t text;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM anon, authenticated', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated', t);
  END LOOP;
END $$;
GRANT SELECT ON v_receivable_balances, v_payment_balances, v_deposit_balances, v_trial_balance, v_contract_history TO authenticated;
REVOKE ALL ON v_receivable_balances, v_payment_balances, v_deposit_balances, v_trial_balance, v_contract_history FROM anon;

-- danh mục / identity
CREATE POLICY sel ON organizations FOR SELECT TO authenticated USING (app.is_member(id));
CREATE POLICY sel ON users FOR SELECT TO authenticated USING (
  id = app.current_user_id() OR EXISTS (SELECT 1 FROM organization_memberships m WHERE m.user_id = users.id AND app.is_member(m.organization_id)));
CREATE POLICY sel ON permissions FOR SELECT TO authenticated USING (true);
CREATE POLICY sel ON organization_memberships FOR SELECT TO authenticated USING (app.is_member(organization_id));
CREATE POLICY sel ON roles FOR SELECT TO authenticated USING (app.is_member(organization_id));
CREATE POLICY sel ON role_permissions FOR SELECT TO authenticated USING (app.is_member(organization_id));
CREATE POLICY sel ON user_roles FOR SELECT TO authenticated USING (app.is_member(organization_id));
CREATE POLICY sel ON user_scopes FOR SELECT TO authenticated USING (
  user_id = app.current_user_id() OR app.has_permission(organization_id, 'admin.users'));
CREATE POLICY sel ON audit_logs FOR SELECT TO authenticated USING (app.has_permission(organization_id, 'admin.users'));
CREATE POLICY sel ON approvals FOR SELECT TO authenticated USING (app.is_member(organization_id));
CREATE POLICY sel ON documents FOR SELECT TO authenticated USING (
  app.is_member(organization_id) AND (uploaded_by = app.current_user_id() OR app.has_permission(organization_id, 'property.all')));

-- tài sản / mặt bằng (theo phạm vi)
CREATE POLICY sel ON properties FOR SELECT TO authenticated USING (app.can_access_property(organization_id, id));
CREATE POLICY sel ON floors FOR SELECT TO authenticated USING (app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON units FOR SELECT TO authenticated USING (app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON unit_change_cases FOR SELECT TO authenticated USING (app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON unit_lineage FOR SELECT TO authenticated USING (
  EXISTS (SELECT 1 FROM unit_change_cases k WHERE k.id = case_id AND app.can_access_property(k.organization_id, k.property_id)));

-- cho thuê
CREATE POLICY sel ON tenants FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'lease.read') AND (app.has_permission(organization_id, 'property.all')
   OR EXISTS (SELECT 1 FROM contracts c WHERE c.tenant_id = tenants.id AND app.can_access_property(c.organization_id, c.property_id))
   OR EXISTS (SELECT 1 FROM reservations r WHERE r.tenant_id = tenants.id AND app.can_access_property(r.organization_id, r.property_id))));
CREATE POLICY sel ON leads FOR SELECT TO authenticated USING (app.has_permission(organization_id, 'lease.read'));
CREATE POLICY sel ON contracts FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'lease.read') AND app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON contract_versions FOR SELECT TO authenticated USING (
  EXISTS (SELECT 1 FROM contracts c WHERE c.id = contract_id));                 -- kế thừa RLS của contracts
CREATE POLICY sel ON contract_units FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'lease.read') AND app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON contract_charges FOR SELECT TO authenticated USING (
  EXISTS (SELECT 1 FROM contracts c WHERE c.id = contract_id));
CREATE POLICY sel ON reservations FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'lease.read') AND app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON occupancy_blocks FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'lease.read') AND app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON lease_change_cases FOR SELECT TO authenticated USING (
  EXISTS (SELECT 1 FROM contracts c WHERE c.id = contract_id));
CREATE POLICY sel ON deposits FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'finance.read') AND EXISTS (SELECT 1 FROM contracts c WHERE c.id = contract_id));

-- tài chính
CREATE POLICY sel ON ledger_accounts FOR SELECT TO authenticated USING (app.has_permission(organization_id, 'finance.read'));
CREATE POLICY sel ON accounting_periods FOR SELECT TO authenticated USING (app.has_permission(organization_id, 'finance.read'));
CREATE POLICY sel ON bank_accounts FOR SELECT TO authenticated USING (app.has_permission(organization_id, 'finance.approve'));
CREATE POLICY sel ON cash_accounts FOR SELECT TO authenticated USING (app.has_permission(organization_id, 'finance.read'));
CREATE POLICY sel ON receivables FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'finance.read') AND app.can_access_property(organization_id, property_id));
CREATE POLICY sel ON receivable_items FOR SELECT TO authenticated USING (
  EXISTS (SELECT 1 FROM receivables r WHERE r.id = receivable_id));
CREATE POLICY sel ON payments FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'finance.read') AND (app.has_permission(organization_id, 'property.all')
   OR EXISTS (SELECT 1 FROM contracts c WHERE c.tenant_id = payments.tenant_id AND app.can_access_property(c.organization_id, c.property_id))));
CREATE POLICY sel ON payment_allocations FOR SELECT TO authenticated USING (
  EXISTS (SELECT 1 FROM receivables r WHERE r.id = receivable_id));
CREATE POLICY sel ON deposit_transactions FOR SELECT TO authenticated USING (
  EXISTS (SELECT 1 FROM deposits d WHERE d.id = deposit_id));
-- Sổ cái: chỉ người có finance.read + toàn quyền tài sản (kế toán trưởng/chủ sở hữu)
CREATE POLICY sel ON financial_events FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'finance.read') AND app.has_permission(organization_id, 'property.all'));
CREATE POLICY sel ON journal_entries FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'finance.read') AND app.has_permission(organization_id, 'property.all'));
CREATE POLICY sel ON journal_lines FOR SELECT TO authenticated USING (
  app.has_permission(organization_id, 'finance.read') AND app.has_permission(organization_id, 'property.all'));

-- ---------------------------------------------------------------- quyền thực thi hàm
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.is_service(), app.current_user_id(), app.is_member(uuid), app.has_permission(uuid, text),
  app.can_access_property(uuid, uuid) TO authenticated, service_role;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION
  public.lease_create_tenant(uuid, jsonb), public.lease_create_contract(uuid, jsonb),
  public.lease_contract_transition(uuid, text, int, jsonb), public.lease_reserve(uuid, jsonb),
  public.lease_cancel_reservation(uuid, text), public.lease_change_create(uuid, text, date, uuid, text, jsonb),
  public.lease_change_preview(uuid), public.lease_change_transition(uuid, text, int, jsonb),
  public.fin_record_payment(uuid, jsonb), public.fin_verify_payment(uuid, date),
  public.fin_allocate_payment(uuid, jsonb, text, date), public.fin_deposit_transaction(uuid, jsonb),
  public.report_package_allocation(uuid, text, jsonb), public.lease_occupancy(uuid, date),
  public.dashboard_kpis(uuid, date, uuid), public.lease_contract_terms_as_of(uuid, date),
  public.unit_apply_change(uuid)
TO authenticated;
-- chỉ server/job (service_role) mới chạy: sinh/áp dụng/ghi nhận doanh thu/khóa kỳ
GRANT EXECUTE ON FUNCTION public.fin_generate_receivables(uuid, date, boolean, date),
  public.lease_change_apply(uuid, date, date), public.fin_recognize_revenue(uuid, date, date),
  public.fin_set_period_status(uuid, text) TO service_role;
GRANT EXECUTE ON FUNCTION public.fin_set_period_status(uuid, text) TO authenticated;  -- vẫn kiểm finance.approve bên trong

-- ===== 20261207000800_rent_from_handover.sql =====
-- PM360 V1.0.1 — Migration 0008: quy tắc chủ sở hữu xác nhận 07/12/2026
-- "Tiền thuê kỳ tiếp theo sẽ tính từ thời điểm nhận mặt bằng":
--  * units[].handover_date (ngày bàn giao) là ngày bắt đầu tính tiền phòng nếu không nhập rent_from;
--    handover_date (cấp payload) cho giá gói/thỏa thuận;
--  * NEXT_PERIOD: phòng mới thêm vẫn tính từ ngày nhận mặt bằng, không miễn đến kỳ sau.
-- Thời gian chiếm dụng (block) vẫn theo start_date; thời gian tính tiền có thể muộn hơn (DATABASE.md DL).

CREATE OR REPLACE FUNCTION app.build_version(p_contract uuid, p_type text, p_eff date, p_payload jsonb, p_base_id uuid)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  c contracts; b contract_versions; v_id uuid; v_no int; v_pm text; v_term date; v_total numeric := 0;
  v_dep numeric; v_pro text; v_terms jsonb; u jsonb; v_cu uuid; v_unit units; v_start date; v_end date;
  v_rent numeric; v_rent_from date; v_ov jsonb; v_old numeric; r record; v_units jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF p_base_id IS NOT NULL THEN SELECT * INTO b FROM contract_versions WHERE id = p_base_id; END IF;
  v_pm   := coalesce(p_payload->>'pricing_method', b.pricing_method, 'PER_UNIT');
  v_term := coalesce((p_payload->>'contract_end_date')::date + 1, b.contract_ends_before, c.ends_before);
  v_dep  := coalesce((p_payload->>'deposit_required')::numeric, b.deposit_required, c.deposit_required, 0);
  v_pro  := coalesce(p_payload->>'proration_method', 'ACTUAL_DAYS');
  IF v_term <= p_eff THEN RAISE EXCEPTION 'Ngày kết thúc hợp đồng phải sau ngày hiệu lực' USING ERRCODE = 'PM422'; END IF;
  IF v_pm NOT IN ('PER_UNIT','PACKAGE','SPECIAL') THEN RAISE EXCEPTION 'pricing_method không hợp lệ' USING ERRCODE = 'PM422'; END IF;

  -- danh sách phòng của phiên bản mới
  IF p_payload ? 'units' THEN
    v_units := p_payload->'units';
  ELSIF b.id IS NOT NULL THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'unit_id', cu.unit_id,
             'start_date', greatest(cu.start_date, p_eff),
             'end_date', CASE WHEN cu.ends_before >= b.contract_ends_before THEN v_term - 1 ELSE least(cu.ends_before, v_term) - 1 END,
             'area', cu.rented_area,
             'rent', coalesce((p_payload->'unit_rents'->>(cu.unit_id::text))::numeric,
                              (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1)))
           ORDER BY cu.created_at), '[]'::jsonb)
      INTO v_units
      FROM contract_units cu
     WHERE cu.contract_version_id = b.id AND cu.status = 'ACTIVE' AND cu.ends_before > p_eff;
  END IF;
  IF jsonb_array_length(v_units) = 0 THEN RAISE EXCEPTION 'Hợp đồng phải có ít nhất 1 phòng' USING ERRCODE = 'PM422'; END IF;

  SELECT coalesce(max(version_no), 0) + 1 INTO v_no FROM contract_versions WHERE contract_id = p_contract;
  v_terms := coalesce(p_payload->'terms', '{}'::jsonb) || jsonb_build_object(
               'rounding', 'ROUND_HALF_UP_VND_PER_SEGMENT', 'proration_basis', 'ACTUAL_DAYS_OF_MONTH');
  IF p_payload ? 'transition_overrides' THEN
    v_terms := v_terms || jsonb_build_object('transition_overrides', p_payload->'transition_overrides');
  END IF;

  INSERT INTO contract_versions (organization_id, contract_id, version_no, amendment_no, amendment_type, pricing_method,
         total_monthly_rent, deposit_required, effective_date, contract_ends_before, proration_method, terms_json)
  VALUES (c.organization_id, c.id, v_no, CASE WHEN v_no > 1 THEN 'PL-' || lpad((v_no - 1)::text, 2, '0') END,
          p_type, v_pm, 0, v_dep, p_eff, v_term, v_pro, v_terms)
  RETURNING id INTO v_id;

  FOR u IN SELECT * FROM jsonb_array_elements(v_units) LOOP
    SELECT * INTO v_unit FROM units WHERE id = (u->>'unit_id')::uuid AND organization_id = c.organization_id;
    IF v_unit.id IS NULL OR v_unit.property_id <> c.property_id THEN
      RAISE EXCEPTION 'Phòng % không thuộc tài sản của hợp đồng', u->>'unit_id' USING ERRCODE = 'PM422';
    END IF;
    v_start := greatest(coalesce((u->>'start_date')::date, p_eff), p_eff);
    v_end   := least(coalesce((u->>'end_date')::date + 1, v_term), v_term);
    IF v_end <= v_start THEN RAISE EXCEPTION 'Khoảng thuê phòng % không hợp lệ', v_unit.code USING ERRCODE = 'PM422'; END IF;
    INSERT INTO contract_units (organization_id, contract_id, contract_version_id, property_id, unit_id, start_date, ends_before, rented_area)
    VALUES (c.organization_id, c.id, v_id, c.property_id, v_unit.id, v_start, v_end, coalesce((u->>'area')::numeric, v_unit.rentable_area))
    RETURNING id INTO v_cu;
    IF v_pm = 'PER_UNIT' THEN
      v_rent := (u->>'rent')::numeric;
      IF v_rent IS NULL OR v_rent < 0 THEN
        RAISE EXCEPTION 'Giá riêng: phải nhập giá thuê cho phòng % (không lấy giá chào)', v_unit.code USING ERRCODE = 'PM422';
      END IF;
      -- Quy tắc chủ sở hữu (07/12/2026): tiền thuê phòng tính từ ngày nhận/bàn giao mặt bằng
      v_rent_from := greatest(coalesce((u->>'rent_from')::date, (u->>'handover_date')::date, v_start), v_start);
      INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from)
      VALUES (c.organization_id, c.id, v_id, v_cu, 'RENT', v_rent, v_rent_from);
      v_total := v_total + v_rent;
    END IF;
  END LOOP;

  IF v_pm IN ('PACKAGE','SPECIAL') THEN
    v_total := (p_payload->>'total_monthly_rent')::numeric;
    IF b.id IS NOT NULL AND coalesce((p_payload->>'handover_date')::date, p_eff) > p_eff THEN
      RAISE EXCEPTION 'Giá gói: đặt ngày hiệu lực phụ lục bằng ngày nhận mặt bằng (%) để phòng cũ không bị bỏ trống tiền thuê',
        p_payload->>'handover_date' USING ERRCODE = 'PM422';
    END IF;
    IF v_total IS NULL OR v_total < 0 THEN
      RAISE EXCEPTION 'Giá trọn gói/thỏa thuận: phải nhập tổng giá thuê tháng' USING ERRCODE = 'PM422';
    END IF;
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount,
                                  effective_from, report_allocation_json)
    VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', v_total,
            greatest(coalesce((p_payload->>'package_rent_from')::date, (p_payload->>'handover_date')::date, p_eff), p_eff),
            p_payload->'package_allocation');
  ELSIF p_payload ? 'total_monthly_rent' AND (p_payload->>'total_monthly_rent')::numeric <> v_total THEN
    RAISE EXCEPTION 'Tổng giá riêng (%) khác tổng nhập (%)', v_total, p_payload->>'total_monthly_rent' USING ERRCODE = 'PM422';
  END IF;

  -- phí khác cấp hợp đồng (dịch vụ, gửi xe…)
  FOR u IN SELECT * FROM jsonb_array_elements(coalesce(p_payload->'other_charges', '[]'::jsonb)) LOOP
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    VALUES (c.organization_id, c.id, v_id, u->>'charge_type', (u->>'amount')::numeric, p_eff);
  END LOOP;

  UPDATE contract_versions SET total_monthly_rent = v_total WHERE id = v_id;

  -- NEXT_PERIOD: phòng đang thuê giữ giá cũ đến hết tháng chuyển tiếp, giá mới từ kỳ sau;
  -- phòng MỚI thêm vẫn tính tiền từ ngày nhận mặt bằng (rent_from/handover_date) theo ngày thực tế.
  IF v_pro = 'NEXT_PERIOD' AND b.id IS NOT NULL AND p_eff <> app.month_start(p_eff) THEN
    SELECT coalesce(sum(o.amount), 0) INTO v_old
      FROM app.contract_obligations(p_contract, app.month_start(p_eff), app.add_months(app.month_start(p_eff), 1)) o
     WHERE o.charge_type = 'RENT';
    IF v_pm = 'PER_UNIT' THEN
      SELECT v_old + coalesce(sum(round(ch.amount * greatest(app.add_months(app.month_start(p_eff), 1)
                                   - greatest(ch.effective_from, cu.start_date), 0)
                                  / app.days_in_month(p_eff), 0)), 0)
        INTO v_old
        FROM contract_charges ch JOIN contract_units cu ON cu.id = ch.contract_unit_id
       WHERE ch.contract_version_id = v_id AND ch.charge_type = 'RENT'
         AND cu.unit_id NOT IN (SELECT unit_id FROM contract_units WHERE contract_version_id = b.id AND ends_before > p_eff);
    END IF;
    UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('transition_overrides',
           coalesce(terms_json->'transition_overrides', '[]'::jsonb) ||
           jsonb_build_array(jsonb_build_object('month', app.month_start(p_eff), 'charge_type', 'RENT', 'amount', v_old)))
     WHERE id = v_id;
  ELSIF v_pro = 'FIXED_AMOUNT' AND NOT (p_payload ? 'transition_overrides') THEN
    RAISE EXCEPTION 'FIXED_AMOUNT cần transition_overrides với số tiền thỏa thuận' USING ERRCODE = 'PM422';
  END IF;
  RETURN v_id;
END $$;

-- ===== 20261207000900_owner_decisions.sql =====
-- PM360 V1.0.1 — Migration 0009: các quyết định chủ sở hữu ngày 07/12/2026
-- 1) Hạn thanh toán chứng từ điều chỉnh = ngày bàn giao phòng (ngày nhận mặt bằng; không có thì ngày hiệu lực).
-- 2) Giá tổng/thỏa thuận chỉ có sau khi hai bên thỏa thuận → nhập trong phụ lục (giữ nguyên cơ chế case DL).
-- 3) Giá mới áp từ thời điểm bàn giao mặt bằng thêm: phòng tiếp tục thuê giữ giá cũ đến ngày bàn giao.
-- 4) Tiền thu (thuê, cọc) ghi vào tài khoản thanh toán của công ty cho thuê (bank_accounts → ledger_account).

-- Cho phép giá gói cũ có thời hạn [hiệu lực, bàn giao) cùng tồn tại với giá gói mới trong 1 phiên bản
DROP INDEX contract_charges_one_package_rent;
CREATE UNIQUE INDEX contract_charges_one_package_rent ON contract_charges (contract_version_id)
  WHERE charge_type = 'RENT' AND contract_unit_id IS NULL AND effective_to IS NULL;

CREATE FUNCTION app.case_handover_date(p_case uuid) RETURNS date LANGUAGE sql STABLE AS $$
  SELECT coalesce(
    (SELECT min(x.h) FROM (
       SELECT (k.payload_json->>'handover_date')::date AS h
       UNION ALL SELECT (e->>'handover_date')::date FROM jsonb_array_elements(coalesce(k.payload_json->'units','[]'::jsonb)) e) x
     WHERE x.h IS NOT NULL),
    k.effective_date)
  FROM lease_change_cases k WHERE k.id = p_case
$$;

-- Tài khoản thanh toán mặc định của công ty cho thuê (tài khoản ngân hàng ACTIVE đầu tiên)
CREATE FUNCTION app.default_bank_account(p_org uuid) RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT id FROM bank_accounts WHERE organization_id = p_org AND status = 'ACTIVE' ORDER BY bank_name, id LIMIT 1
$$;
CREATE FUNCTION app.cash_ledger_code(p_org uuid, p_method text, p_bank uuid) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN p_method = 'CASH' THEN '1111'
              ELSE coalesce((SELECT la.code FROM bank_accounts ba JOIN ledger_accounts la ON la.id = ba.ledger_account_id
                              WHERE ba.id = coalesce(p_bank, app.default_bank_account(p_org)) AND ba.organization_id = p_org), '1121') END
$$;
REVOKE ALL ON FUNCTION app.case_handover_date(uuid), app.default_bank_account(uuid), app.cash_ledger_code(uuid, text, uuid) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.build_version(p_contract uuid, p_type text, p_eff date, p_payload jsonb, p_base_id uuid)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  c contracts; b contract_versions; v_id uuid; v_no int; v_pm text; v_term date; v_total numeric := 0;
  v_dep numeric; v_pro text; v_terms jsonb; u jsonb; v_cu uuid; v_unit units; v_start date; v_end date;
  v_rent numeric; v_rent_from date; v_h date; bc record; v_ov jsonb; v_old numeric; r record; v_units jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF p_base_id IS NOT NULL THEN SELECT * INTO b FROM contract_versions WHERE id = p_base_id; END IF;
  v_pm   := coalesce(p_payload->>'pricing_method', b.pricing_method, 'PER_UNIT');
  v_term := coalesce((p_payload->>'contract_end_date')::date + 1, b.contract_ends_before, c.ends_before);
  v_dep  := coalesce((p_payload->>'deposit_required')::numeric, b.deposit_required, c.deposit_required, 0);
  v_pro  := coalesce(p_payload->>'proration_method', 'ACTUAL_DAYS');
  IF v_term <= p_eff THEN RAISE EXCEPTION 'Ngày kết thúc hợp đồng phải sau ngày hiệu lực' USING ERRCODE = 'PM422'; END IF;
  IF v_pm NOT IN ('PER_UNIT','PACKAGE','SPECIAL') THEN RAISE EXCEPTION 'pricing_method không hợp lệ' USING ERRCODE = 'PM422'; END IF;

  -- danh sách phòng của phiên bản mới
  IF p_payload ? 'units' THEN
    v_units := p_payload->'units';
  ELSIF b.id IS NOT NULL THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'unit_id', cu.unit_id,
             'start_date', greatest(cu.start_date, p_eff),
             'end_date', CASE WHEN cu.ends_before >= b.contract_ends_before THEN v_term - 1 ELSE least(cu.ends_before, v_term) - 1 END,
             'area', cu.rented_area,
             'rent', coalesce((p_payload->'unit_rents'->>(cu.unit_id::text))::numeric,
                              (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1)))
           ORDER BY cu.created_at), '[]'::jsonb)
      INTO v_units
      FROM contract_units cu
     WHERE cu.contract_version_id = b.id AND cu.status = 'ACTIVE' AND cu.ends_before > p_eff;
  END IF;
  IF jsonb_array_length(v_units) = 0 THEN RAISE EXCEPTION 'Hợp đồng phải có ít nhất 1 phòng' USING ERRCODE = 'PM422'; END IF;

  SELECT coalesce(max(version_no), 0) + 1 INTO v_no FROM contract_versions WHERE contract_id = p_contract;
  v_terms := coalesce(p_payload->'terms', '{}'::jsonb) || jsonb_build_object(
               'rounding', 'ROUND_HALF_UP_VND_PER_SEGMENT', 'proration_basis', 'ACTUAL_DAYS_OF_MONTH');
  IF p_payload ? 'transition_overrides' THEN
    v_terms := v_terms || jsonb_build_object('transition_overrides', p_payload->'transition_overrides');
  END IF;

  INSERT INTO contract_versions (organization_id, contract_id, version_no, amendment_no, amendment_type, pricing_method,
         total_monthly_rent, deposit_required, effective_date, contract_ends_before, proration_method, terms_json)
  VALUES (c.organization_id, c.id, v_no, CASE WHEN v_no > 1 THEN 'PL-' || lpad((v_no - 1)::text, 2, '0') END,
          p_type, v_pm, 0, v_dep, p_eff, v_term, v_pro, v_terms)
  RETURNING id INTO v_id;

  FOR u IN SELECT * FROM jsonb_array_elements(v_units) LOOP
    SELECT * INTO v_unit FROM units WHERE id = (u->>'unit_id')::uuid AND organization_id = c.organization_id;
    IF v_unit.id IS NULL OR v_unit.property_id <> c.property_id THEN
      RAISE EXCEPTION 'Phòng % không thuộc tài sản của hợp đồng', u->>'unit_id' USING ERRCODE = 'PM422';
    END IF;
    v_start := greatest(coalesce((u->>'start_date')::date, p_eff), p_eff);
    v_end   := least(coalesce((u->>'end_date')::date + 1, v_term), v_term);
    IF v_end <= v_start THEN RAISE EXCEPTION 'Khoảng thuê phòng % không hợp lệ', v_unit.code USING ERRCODE = 'PM422'; END IF;
    INSERT INTO contract_units (organization_id, contract_id, contract_version_id, property_id, unit_id, start_date, ends_before, rented_area)
    VALUES (c.organization_id, c.id, v_id, c.property_id, v_unit.id, v_start, v_end, coalesce((u->>'area')::numeric, v_unit.rentable_area))
    RETURNING id INTO v_cu;
    IF v_pm = 'PER_UNIT' THEN
      v_rent := (u->>'rent')::numeric;
      IF v_rent IS NULL OR v_rent < 0 THEN
        RAISE EXCEPTION 'Giá riêng: phải nhập giá thuê cho phòng % (không lấy giá chào)', v_unit.code USING ERRCODE = 'PM422';
      END IF;
      -- Quy tắc chủ sở hữu (07/12/2026): tiền thuê phòng tính từ ngày nhận/bàn giao mặt bằng
      v_rent_from := greatest(coalesce((u->>'rent_from')::date, (u->>'handover_date')::date, v_start), v_start);
      INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from)
      VALUES (c.organization_id, c.id, v_id, v_cu, 'RENT', v_rent, v_rent_from);
      v_total := v_total + v_rent;
    END IF;
  END LOOP;

  IF v_pm IN ('PACKAGE','SPECIAL') THEN
    v_total := (p_payload->>'total_monthly_rent')::numeric;
    IF v_total IS NULL OR v_total < 0 THEN
      RAISE EXCEPTION 'Giá trọn gói/thỏa thuận: phải nhập tổng giá thuê tháng' USING ERRCODE = 'PM422';
    END IF;
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount,
                                  effective_from, report_allocation_json)
    VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', v_total,
            greatest(coalesce((p_payload->>'package_rent_from')::date, (p_payload->>'handover_date')::date, p_eff), p_eff),
            p_payload->'package_allocation');
  ELSIF p_payload ? 'total_monthly_rent' AND (p_payload->>'total_monthly_rent')::numeric <> v_total THEN
    RAISE EXCEPTION 'Tổng giá riêng (%) khác tổng nhập (%)', v_total, p_payload->>'total_monthly_rent' USING ERRCODE = 'PM422';
  END IF;

  -- phí khác cấp hợp đồng (dịch vụ, gửi xe…)
  FOR u IN SELECT * FROM jsonb_array_elements(coalesce(p_payload->'other_charges', '[]'::jsonb)) LOOP
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    VALUES (c.organization_id, c.id, v_id, u->>'charge_type', (u->>'amount')::numeric, p_eff);
  END LOOP;

  UPDATE contract_versions SET total_monthly_rent = v_total WHERE id = v_id;

  -- Quy tắc chủ sở hữu: GIÁ MỚI áp từ ngày bàn giao mặt bằng thêm (H). Từ ngày hiệu lực đến trước H,
  -- các phòng tiếp tục thuê giữ đúng giá cũ (dòng charge [p_eff, H)); giá mới/gói bắt đầu từ H.
  IF b.id IS NOT NULL THEN
    SELECT min(x.h) INTO v_h FROM (
      SELECT (p_payload->>'handover_date')::date AS h
      UNION ALL
      SELECT coalesce((e->>'handover_date')::date, (e->>'rent_from')::date)
        FROM jsonb_array_elements(v_units) e
       WHERE (e->>'unit_id')::uuid NOT IN (SELECT unit_id FROM contract_units WHERE contract_version_id = b.id AND ends_before > p_eff)) x
     WHERE x.h IS NOT NULL;
    IF v_h IS NOT NULL AND v_h > p_eff THEN
      IF v_h >= v_term THEN RAISE EXCEPTION 'Ngày bàn giao phải trước ngày kết thúc hợp đồng' USING ERRCODE = 'PM422'; END IF;
      UPDATE contract_charges ch SET effective_from = greatest(ch.effective_from, v_h)
       WHERE ch.contract_version_id = v_id AND ch.charge_type = 'RENT';
      FOR bc IN SELECT ch.amount, ch.contract_unit_id, cu.unit_id FROM contract_charges ch
                  LEFT JOIN contract_units cu ON cu.id = ch.contract_unit_id
                 WHERE ch.contract_version_id = b.id AND ch.charge_type = 'RENT'
                   AND ch.effective_from <= p_eff AND coalesce(ch.effective_to, 'infinity'::date) > p_eff LOOP
        IF bc.contract_unit_id IS NULL THEN          -- giá gói cũ cho phạm vi cũ
          INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from, effective_to)
          VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', bc.amount, p_eff, v_h);
        ELSE
          INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from, effective_to)
          SELECT c.organization_id, c.id, v_id, ncu.id, 'RENT', bc.amount, p_eff, v_h
            FROM contract_units ncu WHERE ncu.contract_version_id = v_id AND ncu.unit_id = bc.unit_id;
        END IF;
      END LOOP;
      UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('new_price_from_handover', v_h) WHERE id = v_id;
    END IF;
  END IF;

  -- NEXT_PERIOD: phòng đang thuê giữ giá cũ đến hết tháng chuyển tiếp, giá mới từ kỳ sau;
  -- phòng MỚI thêm vẫn tính tiền từ ngày nhận mặt bằng (rent_from/handover_date) theo ngày thực tế.
  IF v_pro = 'NEXT_PERIOD' AND b.id IS NOT NULL AND p_eff <> app.month_start(p_eff) THEN
    SELECT coalesce(sum(o.amount), 0) INTO v_old
      FROM app.contract_obligations(p_contract, app.month_start(p_eff), app.add_months(app.month_start(p_eff), 1)) o
     WHERE o.charge_type = 'RENT';
    IF v_pm = 'PER_UNIT' THEN
      SELECT v_old + coalesce(sum(round(ch.amount * greatest(app.add_months(app.month_start(p_eff), 1)
                                   - greatest(ch.effective_from, cu.start_date), 0)
                                  / app.days_in_month(p_eff), 0)), 0)
        INTO v_old
        FROM contract_charges ch JOIN contract_units cu ON cu.id = ch.contract_unit_id
       WHERE ch.contract_version_id = v_id AND ch.charge_type = 'RENT'
         AND cu.unit_id NOT IN (SELECT unit_id FROM contract_units WHERE contract_version_id = b.id AND ends_before > p_eff);
    END IF;
    UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('transition_overrides',
           coalesce(terms_json->'transition_overrides', '[]'::jsonb) ||
           jsonb_build_array(jsonb_build_object('month', app.month_start(p_eff), 'charge_type', 'RENT', 'amount', v_old)))
     WHERE id = v_id;
  ELSIF v_pro = 'FIXED_AMOUNT' AND NOT (p_payload ? 'transition_overrides') THEN
    RAISE EXCEPTION 'FIXED_AMOUNT cần transition_overrides với số tiền thỏa thuận' USING ERRCODE = 'PM422';
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION app.apply_case_inner(p_case uuid, p_posting_date date) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE k lease_change_cases; c contracts; n contract_versions; d record; v_adj uuid; v_cn uuid; oi record;
        v_rem numeric; v_take numeric; v_orig uuid; v_tag text; rb record; v_adj_total numeric := 0; v_cn_total numeric := 0;
BEGIN
  SELECT * INTO k FROM lease_change_cases WHERE id = p_case;
  SELECT * INTO c FROM contracts WHERE id = k.contract_id;
  SELECT * INTO n FROM contract_versions WHERE id = k.version_id;
  v_tag := coalesce(n.amendment_no, 'v' || n.version_no);
  FOR d IN SELECT * FROM app.case_deltas(k.id, false) WHERE delta <> 0 ORDER BY month_start, charge_type LOOP
    IF d.delta > 0 THEN
      IF v_adj IS NULL THEN
        INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                                 due_date, lease_change_case_id)
        VALUES (c.organization_id, c.id, c.property_id, 'ADJUSTMENT', c.contract_no || '-' || v_tag || '-DC', d.month_start,
                d.month_start, app.case_handover_date(k.id), k.id) RETURNING id INTO v_adj;
      END IF;
      SELECT ri.id INTO v_orig FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
       WHERE r.contract_id = c.id AND r.status = 'ISSUED' AND ri.amount > 0 AND ri.charge_type = d.charge_type
         AND app.month_start(ri.service_from) = d.month_start ORDER BY r.kind = 'INVOICE' DESC, ri.created_at LIMIT 1;
      INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                    lease_change_case_id, original_item_id, service_from, service_ends_before, adjustment_key)
      VALUES (c.organization_id, v_adj, d.charge_type,
              'Điều chỉnh tăng ' || to_char(d.month_start, 'MM/YYYY') || ' theo ' || v_tag || ': nghĩa vụ mới ' ||
              app.fmt_vnd(d.new_amount) || ' − đã phát hành ' || app.fmt_vnd(d.issued_amount),
              1, d.delta, d.delta, k.id, v_orig, greatest(d.month_start, k.effective_date), app.add_months(d.month_start, 1),
              k.id || ':' || d.month_start || ':' || d.charge_type);
      v_adj_total := v_adj_total + d.delta;
    ELSE
      IF v_cn IS NULL THEN
        INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                                 due_date, lease_change_case_id)
        VALUES (c.organization_id, c.id, c.property_id, 'CREDIT_NOTE', c.contract_no || '-' || v_tag || '-GG', d.month_start,
                d.month_start, app.case_handover_date(k.id), k.id) RETURNING id INTO v_cn;
      END IF;
      v_rem := -d.delta;
      -- tách credit theo các dòng gốc dương của tháng, mới nhất trước, không vượt giá trị còn lại của dòng gốc
      FOR oi IN SELECT ri.id, ri.amount + coalesce((SELECT sum(x.amount) FROM receivable_items x JOIN receivables xr ON xr.id = x.receivable_id
                                                      WHERE x.original_item_id = ri.id AND x.amount < 0 AND xr.status = 'ISSUED'), 0) AS cap
                  FROM receivable_items ri JOIN receivables r ON r.id = ri.receivable_id
                 WHERE r.contract_id = c.id AND r.status = 'ISSUED' AND ri.amount > 0 AND ri.charge_type = d.charge_type
                   AND app.month_start(ri.service_from) = d.month_start
                 ORDER BY ri.created_at DESC, ri.id LOOP
        EXIT WHEN v_rem <= 0;
        v_take := least(v_rem, oi.cap);
        CONTINUE WHEN v_take <= 0;
        INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                      lease_change_case_id, original_item_id, service_from, service_ends_before, adjustment_key)
        VALUES (c.organization_id, v_cn, d.charge_type,
                'Điều chỉnh giảm ' || to_char(d.month_start, 'MM/YYYY') || ' theo ' || v_tag || ': nghĩa vụ mới ' ||
                app.fmt_vnd(d.new_amount) || ' − đã phát hành ' || app.fmt_vnd(d.issued_amount),
                1, -v_take, -v_take, k.id, oi.id, greatest(d.month_start, k.effective_date), app.add_months(d.month_start, 1),
                k.id || ':' || d.month_start || ':' || d.charge_type || ':' || oi.id);
        v_rem := v_rem - v_take;
        v_cn_total := v_cn_total - v_take;
      END LOOP;
      IF v_rem > 0 THEN RAISE EXCEPTION 'Không tìm đủ dòng gốc để giảm % tháng %', v_rem, d.month_start USING ERRCODE = 'PM422'; END IF;
    END IF;
  END LOOP;
  IF v_adj IS NOT NULL THEN
    UPDATE receivables SET period_end = (SELECT max(service_ends_before) - 1 FROM receivable_items WHERE receivable_id = v_adj)
     WHERE id = v_adj;
    PERFORM app.issue_receivable(v_adj, p_posting_date);
  END IF;
  IF v_cn IS NOT NULL THEN
    UPDATE receivables SET period_end = (SELECT max(service_ends_before) - 1 FROM receivable_items WHERE receivable_id = v_cn)
     WHERE id = v_cn;
    PERFORM app.issue_receivable(v_cn, p_posting_date);
    -- phần đã phân bổ vượt nghĩa vụ mới → giải phân bổ thành tiền trả trước (không tự hoàn tiền, không sửa payment)
    FOR rb IN SELECT * FROM v_receivable_balances WHERE contract_id = c.id AND outstanding < 0 LOOP
      PERFORM app.unallocate_excess(rb.receivable_id, -rb.outstanding, p_posting_date, k.id::text);
    END LOOP;
  END IF;
  UPDATE deposits SET required_amount = n.deposit_required WHERE contract_id = c.id;
  UPDATE contracts SET monthly_rent = n.total_monthly_rent, deposit_required = n.deposit_required WHERE id = c.id;
  RETURN jsonb_build_object('adjustment_receivable_id', v_adj, 'adjustment_total', v_adj_total,
                            'credit_note_id', v_cn, 'credit_total', v_cn_total, 'net_delta', v_adj_total + v_cn_total);
END $$;

CREATE OR REPLACE FUNCTION public.fin_record_payment(p_org uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; v_hash text;
BEGIN
  PERFORM app.assert_access(p_org, NULL, 'finance.post');
  v_hash := md5((p - 'idempotency_key')::text);
  SELECT * INTO v FROM payments WHERE organization_id = p_org AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN
    IF v.payload_hash <> v_hash THEN RAISE EXCEPTION 'Idempotency key đã dùng với nội dung khác' USING ERRCODE = 'PM409'; END IF;
    RETURN v.id;
  END IF;
  BEGIN
    INSERT INTO payments (organization_id, tenant_id, payment_date, amount, method, transaction_ref, bank_account_id, status, recorded_by,
                          idempotency_key, payload_hash)
    VALUES (p_org, (p->>'tenant_id')::uuid, (p->>'payment_date')::date, (p->>'amount')::numeric,
            coalesce(p->>'method','BANK_TRANSFER'), p->>'transaction_ref',
            CASE WHEN coalesce(p->>'method','BANK_TRANSFER') <> 'CASH' THEN coalesce((p->>'bank_account_id')::uuid, app.default_bank_account(p_org)) END, 'PENDING', app.current_user_id(),
            p->>'idempotency_key', v_hash)
    RETURNING * INTO v;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Mã giao dịch % đã được ghi nhận', p->>'transaction_ref' USING ERRCODE = 'PM409';
  END;
  PERFORM app.audit(p_org, 'CREATE', 'payment', v.id, NULL, p);
  RETURN v.id;
END $$;

CREATE OR REPLACE FUNCTION public.fin_verify_payment(p_payment uuid, p_posting_date date DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v payments; v_ev uuid;
BEGIN
  SELECT * INTO v FROM payments WHERE id = p_payment FOR UPDATE;
  PERFORM app.assert_access(v.organization_id, NULL, 'finance.post');
  IF v.status = 'VERIFIED' THEN RETURN; END IF;
  IF v.status <> 'PENDING' THEN RAISE EXCEPTION 'Thanh toán không ở trạng thái chờ xác nhận' USING ERRCODE = 'PM409'; END IF;
  IF v.recorded_by IS NOT NULL AND v.recorded_by = app.current_user_id() THEN
    RAISE EXCEPTION 'Người ghi nhận không tự xác nhận thanh toán' USING ERRCODE = 'PM403'; END IF;
  v_ev := app.post_event(v.organization_id, 'PAYMENT', v.id, 'PAYMENT_RECEIVED', 'PAY-VERIFY:' || v.id,
            coalesce(p_posting_date, v.payment_date),
            app.pair(app.cash_ledger_code(v.organization_id, v.method, v.bank_account_id), '3388', v.amount,
                     'Thu tiền ' || coalesce(v.transaction_ref, ''), NULL));
  UPDATE payments SET status = 'VERIFIED', verified_by = app.current_user_id(), event_id = v_ev WHERE id = v.id;
END $$;

CREATE OR REPLACE FUNCTION public.fin_deposit_transaction(p_contract uuid, p jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE d deposits; c contracts; t deposit_transactions; v_id uuid := gen_random_uuid(); v_ev uuid; v_held numeric;
        v_amt numeric := (p->>'amount')::numeric; v_type text := p->>'type'; ap approvals; v_out numeric; v_cash text;
BEGIN
  d := app.deposit_for_update(p_contract);
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  SELECT * INTO t FROM deposit_transactions WHERE organization_id = d.organization_id AND idempotency_key = p->>'idempotency_key';
  IF FOUND THEN RETURN t.id; END IF;
  SELECT held INTO v_held FROM v_deposit_balances WHERE deposit_id = d.id;
  v_cash := app.cash_ledger_code(d.organization_id, coalesce(p->>'method','BANK_TRANSFER'), (p->>'bank_account_id')::uuid);
  IF v_type IN ('REFUND','DEDUCT') THEN
    SELECT * INTO ap FROM approvals WHERE id = (p->>'approval_id')::uuid AND organization_id = d.organization_id;
    IF ap.id IS NULL OR ap.status <> 'APPROVED' OR ap.entity_id <> d.id THEN
      RAISE EXCEPTION 'Hoàn/khấu trừ cọc cần phê duyệt hợp lệ' USING ERRCODE = 'PM403'; END IF;
    IF v_amt > v_held THEN RAISE EXCEPTION 'Vượt số cọc thực giữ (%)', v_held USING ERRCODE = 'PM422'; END IF;
  END IF;
  IF v_type = 'RECEIVE' THEN
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_RECEIVED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair(v_cash, '344', v_amt, 'Nhận cọc ' || c.contract_no, c.property_id));
  ELSIF v_type = 'REFUND' THEN
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_REFUNDED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair('344', v_cash, v_amt, 'Hoàn cọc ' || c.contract_no, c.property_id));
  ELSIF v_type = 'DEDUCT' THEN
    SELECT outstanding INTO v_out FROM v_receivable_balances
     WHERE receivable_id = (p->>'receivable_id')::uuid AND contract_id = c.id;
    IF v_out IS NULL OR v_amt > v_out THEN RAISE EXCEPTION 'Khấu trừ vượt công nợ khoản thu' USING ERRCODE = 'PM422'; END IF;
    v_ev := app.post_event(d.organization_id, 'DEPOSIT_TRANSACTION', v_id, 'DEPOSIT_DEDUCTED', 'DEP:' || (p->>'idempotency_key'),
              (p->>'date')::date, app.pair('344', '131', v_amt, 'Khấu trừ cọc ' || c.contract_no, c.property_id));
  ELSE RAISE EXCEPTION 'Loại giao dịch cọc không hợp lệ' USING ERRCODE = 'PM422';
  END IF;
  INSERT INTO deposit_transactions (id, organization_id, deposit_id, type, amount, date, receivable_id, approval_id, event_id, idempotency_key)
  VALUES (v_id, d.organization_id, d.id, v_type, v_amt, (p->>'date')::date, (p->>'receivable_id')::uuid,
          (p->>'approval_id')::uuid, v_ev, p->>'idempotency_key');
  PERFORM app.audit(d.organization_id, v_type, 'deposit', d.id, NULL, p);
  RETURN v_id;
END $$;

-- ===== 20261207001000_prepaid_to_other_charges.sql =====
-- PM360 V1.0.1 — Migration 0010: quyết định chủ sở hữu 07/12/2026 (tiếp)
-- * Làm tròn: đến đồng (giữ nguyên ROUND half-up VND từng đoạn).
-- * Khách trả dư (tiền trả trước chưa phân bổ) KHÔNG hoàn tiền mà được tự động trừ vào các khoản
--   phí ngoài tiền thuê hàng tháng (dịch vụ, gửi xe, quản lý, khác) của các khoản thu đã phát hành.
-- * Sửa: phụ lục không nêu lại phí ngoài tiền thuê thì giữ phí của phiên bản cũ.
-- * Cho phép người dùng đọc hàm as-of (STABLE, chạy với quyền người gọi → vẫn chịu RLS).

-- Bù trừ tiền trả trước vào phí ngoài tiền thuê. Phân bổ đánh dấu bằng key 'CREDIT-OTHER:' để chỉ trừ
-- tối đa phần phí ngoài tiền thuê của từng khoản thu; không bao giờ trừ vào tiền thuê.
CREATE FUNCTION app.apply_prepaid_to_other_charges(p_contract uuid, p_date date) RETURNS numeric
LANGUAGE plpgsql AS $$
DECLARE c contracts; r record; p record; v_room numeric; v_take numeric; v_id uuid; v_ev uuid; v_total numeric := 0; v_n int;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  FOR r IN SELECT rb.*, rc.receivable_no,
                  (SELECT coalesce(sum(ri.amount),0) FROM receivable_items ri WHERE ri.receivable_id = rb.receivable_id AND ri.charge_type <> 'RENT')
                + coalesce((SELECT sum(ci.amount) FROM receivable_items ci JOIN receivables cn ON cn.id = ci.receivable_id AND cn.status = 'ISSUED'
                             JOIN receivable_items oi ON oi.id = ci.original_item_id
                            WHERE oi.receivable_id = rb.receivable_id AND oi.charge_type <> 'RENT'), 0)
                - coalesce((SELECT sum(a.amount) FROM payment_allocations a WHERE a.receivable_id = rb.receivable_id
                             AND a.reversed_at IS NULL AND a.idempotency_key LIKE 'CREDIT-OTHER:%'), 0) AS other_room
             FROM v_receivable_balances rb JOIN receivables rc ON rc.id = rb.receivable_id
            WHERE rb.contract_id = c.id AND rb.kind <> 'CREDIT_NOTE' AND rb.outstanding > 0
            ORDER BY rb.due_date, rb.receivable_id LOOP
    v_room := least(r.other_room, r.outstanding);
    CONTINUE WHEN v_room <= 0;
    PERFORM 1 FROM receivables WHERE id = r.receivable_id FOR UPDATE;
    FOR p IN SELECT pb.* FROM v_payment_balances pb WHERE pb.tenant_id = c.tenant_id AND pb.unallocated > 0
              ORDER BY pb.payment_date, pb.payment_id LOOP
      EXIT WHEN v_room <= 0;
      PERFORM 1 FROM payments WHERE id = p.payment_id FOR UPDATE;
      v_take := least(v_room, p.unallocated);
      v_id := gen_random_uuid();
      SELECT count(*) INTO v_n FROM payment_allocations WHERE payment_id = p.payment_id AND receivable_id = r.receivable_id;
      v_ev := app.post_event(c.organization_id, 'PAYMENT_ALLOCATION', v_id, 'PREPAID_APPLIED_TO_OTHER_CHARGES',
                'ALLOC:CREDIT-OTHER:' || p.payment_id || ':' || r.receivable_id || ':' || v_n, p_date,
                app.pair('3388', '131', v_take, 'Trừ tiền trả dư vào phí ngoài tiền thuê ' || r.receivable_no, c.property_id));
      INSERT INTO payment_allocations (id, organization_id, payment_id, receivable_id, amount, effective_date, event_id, idempotency_key)
      VALUES (v_id, c.organization_id, p.payment_id, r.receivable_id, v_take, p_date, v_ev,
              'CREDIT-OTHER:' || p.payment_id || ':' || r.receivable_id || ':' || v_n);
      v_room := v_room - v_take; v_total := v_total + v_take;
    END LOOP;
  END LOOP;
  RETURN v_total;
END $$;
REVOKE ALL ON FUNCTION app.apply_prepaid_to_other_charges(uuid, date) FROM PUBLIC;

CREATE FUNCTION public.fin_apply_prepaid_to_other_charges(p_contract uuid, p_date date) RETURNS numeric
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts;
BEGIN
  c := app.contract_for_update(p_contract, NULL);
  PERFORM app.assert_access(c.organization_id, c.property_id, 'finance.post');
  RETURN app.apply_prepaid_to_other_charges(p_contract, p_date);
END $$;
REVOKE ALL ON FUNCTION public.fin_apply_prepaid_to_other_charges(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fin_apply_prepaid_to_other_charges(uuid, date) TO authenticated;

GRANT EXECUTE ON FUNCTION app.version_as_of(uuid, date), app.latest_signed_version(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION app.build_version(p_contract uuid, p_type text, p_eff date, p_payload jsonb, p_base_id uuid)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
  c contracts; b contract_versions; v_id uuid; v_no int; v_pm text; v_term date; v_total numeric := 0;
  v_dep numeric; v_pro text; v_terms jsonb; u jsonb; v_cu uuid; v_unit units; v_start date; v_end date;
  v_rent numeric; v_rent_from date; v_h date; bc record; v_ov jsonb; v_old numeric; r record; v_units jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO c FROM contracts WHERE id = p_contract;
  IF p_base_id IS NOT NULL THEN SELECT * INTO b FROM contract_versions WHERE id = p_base_id; END IF;
  v_pm   := coalesce(p_payload->>'pricing_method', b.pricing_method, 'PER_UNIT');
  v_term := coalesce((p_payload->>'contract_end_date')::date + 1, b.contract_ends_before, c.ends_before);
  v_dep  := coalesce((p_payload->>'deposit_required')::numeric, b.deposit_required, c.deposit_required, 0);
  v_pro  := coalesce(p_payload->>'proration_method', 'ACTUAL_DAYS');
  IF v_term <= p_eff THEN RAISE EXCEPTION 'Ngày kết thúc hợp đồng phải sau ngày hiệu lực' USING ERRCODE = 'PM422'; END IF;
  IF v_pm NOT IN ('PER_UNIT','PACKAGE','SPECIAL') THEN RAISE EXCEPTION 'pricing_method không hợp lệ' USING ERRCODE = 'PM422'; END IF;

  -- danh sách phòng của phiên bản mới
  IF p_payload ? 'units' THEN
    v_units := p_payload->'units';
  ELSIF b.id IS NOT NULL THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
             'unit_id', cu.unit_id,
             'start_date', greatest(cu.start_date, p_eff),
             'end_date', CASE WHEN cu.ends_before >= b.contract_ends_before THEN v_term - 1 ELSE least(cu.ends_before, v_term) - 1 END,
             'area', cu.rented_area,
             'rent', coalesce((p_payload->'unit_rents'->>(cu.unit_id::text))::numeric,
                              (SELECT ch.amount FROM contract_charges ch WHERE ch.contract_unit_id = cu.id AND ch.charge_type = 'RENT' LIMIT 1)))
           ORDER BY cu.created_at), '[]'::jsonb)
      INTO v_units
      FROM contract_units cu
     WHERE cu.contract_version_id = b.id AND cu.status = 'ACTIVE' AND cu.ends_before > p_eff;
  END IF;
  IF jsonb_array_length(v_units) = 0 THEN RAISE EXCEPTION 'Hợp đồng phải có ít nhất 1 phòng' USING ERRCODE = 'PM422'; END IF;

  SELECT coalesce(max(version_no), 0) + 1 INTO v_no FROM contract_versions WHERE contract_id = p_contract;
  v_terms := coalesce(p_payload->'terms', '{}'::jsonb) || jsonb_build_object(
               'rounding', 'ROUND_HALF_UP_VND_PER_SEGMENT', 'proration_basis', 'ACTUAL_DAYS_OF_MONTH');
  IF p_payload ? 'transition_overrides' THEN
    v_terms := v_terms || jsonb_build_object('transition_overrides', p_payload->'transition_overrides');
  END IF;

  INSERT INTO contract_versions (organization_id, contract_id, version_no, amendment_no, amendment_type, pricing_method,
         total_monthly_rent, deposit_required, effective_date, contract_ends_before, proration_method, terms_json)
  VALUES (c.organization_id, c.id, v_no, CASE WHEN v_no > 1 THEN 'PL-' || lpad((v_no - 1)::text, 2, '0') END,
          p_type, v_pm, 0, v_dep, p_eff, v_term, v_pro, v_terms)
  RETURNING id INTO v_id;

  FOR u IN SELECT * FROM jsonb_array_elements(v_units) LOOP
    SELECT * INTO v_unit FROM units WHERE id = (u->>'unit_id')::uuid AND organization_id = c.organization_id;
    IF v_unit.id IS NULL OR v_unit.property_id <> c.property_id THEN
      RAISE EXCEPTION 'Phòng % không thuộc tài sản của hợp đồng', u->>'unit_id' USING ERRCODE = 'PM422';
    END IF;
    v_start := greatest(coalesce((u->>'start_date')::date, p_eff), p_eff);
    v_end   := least(coalesce((u->>'end_date')::date + 1, v_term), v_term);
    IF v_end <= v_start THEN RAISE EXCEPTION 'Khoảng thuê phòng % không hợp lệ', v_unit.code USING ERRCODE = 'PM422'; END IF;
    INSERT INTO contract_units (organization_id, contract_id, contract_version_id, property_id, unit_id, start_date, ends_before, rented_area)
    VALUES (c.organization_id, c.id, v_id, c.property_id, v_unit.id, v_start, v_end, coalesce((u->>'area')::numeric, v_unit.rentable_area))
    RETURNING id INTO v_cu;
    IF v_pm = 'PER_UNIT' THEN
      v_rent := (u->>'rent')::numeric;
      IF v_rent IS NULL OR v_rent < 0 THEN
        RAISE EXCEPTION 'Giá riêng: phải nhập giá thuê cho phòng % (không lấy giá chào)', v_unit.code USING ERRCODE = 'PM422';
      END IF;
      -- Quy tắc chủ sở hữu (07/12/2026): tiền thuê phòng tính từ ngày nhận/bàn giao mặt bằng
      v_rent_from := greatest(coalesce((u->>'rent_from')::date, (u->>'handover_date')::date, v_start), v_start);
      INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from)
      VALUES (c.organization_id, c.id, v_id, v_cu, 'RENT', v_rent, v_rent_from);
      v_total := v_total + v_rent;
    END IF;
  END LOOP;

  IF v_pm IN ('PACKAGE','SPECIAL') THEN
    v_total := (p_payload->>'total_monthly_rent')::numeric;
    IF v_total IS NULL OR v_total < 0 THEN
      RAISE EXCEPTION 'Giá trọn gói/thỏa thuận: phải nhập tổng giá thuê tháng' USING ERRCODE = 'PM422';
    END IF;
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount,
                                  effective_from, report_allocation_json)
    VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', v_total,
            greatest(coalesce((p_payload->>'package_rent_from')::date, (p_payload->>'handover_date')::date, p_eff), p_eff),
            p_payload->'package_allocation');
  ELSIF p_payload ? 'total_monthly_rent' AND (p_payload->>'total_monthly_rent')::numeric <> v_total THEN
    RAISE EXCEPTION 'Tổng giá riêng (%) khác tổng nhập (%)', v_total, p_payload->>'total_monthly_rent' USING ERRCODE = 'PM422';
  END IF;

  -- phí khác cấp hợp đồng (dịch vụ, gửi xe…)
  -- giữ nguyên phí ngoài tiền thuê của phiên bản cũ nếu phụ lục không nêu lại
  IF NOT (p_payload ? 'other_charges') AND b.id IS NOT NULL THEN
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    SELECT c.organization_id, c.id, v_id, ch.charge_type, ch.amount, p_eff
      FROM contract_charges ch WHERE ch.contract_version_id = b.id AND ch.charge_type <> 'RENT' AND ch.contract_unit_id IS NULL
       AND coalesce(ch.effective_to, 'infinity'::date) > p_eff;
  END IF;
  FOR u IN SELECT * FROM jsonb_array_elements(coalesce(p_payload->'other_charges', '[]'::jsonb)) LOOP
    INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, charge_type, amount, effective_from)
    VALUES (c.organization_id, c.id, v_id, u->>'charge_type', (u->>'amount')::numeric, p_eff);
  END LOOP;

  UPDATE contract_versions SET total_monthly_rent = v_total WHERE id = v_id;

  -- Quy tắc chủ sở hữu: GIÁ MỚI áp từ ngày bàn giao mặt bằng thêm (H). Từ ngày hiệu lực đến trước H,
  -- các phòng tiếp tục thuê giữ đúng giá cũ (dòng charge [p_eff, H)); giá mới/gói bắt đầu từ H.
  IF b.id IS NOT NULL THEN
    SELECT min(x.h) INTO v_h FROM (
      SELECT (p_payload->>'handover_date')::date AS h
      UNION ALL
      SELECT coalesce((e->>'handover_date')::date, (e->>'rent_from')::date)
        FROM jsonb_array_elements(v_units) e
       WHERE (e->>'unit_id')::uuid NOT IN (SELECT unit_id FROM contract_units WHERE contract_version_id = b.id AND ends_before > p_eff)) x
     WHERE x.h IS NOT NULL;
    IF v_h IS NOT NULL AND v_h > p_eff THEN
      IF v_h >= v_term THEN RAISE EXCEPTION 'Ngày bàn giao phải trước ngày kết thúc hợp đồng' USING ERRCODE = 'PM422'; END IF;
      UPDATE contract_charges ch SET effective_from = greatest(ch.effective_from, v_h)
       WHERE ch.contract_version_id = v_id AND ch.charge_type = 'RENT';
      FOR bc IN SELECT ch.amount, ch.contract_unit_id, cu.unit_id FROM contract_charges ch
                  LEFT JOIN contract_units cu ON cu.id = ch.contract_unit_id
                 WHERE ch.contract_version_id = b.id AND ch.charge_type = 'RENT'
                   AND ch.effective_from <= p_eff AND coalesce(ch.effective_to, 'infinity'::date) > p_eff LOOP
        IF bc.contract_unit_id IS NULL THEN          -- giá gói cũ cho phạm vi cũ
          INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from, effective_to)
          VALUES (c.organization_id, c.id, v_id, NULL, 'RENT', bc.amount, p_eff, v_h);
        ELSE
          INSERT INTO contract_charges (organization_id, contract_id, contract_version_id, contract_unit_id, charge_type, amount, effective_from, effective_to)
          SELECT c.organization_id, c.id, v_id, ncu.id, 'RENT', bc.amount, p_eff, v_h
            FROM contract_units ncu WHERE ncu.contract_version_id = v_id AND ncu.unit_id = bc.unit_id;
        END IF;
      END LOOP;
      UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('new_price_from_handover', v_h) WHERE id = v_id;
    END IF;
  END IF;

  -- NEXT_PERIOD: phòng đang thuê giữ giá cũ đến hết tháng chuyển tiếp, giá mới từ kỳ sau;
  -- phòng MỚI thêm vẫn tính tiền từ ngày nhận mặt bằng (rent_from/handover_date) theo ngày thực tế.
  IF v_pro = 'NEXT_PERIOD' AND b.id IS NOT NULL AND p_eff <> app.month_start(p_eff) THEN
    SELECT coalesce(sum(o.amount), 0) INTO v_old
      FROM app.contract_obligations(p_contract, app.month_start(p_eff), app.add_months(app.month_start(p_eff), 1)) o
     WHERE o.charge_type = 'RENT';
    IF v_pm = 'PER_UNIT' THEN
      SELECT v_old + coalesce(sum(round(ch.amount * greatest(app.add_months(app.month_start(p_eff), 1)
                                   - greatest(ch.effective_from, cu.start_date), 0)
                                  / app.days_in_month(p_eff), 0)), 0)
        INTO v_old
        FROM contract_charges ch JOIN contract_units cu ON cu.id = ch.contract_unit_id
       WHERE ch.contract_version_id = v_id AND ch.charge_type = 'RENT'
         AND cu.unit_id NOT IN (SELECT unit_id FROM contract_units WHERE contract_version_id = b.id AND ends_before > p_eff);
    END IF;
    UPDATE contract_versions SET terms_json = terms_json || jsonb_build_object('transition_overrides',
           coalesce(terms_json->'transition_overrides', '[]'::jsonb) ||
           jsonb_build_array(jsonb_build_object('month', app.month_start(p_eff), 'charge_type', 'RENT', 'amount', v_old)))
     WHERE id = v_id;
  ELSIF v_pro = 'FIXED_AMOUNT' AND NOT (p_payload ? 'transition_overrides') THEN
    RAISE EXCEPTION 'FIXED_AMOUNT cần transition_overrides với số tiền thỏa thuận' USING ERRCODE = 'PM422';
  END IF;
  RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION public.fin_generate_receivables(p_contract uuid, p_through date, p_issue boolean DEFAULT true,
                                                p_posting_date date DEFAULT current_date) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE c contracts; k int := 0; ps date; pe date; v_key text; r receivables; o record; res jsonb := '[]'::jsonb;
BEGIN
  c := app.contract_for_update(p_contract, NULL);
  PERFORM app.assert_access(c.organization_id, c.property_id, 'finance.post');
  IF c.status NOT IN ('SIGNED','ACTIVE','TERMINATING') THEN
    RAISE EXCEPTION 'Hợp đồng chưa ký, không sinh khoản thu' USING ERRCODE = 'PM409'; END IF;
  LOOP
    ps := app.add_months(c.start_date, k * c.payment_cycle);
    EXIT WHEN ps > p_through OR ps >= c.ends_before;
    pe := least(app.add_months(c.start_date, (k + 1) * c.payment_cycle), c.ends_before);
    k := k + 1;
    v_key := 'RENT:' || c.id || ':' || ps;
    SELECT * INTO r FROM receivables WHERE organization_id = c.organization_id AND generation_key = v_key FOR UPDATE;
    IF r.status = 'ISSUED' THEN CONTINUE; END IF;
    IF r.id IS NULL THEN
      INSERT INTO receivables (organization_id, contract_id, property_id, kind, receivable_no, period_start, period_end,
                               due_date, generation_key)
      VALUES (c.organization_id, c.id, c.property_id, 'INVOICE', c.contract_no || '-' || to_char(ps, 'YYYYMMDD'), ps, pe - 1,
              app.due_date_for(ps, c.due_day), v_key)
      RETURNING * INTO r;
    ELSE
      DELETE FROM receivable_items WHERE receivable_id = r.id;    -- nháp: tính lại theo phiên bản hiện hành
    END IF;
    FOR o IN SELECT month_start, charge_id, charge_type, contract_unit_id, unit_id, min(service_from) sf,
                    max(service_ends_before) se, sum(amount) amt
               FROM app.contract_obligations(c.id, ps, pe) GROUP BY 1,2,3,4,5 ORDER BY 1, 5 NULLS FIRST LOOP
      CONTINUE WHEN o.amt = 0;
      INSERT INTO receivable_items (organization_id, receivable_id, charge_type, description, quantity, unit_price, amount,
                                    contract_charge_id, service_from, service_ends_before)
      VALUES (c.organization_id, r.id, o.charge_type,
              CASE o.charge_type WHEN 'RENT' THEN 'Tiền thuê ' ELSE o.charge_type || ' ' END || to_char(o.month_start, 'MM/YYYY') ||
              CASE WHEN o.unit_id IS NULL THEN ' – trọn gói/cấp hợp đồng'
                   ELSE ' – phòng ' || (SELECT code FROM units WHERE id = o.unit_id) END,
              1, o.amt, o.amt, o.charge_id, o.sf, o.se);
    END LOOP;
    UPDATE receivables SET total_amount = (SELECT coalesce(sum(amount),0) FROM receivable_items WHERE receivable_id = r.id)
     WHERE id = r.id;
    IF p_issue THEN PERFORM app.issue_receivable(r.id, p_posting_date); END IF;
    res := res || jsonb_build_array(r.id);
    IF p_issue THEN PERFORM app.apply_prepaid_to_other_charges(c.id, p_posting_date); END IF;
  END LOOP;
  RETURN res;
END $$;

-- ===== dữ liệu demo (giả lập) =====
SELECT set_config('request.jwt.claim.role', 'service_role', false); -- seed chạy dưới quyền service (Supabase không cấp superuser)
-- PM360 — DỮ LIỆU GIẢ LẬP cho môi trường dev/demo. KHÔNG phải dữ liệu thật. Không chạy trên production.
-- Chạy bằng tài khoản service (superuser local) sau khi migrate: ./scripts/db-reset.sh --seed
BEGIN;
DO $$
DECLARE
  org uuid; hn uuid; dn uuid; f1 uuid; f2 uuid; t2 uuid; u jsonb := '{}'::jsonb; v uuid;
  tA uuid; tABC uuid; tXYZ uuid; tC uuid; cA uuid; cABC uuid; cXYZ uuid; cDN uuid; k uuid; inv uuid; p uuid;
  uOwner uuid; uMgr uuid; uAcc uuid; rOwner uuid; rMgr uuid; rAcc uuid; v_code text; v_area numeric;
BEGIN
  INSERT INTO organizations (id, name) VALUES ('00000000-0000-0000-0000-00000000a001', 'Công ty Quản lý BĐS Demo (giả lập)') RETURNING id INTO org;
  PERFORM app.seed_chart_of_accounts(org);
  -- tài khoản thanh toán của công ty cho thuê (quyết định chủ sở hữu 07/12/2026); số TK giả lập, không lưu plaintext
  INSERT INTO ledger_accounts (organization_id, code, name, account_type) VALUES (org, '11211', 'TGNH – TK thanh toán Công ty cho thuê', 'ASSET');
  INSERT INTO bank_accounts (organization_id, bank_name, account_holder, ledger_account_id)
  SELECT org, 'Ngân hàng giả lập', 'Công ty Quản lý BĐS Demo (giả lập)', id FROM ledger_accounts WHERE organization_id = org AND code = '11211';
  INSERT INTO accounting_periods (organization_id, start_date, end_date)
  SELECT org, m::date, (m + interval '1 month - 1 day')::date FROM generate_series('2026-09-01'::date, '2028-12-01'::date, interval '1 month') m;

  -- người dùng demo (auth_subject giả lập; khi dùng Supabase thay bằng auth.users.id thật)
  INSERT INTO users (auth_subject, email, display_name) VALUES
    ('11111111-1111-1111-1111-111111111111', 'owner@demo.local', 'Chủ sở hữu (demo)') RETURNING id INTO uOwner;
  INSERT INTO users (auth_subject, email, display_name) VALUES
    ('22222222-2222-2222-2222-222222222222', 'manager@demo.local', 'Quản lý tòa HN001 (demo)') RETURNING id INTO uMgr;
  INSERT INTO users (auth_subject, email, display_name) VALUES
    ('33333333-3333-3333-3333-333333333333', 'accountant@demo.local', 'Kế toán (demo)') RETURNING id INTO uAcc;
  INSERT INTO organization_memberships (organization_id, user_id) VALUES (org, uOwner), (org, uMgr), (org, uAcc);
  INSERT INTO roles (organization_id, code, name) VALUES (org, 'OWNER', 'Chủ sở hữu') RETURNING id INTO rOwner;
  INSERT INTO roles (organization_id, code, name) VALUES (org, 'MANAGER', 'Quản lý tòa') RETURNING id INTO rMgr;
  INSERT INTO roles (organization_id, code, name) VALUES (org, 'ACCOUNTANT', 'Kế toán') RETURNING id INTO rAcc;
  INSERT INTO role_permissions (organization_id, role_id, permission_id) SELECT org, rOwner, id FROM permissions;
  INSERT INTO role_permissions (organization_id, role_id, permission_id) SELECT org, rMgr, id FROM permissions
   WHERE code IN ('property.manage','lease.read','lease.manage','finance.read');
  INSERT INTO role_permissions (organization_id, role_id, permission_id) SELECT org, rAcc, id FROM permissions
   WHERE code IN ('property.all','lease.read','finance.read','finance.post');
  INSERT INTO user_roles (organization_id, user_id, role_id) VALUES (org, uOwner, rOwner), (org, uMgr, rMgr), (org, uAcc, rAcc);

  INSERT INTO properties (organization_id, code, name, address, city) VALUES
    (org, 'HN001', '27–29 Lãng Yên (giả lập)', '27–29 Lãng Yên', 'Hà Nội') RETURNING id INTO hn;
  INSERT INTO properties (organization_id, code, name, address, city, type) VALUES
    (org, 'DN001', 'Hoàng Văn Thụ (giả lập)', 'Hoàng Văn Thụ', 'Đà Nẵng', 'BUILDING') RETURNING id INTO dn;
  INSERT INTO user_scopes (organization_id, user_id, property_id) VALUES (org, uMgr, hn);

  INSERT INTO floors (organization_id, property_id, code, name, level) VALUES (org, hn, 'T1', 'Tầng 1 – mặt bằng', 1) RETURNING id INTO f1;
  INSERT INTO floors (organization_id, property_id, code, name, level) VALUES (org, hn, 'T2', 'Tầng 2 – văn phòng', 2) RETURNING id INTO f2;
  INSERT INTO units (organization_id, property_id, floor_id, code, name, type, rentable_area, asking_rent, physical_leaf)
  VALUES (org, hn, f2, 'T2-FULL', 'Nguyên tầng 2', 'FLOOR', 145, 32000000, false) RETURNING id INTO t2;
  INSERT INTO units (organization_id, property_id, floor_id, code, name, type, rentable_area, asking_rent)
  VALUES (org, hn, f1, '101', 'Mặt bằng 101', 'RETAIL', 80, 20000000) RETURNING id INTO v;
  u := u || jsonb_build_object('101', v);
  FOR v_code, v_area IN SELECT * FROM (VALUES ('201',20),('202',25),('203',25),('204',30),('205',20),('206',25)) x LOOP
    INSERT INTO units (organization_id, property_id, floor_id, parent_unit_id, code, name, type, rentable_area, asking_rent,
                       operational_status)
    VALUES (org, hn, f2, t2, v_code, 'Phòng ' || v_code, 'OFFICE', v_area, 6000000,
            CASE WHEN v_code = '205' THEN 'MAINTENANCE' ELSE 'AVAILABLE' END) RETURNING id INTO v;
    u := u || jsonb_build_object(v_code, v);
  END LOOP;
  INSERT INTO units (organization_id, property_id, code, name, type, rentable_area, asking_rent)
  VALUES (org, dn, 'DN-ALL', 'Nguyên tòa DN001', 'WHOLE_BUILDING', 900, 100000000) RETURNING id INTO v;
  u := u || jsonb_build_object('DN-ALL', v);

  tA   := lease_create_tenant(org, '{"code":"CTA","name":"Công ty A (giả lập)","type":"COMPANY","tax_code":"0100000001","display_color":"#2563EB"}');
  tABC := lease_create_tenant(org, '{"code":"ABC","name":"Công ty ABC (giả lập)","type":"COMPANY","tax_code":"0100000002","display_color":"#059669"}');
  tXYZ := lease_create_tenant(org, '{"code":"XYZ","name":"Công ty XYZ (giả lập)","type":"COMPANY","tax_code":"0100000003","display_color":"#D97706"}');
  tC   := lease_create_tenant(org, '{"code":"KC","name":"Khách C (giả lập)","type":"INDIVIDUAL","display_color":"#9333EA"}');

  -- Công ty A: 201, 5,5 triệu, trả 3 tháng/lần, cọc 11 triệu
  cA := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-001','property_id',hn,'tenant_id',tA,
          'start_date','2026-11-01','end_date','2027-10-31','payment_cycle',3,'due_day',5,'deposit_required',11000000,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'201','rent',5500000)),
          'other_charges', jsonb_build_array(jsonb_build_object('charge_type','SERVICE','amount',500000))));
  PERFORM lease_contract_transition(cA,'submit'); PERFORM lease_contract_transition(cA,'approve');
  PERFORM lease_contract_transition(cA,'sign', NULL, '{"signed_at":"2026-10-25T09:00:00+07"}');
  PERFORM fin_deposit_transaction(cA, '{"type":"RECEIVE","amount":11000000,"date":"2026-10-25","idempotency_key":"seed-dep-a"}');
  PERFORM lease_contract_transition(cA,'activate');
  PERFORM fin_generate_receivables(cA, '2026-11-01', true, '2026-11-01');
  SELECT id INTO inv FROM receivables WHERE contract_id = cA;
  p := fin_record_payment(org, jsonb_build_object('tenant_id',tA,'amount',10000000,'payment_date','2026-11-05',
         'method','BANK_TRANSFER','transaction_ref','VCB-DEMO-0001','idempotency_key','seed-pay-a'));
  PERFORM fin_verify_payment(p);
  PERFORM fin_allocate_payment(p, jsonb_build_array(jsonb_build_object('receivable_id',inv,'amount',10000000)), 'seed-alloc-a');

  -- Phụ lục: thuê thêm 202 từ 16/12/2026, giá trọn gói 10 triệu (đã ký, chưa áp dụng → xem trước chênh lệch)
  k := lease_change_create(cA, 'EXPAND', '2026-12-16', (app.latest_signed_version(cA)).id, 'seed-case-a-expand',
         jsonb_build_object('pricing_method','PACKAGE','total_monthly_rent',10000000,'reason','Mở rộng thêm phòng 202 (giả lập)',
           'units', jsonb_build_array(jsonb_build_object('unit_id',u->>'201'), jsonb_build_object('unit_id',u->>'202'))));
  PERFORM lease_change_transition(k,'submit'); PERFORM lease_change_transition(k,'approve');
  PERFORM lease_change_transition(k,'sign', NULL, '{"signed_at":"2026-12-05T10:00:00+07"}');

  -- Công ty ABC: mặt bằng 101
  cABC := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-002','property_id',hn,'tenant_id',tABC,
          'start_date','2026-09-01','end_date','2027-08-31','payment_cycle',1,'due_day',5,'deposit_required',40000000,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'101','rent',20000000))));
  PERFORM lease_contract_transition(cABC,'submit'); PERFORM lease_contract_transition(cABC,'approve');
  PERFORM lease_contract_transition(cABC,'sign', NULL, '{"signed_at":"2026-08-25T09:00:00+07"}');
  PERFORM lease_contract_transition(cABC,'activate', NULL, '{"deposit_exception_approved":true}');
  PERFORM fin_generate_receivables(cABC, '2026-11-01', true, '2026-11-01');

  -- Công ty XYZ: 203 + 204 giá riêng
  cXYZ := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-003','property_id',hn,'tenant_id',tXYZ,
          'start_date','2026-10-01','end_date','2027-09-30','payment_cycle',1,'due_day',10,'deposit_required',0,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'203','rent',6000000),
                                                                jsonb_build_object('unit_id',u->>'204','rent',7000000))));
  PERFORM lease_contract_transition(cXYZ,'submit'); PERFORM lease_contract_transition(cXYZ,'approve');
  PERFORM lease_contract_transition(cXYZ,'sign'); PERFORM lease_contract_transition(cXYZ,'activate');
  PERFORM fin_generate_receivables(cXYZ, '2026-11-01', true, '2026-11-01');

  -- DN001 nguyên tòa cho Công ty ABC (hợp đồng riêng, cùng khách thuê)
  cDN := lease_create_contract(org, jsonb_build_object('contract_no','HD-2026-004','property_id',dn,'tenant_id',tABC,
          'start_date','2026-07-01','end_date','2029-06-30','payment_cycle',3,'due_day',5,'deposit_required',0,
          'pricing_method','PER_UNIT','units', jsonb_build_array(jsonb_build_object('unit_id',u->>'DN-ALL','rent',100000000))));
  PERFORM lease_contract_transition(cDN,'submit'); PERFORM lease_contract_transition(cDN,'approve');
  PERFORM lease_contract_transition(cDN,'sign'); PERFORM lease_contract_transition(cDN,'activate');

  -- Khách C giữ chỗ phòng 206 từ 01/01/2027
  PERFORM lease_reserve(org, jsonb_build_object('unit_id',u->>'206','tenant_id',tC,'start_date','2027-01-01',
          'end_date','2027-12-31','expires_at','2027-01-15T00:00:00+07','idempotency_key','seed-res-c'));
END $$;
COMMIT;
SELECT set_config('request.jwt.claim.role', '', false);
SELECT 'PM360: cài đặt xong' AS ket_qua, (SELECT count(*) FROM pg_tables WHERE schemaname='public') AS so_bang;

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

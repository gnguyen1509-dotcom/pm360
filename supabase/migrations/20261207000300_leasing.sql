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

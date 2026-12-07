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

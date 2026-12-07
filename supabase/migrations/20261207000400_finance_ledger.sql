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

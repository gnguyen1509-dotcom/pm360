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

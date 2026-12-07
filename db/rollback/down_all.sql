-- Rollback toàn bộ migration PM360 V1.0.1 (CHỈ dùng trên DB dev/test cô lập; xóa dữ liệu).
DROP VIEW IF EXISTS v_contract_history, v_trial_balance, v_deposit_balances, v_payment_balances, v_receivable_balances CASCADE;
DO $$ DECLARE f record; BEGIN
  FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
           WHERE n.nspname = 'public' AND (p.proname LIKE 'lease\_%' OR p.proname LIKE 'fin\_%' OR p.proname LIKE 'report\_%'
                  OR p.proname IN ('dashboard_kpis','unit_apply_change')) LOOP
    EXECUTE 'DROP FUNCTION ' || f.sig || ' CASCADE';
  END LOOP;
END $$;
DROP TABLE IF EXISTS deposit_transactions, payment_allocations, payments, receivable_items, receivables, journal_lines,
  journal_entries, financial_events, cash_accounts, bank_accounts, accounting_periods, ledger_accounts, deposits,
  lease_change_cases, occupancy_blocks, reservations, contract_charges, contract_units, contract_versions, contracts,
  leads, tenants, unit_lineage, unit_change_cases, units, floors, user_scopes, properties, audit_logs, approvals,
  documents, user_roles, role_permissions, roles, organization_memberships, permissions, users, organizations CASCADE;
DROP SCHEMA IF EXISTS app CASCADE;

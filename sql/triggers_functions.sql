-- ============================================================================
-- sql/triggers_functions.sql
-- DBA: триггеры и функции для схемы Lending Club (PostgreSQL)
-- Исправления по ревью:
--   1. check_loan_limit: учёт совместного дохода (Joint), блокировка NULL/0 дохода,
--      учёт verification_status (коэффициенты).
--   2. Добавлен аудит на clients.
--   3. audit_trigger_func: record_id определяется по TG_TABLE_NAME.
--   4. Убран вложенный DECLARE внутри IF (PL/pgSQL).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Функция аудита (универсальная для всех таблиц)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION audit_trigger_func() RETURNS TRIGGER AS $$
DECLARE
    v_record_id bigint;
    v_old_data  jsonb;
    v_new_data  jsonb;
BEGIN
    IF (TG_OP = 'DELETE') THEN
        v_old_data := to_jsonb(OLD);
        v_new_data := NULL;
        v_record_id := CASE TG_TABLE_NAME
            WHEN 'loans'                THEN OLD.loan_id
            WHEN 'guarantors'           THEN OLD.guarantor_id
            WHEN 'clients'              THEN OLD.client_id
            WHEN 'credit_profiles'      THEN OLD.profile_id
            WHEN 'loan_financial_state' THEN OLD.state_id
            WHEN 'joint_applications'   THEN OLD.joint_application_id
            WHEN 'collaterals'          THEN OLD.collateral_id
            WHEN 'loan_purposes'        THEN OLD.purpose_id
            ELSE NULL
        END;
    ELSIF (TG_OP = 'UPDATE') THEN
        v_old_data := to_jsonb(OLD);
        v_new_data := to_jsonb(NEW);
        v_record_id := CASE TG_TABLE_NAME
            WHEN 'loans'                THEN NEW.loan_id
            WHEN 'guarantors'           THEN NEW.guarantor_id
            WHEN 'clients'              THEN NEW.client_id
            WHEN 'credit_profiles'      THEN NEW.profile_id
            WHEN 'loan_financial_state' THEN NEW.state_id
            WHEN 'joint_applications'   THEN NEW.joint_application_id
            WHEN 'collaterals'          THEN NEW.collateral_id
            WHEN 'loan_purposes'        THEN NEW.purpose_id
            ELSE NULL
        END;
    ELSIF (TG_OP = 'INSERT') THEN
        v_old_data := NULL;
        v_new_data := to_jsonb(NEW);
        v_record_id := CASE TG_TABLE_NAME
            WHEN 'loans'                THEN NEW.loan_id
            WHEN 'guarantors'           THEN NEW.guarantor_id
            WHEN 'clients'              THEN NEW.client_id
            WHEN 'credit_profiles'      THEN NEW.profile_id
            WHEN 'loan_financial_state' THEN NEW.state_id
            WHEN 'joint_applications'   THEN NEW.joint_application_id
            WHEN 'collaterals'          THEN NEW.collateral_id
            WHEN 'loan_purposes'        THEN NEW.purpose_id
            ELSE NULL
        END;
    END IF;

    INSERT INTO audit_log (table_name, record_id, operation, changed_by, old_value, new_value)
    VALUES (TG_TABLE_NAME, v_record_id, TG_OP, session_user, v_old_data, v_new_data);

    RETURN NULL; -- AFTER-триггер
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- 2. Функция проверки лимита платежа по доходу
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION check_loan_limit() RETURNS TRIGGER AS $$
DECLARE
    v_total_inc numeric(14,2);
    v_coeff     numeric := 0.5; -- базовый коэффициент (50% месячного дохода)
BEGIN
    -- Определяем совокупный доход
    IF NEW.application_type = 'Joint' THEN
        -- Пытаемся получить annual_inc_joint из joint_applications
        SELECT (COALESCE(NEW.annual_inc, 0) + COALESCE(ja.annual_inc_joint, 0))
        INTO v_total_inc
        FROM joint_applications ja
        WHERE ja.loan_id = NEW.loan_id;

        -- Если записи в joint_applications ещё нет (INSERT в loans раньше),
        -- используем только доход основного заёмщика
        IF v_total_inc IS NULL OR v_total_inc = 0 THEN
            v_total_inc := NEW.annual_inc;
        END IF;
    ELSE
        v_total_inc := NEW.annual_inc;
    END IF;

    -- 1. Доход обязателен и должен быть > 0
    IF v_total_inc IS NULL OR v_total_inc <= 0 THEN
        RAISE EXCEPTION 'Loan % rejected: annual income is missing or zero', NEW.loan_id;
    END IF;

    -- 2. Учитываем статус верификации дохода
    IF NEW.verification_status = 'Not Verified' THEN
        v_coeff := 0.3;
    ELSIF NEW.verification_status = 'Source Verified' THEN
        v_coeff := 0.4;
    ELSIF NEW.verification_status = 'Verified' THEN
        v_coeff := 0.5;
    ELSE
        -- Неизвестный статус — трактуем как неподтверждённый
        v_coeff := 0.3;
    END IF;

    -- 3. Проверка лимита
    IF NEW.installment > (v_total_inc / 12 * v_coeff) THEN
        RAISE EXCEPTION 'Loan % rejected: installment (%) exceeds %% of monthly income (status: %)',
            NEW.loan_id, NEW.installment, v_coeff * 100, NEW.verification_status;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- ----------------------------------------------------------------------------
-- 3. Триггер проверки лимита на loans
-- ----------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_check_loan_limit ON loans;
CREATE TRIGGER trg_check_loan_limit
BEFORE INSERT OR UPDATE ON loans
FOR EACH ROW EXECUTE FUNCTION check_loan_limit();

-- ----------------------------------------------------------------------------
-- 4. Триггеры аудита на все таблицы (включая clients)
-- ----------------------------------------------------------------------------
DROP TRIGGER IF EXISTS trg_audit_clients ON clients;
CREATE TRIGGER trg_audit_clients
AFTER INSERT OR UPDATE OR DELETE ON clients
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

DROP TRIGGER IF EXISTS trg_audit_loans ON loans;
CREATE TRIGGER trg_audit_loans
AFTER INSERT OR UPDATE OR DELETE ON loans
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

DROP TRIGGER IF EXISTS trg_audit_credit_profiles ON credit_profiles;
CREATE TRIGGER trg_audit_credit_profiles
AFTER INSERT OR UPDATE OR DELETE ON credit_profiles
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

DROP TRIGGER IF EXISTS trg_audit_loan_financial_state ON loan_financial_state;
CREATE TRIGGER trg_audit_loan_financial_state
AFTER INSERT OR UPDATE OR DELETE ON loan_financial_state
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

DROP TRIGGER IF EXISTS trg_audit_joint_applications ON joint_applications;
CREATE TRIGGER trg_audit_joint_applications
AFTER INSERT OR UPDATE OR DELETE ON joint_applications
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

DROP TRIGGER IF EXISTS trg_audit_guarantors ON guarantors;
CREATE TRIGGER trg_audit_guarantors
AFTER INSERT OR UPDATE OR DELETE ON guarantors
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

DROP TRIGGER IF EXISTS trg_audit_collaterals ON collaterals;
CREATE TRIGGER trg_audit_collaterals
AFTER INSERT OR UPDATE OR DELETE ON collaterals
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

DROP TRIGGER IF EXISTS trg_audit_loan_purposes ON loan_purposes;
CREATE TRIGGER trg_audit_loan_purposes
AFTER INSERT OR UPDATE OR DELETE ON loan_purposes
FOR EACH ROW EXECUTE FUNCTION audit_trigger_func();

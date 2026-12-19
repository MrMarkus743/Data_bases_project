BEGIN;

CREATE OR REPLACE FUNCTION calculate_risk_level(
    p_dti NUMERIC,
    p_grade CHAR(1),
    p_fico NUMERIC
) RETURNS VARCHAR AS $$
DECLARE
    v_risk_score INT := 0;
BEGIN
    IF p_dti IS NULL OR p_grade IS NULL OR p_fico IS NULL THEN
        RETURN 'UNKNOWN';
    END IF;

    IF p_dti < 20 THEN v_risk_score := v_risk_score + 1;
    ELSIF p_dti < 35 THEN v_risk_score := v_risk_score + 2;
    ELSE v_risk_score := v_risk_score + 3;
    END IF;

    IF p_grade IN ('A', 'B') THEN v_risk_score := v_risk_score + 1;
    ELSIF p_grade IN ('C', 'D') THEN v_risk_score := v_risk_score + 2;
    ELSE v_risk_score := v_risk_score + 3;
    END IF;

    IF p_fico >= 720 THEN v_risk_score := v_risk_score + 1;
    ELSIF p_fico >= 650 THEN v_risk_score := v_risk_score + 2;
    ELSE v_risk_score := v_risk_score + 3;
    END IF;

    IF v_risk_score <= 4 THEN RETURN 'LOW';
    ELSIF v_risk_score <= 7 THEN RETURN 'MEDIUM';
    ELSE RETURN 'HIGH';
    END IF;
END;
$$ LANGUAGE plpgsql;


-- Проверка лимита только для Individual-заявок.
-- Joint-заявки проверяются в check_joint_limit() после вставки в joint_applications.
CREATE OR REPLACE FUNCTION check_loan_limit() RETURNS TRIGGER AS $$
DECLARE
    v_annual_inc       NUMERIC;
    v_annual_inc_joint NUMERIC;
    v_coeff_main       NUMERIC;
    v_coeff_joint      NUMERIC;
    v_coeff            NUMERIC;
    v_total_inc        NUMERIC;
    v_status_joint     VARCHAR(20);
BEGIN
    -- Для Individual — проверяем только основной доход
    IF NEW.application_type = 'Individual' THEN
        v_annual_inc := NEW.annual_inc;

        IF v_annual_inc IS NULL OR v_annual_inc <= 0 THEN
            RAISE EXCEPTION 'Заявка % отклонена: годовой доход отсутствует или равен нулю',
                NEW.loan_id;
        END IF;

        IF NEW.verification_status = 'Not Verified' THEN
            v_coeff := 0.3;
        ELSIF NEW.verification_status = 'Source Verified' THEN
            v_coeff := 0.4;
        ELSIF NEW.verification_status = 'Verified' THEN
            v_coeff := 0.5;
        ELSE
            v_coeff := 0.3;
        END IF;

        IF NEW.installment > (v_annual_inc / 12 * v_coeff) THEN
            RAISE EXCEPTION 'Сумма платежа (%) превышает %% от месячного дохода (%) (статус: %)',
                NEW.installment, (v_annual_inc / 12), NEW.verification_status;
        END IF;

        RETURN NEW;
    END IF;

    -- Для Joint при INSERT пропускаем: проверит check_joint_limit и отложенный триггер
    IF TG_OP = 'INSERT' THEN
        RETURN NEW;
    END IF;

    -- Для Joint при UPDATE: если созаёмщик уже есть — пересчитываем лимит
    SELECT ja.annual_inc_joint, ja.verification_status_joint
      INTO v_annual_inc_joint, v_status_joint
      FROM joint_applications ja
     WHERE ja.loan_id = NEW.loan_id;

    -- Если созаёмщика ещё нет, отложенный триггер проверит это в конце транзакции
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    v_annual_inc := NEW.annual_inc;

    IF v_annual_inc IS NULL OR v_annual_inc <= 0 THEN
        RAISE EXCEPTION 'Заём %: годовой доход основного заёмщика отсутствует или равен нулю',
            NEW.loan_id;
    END IF;

    IF v_annual_inc_joint IS NULL OR v_annual_inc_joint <= 0 THEN
        RAISE EXCEPTION 'Заём %: годовой доход созаёмщика отсутствует или равен нулю',
            NEW.loan_id;
    END IF;

    v_total_inc := v_annual_inc + v_annual_inc_joint;

    IF NEW.verification_status = 'Not Verified' THEN
        v_coeff_main := 0.3;
    ELSIF NEW.verification_status = 'Source Verified' THEN
        v_coeff_main := 0.4;
    ELSIF NEW.verification_status = 'Verified' THEN
        v_coeff_main := 0.5;
    ELSE
        v_coeff_main := 0.3;
    END IF;

    IF v_status_joint = 'Not Verified' THEN
        v_coeff_joint := 0.3;
    ELSIF v_status_joint = 'Source Verified' THEN
        v_coeff_joint := 0.4;
    ELSIF v_status_joint = 'Verified' THEN
        v_coeff_joint := 0.5;
    ELSE
        v_coeff_joint := 0.3;
    END IF;

    v_coeff := LEAST(v_coeff_main, v_coeff_joint);

    IF NEW.installment > (v_total_inc / 12 * v_coeff) THEN
        RAISE EXCEPTION 'Заём %: совокупный платеж (%) превышает %% от совокупного месячного дохода (%) (статус осн.: %, статус созаёмщика: %)',
            NEW.loan_id, NEW.installment, (v_total_inc / 12), NEW.verification_status, v_status_joint;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_check_loan_limit ON loans;
CREATE TRIGGER trg_check_loan_limit
BEFORE INSERT OR UPDATE ON loans
FOR EACH ROW EXECUTE FUNCTION check_loan_limit();


CREATE OR REPLACE FUNCTION check_joint_limit() RETURNS TRIGGER AS $$
DECLARE
    v_annual_inc       NUMERIC;
    v_installment      NUMERIC;
    v_verification     VARCHAR(20);
    v_total_inc        NUMERIC;
    v_coeff_main       NUMERIC;
    v_coeff_joint      NUMERIC;
    v_coeff            NUMERIC;
BEGIN
    SELECT l.annual_inc, l.installment, l.verification_status
      INTO v_annual_inc, v_installment, v_verification
      FROM loans l
     WHERE l.loan_id = NEW.loan_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Заявка %: заём % не найден', NEW.joint_application_id, NEW.loan_id;
    END IF;

    IF v_annual_inc IS NULL OR v_annual_inc <= 0 THEN
        RAISE EXCEPTION 'Заявка %: годовой доход основного заёмщика отсутствует или равен нулю',
            NEW.joint_application_id;
    END IF;

    IF NEW.annual_inc_joint IS NULL OR NEW.annual_inc_joint <= 0 THEN
        RAISE EXCEPTION 'Заявка %: годовой доход созаёмщика отсутствует или равен нулю',
            NEW.joint_application_id;
    END IF;

    v_total_inc := v_annual_inc + NEW.annual_inc_joint;

    -- Коэффициент основного заёмщика
    IF v_verification = 'Not Verified' THEN
        v_coeff_main := 0.3;
    ELSIF v_verification = 'Source Verified' THEN
        v_coeff_main := 0.4;
    ELSIF v_verification = 'Verified' THEN
        v_coeff_main := 0.5;
    ELSE
        v_coeff_main := 0.3;
    END IF;

    -- Коэффициент созаёмщика (verification_status_joint)
    IF NEW.verification_status_joint = 'Not Verified' THEN
        v_coeff_joint := 0.3;
    ELSIF NEW.verification_status_joint = 'Source Verified' THEN
        v_coeff_joint := 0.4;
    ELSIF NEW.verification_status_joint = 'Verified' THEN
        v_coeff_joint := 0.5;
    ELSE
        v_coeff_joint := 0.3;
    END IF;

    -- Берём более строгий (минимальный) коэффициент из двух
    v_coeff := LEAST(v_coeff_main, v_coeff_joint);

    IF v_installment > (v_total_inc / 12 * v_coeff) THEN
        RAISE EXCEPTION 'Совокупный платеж (%) превышает %% от совокупного месячного дохода (%) (статус осн.: %, статус созаёмщика: %)',
            v_installment, (v_total_inc / 12), v_verification, NEW.verification_status_joint;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_check_joint_limit ON joint_applications;
CREATE TRIGGER trg_check_joint_limit
BEFORE INSERT OR UPDATE ON joint_applications
FOR EACH ROW EXECUTE FUNCTION check_joint_limit();


CREATE OR REPLACE FUNCTION process_audit_log() RETURNS TRIGGER AS $$
DECLARE
    v_old_data  JSONB;
    v_new_data  JSONB;
    v_record_id BIGINT;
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

    INSERT INTO audit_log (table_name, record_id, operation_type, changed_by, changed_at, old_value, new_value)
    VALUES (TG_TABLE_NAME, v_record_id, TG_OP, current_user, now(), v_old_data, v_new_data);

    IF (TG_OP = 'DELETE') THEN
        RETURN OLD;
    ELSE
        RETURN NEW;
    END IF;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_audit_clients ON clients;
CREATE TRIGGER trg_audit_clients
AFTER INSERT OR UPDATE OR DELETE ON clients
FOR EACH ROW EXECUTE FUNCTION process_audit_log();

DROP TRIGGER IF EXISTS trg_audit_loans ON loans;
CREATE TRIGGER trg_audit_loans
AFTER INSERT OR UPDATE OR DELETE ON loans
FOR EACH ROW EXECUTE FUNCTION process_audit_log();

DROP TRIGGER IF EXISTS trg_audit_guarantors ON guarantors;
CREATE TRIGGER trg_audit_guarantors
AFTER INSERT OR UPDATE OR DELETE ON guarantors
FOR EACH ROW EXECUTE FUNCTION process_audit_log();

CREATE OR REPLACE FUNCTION check_joint_has_coborrower() RETURNS TRIGGER AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM joint_applications WHERE loan_id = NEW.loan_id
    ) THEN
        RAISE EXCEPTION 'Заём % с application_type = Joint не имеет записи в joint_applications (созаёмщик отсутствует)',
            NEW.loan_id;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

DROP TRIGGER IF EXISTS trg_check_joint_has_coborrower ON loans;
CREATE CONSTRAINT TRIGGER trg_check_joint_has_coborrower
AFTER INSERT OR UPDATE OF application_type ON loans
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW
WHEN (new.application_type = 'Joint')
EXECUTE FUNCTION check_joint_has_coborrower();

COMMIT;

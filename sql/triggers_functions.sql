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



CREATE OR REPLACE FUNCTION check_loan_limit() RETURNS TRIGGER AS $$
DECLARE
    v_annual_inc NUMERIC;
BEGIN
    SELECT annual_inc INTO v_annual_inc FROM loans WHERE loan_id = NEW.loan_id;
    
    IF v_annual_inc IS NOT NULL AND v_annual_inc > 0 THEN
        IF NEW.installment > (v_annual_inc / 12 * 0.5) THEN
            RAISE EXCEPTION 'Сумма платежа (%) превышает 50%% от месячного дохода (%)', 
                NEW.installment, (v_annual_inc / 12);
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_check_loan_limit
BEFORE INSERT OR UPDATE ON loans
FOR EACH ROW EXECUTE FUNCTION check_loan_limit();



CREATE OR REPLACE FUNCTION check_joint_limit() RETURNS TRIGGER AS $$
DECLARE
    v_annual_inc NUMERIC;
    v_installment NUMERIC;
BEGIN
    SELECT l.annual_inc, l.installment INTO v_annual_inc, v_installment 
    FROM loans l WHERE l.loan_id = NEW.loan_id;

    IF v_annual_inc IS NOT NULL AND NEW.annual_inc_joint IS NOT NULL THEN
        -- Совокупный доход
        DECLARE
            v_total_inc NUMERIC := v_annual_inc + NEW.annual_inc_joint;
        BEGIN
            IF v_installment > (v_total_inc / 12 * 0.5) THEN
                RAISE EXCEPTION 'Совокупный платеж (%) превышает 50%% от совокупного месячного дохода (%)', 
                    v_installment, (v_total_inc / 12);
            END IF;
        END;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_check_joint_limit
BEFORE INSERT OR UPDATE ON joint_applications
FOR EACH ROW EXECUTE FUNCTION check_joint_limit();



CREATE OR REPLACE FUNCTION process_audit_log() RETURNS TRIGGER AS $$
DECLARE
    v_old_data JSONB;
    v_new_data JSONB;
    v_record_id BIGINT;
BEGIN
    IF (TG_OP = 'DELETE') THEN
        v_old_data := to_jsonb(OLD);
        v_new_data := NULL;
        v_record_id := OLD.loan_id; 
    ELSIF (TG_OP = 'UPDATE') THEN
        v_old_data := to_jsonb(OLD);
        v_new_data := to_jsonb(NEW);
        v_record_id := NEW.loan_id;
    ELSIF (TG_OP = 'INSERT') THEN
        v_old_data := NULL;
        v_new_data := to_jsonb(NEW);
        v_record_id := NEW.loan_id;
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

CREATE TRIGGER trg_audit_loans
AFTER INSERT OR UPDATE OR DELETE ON loans
FOR EACH ROW EXECUTE FUNCTION process_audit_log();

CREATE TRIGGER trg_audit_guarantors
AFTER INSERT OR UPDATE OR DELETE ON guarantors
FOR EACH ROW EXECUTE FUNCTION process_audit_log();

COMMIT;

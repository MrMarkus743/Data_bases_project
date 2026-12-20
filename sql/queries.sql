--Аналитические запросы по Lending Club

--1. ТОП-5 заёмщиков по объёму чистой прибыли за последний год
--с указанием общей суммы непогашенных кредитов (CTE + JOIN)
WITH last_year AS (
    SELECT
        l.client_id,
        l.loan_id,
        l.funded_amnt,
        fs.total_pymnt,
        fs.out_prncp
    FROM loans AS l
    INNER JOIN loan_financial_state AS fs ON fs.loan_id = l.loan_id
    WHERE l.issue_d >= (
        SELECT MAX(issue_d) - INTERVAL '1 year' FROM loans
    )
),
client_profit AS (
    SELECT
        c.client_id,
        c.addr_state,
        SUM(ly.total_pymnt - ly.funded_amnt) AS net_profit,
        SUM(ly.out_prncp) AS total_out_prncp
    FROM last_year AS ly
    INNER JOIN clients AS c ON c.client_id = ly.client_id
    GROUP BY c.client_id, c.addr_state
)
SELECT
    client_id,
    addr_state,
    net_profit,
    total_out_prncp
FROM client_profit
ORDER BY net_profit DESC
LIMIT 5;

--2. Кредитные договоры, где сумма залога<80% от суммы кредита
--(CTE + подзапрос)
WITH collateral_agg AS (
    SELECT
        loan_id,
        SUM(appraised_value) AS total_appraised_value
    FROM collaterals
    GROUP BY loan_id
)
SELECT
    l.loan_id,
    l.loan_amnt,
    COALESCE(c.total_appraised_value, 0) AS total_appraised_value,
    ROUND(
        COALESCE(c.total_appraised_value, 0) / NULLIF(l.loan_amnt, 0),
        4
    ) AS coverage_ratio
FROM loans AS l
LEFT JOIN collateral_agg AS c ON c.loan_id = l.loan_id
WHERE COALESCE(c.total_appraised_value, 0) < 0.8 * l.loan_amnt;

--3. Распределение статусов займов по целям (JOIN + GROUP BY)
SELECT
    lp.purpose_name,
    COUNT(*) AS total_loans,
    COUNT(*) FILTER (WHERE l.loan_status IN ('Charged Off', 'Default')) AS bad_loans,
    ROUND(
        100.0 * COUNT(*) FILTER (WHERE l.loan_status IN ('Charged Off', 'Default'))
        / COUNT(*),
        2
    ) AS bad_share_pct
FROM loans AS l
INNER JOIN loan_purposes AS lp ON lp.purpose_id = l.purpose_id
GROUP BY lp.purpose_name
ORDER BY bad_share_pct DESC;

--4. MATERIALIZED VIEW v_portfolio_analytics + REFRESH
CREATE MATERIALIZED VIEW v_portfolio_analytics AS
SELECT
    c.client_id,
    c.addr_state,
    l.grade,
    l.term_months,
    lp.purpose_name,
    COUNT(*) AS loan_count,
    SUM(l.loan_amnt) AS total_loan_amnt,
    SUM(fs.out_prncp) AS total_out_prncp,
    SUM(fs.total_pymnt) AS total_pymnt,
    AVG(cp.dti) AS avg_dti,
    ROUND(
        100.0 * COUNT(*) FILTER (WHERE l.loan_status IN ('Charged Off', 'Default'))
        / COUNT(*),
        2
    ) AS default_share_pct
FROM loans AS l
INNER JOIN clients AS c ON c.client_id = l.client_id
INNER JOIN loan_purposes AS lp ON lp.purpose_id = l.purpose_id
LEFT JOIN credit_profiles AS cp ON cp.loan_id = l.loan_id
LEFT JOIN loan_financial_state AS fs ON fs.loan_id = l.loan_id
GROUP BY c.client_id, c.addr_state, l.grade, l.term_months, lp.purpose_name
WITH NO DATA;

REFRESH MATERIALIZED VIEW v_portfolio_analytics;

--5. Ранжирование заёмщиков по DTI внутри grade (оконная функция)
SELECT
    l.loan_id,
    l.grade,
    cp.dti,
    DENSE_RANK() OVER (PARTITION BY l.grade ORDER BY cp.dti DESC) AS dti_rank
FROM loans AS l
INNER JOIN credit_profiles AS cp ON cp.loan_id = l.loan_id
WHERE cp.dti IS NOT NULL;

--6. Топ-3 проблемных займа по штатам (оконная функция + CTE)
WITH ranked AS (
    SELECT
        c.addr_state,
        l.loan_id,
        l.loan_amnt,
        l.loan_status,
        ROW_NUMBER() OVER (
            PARTITION BY c.addr_state
            ORDER BY l.loan_amnt DESC
        ) AS rn
    FROM loans AS l
    INNER JOIN clients AS c ON c.client_id = l.client_id
    WHERE l.loan_status IN ('Charged Off', 'Default')
)
SELECT *
FROM ranked
WHERE rn <= 3
ORDER BY addr_state, rn;

-- ═══════════════════════════════════════════════════════════════
-- 03_load_dim_date.sql — populate dw.dim_date for 2020-01-01 .. 2030-12-31
-- Pure SQL (GENERATE_SERIES), calendar year only. Idempotent (ON CONFLICT).
-- ═══════════════════════════════════════════════════════════════

INSERT INTO dw.dim_date
SELECT
    TO_CHAR(d, 'YYYYMMDD')::INT                 AS date_key,
    d::DATE                                     AS full_date,
    EXTRACT(ISODOW FROM d)::SMALLINT            AS day_of_week,
    TRIM(TO_CHAR(d, 'Day'))                     AS day_name,      -- TO_CHAR pads to 9 chars
    EXTRACT(DAY FROM d)::SMALLINT               AS day_of_month,
    EXTRACT(DOY FROM d)::SMALLINT               AS day_of_year,
    EXTRACT(WEEK FROM d)::SMALLINT              AS week_of_year,
    EXTRACT(MONTH FROM d)::SMALLINT             AS month_number,
    TRIM(TO_CHAR(d, 'Month'))                   AS month_name,
    TO_CHAR(d, 'Mon')                           AS month_short,
    DATE_TRUNC('month', d)::DATE                AS month_start_date,
    EXTRACT(QUARTER FROM d)::SMALLINT           AS quarter_number,
    'Q' || EXTRACT(QUARTER FROM d)::TEXT        AS quarter_name,
    EXTRACT(YEAR FROM d)::SMALLINT              AS year_number,
    TO_CHAR(d, 'YYYY-MM')                       AS year_month,
    EXTRACT(ISODOW FROM d) IN (6, 7)            AS is_weekend,
    FALSE                                       AS is_holiday,
    NULL                                        AS holiday_name
FROM GENERATE_SERIES('2020-01-01'::DATE, '2030-12-31'::DATE, '1 day'::INTERVAL) AS d
ON CONFLICT (date_key) DO NOTHING;

-- Fixed-date US public holidays
UPDATE dw.dim_date SET is_holiday = TRUE, holiday_name = 'New Year''s Day'   WHERE month_number = 1  AND day_of_month = 1;
UPDATE dw.dim_date SET is_holiday = TRUE, holiday_name = 'Independence Day'  WHERE month_number = 7  AND day_of_month = 4;
UPDATE dw.dim_date SET is_holiday = TRUE, holiday_name = 'Christmas Day'     WHERE month_number = 12 AND day_of_month = 25;

-- Verify
SELECT COUNT(*) AS days, MIN(full_date) AS first_day, MAX(full_date) AS last_day,
       COUNT(*) FILTER (WHERE is_weekend) AS weekend_days,
       COUNT(*) FILTER (WHERE is_holiday) AS holidays
FROM dw.dim_date;

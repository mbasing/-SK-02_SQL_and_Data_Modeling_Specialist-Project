-- ═══════════════════════════════════════════════════════════════
-- 01_seed_source_oltp.sql — deterministic synthetic MedInsure data (pure SQL)
-- Run after 00_create_source_oltp.sql, in ONE psql session (uses temp tables).
-- Volumes: 8 plans, 12,000 ICD-10 codes, 8,500 CPT codes, 500,000 members,
--          750,000 member plan periods, 15,000 providers, 22,000 provider
--          network periods, 2,000,000 claims (2023-01-01..2025-12-31), ~7.5M lines.
-- Every "random" value comes from oltp.rnd(seed, salt): same data on every run.
--
-- Deliberate, realistic data-quality defects (for the ETL dead-letter and DQ report):
--   * ~0.04% of claims have a service date BEFORE the member's enrollment  → dead-letter
--   * 150 providers were credentialed in 2024 but have earlier claims      → anachronistic claims
--   * ~0.03% of lines carry a procedure code missing from procedure_codes  → orphaned codes
--   * claims with claim_id % 5000 = 123 were overpaid (paid = 112% of allowed)
-- ═══════════════════════════════════════════════════════════════

\timing on

-- ── Shared location list (regional insurer: Midwest / Great Lakes) ──
DROP TABLE IF EXISTS tmp_loc;
CREATE TEMP TABLE tmp_loc (loc_id INT PRIMARY KEY, city VARCHAR(50), state CHAR(2), zip_code CHAR(5));
INSERT INTO tmp_loc VALUES
 (1,'Columbus','OH','43215'),(2,'Cleveland','OH','44114'),(3,'Cincinnati','OH','45202'),(4,'Toledo','OH','43604'),
 (5,'Detroit','MI','48226'),(6,'Grand Rapids','MI','49503'),(7,'Lansing','MI','48933'),(8,'Indianapolis','IN','46204'),
 (9,'Fort Wayne','IN','46802'),(10,'Chicago','IL','60601'),(11,'Springfield','IL','62701'),(12,'Milwaukee','WI','53202'),
 (13,'Madison','WI','53703'),(14,'Louisville','KY','40202'),(15,'Lexington','KY','40507'),(16,'Pittsburgh','PA','15222'),
 (17,'Erie','PA','16501'),(18,'Akron','OH','44308'),(19,'Ann Arbor','MI','48104'),(20,'Evansville','IN','47708');

-- ── 1. plan_types (8) ─────────────────────────────────────────
INSERT INTO oltp.plan_types (plan_code, plan_name, plan_type, metal_tier, annual_deductible,
                             oop_max, coinsurance_pct, monthly_premium, oon_covered, updated_at)
VALUES ('HMO-BRZ', 'HMO Bronze',   'HMO',  'Bronze',   6000, 9100, 0.60, 320.00, FALSE, '2022-01-01'),
       ('HMO-SLV', 'HMO Silver',   'HMO',  'Silver',   4000, 8000, 0.70, 410.00, FALSE, '2022-01-01'),
       ('HMO-GLD', 'HMO Gold',     'HMO',  'Gold',     1500, 6000, 0.80, 520.00, FALSE, '2022-01-01'),
       ('PPO-SLV', 'PPO Silver',   'PPO',  'Silver',   3500, 8500, 0.70, 480.00, TRUE,  '2022-01-01'),
       ('PPO-GLD', 'PPO Gold',     'PPO',  'Gold',     1000, 5500, 0.80, 610.00, TRUE,  '2022-01-01'),
       ('PPO-PLT', 'PPO Platinum', 'PPO',  'Platinum',  250, 3500, 0.90, 780.00, TRUE,  '2022-01-01'),
       ('EPO-SLV', 'EPO Silver',   'EPO',  'Silver',   3000, 8000, 0.70, 430.00, FALSE, '2022-01-01'),
       ('HDHP-BRZ','HDHP Bronze',  'HDHP', 'Bronze',   7000, 8700, 0.60, 280.00, TRUE,  '2022-01-01');

-- ── 2. diagnosis_codes (12,000 = 25 letters × 480) ────────────
INSERT INTO oltp.diagnosis_codes (diagnosis_code, description, block_code, chapter_code, chapter_name, is_billable, updated_at)
SELECT
    ch.letter || lpad((k / 10)::text, 2, '0') || '.' || (k % 10)          AS diagnosis_code,
    ch.chapter_name || ' — condition ' || ch.letter || lpad((k / 10)::text, 2, '0') || '.' || (k % 10),
    ch.letter || lpad((k / 10)::text, 2, '0')                              AS block_code,
    ch.chapter_code,
    ch.chapter_name,
    TRUE,
    TIMESTAMP '2022-01-01'
FROM (VALUES
    ('A','A00-B99','Certain infectious and parasitic diseases'),
    ('B','A00-B99','Certain infectious and parasitic diseases'),
    ('C','C00-D49','Neoplasms'),
    ('D','C00-D49','Neoplasms'),
    ('E','E00-E89','Endocrine, nutritional and metabolic diseases'),
    ('F','F01-F99','Mental, behavioral and neurodevelopmental disorders'),
    ('G','G00-G99','Diseases of the nervous system'),
    ('H','H00-H59','Diseases of the eye and adnexa'),
    ('I','I00-I99','Diseases of the circulatory system'),
    ('J','J00-J99','Diseases of the respiratory system'),
    ('K','K00-K95','Diseases of the digestive system'),
    ('L','L00-L99','Diseases of the skin and subcutaneous tissue'),
    ('M','M00-M99','Diseases of the musculoskeletal system and connective tissue'),
    ('N','N00-N99','Diseases of the genitourinary system'),
    ('O','O00-O9A','Pregnancy, childbirth and the puerperium'),
    ('P','P00-P96','Certain conditions originating in the perinatal period'),
    ('Q','Q00-Q99','Congenital malformations, deformations and chromosomal abnormalities'),
    ('R','R00-R99','Symptoms, signs and abnormal clinical and laboratory findings'),
    ('S','S00-T88','Injury, poisoning and certain other consequences of external causes'),
    ('T','S00-T88','Injury, poisoning and certain other consequences of external causes'),
    ('V','V00-Y99','External causes of morbidity'),
    ('W','V00-Y99','External causes of morbidity'),
    ('X','V00-Y99','External causes of morbidity'),
    ('Y','V00-Y99','External causes of morbidity'),
    ('Z','Z00-Z99','Factors influencing health status and contact with health services')
) AS ch(letter, chapter_code, chapter_name)
CROSS JOIN generate_series(0, 479) AS k
ORDER BY 1;

-- ── 3. procedure_codes (8,500 CPT codes in 6 categories) ──────
INSERT INTO oltp.procedure_codes (procedure_code, description, category, subcategory, updated_at)
SELECT
    lpad((c.start_code + k * c.step)::text, 5, '0'),
    c.category || ' service ' || lpad((c.start_code + k * c.step)::text, 5, '0'),
    c.category,
    CASE c.category
        WHEN 'Evaluation & Management' THEN
            CASE WHEN c.start_code + k * c.step < 99221 THEN 'Office/Outpatient Visit'
                 WHEN c.start_code + k * c.step < 99240 THEN 'Hospital Inpatient Care'
                 WHEN c.start_code + k * c.step < 99281 THEN 'Consultations'
                 WHEN c.start_code + k * c.step < 99300 THEN 'Emergency Department'
                 ELSE 'Other E&M' END
        WHEN 'Anesthesia' THEN
            CASE WHEN c.start_code + k * c.step < 300  THEN 'Head'
                 WHEN c.start_code + k * c.step < 600  THEN 'Neck and Thorax'
                 WHEN c.start_code + k * c.step < 800  THEN 'Spine'
                 WHEN c.start_code + k * c.step < 1200 THEN 'Abdomen and Pelvis'
                 ELSE 'Extremities and Other' END
        WHEN 'Surgery' THEN
            CASE WHEN c.start_code + k * c.step < 20000 THEN 'Integumentary System'
                 WHEN c.start_code + k * c.step < 30000 THEN 'Musculoskeletal System'
                 WHEN c.start_code + k * c.step < 33000 THEN 'Respiratory System'
                 WHEN c.start_code + k * c.step < 38000 THEN 'Cardiovascular System'
                 WHEN c.start_code + k * c.step < 40000 THEN 'Hemic and Lymphatic Systems'
                 WHEN c.start_code + k * c.step < 50000 THEN 'Digestive System'
                 WHEN c.start_code + k * c.step < 54000 THEN 'Urinary System'
                 WHEN c.start_code + k * c.step < 60000 THEN 'Reproductive System'
                 WHEN c.start_code + k * c.step < 61000 THEN 'Endocrine System'
                 WHEN c.start_code + k * c.step < 65000 THEN 'Nervous System'
                 ELSE 'Eye and Ear' END
        WHEN 'Radiology' THEN
            CASE WHEN c.start_code + k * c.step < 76000 THEN 'Diagnostic Imaging'
                 WHEN c.start_code + k * c.step < 77000 THEN 'Ultrasound'
                 WHEN c.start_code + k * c.step < 78000 THEN 'Radiation Oncology'
                 ELSE 'Nuclear Medicine' END
        WHEN 'Pathology & Laboratory' THEN
            CASE WHEN c.start_code + k * c.step < 81000 THEN 'Chemistry Panels'
                 WHEN c.start_code + k * c.step < 82000 THEN 'Urinalysis'
                 WHEN c.start_code + k * c.step < 86000 THEN 'Chemistry'
                 WHEN c.start_code + k * c.step < 87000 THEN 'Immunology'
                 WHEN c.start_code + k * c.step < 88000 THEN 'Microbiology'
                 ELSE 'Anatomic Pathology' END
        ELSE
            CASE WHEN c.start_code + k * c.step < 90750 THEN 'Immunization'
                 WHEN c.start_code + k * c.step < 91000 THEN 'Psychiatry'
                 WHEN c.start_code + k * c.step < 93000 THEN 'Gastroenterology and Ophthalmology'
                 WHEN c.start_code + k * c.step < 94000 THEN 'Cardiovascular'
                 WHEN c.start_code + k * c.step < 97000 THEN 'Pulmonary and Neurology'
                 ELSE 'Physical Medicine and Rehabilitation' END
    END,
    TIMESTAMP '2022-01-01'
FROM (VALUES ('Evaluation & Management', 99202,  250,  1),
             ('Anesthesia',                100,  500,  3),
             ('Surgery',                 10004, 4500, 13),
             ('Radiology',               70010, 1000,  9),
             ('Pathology & Laboratory',  80047, 1250,  7),
             ('Medicine',                90281, 1000,  8)) AS c(category, start_code, n, step)
CROSS JOIN LATERAL generate_series(0, c.n - 1) AS k
ORDER BY 1;

-- Helper lookups for the claim generator: pick a code by (category, position)
DROP TABLE IF EXISTS tmp_proc;
CREATE TEMP TABLE tmp_proc AS
SELECT pc.procedure_code, pc.category,
       ROW_NUMBER() OVER (PARTITION BY pc.category ORDER BY pc.procedure_code)::int AS cat_seq,
       pr.lo, pr.hi                                    -- typical billed charge range per unit
FROM oltp.procedure_codes pc
JOIN (VALUES ('Evaluation & Management', 80, 400), ('Anesthesia', 400, 3000), ('Surgery', 600, 18000),
             ('Radiology', 120, 2500), ('Pathology & Laboratory', 15, 250), ('Medicine', 40, 900))
     AS pr(category, lo, hi) ON pr.category = pc.category;
CREATE INDEX ON tmp_proc (category, cat_seq);

DROP TABLE IF EXISTS tmp_dx;
CREATE TEMP TABLE tmp_dx AS
SELECT diagnosis_code, ROW_NUMBER() OVER (ORDER BY diagnosis_code)::int AS seq FROM oltp.diagnosis_codes;
-- External-cause codes (V–Y) are never a PRIMARY diagnosis
DROP TABLE IF EXISTS tmp_dx_primary;
CREATE TEMP TABLE tmp_dx_primary AS
SELECT diagnosis_code, ROW_NUMBER() OVER (ORDER BY diagnosis_code)::int AS seq
FROM oltp.diagnosis_codes WHERE left(diagnosis_code, 1) NOT IN ('V','W','X','Y');   -- 10,080 codes

-- ── 4. Members (500,000) and member_plan_history (750,000) ────
-- 60% of members have 1 coverage period, 30% have 2, 10% have 3 → 750,000 periods.
-- Each change is a plan change, a move (state/zip), or both.
DROP TABLE IF EXISTS tmp_mv;
CREATE TEMP TABLE tmp_mv AS
SELECT m AS member_id, ver.v, nv.n, e.enroll, ver.plan_id, ver.loc_id, ver.vstart, ver.vend
FROM generate_series(1, 500000) AS m
CROSS JOIN LATERAL (SELECT DATE '2018-01-01' + floor(oltp.rnd(m, 101) * 2737)::int AS enroll) AS e   -- 2018-01-01 .. 2025-06-29
CROSS JOIN LATERAL (SELECT CASE WHEN m % 10 < 6 THEN 1 WHEN m % 10 < 9 THEN 2 ELSE 3 END AS n) AS nv
CROSS JOIN LATERAL (SELECT DATE '2025-12-31' - e.enroll AS span) AS s
CROSS JOIN LATERAL (SELECT
    1 + floor(oltp.rnd(m, 102) * 8)::int  AS p1,
    1 + floor(oltp.rnd(m, 103) * 20)::int AS l1,
    CASE nv.n WHEN 2 THEN e.enroll + floor(s.span * (0.30 + 0.40 * oltp.rnd(m, 104)))::int
              WHEN 3 THEN e.enroll + floor(s.span * (0.15 + 0.20 * oltp.rnd(m, 104)))::int END AS c1,
    CASE WHEN nv.n = 3 THEN e.enroll + floor(s.span * (0.55 + 0.30 * oltp.rnd(m, 105)))::int END AS c2,
    floor(oltp.rnd(m, 106) * 4)::int AS ct2,          -- 0,1 = plan change; 2 = move; 3 = both
    floor(oltp.rnd(m, 107) * 4)::int AS ct3) AS a
CROSS JOIN LATERAL (SELECT                              -- (x + 1..7) % 8 never returns x: a real change
    CASE WHEN a.ct2 IN (0,1,3) THEN 1 + (a.p1 + floor(oltp.rnd(m, 108) * 7)::int) % 8  ELSE a.p1 END AS p2,
    CASE WHEN a.ct2 IN (2,3)   THEN 1 + (a.l1 + floor(oltp.rnd(m, 109) * 19)::int) % 20 ELSE a.l1 END AS l2) AS b
CROSS JOIN LATERAL (SELECT
    CASE WHEN a.ct3 IN (0,1,3) THEN 1 + (b.p2 + floor(oltp.rnd(m, 110) * 7)::int) % 8  ELSE b.p2 END AS p3,
    CASE WHEN a.ct3 IN (2,3)   THEN 1 + (b.l2 + floor(oltp.rnd(m, 111) * 19)::int) % 20 ELSE b.l2 END AS l3) AS c
CROSS JOIN LATERAL (VALUES (1, a.p1, a.l1, e.enroll, a.c1 - 1),
                           (2, b.p2, b.l2, a.c1,     a.c2 - 1),
                           (3, c.p3, c.l3, a.c2,     NULL::date)) AS ver(v, plan_id, loc_id, vstart, vend)
WHERE ver.v <= nv.n;

INSERT INTO oltp.members (member_id, member_number, first_name, last_name, date_of_birth, gender,
                          city, state, zip_code, plan_id, enrollment_date, updated_at)
SELECT
    t.member_id,
    'MI' || lpad(t.member_id::text, 8, '0'),
    (ARRAY['Olivia','Liam','Emma','Noah','Ava','Elijah','Sophia','Lucas','Isabella','Mason',
           'Mia','Ethan','Amelia','Logan','Harper','James','Evelyn','Aiden','Abigail','Jackson',
           'Grace','Henry','Chloe','Owen','Nora'])[1 + floor(oltp.rnd(t.member_id, 112) * 25)::int],
    (ARRAY['Smith','Johnson','Williams','Brown','Jones','Garcia','Miller','Davis','Rodriguez','Martinez',
           'Hernandez','Lopez','Gonzalez','Wilson','Anderson','Thomas','Taylor','Moore','Jackson','Martin',
           'Lee','Perez','Thompson','White','Harris','Clark','Lewis','Walker','Young','Allen'])[1 + floor(oltp.rnd(t.member_id, 113) * 30)::int],
    DATE '1940-01-01' + floor(oltp.rnd(t.member_id, 114) * 29000)::int,
    CASE WHEN oltp.rnd(t.member_id, 115) < 0.505 THEN 'F'
         WHEN oltp.rnd(t.member_id, 115) < 0.995 THEN 'M' ELSE 'U' END,
    l.city, l.state, l.zip_code,
    t.plan_id,                                  -- current = last period
    t.enroll,
    t.vstart::timestamp                         -- last change (= enrollment if never changed)
FROM tmp_mv t
JOIN tmp_loc l ON l.loc_id = t.loc_id
WHERE t.v = t.n
ORDER BY t.member_id;
SELECT setval('oltp.members_member_id_seq', (SELECT MAX(member_id) FROM oltp.members));

INSERT INTO oltp.member_plan_history (member_id, plan_id, city, state, zip_code, effective_start, effective_end)
SELECT t.member_id, t.plan_id, l.city, l.state, l.zip_code, t.vstart, t.vend
FROM tmp_mv t
JOIN tmp_loc l ON l.loc_id = t.loc_id
ORDER BY t.member_id, t.v;

-- ── 5. Providers (15,000) and provider_network_history (22,000) ──
-- Providers 1–300 are facilities; the rest are physicians. Claim volume is skewed
-- towards low provider ids (big hospitals), like real claims data.
-- 7,000 providers (p % 15 < 7) have one change: network status flips; every 10th
-- physician is also reclassified to another specialty.
DROP TABLE IF EXISTS tmp_pv;
CREATE TEMP TABLE tmp_pv AS
SELECT p AS provider_id, ver.v, f.ptype, f.loc_id, f.eff, f.has_change, ver.network_status, ver.specialty, ver.vstart, ver.vend
FROM generate_series(1, 15000) AS p
CROSS JOIN LATERAL (SELECT
    CASE WHEN p > 300 THEN 'Physician' WHEN p % 3 = 0 THEN 'Facility' ELSE 'Hospital' END AS ptype,
    1 + floor(oltp.rnd(p, 201) * 20)::int AS loc_id,
    CASE WHEN p % 100 = 0 THEN DATE '2024-01-01' + floor(oltp.rnd(p, 202) * 365)::int      -- late credentialing
         ELSE DATE '2008-01-01' + floor(oltp.rnd(p, 202) * 5000)::int END AS eff,          -- 2008 .. 2021
    p % 15 < 7 AS has_change) AS f
CROSS JOIN LATERAL (SELECT
    CASE f.ptype WHEN 'Hospital' THEN 'Acute Care Hospital'
                 WHEN 'Facility' THEN CASE WHEN p % 2 = 0 THEN 'Ambulatory Surgery Center' ELSE 'Urgent Care Center' END
                 ELSE (ARRAY['Family Medicine','Internal Medicine','Pediatrics','Cardiology','Orthopedic Surgery',
                             'Dermatology','Psychiatry','Obstetrics & Gynecology','Radiology','Emergency Medicine',
                             'Oncology','Neurology','General Surgery','Gastroenterology'])[1 + floor(oltp.rnd(p, 203) * 14)::int]
    END AS spec1,
    CASE WHEN oltp.rnd(p, 204) < 0.12 THEN 'Out-of-Network' ELSE 'In-Network' END AS net1,
    GREATEST(f.eff + 90, DATE '2022-06-01') AS d0) AS a
CROSS JOIN LATERAL (SELECT
    CASE WHEN f.has_change THEN a.d0 + floor(oltp.rnd(p, 205) * (DATE '2025-11-30' - a.d0))::int END AS c1,
    CASE WHEN a.net1 = 'In-Network' THEN 'Out-of-Network' ELSE 'In-Network' END AS net2,
    CASE WHEN f.ptype = 'Physician' AND p % 10 = 3
         THEN (ARRAY['Family Medicine','Internal Medicine','Pediatrics','Cardiology','Orthopedic Surgery',
                     'Dermatology','Psychiatry','Obstetrics & Gynecology','Radiology','Emergency Medicine',
                     'Oncology','Neurology','General Surgery','Gastroenterology'])[1 + (floor(oltp.rnd(p, 203) * 14)::int + 1 + floor(oltp.rnd(p, 206) * 13)::int) % 14]
         ELSE a.spec1 END AS spec2) AS b
CROSS JOIN LATERAL (VALUES (1, a.net1, a.spec1, f.eff, b.c1 - 1),
                           (2, b.net2, b.spec2, b.c1,  NULL::date)) AS ver(v, network_status, specialty, vstart, vend)
WHERE ver.v = 1 OR f.has_change;

INSERT INTO oltp.providers (provider_id, npi, provider_name, provider_type, specialty, network_status,
                            city, state, zip_code, network_effective_date, updated_at)
SELECT
    t.provider_id,
    '1' || lpad(t.provider_id::text, 9, '0'),
    CASE t.ptype
        WHEN 'Physician' THEN 'Dr. ' ||
             (ARRAY['Sarah','Michael','Priya','David','Laura','James','Aisha','Robert','Mei','Daniel',
                    'Fatima','John','Elena','Kwame','Rachel'])[1 + floor(oltp.rnd(t.provider_id, 207) * 15)::int] || ' ' ||
             (ARRAY['Patel','Nguyen','Kim','Okafor','Schmidt','Rossi','Cohen','Mensah','Silva','Novak',
                    'Murphy','Chen','Ali','Kowalski','Fischer','Reyes'])[1 + floor(oltp.rnd(t.provider_id, 208) * 16)::int]
        WHEN 'Hospital' THEN l.city || ' ' ||
             (ARRAY['General Hospital','Medical Center','Regional Hospital','Memorial Hospital'])[1 + t.provider_id % 4]
        ELSE l.city || ' ' || t.specialty || ' #' || t.provider_id
    END,
    t.ptype, t.specialty, t.network_status,
    l.city, l.state, l.zip_code,
    t.eff,
    t.vstart::timestamp
FROM tmp_pv t
JOIN tmp_loc l ON l.loc_id = t.loc_id
WHERE t.v = CASE WHEN t.has_change THEN 2 ELSE 1 END      -- current = last version
ORDER BY t.provider_id;
SELECT setval('oltp.providers_provider_id_seq', (SELECT MAX(provider_id) FROM oltp.providers));

INSERT INTO oltp.provider_network_history (provider_id, network_status, specialty, effective_start, effective_end)
SELECT provider_id, network_status, specialty, vstart, vend
FROM tmp_pv
ORDER BY provider_id, v;

ANALYZE oltp.members, oltp.member_plan_history, oltp.providers, oltp.provider_network_history;

-- ── 6. Claims (2,000,000 headers) ────────────────────────────
-- Stage claims with the attributes the line generator needs (network status and
-- plan in force on the service date drive denials and payment ratios).
DROP TABLE IF EXISTS tmp_claim;
CREATE TEMP TABLE tmp_claim AS
SELECT
    o                                   AS claim_id,
    m.member_id,
    p.provider_id,
    x.claim_type,
    sd.service_date,
    st.received_date,
    CASE WHEN st.claim_status = 'Pending' THEN NULL
         ELSE (st.received_date + 2 + floor(oltp.rnd(o, 310) * 25)::int)
              + floor(oltp.rnd(o, 311) * 86400)::int * INTERVAL '1 second' END AS processed_date,
    st.claim_status,
    dn.denial_reason,
    dxp.diagnosis_code                  AS primary_diagnosis_code,
    x.in_network,
    CASE WHEN x.in_network OR x.claim_type = 'Emergency' THEN pt.coinsurance_pct
         ELSE GREATEST(pt.coinsurance_pct - 0.20, 0) END AS paid_ratio   -- PPO/HDHP pay less out of network
FROM generate_series(1, 2000000) AS o
CROSS JOIN LATERAL (SELECT 1 + floor(oltp.rnd(o, 301) * 500000)::int                         AS member_id,
                           LEAST(15000, 1 + floor(15000 * power(oltp.rnd(o, 302), 2.5))::int) AS provider_id) AS k
JOIN oltp.members   m ON m.member_id   = k.member_id
JOIN oltp.providers p ON p.provider_id = k.provider_id
CROSS JOIN LATERAL (SELECT CASE
        WHEN o % 2000 = 7 AND m.enrollment_date > DATE '2023-03-01'
            THEN m.enrollment_date - (1 + floor(oltp.rnd(o, 303) * 60)::int)   -- defect: before enrollment
        ELSE GREATEST(m.enrollment_date, DATE '2023-01-01')
             + floor(oltp.rnd(o, 303) * (DATE '2025-12-31' - GREATEST(m.enrollment_date, DATE '2023-01-01') + 1))::int
    END AS service_date) AS sd
LEFT JOIN LATERAL (SELECT h.plan_id FROM oltp.member_plan_history h
                   WHERE h.member_id = m.member_id AND h.effective_start <= sd.service_date
                   ORDER BY h.effective_start DESC LIMIT 1) AS mh ON TRUE
LEFT JOIN LATERAL (SELECT h.network_status, h.specialty FROM oltp.provider_network_history h
                   WHERE h.provider_id = p.provider_id AND h.effective_start <= sd.service_date
                   ORDER BY h.effective_start DESC LIMIT 1) AS ph ON TRUE
JOIN oltp.plan_types pt ON pt.plan_id = COALESCE(mh.plan_id, m.plan_id)
CROSS JOIN LATERAL (SELECT
    COALESCE(ph.network_status, 'Out-of-Network') = 'In-Network' AS in_network,
    COALESCE(ph.specialty, p.specialty)                          AS specialty,
    CASE WHEN p.provider_type = 'Physician' THEN 'Professional'
         WHEN oltp.rnd(o, 304) < 0.25 THEN 'Inpatient'
         WHEN oltp.rnd(o, 304) < 0.75 THEN 'Outpatient'
         ELSE 'Emergency' END                                    AS claim_type) AS x
CROSS JOIN LATERAL (SELECT CASE
    WHEN NOT x.in_network AND NOT pt.oon_covered AND x.claim_type <> 'Emergency'
        THEN 'Out-of-network: no OON benefit'
    WHEN oltp.rnd(o, 305) < (CASE x.claim_type WHEN 'Professional' THEN 0.06 WHEN 'Outpatient' THEN 0.08
                                               WHEN 'Emergency' THEN 0.05 ELSE 0.11 END
                             + CASE WHEN x.specialty IN ('Dermatology','Psychiatry','Orthopedic Surgery') THEN 0.05 ELSE 0 END
                             + CASE WHEN NOT x.in_network THEN 0.04 ELSE 0 END)
        THEN (ARRAY['Not medically necessary','Prior authorization missing','Duplicate claim',
                    'Coding error','Timely filing limit exceeded'])[1 + floor(oltp.rnd(o, 306) * 5)::int]
    END AS denial_reason) AS dn
CROSS JOIN LATERAL (SELECT
    CASE WHEN dn.denial_reason IS NOT NULL THEN 'Denied'
         WHEN sd.service_date >= DATE '2025-11-01' AND oltp.rnd(o, 307) < 0.25 THEN 'Pending'
         WHEN oltp.rnd(o, 308) < 0.04 THEN 'Adjusted'
         ELSE 'Paid' END                                         AS claim_status,
    sd.service_date + 1 + floor(oltp.rnd(o, 309) * 20)::int      AS received_date) AS st
LEFT JOIN tmp_dx_primary dxp
       ON dxp.seq = CASE WHEN oltp.rnd(o, 312) < 0.01 THEN NULL              -- 1% without a diagnosis
                         ELSE 1 + floor(oltp.rnd(o, 313) * 10080)::int END;

INSERT INTO oltp.claims (claim_id, member_id, provider_id, claim_type, service_date, received_date,
                         processed_date, claim_status, denial_reason, primary_diagnosis_code)
SELECT claim_id, member_id, provider_id, claim_type, service_date, received_date,
       processed_date, claim_status, denial_reason, primary_diagnosis_code
FROM tmp_claim
ORDER BY claim_id;
SELECT setval('oltp.claims_claim_id_seq', (SELECT MAX(claim_id) FROM oltp.claims));

-- ── 7. Claim lines (~7.5M; 1–7 lines per claim, mean ≈ 3.77) ─
DROP TABLE IF EXISTS tmp_cat;
CREATE TEMP TABLE tmp_cat AS SELECT category, COUNT(*)::int AS n FROM tmp_proc GROUP BY category;

INSERT INTO oltp.claim_lines (claim_id, line_number, procedure_code, diagnosis_code, service_date,
                              units, billed_amount, allowed_amount, paid_amount, line_status)
SELECT
    c.claim_id,
    l.n,
    CASE WHEN k.s % 3000 = 11 THEN 'T' || lpad((c.claim_id % 10000)::text, 4, '0')   -- defect: code not in CPT reference
         ELSE pr.procedure_code END,
    CASE WHEN l.n = 1 THEN c.primary_diagnosis_code
         WHEN oltp.rnd(k.s, 408) < 0.50 THEN c.primary_diagnosis_code
         WHEN oltp.rnd(k.s, 408) < 0.80 THEN dxa.diagnosis_code
         ELSE NULL END,                                                               -- no diagnosis pointer
    c.service_date,
    u.units,
    b.billed,
    al.allowed,
    CASE WHEN ls.line_status IN ('Paid','Adjusted')
         THEN round(al.allowed * (CASE WHEN c.claim_id % 5000 = 123 THEN 1.12        -- defect: overpayment
                                       ELSE c.paid_ratio END), 2)
         ELSE 0 END,
    ls.line_status
FROM tmp_claim c
CROSS JOIN LATERAL generate_series(1, 1 + floor(oltp.rnd(c.claim_id, 401) * 6.5)::int) AS l(n)
CROSS JOIN LATERAL (SELECT c.claim_id::bigint * 10 + l.n AS s) AS k
CROSS JOIN LATERAL (SELECT oltp.rnd(k.s, 402) AS rc) AS r
CROSS JOIN LATERAL (SELECT CASE c.claim_type
    WHEN 'Professional' THEN CASE WHEN r.rc < 0.45 THEN 'Evaluation & Management' WHEN r.rc < 0.65 THEN 'Medicine'
                                  WHEN r.rc < 0.85 THEN 'Pathology & Laboratory'  ELSE 'Radiology' END
    WHEN 'Outpatient'   THEN CASE WHEN r.rc < 0.30 THEN 'Surgery' WHEN r.rc < 0.55 THEN 'Radiology'
                                  WHEN r.rc < 0.80 THEN 'Pathology & Laboratory' ELSE 'Medicine' END
    WHEN 'Emergency'    THEN CASE WHEN r.rc < 0.35 THEN 'Evaluation & Management' WHEN r.rc < 0.65 THEN 'Radiology'
                                  WHEN r.rc < 0.90 THEN 'Pathology & Laboratory'  ELSE 'Surgery' END
    ELSE                     CASE WHEN r.rc < 0.35 THEN 'Surgery' WHEN r.rc < 0.55 THEN 'Anesthesia'
                                  WHEN r.rc < 0.75 THEN 'Pathology & Laboratory' WHEN r.rc < 0.85 THEN 'Radiology'
                                  ELSE 'Medicine' END
    END AS category) AS cat
JOIN tmp_cat tc ON tc.category = cat.category
JOIN tmp_proc pr ON pr.category = cat.category
                AND pr.cat_seq  = 1 + floor(oltp.rnd(k.s, 403) * tc.n)::int
LEFT JOIN tmp_dx dxa ON dxa.seq = 1 + floor(oltp.rnd(k.s, 409) * 12000)::int
CROSS JOIN LATERAL (SELECT CASE WHEN cat.category IN ('Pathology & Laboratory','Medicine')
                                THEN 1 + floor(oltp.rnd(k.s, 404) * 3)::int ELSE 1 END AS units) AS u
CROSS JOIN LATERAL (SELECT round((u.units * (pr.lo + oltp.rnd(k.s, 405) * (pr.hi - pr.lo)))::numeric, 2) AS billed) AS b
CROSS JOIN LATERAL (SELECT CASE
    WHEN c.claim_status = 'Denied' THEN 'Denied'
    WHEN c.claim_status IN ('Paid','Adjusted') AND oltp.rnd(k.s, 406) < 0.03 THEN 'Denied'   -- single line denied
    ELSE c.claim_status END AS line_status) AS ls
CROSS JOIN LATERAL (SELECT CASE WHEN ls.line_status = 'Denied' THEN 0
    ELSE round((b.billed * CASE WHEN c.in_network THEN 0.45 + 0.20 * oltp.rnd(k.s, 407)
                                ELSE 0.65 + 0.15 * oltp.rnd(k.s, 407) END)::numeric, 2) END AS allowed) AS al
ORDER BY c.claim_id, l.n;

-- Header totals = sum of the lines
UPDATE oltp.claims c
SET total_billed          = s.billed,
    total_allowed         = s.allowed,
    total_paid            = s.paid,
    member_responsibility = GREATEST(s.allowed - s.paid, 0)
FROM (SELECT claim_id, SUM(billed_amount) AS billed, SUM(allowed_amount) AS allowed, SUM(paid_amount) AS paid
      FROM oltp.claim_lines GROUP BY claim_id) AS s
WHERE s.claim_id = c.claim_id;

-- The incremental ETL reads claims by processed_date
CREATE INDEX idx_claims_processed_date ON oltp.claims(processed_date);

VACUUM ANALYZE oltp.claims;
ANALYZE oltp.claim_lines;

-- ── Summary ───────────────────────────────────────────────────
SELECT 'plan_types' AS table_name, COUNT(*) AS row_count FROM oltp.plan_types
UNION ALL SELECT 'diagnosis_codes',          COUNT(*) FROM oltp.diagnosis_codes
UNION ALL SELECT 'procedure_codes',          COUNT(*) FROM oltp.procedure_codes
UNION ALL SELECT 'members',                  COUNT(*) FROM oltp.members
UNION ALL SELECT 'member_plan_history',      COUNT(*) FROM oltp.member_plan_history
UNION ALL SELECT 'providers',                COUNT(*) FROM oltp.providers
UNION ALL SELECT 'provider_network_history', COUNT(*) FROM oltp.provider_network_history
UNION ALL SELECT 'claims',                   COUNT(*) FROM oltp.claims
UNION ALL SELECT 'claim_lines',              COUNT(*) FROM oltp.claim_lines;

SELECT claim_status, COUNT(*) AS claims, ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2) AS pct
FROM oltp.claims GROUP BY claim_status ORDER BY claim_status;

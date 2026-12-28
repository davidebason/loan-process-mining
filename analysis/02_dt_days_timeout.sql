-- analysis/02_dt_days_timeout.sql
--
-- Question: what if automatic cancellation after 14 days?
--
-- Reads: cancellation_gaps, cancellations (built by sql/05)
-- Known: we are going to assume no change in the clients behaviour and see 
--        this change of cut-off changes the result.
--
-- The cost is measured to O_Returned, when the customer answers, and not to
-- O_Accepted, which the bank records after validating. Section 3 shows why.
-- See DATA.md, "The expiry clock stops when the customer returns the offer".

SET TimeZone = 'Europe/Amsterdam';
SET VARIABLE dt = 14;
.mode markdown
.maxrows 100

-- 1. Every case, with its actual and counterfactual duration.
CREATE OR REPLACE TEMP TABLE counterfactual AS
SELECT
    cd.case_id,
    cd.outcome,
    cd.duration_hours,
    CASE WHEN c.offer_expired IS TRUE THEN cd.duration_hours - (30-getvariable('dt'))*24 ELSE cd.duration_hours END AS counterfactual_hours
FROM case_durations cd LEFT JOIN cancellations c ON cd.case_id = c.case_id
;

-- 2. Before and after, over all 31,509 cases.
SELECT
    COUNT(*) AS n_cases,
    MEDIAN(duration_hours) / 24        AS median_days_now,
    MEDIAN(counterfactual_hours) / 24  AS median_days_then,
    AVG(duration_hours) / 24          AS mean_days_now,
    AVG(counterfactual_hours) / 24    AS mean_days_then,
    PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY counterfactual_hours) / 24 AS p90_days_then,
    PERCENTILE_CONT(0.9) WITHIN GROUP (ORDER BY duration_hours) / 24 AS p90_days_now
FROM counterfactual;

-- 3. Does the timer stop when the customer returns the offer?
--    Applications still open 30 days after their last offer was sent. If the
--    timer ignored the return, returned ones would be cancelled like the rest.
.print
.print === 3. applications open at day 30, by whether the offer had come back ===
WITH last_sent AS (
    SELECT case_id, MAX(event_time) AS sent_at
    FROM events
    WHERE starts_with(activity, 'O_Sent')
    GROUP BY case_id
),
returns AS (
    SELECT l.case_id,
           COUNT(*)                                                   AS n_returns,
           COUNT(*) FILTER (WHERE epoch(e.event_time) >= epoch(l.sent_at)
                              AND epoch(e.event_time) - epoch(l.sent_at)
                                  <= 30 * 86400)                      AS n_by_day_30
    FROM last_sent l JOIN events e ON e.case_id = l.case_id
    WHERE e.activity = 'O_Returned'
    GROUP BY l.case_id
),
terminal AS (
    SELECT case_id,
           MIN(event_time)                                            AS resolved_at,
           MAX(CASE WHEN activity = 'A_Cancelled' AND resource = 'User_1'
                    THEN 1 ELSE 0 END)                                AS by_timer
    FROM events
    WHERE activity IN ('A_Pending', 'A_Cancelled', 'A_Denied')
    GROUP BY case_id
)
SELECT
    CASE WHEN r.case_id IS NULL    THEN 'never returned'
         WHEN r.n_by_day_30 > 0    THEN 'returned by day 30'
         ELSE 'returned at another time' END                          AS offer,
    COUNT(*)                                                          AS open_at_day_30,
    COALESCE(SUM(t.by_timer), 0)                                      AS cancelled_by_timer
FROM last_sent l
LEFT JOIN returns  r ON r.case_id = l.case_id
LEFT JOIN terminal t ON t.case_id = l.case_id
WHERE t.case_id IS NULL
   OR epoch(t.resolved_at) - epoch(l.sent_at) > 30 * 86400
GROUP BY 1
ORDER BY 2 DESC
;


-- 4. How long each successful customer left the bank waiting. One row per
--    accepted application, 17,228.
--
--    longest_silence_days  every offer sent restarts the timer, so this is the
--                          longest stretch from any offer sent to the next one
--                          sent, or to the first one returned. The headline.
--    accepted_offer_days   the accepted offer alone, last sent to returned.
--                          The lower figure: it ignores a stretch before a
--                          replacement offer, which a shorter timer would end.
CREATE OR REPLACE TEMP TABLE customer_silence AS
WITH first_return AS (
    SELECT case_id, MIN(event_time) AS returned_at
    FROM events WHERE activity = 'O_Returned'
    GROUP BY case_id
),
clock AS (
    SELECT case_id, event_time,
           LEAD(event_time) OVER (PARTITION BY case_id ORDER BY event_time) AS next_time
    FROM events
    WHERE starts_with(activity, 'O_Sent') OR activity = 'O_Returned'
),
longest AS (
    SELECT c.case_id,
           MAX(epoch(c.next_time) - epoch(c.event_time)) / 86400.0 AS longest_silence_days
    FROM clock c JOIN first_return f ON f.case_id = c.case_id
    WHERE c.event_time < f.returned_at
    GROUP BY c.case_id
),
per_offer AS (
    SELECT offer_id,
           MAX(CASE WHEN starts_with(activity, 'O_Sent') THEN event_time END) AS sent_at,
           MIN(CASE WHEN activity = 'O_Returned'         THEN event_time END) AS returned_at
    FROM events WHERE offer_id IS NOT NULL
    GROUP BY offer_id
)
SELECT
    a.case_id,
    o.offered_amount,
    -- Gross interest: total repayments minus the sum lent. Principal is
    -- returned to the bank, so the economic loss of a foregone loan is the
    -- interest never earned, not the principal never lent. Gross, because
    -- cost of funds, defaults and servicing are not in this data.
    o.monthly_cost * o.number_terms - o.offered_amount                 AS gross_interest,
    l.longest_silence_days,
    (epoch(p.returned_at) - epoch(p.sent_at)) / 86400.0                AS accepted_offer_days
FROM events a
JOIN longest   l ON l.case_id  = a.case_id
JOIN per_offer p ON p.offer_id = a.offer_id
JOIN offers    o ON o.offer_id = a.offer_id
WHERE a.activity = 'O_Accepted'
;


-- 5. The cost at every threshold the memo quotes, by both measures.
.print
.print === 5. cost of a shorter expiry: longest silence after any offer (headline) ===
CREATE OR REPLACE TEMP TABLE thresholds AS SELECT UNNEST([7, 14, 21, 25, 30]) AS dt;

SELECT
    t.dt                                                               AS expiry_days,
    COUNT(*)                                                           AS n_accepted,
    COUNT(*) FILTER (WHERE longest_silence_days > t.dt)                AS conversions_lost,
    ROUND(100.0 * COUNT(*) FILTER (WHERE longest_silence_days > t.dt)
          / COUNT(*), 1)                                               AS pct_conversions,
    ROUND(SUM(offered_amount) FILTER (WHERE longest_silence_days > t.dt) / 1e6, 1) AS principal_lost_m,
    ROUND(100.0 * SUM(offered_amount) FILTER (WHERE longest_silence_days > t.dt)
          / SUM(offered_amount), 1)                                    AS pct_principal,
    ROUND(SUM(gross_interest) FILTER (WHERE longest_silence_days > t.dt) / 1e6, 1) AS interest_lost_m,
    ROUND(100.0 * SUM(gross_interest) FILTER (WHERE longest_silence_days > t.dt)
          / SUM(gross_interest), 1)                                    AS pct_interest
FROM customer_silence CROSS JOIN thresholds t
GROUP BY t.dt
ORDER BY t.dt
;

.print
.print === 5b. the same, following the accepted offer alone (lower figure) ===
SELECT
    t.dt                                                               AS expiry_days,
    COUNT(*) FILTER (WHERE accepted_offer_days > t.dt)                 AS conversions_lost,
    ROUND(100.0 * COUNT(*) FILTER (WHERE accepted_offer_days > t.dt)
          / COUNT(*), 1)                                               AS pct_conversions,
    ROUND(SUM(offered_amount) FILTER (WHERE accepted_offer_days > t.dt) / 1e6, 1) AS principal_lost_m
FROM customer_silence CROSS JOIN thresholds t
GROUP BY t.dt
ORDER BY t.dt
;


-- 6. What each threshold buys: median cycle time, and application-days freed.
.print
.print === 6. what a shorter expiry saves, at every threshold ===
SELECT
    t.dt                                                               AS expiry_days,
    ROUND(MEDIAN(duration_hours) / 24, 1)                              AS median_days_now,
    ROUND(MEDIAN(CASE WHEN c.offer_expired THEN duration_hours - (30 - t.dt) * 24
                      ELSE duration_hours END) / 24, 1)                AS median_days_then,
    SUM(CASE WHEN c.offer_expired THEN 30 - t.dt ELSE 0 END)           AS days_freed
FROM case_durations cd
LEFT JOIN cancellations c ON c.case_id = cd.case_id
CROSS JOIN thresholds t
GROUP BY t.dt
ORDER BY t.dt
;

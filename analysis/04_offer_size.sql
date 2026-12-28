-- analysis/04_offer_size.sql
--
-- Hypothesis: larger loans take longer to consider, so a shorter offer expiry
-- would destroy disproportionately large loans and the cost of that change
-- would be understated by a headcount alone.
--
-- Tested and rejected. See DATA.md, "Offer size does not affect how long a
-- customer takes to answer".
--
-- Reads: events, offers

SET TimeZone = 'Europe/Amsterdam';
.mode markdown

-- one row per successful case: the wait for the customer's answer, from the
-- accepted offer being sent to its return, and the amount. Not the wait to
-- O_Accepted, which also holds the bank's own validation.
CREATE OR REPLACE TEMP TABLE accepted_wait AS
WITH per_offer AS (
    SELECT offer_id,
           MAX(CASE WHEN starts_with(activity, 'O_Sent') THEN event_time END) AS sent_at,
           MIN(CASE WHEN activity = 'O_Returned'         THEN event_time END) AS returned_at
    FROM events WHERE offer_id IS NOT NULL
    GROUP BY offer_id
)
SELECT
    a.case_id,
    o.offered_amount,
    (epoch(p.returned_at) - epoch(p.sent_at)) / 86400.0 AS answer_days,
    (epoch(a.event_time) - epoch(p.returned_at)) / 86400.0 AS validation_days
FROM events a
JOIN per_offer p ON p.offer_id = a.offer_id
JOIN offers    o ON o.offer_id = a.offer_id
WHERE a.activity = 'O_Accepted';


.print === 1. is the accepted offer always the last one sent? ===
-- If it were, MAX(sent time) per case would be a valid shortcut. It is not:
-- 1,094 of 17,228 successes accepted an earlier offer, so the join above must
-- key on offer_id.
WITH per_case AS (
    SELECT
        case_id,
        MAX(CASE WHEN activity = 'O_Accepted' THEN offer_id END)         AS accepted_offer,
        MAX_BY(offer_id, event_time)
            FILTER (WHERE starts_with(activity, 'O_Sent'))               AS last_sent_offer,
        COUNT(*) FILTER (WHERE starts_with(activity, 'O_Sent'))          AS n_sent
    FROM events GROUP BY case_id
)
SELECT
    COUNT(*) FILTER (WHERE accepted_offer IS NOT NULL)                AS cases_with_accept,
    COUNT(*) FILTER (WHERE accepted_offer IS NOT NULL AND n_sent = 1) AS only_one_offer_sent,
    COUNT(*) FILTER (WHERE accepted_offer = last_sent_offer)          AS accepted_is_last_sent,
    COUNT(*) FILTER (WHERE accepted_offer IS NOT NULL
                       AND accepted_offer <> last_sent_offer)         AS accepted_is_not_last
FROM per_case;


.print
.print === 2. the customer's answer, and the bank's validation, by offer size ===
WITH b AS (
    SELECT *, NTILE(5) OVER (ORDER BY offered_amount, case_id) AS quintile
    FROM accepted_wait
)
SELECT
    quintile,
    MIN(offered_amount)        AS min_amount,
    MAX(offered_amount)        AS max_amount,
    COUNT(*)                   AS n,
    ROUND(MEDIAN(answer_days), 2)     AS median_answer_days,
    ROUND(AVG(answer_days), 2)        AS mean_answer_days,
    ROUND(MEDIAN(validation_days), 2) AS median_validation_days
FROM b
GROUP BY quintile
ORDER BY quintile;


.print
.print === 3. correlation between amount and the customer's answer ===
-- r = 0.02: size explains nothing measurable of how long a customer takes.
SELECT
    ROUND(CORR(offered_amount, answer_days), 4)     AS pearson_r,
    ROUND(CORR(LN(offered_amount), answer_days), 4) AS pearson_r_log_amount
FROM accepted_wait
WHERE offered_amount > 0;


-- 4. Does principal lost outrun conversions lost under a shorter expiry? That
--    comparison is analysis/02, section 5, which prints both shares.

"""Build the report figure: what happens after an offer is sent.

One figure, because it has to carry the whole recommendation. It shows the
problem and the reason the obvious fix fails, in the same axes:

  - Cancellations pile against a wall at day 30. That wall is an automated
    expiry, not a customer decision: 7,932 of them land a median of 30.7 days
    after the last offer was sent, with a standard deviation of 0.16 days
    against 16.4 for the human cancellations.
  - Customers who go on to accept are still answering past day 14, which is
    why shortening the expiry to 14 days costs 2,613 conversions (15.2%) to
    save 3.5 days of median cycle time.

Run:  python figures/make_figure.py
Reads data/processed/loans.duckdb, writes figures/offer_response.png.
"""

from __future__ import annotations

import logging
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
from matplotlib.ticker import FuncFormatter  # noqa: E402

from procmine import db  # noqa: E402

logger = logging.getLogger(__name__)

REPO = Path(__file__).resolve().parents[1]
DB_PATH = REPO / "data" / "processed" / "loans.duckdb"
OUT_PATH = REPO / "figures" / "offer_response.png"

# Accepted: the longest the customer left an offer unanswered, as measured in
# analysis/02 section 4, because the timer stops at the return and restarts at
# each new offer. Cancelled: days from the last offer sent to the cancellation.
QUERY = """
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
last_offer AS (
    SELECT case_id, MAX(event_time) AS sent_at
    FROM events
    WHERE starts_with(activity, 'O_Sent')
    GROUP BY case_id
)
SELECT 'A_Pending' AS outcome,
       MAX(epoch(c.next_time) - epoch(c.event_time)) / 86400.0 AS days
FROM clock c
JOIN first_return f ON f.case_id = c.case_id
JOIN events a ON a.case_id = c.case_id AND a.activity = 'A_Pending'
WHERE c.event_time < f.returned_at
GROUP BY c.case_id
UNION ALL
SELECT 'A_Cancelled',
       (epoch(e.event_time) - epoch(o.sent_at)) / 86400.0
FROM events e
JOIN last_offer o ON o.case_id = e.case_id
WHERE e.activity = 'A_Cancelled' AND e.event_time >= o.sent_at
"""

EXPIRY_DAYS = 30
PROPOSED_CUT = 14
XMAX = 45

INK = "#1a1a1a"
MUTED = "#666666"
GRID = "#d8d8d8"
ACCEPTED = "#2166ac"  # blue
CANCELLED = "#b2182b"  # red


def fetch(con) -> tuple[dict[str, list[float]], dict[str, int]]:
    """Return ({outcome: [days]}, {outcome: n_excluded}) for the two outcomes shown."""
    rows = con.execute(QUERY).fetchall()
    series: dict[str, list[float]] = {"A_Pending": [], "A_Cancelled": []}
    excluded: dict[str, int] = {"A_Pending": 0, "A_Cancelled": 0}
    for outcome, days in rows:
        if outcome not in series:
            continue
        if 0 <= days <= XMAX:
            series[outcome].append(days)
        else:
            excluded[outcome] += 1
    return series, excluded


def build(series: dict[str, list[float]], excluded: dict[str, int]) -> plt.Figure:
    """Draw the figure. Returns it rather than saving, so a caller can test it."""
    fig, ax = plt.subplots(figsize=(10, 5.4), dpi=200)
    bins = range(0, XMAX + 1)

    ax.hist(
        series["A_Pending"],
        bins=bins,
        color=ACCEPTED,
        alpha=0.85,
        label=f"Accepted  (n={len(series['A_Pending']):,})",
    )
    ax.hist(
        series["A_Cancelled"],
        bins=bins,
        color=CANCELLED,
        alpha=0.85,
        label=f"Cancelled  (n={len(series['A_Cancelled']):,})",
    )

    top = ax.get_ylim()[1]

    ax.axvline(EXPIRY_DAYS, color=INK, lw=1.1, ls="--", zorder=5)
    ax.annotate(
        "7,932 cancellations at a median of\n"
        "30.7 days, standard deviation 0.16:\n"
        "an automated expiry, not a decision.",
        xy=(EXPIRY_DAYS - 0.4, top * 0.96),
        xytext=(EXPIRY_DAYS - 2.5, top * 0.70),
        color=INK,
        fontsize=9.5,
        ha="right",
        va="center",
        arrowprops={"arrowstyle": "->", "color": INK, "lw": 1, "connectionstyle": "arc3,rad=0.28"},
    )

    ax.axvspan(PROPOSED_CUT, XMAX, color="#000000", alpha=0.045, zorder=0)
    ax.axvline(PROPOSED_CUT, color=INK, lw=1.1, ls=":", zorder=5)
    ax.annotate(
        "Cutting the expiry to 14 days loses\n"
        "the blue bars in the shaded area:\n"
        "2,613 conversions, to save 3.5 days\n"
        "of median cycle time.",
        xy=(PROPOSED_CUT + 0.6, top * 0.40),
        color=INK,
        fontsize=9.5,
        ha="left",
        va="center",
    )

    ax.set_xlabel(
        "Days an offer waited: for the customer's answer (accepted), or until the cancellation"
    )
    ax.set_ylabel("Applications")
    ax.set_xlim(0, XMAX)
    ax.set_title(
        "Cancellations are a timer expiring, not customers saying no",
        fontsize=13.5,
        fontweight="bold",
        color=INK,
        loc="left",
        pad=14,
    )
    ax.yaxis.set_major_formatter(FuncFormatter(lambda v, _: f"{v:,.0f}"))
    ax.legend(frameon=False, loc="upper left", fontsize=10)
    ax.grid(axis="y", color=GRID, lw=0.7)
    ax.set_axisbelow(True)
    for side in ("top", "right"):
        ax.spines[side].set_visible(False)
    for side in ("left", "bottom"):
        ax.spines[side].set_color(GRID)

    fig.text(
        0.125,
        -0.02,
        "BPI Challenge 2017. Accepted: the longest wait for an answer after any offer; "
        "cancelled: from the last offer.\n"
        f"{excluded['A_Pending']} accepted and {excluded['A_Cancelled']} cancelled "
        "applications waited over 45 days. "
        "Source: sql/05_cancellation_gaps.sql, analysis/01, analysis/02.",
        fontsize=8,
        color=MUTED,
        ha="left",
    )
    fig.tight_layout()
    return fig


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    con = db.connect(str(DB_PATH))
    try:
        series, excluded = fetch(con)
    finally:
        con.close()
    fig = build(series, excluded)
    OUT_PATH.parent.mkdir(exist_ok=True)
    fig.savefig(OUT_PATH, bbox_inches="tight", facecolor="white")
    logger.info(
        "wrote %s  (accepted %d, cancelled %d; excluded %d / %d)",
        OUT_PATH,
        len(series["A_Pending"]),
        len(series["A_Cancelled"]),
        excluded["A_Pending"],
        excluded["A_Cancelled"],
    )


if __name__ == "__main__":
    main()

/**
 * MIND §14 — Ads auction scaffold (independent of organic rank).
 *
 * Handbook: auction/price optimization is a separate audited subsystem —
 * never tune organic Feed rank to maximize platform commission.
 *
 * Default OFF (`MIND_ADS_AUCTION_ENABLED`). When on, `serveVideoAd` reorders
 * eligible prepaid campaigns with a transparent score + second-price clear
 * for audit logging. Wallet debit stays flat ADS_COST_PER_IMPRESSION_CENTS
 * until real price optimization ships.
 */
export const ADS_COST_PER_IMPRESSION_CENTS = 10;

export function mindAdsAuctionEnabled(): boolean {
  const v = process.env.MIND_ADS_AUCTION_ENABLED;
  if (v == null || v === '') return false;
  return v === '1' || v.toLowerCase() === 'true' || v === 'yes';
}

export type AdAuctionCandidate = {
  campaignId: string;
  creativeId: string;
  advertiserUserId: string;
  /** 0 = country match / global, higher = worse geo fit (from serve SQL). */
  countryRank: number;
  budgetCents: number;
  dailyBudgetCents: number;
  impressionCount: number;
  clickCount: number;
  dayServes?: number;
};

export type AdAuctionScore = {
  campaignId: string;
  creativeId: string;
  /** Expected value score used for ranking (not charged amount). */
  score: number;
  /** Bid proxy in cents (remaining budget pressure + floor). */
  bidCents: number;
  predictedCtr: number;
  countryBoost: number;
  exploreBoost: number;
};

export type AdAuctionResult = {
  version: string;
  winner: AdAuctionScore | null;
  /** Second-price clear (audit) — max(floor, second bid). Not charged yet. */
  clearCents: number;
  floorCents: number;
  ranked: AdAuctionScore[];
  candidateCount: number;
};

export const ADS_AUCTION_VERSION = 'ads.auction.v0-scaffold';

/** Bayesian CTR prior — cold campaigns get a mild explore rate. */
const CTR_PRIOR_CLICKS = 1;
const CTR_PRIOR_IMPRESSIONS = 100;
const EXPLORE_BOOST_MAX = 0.08;

/**
 * Score eligible ad slots. Higher score wins.
 * Does not mutate organic recommendation ranking.
 */
export function scoreAdCandidates(
  candidates: AdAuctionCandidate[]
): AdAuctionScore[] {
  const scored: AdAuctionScore[] = [];
  for (const c of candidates) {
    const impressions = Math.max(0, Number(c.impressionCount) || 0);
    const clicks = Math.max(0, Number(c.clickCount) || 0);
    const predictedCtr =
      (clicks + CTR_PRIOR_CLICKS) / (impressions + CTR_PRIOR_IMPRESSIONS);

    // Bid proxy: floor + mild remaining-budget pressure (capped).
    // Prevents uncapped/high budgets from drowning CTR + geo fit.
    let remaining = 0;
    if (c.budgetCents > 0) {
      remaining = Math.max(
        0,
        c.budgetCents - impressions * ADS_COST_PER_IMPRESSION_CENTS
      );
    } else if (c.dailyBudgetCents > 0) {
      remaining = c.dailyBudgetCents;
    } else {
      remaining = ADS_COST_PER_IMPRESSION_CENTS * 20;
    }
    const pressure = Math.min(40, Math.floor(remaining / 50));
    const bidCents = ADS_COST_PER_IMPRESSION_CENTS + pressure;

    // Country: exact/global (rank 0/1) boost; miss (2) soft-penalize.
    const countryBoost =
      c.countryRank <= 0 ? 1.15 : c.countryRank === 1 ? 1.05 : 0.75;

    // Explore: slightly lift low-impression creatives so they get a fair trial.
    const exploreBoost =
      impressions < 20
        ? EXPLORE_BOOST_MAX * (1 - impressions / 20)
        : 0;

    const score =
      (bidCents / ADS_COST_PER_IMPRESSION_CENTS) *
      predictedCtr *
      countryBoost *
      (1 + exploreBoost);

    scored.push({
      campaignId: c.campaignId,
      creativeId: c.creativeId,
      score,
      bidCents,
      predictedCtr,
      countryBoost,
      exploreBoost,
    });
  }
  scored.sort((a, b) => b.score - a.score);
  return scored;
}

/**
 * Second-price style clear for audit. Wallet still charges flat floor until
 * price optimization is product-approved.
 */
export function runAdAuction(
  candidates: AdAuctionCandidate[]
): AdAuctionResult {
  const ranked = scoreAdCandidates(candidates);
  const floorCents = ADS_COST_PER_IMPRESSION_CENTS;
  if (!ranked.length) {
    return {
      version: ADS_AUCTION_VERSION,
      winner: null,
      clearCents: floorCents,
      floorCents,
      ranked: [],
      candidateCount: 0,
    };
  }
  const winner = ranked[0]!;
  const second = ranked[1];
  const clearCents = Math.max(
    floorCents,
    second ? Math.min(second.bidCents, winner.bidCents) : floorCents
  );
  return {
    version: ADS_AUCTION_VERSION,
    winner,
    clearCents,
    floorCents,
    ranked: ranked.slice(0, 8),
    candidateCount: candidates.length,
  };
}

export function getAdsAuctionStatus(): {
  enabled: boolean;
  version: string;
  floorCents: number;
  note: string;
} {
  return {
    enabled: mindAdsAuctionEnabled(),
    version: ADS_AUCTION_VERSION,
    floorCents: ADS_COST_PER_IMPRESSION_CENTS,
    note: mindAdsAuctionEnabled()
      ? 'Auction reorders eligible ads in serveVideoAd; wallet debit stays flat €0.10/impression; organic rank untouched.'
      : 'Scaffold loaded; set MIND_ADS_AUCTION_ENABLED=1 to reorder serve candidates. Default uses legacy SQL order.',
  };
}

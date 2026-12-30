"""
Independent Causal Bid/Ask Backtest & Statistical Audit Engine (Python).
Copyright (c) 2026 Nguyen Nam Tung Khanh — MIT License.

Pure offline quantitative validation toolkit featuring:
  1. Realistic Bid/Ask execution (BUY @ Ask -> Bid; SELL @ Bid -> Ask).
  2. Conservative SL_FIRST intrabar tie-breaking & gap-through-SL pricing.
  3. 1x / 1.5x / 2.0x spread + slippage + commission cost stress testing.
  4. Lo (2002) Autocorrelation-Adjusted Sharpe Ratio (Bartlett kernel).
  5. Top-5 outlier trade removal & +1 bar execution-delay robustness audit.

Run `python tick_audit_engine.py` for a self-contained synthetic audit demo.
"""
from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Callable

import numpy as np


@dataclass(frozen=True)
class ExecutionConfig:
    initial_equity: float = 10_000.0
    risk_per_trade_pct: float = 0.50
    commission_per_unit: float = 0.07    # e.g. $7 round-trip per 100 oz / 1 std lot
    slippage_price: float = 0.15         # adverse slippage in price units
    cost_multiplier: float = 1.0         # 1.0x observed, 1.5x / 2.0x stress
    entry_delay_bars: int = 0            # 0 = next-bar open, +1 = delayed execution stress


@dataclass
class TradeRecord:
    entry_bar: int
    exit_bar: int
    direction: int        # +1 BUY, -1 SELL
    entry_price: float
    exit_price: float
    sl_price: float
    tp_price: float
    units: float
    net_pnl: float
    exit_reason: str


def lo_sharpe_bartlett(daily_returns: np.ndarray, annualization: float = 252.0) -> dict[str, float]:
    """
    Compute IID Sharpe and Lo (2002) autocorrelation-adjusted annualized Sharpe
    using Newey-West / Bartlett kernel weights.
    """
    r = np.asarray(daily_returns, dtype=np.float64)
    n = len(r)
    if n < 10 or np.std(r, ddof=1) < 1e-12:
        return {"sr_iid_ann": 0.0, "sr_lo_ann": 0.0, "eta_q": 1.0, "q_lags": 0}

    mean_r = float(np.mean(r))
    std_r = float(np.std(r, ddof=1))
    sr_non_ann = mean_r / std_r
    sr_iid_ann = sr_non_ann * math.sqrt(annualization)

    # Andrews / Newey-West rule-of-thumb lag length
    q = max(1, int(round(4.0 * ((n / 100.0) ** (2.0 / 9.0)))))
    q = min(q, n - 2)

    centered = r - mean_r
    denom = float(np.dot(centered, centered))
    autocorrs = [float(np.dot(centered[k:], centered[:-k]) / denom) for k in range(1, q + 1)]

    # Bartlett variance inflation factor
    variance_mult = 1.0 + 2.0 * sum((1.0 - k / (q + 1.0)) * rho for k, rho in enumerate(autocorrs, start=1))
    variance_mult = max(variance_mult, 1e-6)
    eta_q = 1.0 / math.sqrt(variance_mult)
    sr_lo_ann = sr_iid_ann * eta_q

    return {
        "sr_iid_ann": round(sr_iid_ann, 4),
        "sr_lo_ann": round(sr_lo_ann, 4),
        "eta_q": round(eta_q, 4),
        "q_lags": q,
    }


def run_causal_backtest(
    bid_open: np.ndarray,
    bid_high: np.ndarray,
    bid_low: np.ndarray,
    bid_close: np.ndarray,
    spread: np.ndarray,
    signal_fn: Callable[[int], tuple[int, float, float]],
    cfg: ExecutionConfig,
) -> dict[str, object]:
    """
    Strictly causal bar-by-bar execution simulator:
      - `signal_fn(i)` sees ONLY data up to closed bar `i` and returns
        `(direction, sl_dist, tp_dist)` where direction in {-1, 0, +1}.
      - Orders execute at bar `i + 1 + entry_delay_bars` open (Ask for BUY, Bid for SELL).
      - Intrabar SL/TP tie-breaking ALWAYS enforces SL_FIRST.
      - Gaps beyond SL fill at the actual adverse gapped open price.
    """
    n = len(bid_close)
    equity = cfg.initial_equity
    peak_eq = equity
    max_dd_pct = 0.0
    trades: list[TradeRecord] = []
    eq_curve = np.full(n, equity, dtype=np.float64)

    open_pos: dict[str, float | int] | None = None
    pending_sig: tuple[int, int, float, float] | None = None  # (exec_bar, dir, sl_dist, tp_dist)

    eff_slip = cfg.slippage_price * cfg.cost_multiplier
    eff_comm = cfg.commission_per_unit * cfg.cost_multiplier

    for i in range(n):
        sp = float(spread[i]) * cfg.cost_multiplier
        bo, bh, bl, bc = float(bid_open[i]), float(bid_high[i]), float(bid_low[i]), float(bid_close[i])
        ao, ah, al = bo + sp, bh + sp, bl + sp

        # 1. Execute scheduled causal entry at current bar open
        if open_pos is None and pending_sig is not None and i >= pending_sig[0]:
            _, direction, sl_dist, tp_dist = pending_sig
            pending_sig = None
            if sl_dist > 0.0 and tp_dist > 0.0:
                entry_px = (ao + eff_slip) if direction > 0 else (bo - eff_slip)
                sl_px = (entry_px - sl_dist) if direction > 0 else (entry_px + sl_dist)
                tp_px = (entry_px + tp_dist) if direction > 0 else (entry_px - tp_dist)
                risk_money = equity * (cfg.risk_per_trade_pct / 100.0)
                units = risk_money / sl_dist
                if units > 0.0:
                    open_pos = {
                        "entry_bar": i,
                        "dir": direction,
                        "entry": entry_px,
                        "sl": sl_px,
                        "tp": tp_px,
                        "units": units,
                    }

        # 2. Check intrabar exit on active position (Gap-Through-SL + SL_FIRST)
        if open_pos is not None:
            d = int(open_pos["dir"])
            ep = float(open_pos["entry"])
            sl_px = float(open_pos["sl"])
            tp_px = float(open_pos["tp"])
            units = float(open_pos["units"])
            exit_px: float | None = None
            reason = ""

            if d > 0:  # BUY exits on Bid
                if bo <= sl_px:
                    exit_px, reason = bo - eff_slip, "GAP_SL"
                elif bl <= sl_px:
                    exit_px, reason = sl_px - eff_slip, "SL"
                elif bh >= tp_px:
                    exit_px, reason = tp_px, "TP"
            else:  # SELL exits on Ask
                if ao >= sl_px:
                    exit_px, reason = ao + eff_slip, "GAP_SL"
                elif ah >= sl_px:
                    exit_px, reason = sl_px + eff_slip, "SL"
                elif al <= tp_px:
                    exit_px, reason = tp_px, "TP"

            if exit_px is not None:
                raw_pnl = ((exit_px - ep) if d > 0 else (ep - exit_px)) * units
                net_pnl = raw_pnl - eff_comm * units
                equity += net_pnl
                trades.append(TradeRecord(
                    entry_bar=int(open_pos["entry_bar"]),
                    exit_bar=i,
                    direction=d,
                    entry_price=ep,
                    exit_price=exit_px,
                    sl_price=sl_px,
                    tp_price=tp_px,
                    units=units,
                    net_pnl=net_pnl,
                    exit_reason=reason,
                ))
                open_pos = None

        # 3. Mark-to-market equity & drawdown
        if open_pos is not None:
            d = int(open_pos["dir"])
            mtm = ((bc - float(open_pos["entry"])) if d > 0 else (float(open_pos["entry"]) - (bc + sp))) * float(open_pos["units"])
            cur_eq = equity + mtm
        else:
            cur_eq = equity
        eq_curve[i] = cur_eq
        if cur_eq > peak_eq:
            peak_eq = cur_eq
        if peak_eq > 0.0:
            max_dd_pct = max(max_dd_pct, (peak_eq - cur_eq) / peak_eq * 100.0)

        # 4. Evaluate strictly causal signal after bar `i` closes for next bar open
        if open_pos is None and pending_sig is None and (i + 1 + cfg.entry_delay_bars) < n:
            direction, sl_dist, tp_dist = signal_fn(i)
            if direction != 0:
                pending_sig = (i + 1 + cfg.entry_delay_bars, direction, sl_dist, tp_dist)

    pnls = np.array([t.net_pnl for t in trades], dtype=np.float64)
    gross_win = float(pnls[pnls > 0].sum()) if len(pnls) else 0.0
    gross_loss = float(abs(pnls[pnls < 0].sum())) if len(pnls) else 0.0
    pf = (gross_win / gross_loss) if gross_loss > 0 else (99.9 if gross_win > 0 else 0.0)
    wr = float((pnls > 0).mean() * 100.0) if len(pnls) else 0.0

    # Ex-Top-5 outlier robustness test
    if len(pnls) > 5:
        ex_top5 = float(np.sort(pnls)[:-5].sum())
    else:
        ex_top5 = float(pnls.sum()) if len(pnls) else 0.0

    # Aggregate equity curve into 6-bar (~daily on H4) return grid for Lo-Sharpe
    step = 6
    sampled = eq_curve[::step]
    rets = np.diff(sampled) / np.maximum(sampled[:-1], 1e-9)
    lo_stats = lo_sharpe_bartlett(rets, annualization=252.0)

    return {
        "n_trades": len(trades),
        "net_pnl": round(float(pnls.sum()) if len(pnls) else 0.0, 2),
        "win_rate_pct": round(wr, 1),
        "profit_factor": round(pf, 3),
        "max_dd_pct": round(max_dd_pct, 2),
        "ex_top5_net": round(ex_top5, 2),
        "lo_sharpe": lo_stats,
    }


def _run_self_demo() -> None:
    """Self-contained synthetic demo demonstrating 1x vs 2x cost & +1 bar delay audit."""
    rng = np.random.default_rng(42)
    n = 3000
    # Mean-reverting Ornstein-Uhlenbeck + volatility-clustered synthetic price series
    price = np.empty(n, dtype=np.float64)
    price[0] = 2500.0
    for i in range(1, n):
        shock = rng.normal(0.0, 6.0)
        price[i] = price[i - 1] + 0.03 * (2500.0 - price[i - 1]) + shock

    bid_open = np.roll(price, 1)
    bid_open[0] = price[0]
    bid_close = price.copy()
    wick_up = np.abs(rng.normal(0.0, 3.5, size=n))
    wick_dn = np.abs(rng.normal(0.0, 3.5, size=n))
    bid_high = np.maximum(bid_open, bid_close) + wick_up
    bid_low = np.minimum(bid_open, bid_close) - wick_dn
    spread = np.full(n, 0.25, dtype=np.float64)

    # Precompute causal ATR(14)
    tr = np.maximum(bid_high - bid_low, np.maximum(np.abs(bid_high - bid_open), np.abs(bid_low - bid_open)))
    atr = np.convolve(tr, np.ones(14) / 14.0, mode="full")[:n]

    def sweep_signal(i: int) -> tuple[int, float, float]:
        if i < 25 or atr[i] <= 0.0:
            return 0, 0.0, 0.0
        prior_hi = float(np.max(bid_high[i - 20 : i]))
        prior_lo = float(np.min(bid_low[i - 20 : i]))
        if bid_low[i] < prior_lo and bid_close[i] > prior_lo and bid_close[i] > bid_open[i]:
            return +1, 1.5 * float(atr[i]), 2.25 * float(atr[i])
        if bid_high[i] > prior_hi and bid_close[i] < prior_hi and bid_close[i] < bid_open[i]:
            return -1, 1.5 * float(atr[i]), 2.25 * float(atr[i])
        return 0, 0.0, 0.0

    print("=== CAUSAL BID/ASK BACKTEST & STRESS AUDIT DEMO ===")
    for label, cm, delay in [
        ("1.0x Observed Cost", 1.0, 0),
        ("1.5x Cost Stress  ", 1.5, 0),
        ("2.0x Cost Stress  ", 2.0, 0),
        ("+1 Bar Delay      ", 1.0, 1),
    ]:
        res = run_causal_backtest(
            bid_open, bid_high, bid_low, bid_close, spread,
            sweep_signal,
            ExecutionConfig(cost_multiplier=cm, entry_delay_bars=delay),
        )
        print(
            f"{label} | N={res['n_trades']:3d} | WR={res['win_rate_pct']:5.1f}% | "
            f"PF={res['profit_factor']:5.3f} | Net={res['net_pnl']:+8.2f} | "
            f"MDD={res['max_dd_pct']:5.2f}% | ExTop5={res['ex_top5_net']:+8.2f} | "
            f"LoSR={res['lo_sharpe']['sr_lo_ann']:+.3f}"
        )


if __name__ == "__main__":
    _run_self_demo()

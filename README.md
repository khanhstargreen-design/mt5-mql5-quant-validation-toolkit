# Algorithmic Trading & Quantitative Validation Toolkit (MQL5 + Python)

[![MQL5](https://img.shields.io/badge/MetaTrader%205-MQL5%20Strict-blue.svg)](#mql5-production-modules)
[![Python](https://img.shields.io/badge/Python-3.10%2B-3776AB.svg)](#python-tick--statistical-audit-engine)
[![Validation](https://img.shields.io/badge/Audit-Zero%20Repaint%20%7C%20Zero%20Look--Ahead-059669.svg)](#anti-overfitting--execution-integrity-standards)
[![License: MIT](https://img.shields.io/badge/License-MIT-slate.svg)](LICENSE)

Production-grade **MetaTrader 5 (MQL5)** execution templates and an independent **Python tick-level backtest & statistical auditing engine** designed for **Gold (`XAUUSD`), Forex, and Crypto (`BTCUSD`)** algorithmic trading systems.

Built to eliminate the three most common failure modes in retail trading bots: **indicator repainting**, **look-ahead bias**, and **optimistic OHLC backtest assumptions**.

---

## Repository Structure

```text
.
├── mql5/
│   ├── Indicators/
│   │   └── NonRepaint_SwingStructure_Liquidity.mq5   # Strictly causal swing & liquidity sweep detector
│   └── Experts/
│       └── QuantTemplate_PriceAction_RiskGuard_EA.mq5 # Multi-broker EA with Hard SL, Daily DD & Kill-Switch
├── python/
│   ├── tick_audit_engine.py                          # Bid/Ask execution simulator + Lo (2002) Sharpe + 2x cost stress
│   └── requirements.txt
├── LICENSE
└── README.md
```

---

## System Architecture

```mermaid
flowchart LR
    A["Confirmed Market Data\n(Bid/Ask Ticks & Closed Bars)"] --> B["Causal Signal Layer\n(Non-Repainting MQL5 / Python)"]
    B --> C["Risk & Exposure Guard\n(Risk % Sizing, Daily Loss Cap,\nMax Equity DD Kill-Switch)"]
    C --> D["Broker-Agnostic Execution\n(Vantage / IC Markets / Exness\nStandard & Cent Auto-Adapt)"]
    D --> E["Independent Python Audit\n(1x/2x Slippage Stress,\nLo-Sharpe, Blind OOS)"]
```

---

## MQL5 Production Modules

### 1. `NonRepaint_SwingStructure_Liquidity.mq5`
A strictly non-repainting Market Structure & Liquidity Sweep indicator compiled cleanly under `#property strict` (**0 errors, 0 warnings**):
- **Confirmed Pivot Logic:** A swing high/low at bar `k` is only confirmed and plotted after `R` right-hand bars have fully closed (`shift >= R + 1`). Historical markers never shift or disappear.
- **Liquidity Sweep Detection:** Flags stop-runs above prior confirmed swing highs (bearish sweep) or below prior confirmed swing lows (bullish sweep) only on closed-bar confirmation.

### 2. `QuantTemplate_PriceAction_RiskGuard_EA.mq5`
A clean, extensible Expert Advisor skeleton ready for **Vantage, IC Markets, Exness, LiteFinance** (both **Standard USD** and **Cent USC** accounts):
- **Zero-Repaint Signal Evaluation:** Processes entries strictly once per newly closed bar (`iTime(_Symbol, _Period, 0)` new-bar latch, reading `shift >= 1`).
- **Dynamic Risk-Based Position Sizing:** Automatically computes lot size from `SYMBOL_TRADE_TICK_VALUE`, `SYMBOL_TRADE_TICK_SIZE`, `SYMBOL_VOLUME_STEP`, and `AccountEquity` so risk per trade remains exact across FX, Gold, Crypto, Standard, and Cent accounts.
- **Institutional Risk Guards:**
  - Server-side **Hard Stop Loss & Take Profit** on every order.
  - Optional **ATR Trailing Stop** with `SYMBOL_TRADE_STOPS_LEVEL` validation.
  - **Daily Realized + Floating Loss Cap (`%`)** with automatic UTC midnight reset.
  - **Max Equity Drawdown Kill-Switch (`%`)** — flattens positions and halts new entries.
  - **Spread & Rollover Window Guard (`21:00–22:15 UTC`)**.

---

## Python Tick & Statistical Audit Engine

Run the standalone offline verification demo:

```bash
pip install -r python/requirements.txt
python python/tick_audit_engine.py
```

### Key Audit Capabilities in `python/tick_audit_engine.py`
1. **Realistic Bid/Ask Execution:**
   - `BUY` enters on `Ask` and exits on `Bid`; `SELL` enters on `Bid` and exits on `Ask`.
   - Variable spread + broker commission + configurable **1x / 1.5x / 2.0x slippage stress**.
   - **Conservative Intrabar Tie-Breaker (`SL_FIRST`):** If both SL and TP fall inside the same bar range, SL is assumed hit first.
   - **Gap-Through-SL Pricing:** Overnight/weekend gaps past stop-loss fill at the actual gapped open price, never at the idealized SL price.
2. **Statistical & Anti-Overfitting Diagnostics:**
   - **Lo (2002) Autocorrelation-Adjusted Sharpe Ratio** with Bartlett kernel (`q` lags) to penalize serial correlation in strategy returns.
   - **Top-N Outlier Removal Test:** Verifies whether strategy expectancy collapses if the top 5 luckiest trades are removed.
   - **Execution Delay Stress (`+1` bar)** & **Cost Multiplier Stress (`1.5x` / `2.0x`)**.

---

## Anti-Overfitting & Execution Integrity Standards

Every production strategy I deliver follows a strict 5-gate verification protocol before any live or demo capital is deployed:

| Gate | Requirement | Purpose |
| :--- | :--- | :--- |
| **1. Causality Audit** | `shift >= 1` closed-bar signals only; zero future peeks | Eliminates repainting & look-ahead bias |
| **2. Cost Stress (`2x`)** | Profit Factor remains `> 1.20` at double spread & slippage | Ensures real-world broker survivability |
| **3. Execution Delay** | Profitable under `+1` bar entry latency | Prevents fragile tick-timing artifacts |
| **4. Parameter Stability** | Positive across `±15%` neighborhood perturbations | Rejects sharp curve-fitted peaks |
| **5. Blind Holdout OOS** | Evaluated once on untouched chronological future data | Measures true out-of-sample expectancy |

---

## Selected Public Benchmark Summary (Proprietary Weights Redacted)

- **Gold (`XAUUSD`) Non-Martingale Mean-Reversion EA:** Validated across **5 consecutive profitable calendar years** (`2022–2025` Dev + `2026` Blind Holdout OOS), `PF 1.53` (Dev) / `1.37` (Blind OOS), `PF 1.42 / 1.35` under `2x` execution costs, `MaxDD 6.66%` (Dev) / `4.59%` (OOS).
- **Multi-Asset Quantitative Portfolio (`Gold + Crypto + FX`):** Risk-parity allocation achieving Lo-Sharpe `> 2.1`, `MaxDD < 3%`, White's Reality Check `p = 0.005`, Hansen SPA `p = 0.0005`.

---

## Contact & Custom Development

Available for custom **MQL5 / MT5 Expert Advisors**, **non-repainting Indicators**, **TradingView-to-MT5 conversions**, **Python AI/Quant bridges**, and **independent backtest auditing**.

- **Author:** Nguyen Nam Tung Khanh
- **Email:** `khanhstargreen@gmail.com`

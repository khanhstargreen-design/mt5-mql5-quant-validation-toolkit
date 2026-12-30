//+------------------------------------------------------------------+
//|                        QuantTemplate_PriceAction_RiskGuard_EA.mq5|
//|    Production MQL5 EA Architecture — Strict Closed-Bar Signals   |
//|    Broker-Agnostic Risk Sizing + Daily Loss Cap + DD Kill-Switch |
//|    Copyright (c) 2026 Nguyen Nam Tung Khanh — MIT License        |
//|                                                                  |
//|  Demonstrates clean institutional MQL5 engineering:              |
//|    - Zero-repaint closed-bar signal evaluation (shift >= 1)      |
//|    - Broker-agnostic tick-value risk sizing (Standard & Cent)    |
//|    - Mandatory server-side Hard SL & Limit TP                    |
//|    - Optional ATR Trailing Stop with STOPS_LEVEL compliance      |
//|    - Daily Loss Limit (%) + Max Equity Drawdown Kill-Switch (%)  |
//|    - Spread & UTC Rollover Window Filter (21:00-22:15 UTC)       |
//+------------------------------------------------------------------+
#property copyright "Copyright (c) 2026 Nguyen Nam Tung Khanh"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

//--- INPUTS
input group "=== 1. EXECUTION & IDENTITY ==="
input ulong  InpMagicNumber        = 20260101;  // Unique EA Magic Number
input double InpRiskPerTradePct    = 0.50;      // Risk per trade (% of current Equity)
input double InpMaxSpreadAtrRatio  = 0.15;      // Max spread as fraction of ATR(14)
input int    InpMaxSlippagePts     = 30;        // Max order deviation (points)
input bool   InpSkipRolloverUtc    = true;      // Skip 21:00-22:15 UTC rollover spread spike

input group "=== 2. CAUSAL SWING-SWEEP STRATEGY PARAMS (SHIFT >= 1) ==="
input int    InpLookbackBars       = 20;        // Confirmed swing high/low lookback (bars)
input int    InpAtrPeriod          = 14;        // ATR period for volatility scaling
input double InpSlAtrMult          = 1.50;      // Server Hard SL distance (ATR multiple)
input double InpTpAtrMult          = 2.25;      // Server Limit TP distance (1.5R default)
input bool   InpEnableAtrTrail     = true;      // Enable server-side ATR trailing stop
input double InpTrailArmR          = 1.00;      // Arm trailing SL after +1.0R unrealized profit
input double InpTrailAtrMult       = 1.00;      // Trailing distance behind price (ATR multiple)

input group "=== 3. INSTITUTIONAL RISK GUARD ==="
input double InpDailyLossLimitPct  = 2.00;      // Daily equity loss limit % (0 = disabled)
input double InpMaxEquityDdPct     = 8.00;      // Hard max equity DD kill-switch % (0 = disabled)
input int    InpMaxOpenPositions   = 1;         // Max concurrent positions for this symbol/magic
input bool   InpShowTelemetryHud   = true;      // Render real-time telemetry HUD on chart

//--- GLOBALS
CTrade   g_trade;
int      g_atrHandle     = INVALID_HANDLE;
datetime g_lastBarTime   = 0;
int      g_utcDayOfYear  = -1;
double   g_dayStartEq    = 0.0;
double   g_peakEquity    = 0.0;
bool     g_dailyHalted   = false;
bool     g_hardDdHalted  = false;

//+------------------------------------------------------------------+
//| Helper: Check UTC Rollover Window (21:00 - 22:15 UTC)            |
//+------------------------------------------------------------------+
bool IsRolloverWindowUtc()
{
   if(!InpSkipRolloverUtc) return false;
   MqlDateTime gm;
   TimeToStruct(TimeGMT(), gm);
   int mins = gm.hour * 60 + gm.min;
   return (mins >= 21 * 60 && mins < 22 * 60 + 15);
}

//+------------------------------------------------------------------+
//| Helper: Count open positions belonging to this EA & symbol       |
//+------------------------------------------------------------------+
int CountMyPositions()
{
   int cnt = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber) continue;
      cnt++;
   }
   return cnt;
}

//+------------------------------------------------------------------+
//| Helper: Close all positions belonging to this EA & symbol        |
//+------------------------------------------------------------------+
void FlattenAllMyPositions()
{
   g_trade.SetExpertMagicNumber(InpMagicNumber);
   for(int pass = 0; pass < 3; pass++)
   {
      int rem = 0;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
      {
         ulong tk = PositionGetTicket(i);
         if(tk == 0) continue;
         if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
         if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber) continue;
         rem++;
         g_trade.PositionClose(tk, InpMaxSlippagePts);
      }
      if(rem == 0) break;
      Sleep(50);
   }
}

//+------------------------------------------------------------------+
//| Broker-Agnostic Risk Position Sizing (Standard & Cent / FX / XAU)|
//+------------------------------------------------------------------+
double CalcRiskLotSize(const double slDistancePrice)
{
   if(slDistancePrice <= 0.0) return 0.0;

   double equity    = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskMoney = equity * (InpRiskPerTradePct / 100.0);
   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal   = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double minLot    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double lotStep   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(tickSize <= 0.0 || tickVal <= 0.0 || lotStep <= 0.0)
      return 0.0;

   double lossPerOneLot = (slDistancePrice / tickSize) * tickVal;
   if(lossPerOneLot <= 0.0) return 0.0;

   double rawLot = riskMoney / lossPerOneLot;
   double stepped = MathFloor(rawLot / lotStep) * lotStep;
   stepped = MathMax(minLot, MathMin(maxLot, stepped));
   return NormalizeDouble(stepped, 2);
}

//+------------------------------------------------------------------+
//| Manage Server-Side ATR Trailing Stop on Open Positions           |
//+------------------------------------------------------------------+
void ManageTrailingStops(const double curAtr)
{
   if(!InpEnableAtrTrail || curAtr <= 0.0) return;

   int    digits  = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double pt      = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   double stopLvl = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * pt;
   double minGap  = MathMax(stopLvl + 5.0 * pt, 10.0 * pt);
   double bid     = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask     = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   g_trade.SetExpertMagicNumber(InpMagicNumber);

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagicNumber) continue;

      ENUM_POSITION_TYPE ptype = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
      double openPx = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSl  = PositionGetDouble(POSITION_SL);
      double curTp  = PositionGetDouble(POSITION_TP);
      double initR  = curAtr * InpSlAtrMult;
      double trailD = curAtr * InpTrailAtrMult;

      if(ptype == POSITION_TYPE_BUY)
      {
         if((bid - openPx) >= initR * InpTrailArmR)
         {
            double newSl = NormalizeDouble(bid - trailD, digits);
            if(newSl > openPx + pt && newSl <= bid - minGap && (curSl == 0.0 || newSl > curSl + 5.0 * pt))
               g_trade.PositionModify(tk, newSl, curTp);
         }
      }
      else if(ptype == POSITION_TYPE_SELL)
      {
         if((openPx - ask) >= initR * InpTrailArmR)
         {
            double newSl = NormalizeDouble(ask + trailD, digits);
            if(newSl < openPx - pt && newSl >= ask + minGap && (curSl == 0.0 || newSl < curSl - 5.0 * pt))
               g_trade.PositionModify(tk, newSl, curTp);
         }
      }
   }
}

//+------------------------------------------------------------------+
//| Update Risk Guards (Daily Loss Cap + Max Equity DD Kill-Switch)  |
//+------------------------------------------------------------------+
void CheckRiskGuards()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   MqlDateTime gm;
   TimeToStruct(TimeGMT(), gm);

   // Reset daily baseline at UTC midnight
   if(gm.day_of_year != g_utcDayOfYear)
   {
      g_utcDayOfYear = gm.day_of_year;
      g_dayStartEq   = eq;
      g_dailyHalted  = false;
   }

   if(eq > g_peakEquity) g_peakEquity = eq;

   // 1. Max Equity Drawdown Kill-Switch
   if(InpMaxEquityDdPct > 0.0 && g_peakEquity > 0.0)
   {
      double ddPct = (g_peakEquity - eq) / g_peakEquity * 100.0;
      if(ddPct >= InpMaxEquityDdPct && !g_hardDdHalted)
      {
         FlattenAllMyPositions();
         g_hardDdHalted = true;
         PrintFormat("[RISK_GUARD] HARD DD KILL-SWITCH TRIGGERED (%.2f%% >= %.2f%%). Halting EA.", ddPct, InpMaxEquityDdPct);
      }
   }

   // 2. Daily Loss Limit
   if(InpDailyLossLimitPct > 0.0 && g_dayStartEq > 0.0)
   {
      double dayLossPct = (g_dayStartEq - eq) / g_dayStartEq * 100.0;
      if(dayLossPct >= InpDailyLossLimitPct && !g_dailyHalted)
      {
         FlattenAllMyPositions();
         g_dailyHalted = true;
         PrintFormat("[RISK_GUARD] DAILY LOSS LIMIT HIT (%.2f%% >= %.2f%%). Pausing until next UTC day.", dayLossPct, InpDailyLossLimitPct);
      }
   }
}

//+------------------------------------------------------------------+
//| Causal Closed-Bar Liquidity Sweep Signal (Reads shift >= 1 ONLY) |
//| Returns: +1 (Bullish Sweep), -1 (Bearish Sweep), 0 (No Signal)   |
//+------------------------------------------------------------------+
int EvaluateClosedBarSignal(double &outAtr)
{
   double atrBuf[];
   if(CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) != 1) return 0;
   outAtr = atrBuf[0];
   if(outAtr <= 0.0) return 0;

   // Prior swing range strictly from bars [2 .. InpLookbackBars + 1] (never overlaps signal bar 1)
   int idxHi = iHighest(_Symbol, _Period, MODE_HIGH, InpLookbackBars, 2);
   int idxLo = iLowest(_Symbol,  _Period, MODE_LOW,  InpLookbackBars, 2);
   if(idxHi < 0 || idxLo < 0) return 0;

   double priorHigh = iHigh(_Symbol, _Period, idxHi);
   double priorLow  = iLow(_Symbol,  _Period, idxLo);

   // Signal bar = strictly confirmed closed bar 1
   double hi1 = iHigh(_Symbol,  _Period, 1);
   double lo1 = iLow(_Symbol,   _Period, 1);
   double cl1 = iClose(_Symbol, _Period, 1);
   double op1 = iOpen(_Symbol,  _Period, 1);

   // Bullish liquidity sweep: pierces prior N-bar low, closes back above it with bullish body
   if(lo1 < priorLow && cl1 > priorLow && cl1 > op1)
      return +1;

   // Bearish liquidity sweep: pierces prior N-bar high, closes back below it with bearish body
   if(hi1 > priorHigh && cl1 < priorHigh && cl1 < op1)
      return -1;

   return 0;
}

//+------------------------------------------------------------------+
//| HUD Telemetry                                                    |
//+------------------------------------------------------------------+
void RenderHud(const double curAtr)
{
   if(!InpShowTelemetryHud) return;
   double eq  = AccountInfoDouble(ACCOUNT_EQUITY);
   double dd  = (g_peakEquity > 0.0) ? ((g_peakEquity - eq) / g_peakEquity * 100.0) : 0.0;
   double day = (g_dayStartEq > 0.0) ? ((eq - g_dayStartEq) / g_dayStartEq * 100.0) : 0.0;
   string cur = AccountInfoString(ACCOUNT_CURRENCY);
   string st  = g_hardDdHalted ? "HALTED (MAX DD)" : (g_dailyHalted ? "PAUSED (DAILY CAP)" : "ACTIVE");

   Comment(StringFormat(
      "=== QUANT PRICE-ACTION RISK-GUARD EA v1.0 ===\n"
      "Symbol : %s (%s) | Status: %s\n"
      "Equity : %.2f %s | Day: %+.2f%% | Peak DD: %.2f%% (Max %.1f%%)\n"
      "Risk   : %.2f%%/trade | ATR(%d): %.5f | Open Pos: %d/%d",
      _Symbol, EnumToString(_Period), st,
      eq, cur, day, dd, InpMaxEquityDdPct,
      InpRiskPerTradePct, InpAtrPeriod, curAtr, CountMyPositions(), InpMaxOpenPositions
   ));
}

//+------------------------------------------------------------------+
//| Expert initialization                                            |
//+------------------------------------------------------------------+
int OnInit()
{
   if(InpLookbackBars < 5 || InpAtrPeriod < 2 || InpRiskPerTradePct <= 0.0)
      return INIT_PARAMETERS_INCORRECT;

   g_atrHandle = iATR(_Symbol, _Period, InpAtrPeriod);
   if(g_atrHandle == INVALID_HANDLE)
      return INIT_FAILED;

   g_trade.SetExpertMagicNumber(InpMagicNumber);
   g_trade.SetDeviationInPoints(InpMaxSlippagePts);
   g_trade.SetAsyncMode(false);

   g_peakEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   g_dayStartEq = g_peakEquity;

   MqlDateTime gm;
   TimeToStruct(TimeGMT(), gm);
   g_utcDayOfYear = gm.day_of_year;

   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Expert deinitialization                                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(g_atrHandle != INVALID_HANDLE)
      IndicatorRelease(g_atrHandle);
   Comment("");
}

//+------------------------------------------------------------------+
//| Expert tick handler                                              |
//+------------------------------------------------------------------+
void OnTick()
{
   CheckRiskGuards();

   double atrBuf[];
   double curAtr = (CopyBuffer(g_atrHandle, 0, 1, 1, atrBuf) == 1) ? atrBuf[0] : 0.0;
   ManageTrailingStops(curAtr);
   RenderHud(curAtr);

   if(g_hardDdHalted || g_dailyHalted) return;
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED)) return;

   // Strict New-Bar Gate: evaluate entries ONLY once per newly closed bar
   datetime barTime = iTime(_Symbol, _Period, 0);
   if(barTime == g_lastBarTime) return;
   g_lastBarTime = barTime;

   if(IsRolloverWindowUtc()) return;
   if(CountMyPositions() >= InpMaxOpenPositions) return;

   double signalAtr = 0.0;
   int sig = EvaluateClosedBarSignal(signalAtr);
   if(sig == 0 || signalAtr <= 0.0) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double spread = ask - bid;
   if(spread > signalAtr * InpMaxSpreadAtrRatio) return;

   int    digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double slDist = signalAtr * InpSlAtrMult;
   double tpDist = signalAtr * InpTpAtrMult;
   double lots   = CalcRiskLotSize(slDist);
   if(lots <= 0.0) return;

   g_trade.SetExpertMagicNumber(InpMagicNumber);
   if(sig > 0)
   {
      double sl = NormalizeDouble(ask - slDist, digits);
      double tp = NormalizeDouble(ask + tpDist, digits);
      g_trade.Buy(lots, _Symbol, 0.0, sl, tp, "QuantPA_BullSweep");
   }
   else
   {
      double sl = NormalizeDouble(bid + slDist, digits);
      double tp = NormalizeDouble(bid - tpDist, digits);
      g_trade.Sell(lots, _Symbol, 0.0, sl, tp, "QuantPA_BearSweep");
   }
}
//+------------------------------------------------------------------+

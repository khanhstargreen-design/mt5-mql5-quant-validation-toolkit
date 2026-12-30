//+------------------------------------------------------------------+
//|                        NonRepaint_SwingStructure_Liquidity.mq5   |
//|        Strictly Non-Repainting Swing High/Low & Sweep Detector   |
//|        Copyright (c) 2026 Nguyen Nam Tung Khanh — MIT License    |
//|                                                                  |
//|  Anti-Repaint Guarantee:                                         |
//|    - A fractal swing at bar (i + InpRightBars) is ONLY confirmed |
//|      once InpRightBars bars to its right have fully closed.      |
//|    - Liquidity sweep arrows are plotted ONLY on confirmed closed |
//|      bars (shift >= 1). Current forming bar (0) is never used    |
//|      to trigger signals or alter historical buffers.             |
//+------------------------------------------------------------------+
#property copyright "Copyright (c) 2026 Nguyen Nam Tung Khanh"
#property version   "1.00"
#property strict
#property indicator_chart_window
#property indicator_buffers 4
#property indicator_plots   4

//--- Plot 1: Confirmed Swing High
#property indicator_label1  "Confirmed Swing High"
#property indicator_type1   DRAW_ARROW
#property indicator_color1  clrCrimson
#property indicator_width1  2

//--- Plot 2: Confirmed Swing Low
#property indicator_label2  "Confirmed Swing Low"
#property indicator_type2   DRAW_ARROW
#property indicator_color2  clrDodgerBlue
#property indicator_width2  2

//--- Plot 3: Bearish Liquidity Sweep (Closed Bar)
#property indicator_label3  "Bearish Liquidity Sweep"
#property indicator_type3   DRAW_ARROW
#property indicator_color3  clrOrangeRed
#property indicator_width3  2

//--- Plot 4: Bullish Liquidity Sweep (Closed Bar)
#property indicator_label4  "Bullish Liquidity Sweep"
#property indicator_type4   DRAW_ARROW
#property indicator_color4  clrLimeGreen
#property indicator_width4  2

//--- Inputs
input int    InpLeftBars        = 5;     // Bars to the left of swing pivot
input int    InpRightBars       = 3;     // Confirmed closed bars to the right (causal delay)
input double InpMinSweepAtrMult = 0.15;  // Min wick protrusion beyond prior swing (in ATR units)
input int    InpAtrPeriod       = 14;    // ATR period for volatility-scaled offset

//--- Buffers
double g_bufSwingHigh[];
double g_bufSwingLow[];
double g_bufBearSweep[];
double g_bufBullSweep[];

int g_atrHandle = INVALID_HANDLE;

//+------------------------------------------------------------------+
//| Custom indicator initialization function                         |
//+------------------------------------------------------------------+
int OnInit()
{
   if(InpLeftBars < 1 || InpRightBars < 1 || InpAtrPeriod < 2)
   {
      Print("[NonRepaint_SwingStructure] Invalid input parameters.");
      return INIT_PARAMETERS_INCORRECT;
   }

   SetIndexBuffer(0, g_bufSwingHigh, INDICATOR_DATA);
   SetIndexBuffer(1, g_bufSwingLow,  INDICATOR_DATA);
   SetIndexBuffer(2, g_bufBearSweep, INDICATOR_DATA);
   SetIndexBuffer(3, g_bufBullSweep, INDICATOR_DATA);

   PlotIndexSetInteger(0, PLOT_ARROW, 159); // Dot above swing high
   PlotIndexSetInteger(1, PLOT_ARROW, 159); // Dot below swing low
   PlotIndexSetInteger(2, PLOT_ARROW, 234); // Down arrow on bearish sweep
   PlotIndexSetInteger(3, PLOT_ARROW, 233); // Up arrow on bullish sweep

   for(int p = 0; p < 4; p++)
      PlotIndexSetDouble(p, PLOT_EMPTY_VALUE, EMPTY_VALUE);

   g_atrHandle = iATR(_Symbol, _Period, InpAtrPeriod);
   if(g_atrHandle == INVALID_HANDLE)
      return INIT_FAILED;

   IndicatorSetString(INDICATOR_SHORTNAME,
      StringFormat("NonRepaint_Structure(L=%d,R=%d)", InpLeftBars, InpRightBars));
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Custom indicator deinitialization                                |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(g_atrHandle != INVALID_HANDLE)
      IndicatorRelease(g_atrHandle);
}

//+------------------------------------------------------------------+
//| Custom indicator iteration function (forward-only, zero repaint) |
//+------------------------------------------------------------------+
int OnCalculate(const int rates_total,
                const int prev_calculated,
                const datetime &time[],
                const double &open[],
                const double &high[],
                const double &low[],
                const double &close[],
                const long &tick_volume[],
                const long &volume[],
                const int &spread[])
{
   const int minBars = InpLeftBars + InpRightBars + InpAtrPeriod + 5;
   if(rates_total < minBars) return 0;

   double atr[];
   if(CopyBuffer(g_atrHandle, 0, 0, rates_total, atr) <= 0)
      return prev_calculated;

   // Process strictly closed bars only (index <= rates_total - 2; bar rates_total - 1 is forming)
   int lastClosed = rates_total - 2;
   int start = (prev_calculated == 0) ? (InpLeftBars + InpRightBars) : MathMax(InpLeftBars + InpRightBars, prev_calculated - 2);

   if(prev_calculated == 0)
   {
      ArrayInitialize(g_bufSwingHigh, EMPTY_VALUE);
      ArrayInitialize(g_bufSwingLow,  EMPTY_VALUE);
      ArrayInitialize(g_bufBearSweep, EMPTY_VALUE);
      ArrayInitialize(g_bufBullSweep, EMPTY_VALUE);
   }

   // Track most recent ALREADY-CONFIRMED swing high/low strictly prior to bar i
   double lastConfirmedHigh = 0.0;
   double lastConfirmedLow  = 0.0;
   bool   highSwept = false;
   bool   lowSwept  = false;

   // Seed state up to 'start' on incremental updates
   if(start > InpLeftBars + InpRightBars)
   {
      for(int k = start - 1; k >= InpLeftBars; k--)
      {
         int pivotAtK = k - InpRightBars;
         if(lastConfirmedHigh == 0.0 && pivotAtK >= 0 && g_bufSwingHigh[pivotAtK] != EMPTY_VALUE)
            lastConfirmedHigh = high[pivotAtK];
         if(lastConfirmedLow == 0.0 && pivotAtK >= 0 && g_bufSwingLow[pivotAtK] != EMPTY_VALUE)
            lastConfirmedLow = low[pivotAtK];
         if(lastConfirmedHigh > 0.0 && lastConfirmedLow > 0.0)
            break;
      }
   }

   for(int i = start; i <= lastClosed; i++)
   {
      g_bufBearSweep[i] = EMPTY_VALUE;
      g_bufBullSweep[i] = EMPTY_VALUE;

      // 1. Check if pivot at (i - InpRightBars) is now causally confirmed by closed bars [i-R .. i]
      int p = i - InpRightBars;
      if(p >= InpLeftBars)
      {
         bool isSwingHigh = true;
         bool isSwingLow  = true;
         for(int j = p - InpLeftBars; j <= p + InpRightBars; j++)
         {
            if(j == p) continue;
            if(high[j] >= high[p]) isSwingHigh = false;
            if(low[j]  <= low[p])  isSwingLow  = false;
            if(!isSwingHigh && !isSwingLow) break;
         }

         if(isSwingHigh)
         {
            g_bufSwingHigh[p] = high[p];
            lastConfirmedHigh = high[p];
            highSwept = false;
         }
         if(isSwingLow)
         {
            g_bufSwingLow[p] = low[p];
            lastConfirmedLow = low[p];
            lowSwept = false;
         }
      }

      // 2. Causal liquidity sweep check on closed bar i against prior confirmed swings
      double curAtr = atr[i];
      if(curAtr <= 0.0) continue;
      double minSweep = curAtr * InpMinSweepAtrMult;

      // Bearish Sweep: high pierces confirmed swing high by >= minSweep, but bar closes back BELOW swing high
      if(lastConfirmedHigh > 0.0 && !highSwept)
      {
         if(high[i] >= lastConfirmedHigh + minSweep && close[i] < lastConfirmedHigh)
         {
            g_bufBearSweep[i] = high[i] + 0.35 * curAtr;
            highSwept = true;
         }
      }

      // Bullish Sweep: low pierces confirmed swing low by >= minSweep, but bar closes back ABOVE swing low
      if(lastConfirmedLow > 0.0 && !lowSwept)
      {
         if(low[i] <= lastConfirmedLow - minSweep && close[i] > lastConfirmedLow)
         {
            g_bufBullSweep[i] = low[i] - 0.35 * curAtr;
            lowSwept = true;
         }
      }
   }

   // Always keep forming bar empty (strict non-repainting)
   g_bufSwingHigh[rates_total - 1] = EMPTY_VALUE;
   g_bufSwingLow[rates_total - 1]  = EMPTY_VALUE;
   g_bufBearSweep[rates_total - 1] = EMPTY_VALUE;
   g_bufBullSweep[rates_total - 1] = EMPTY_VALUE;

   return rates_total;
}
//+------------------------------------------------------------------+

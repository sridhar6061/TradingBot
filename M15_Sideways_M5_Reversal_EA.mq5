//+------------------------------------------------------------------+
//| M15_Sideways_M5_Reversal_EA.mq5                                  |
//| Detects a sideways range on M15 and trades M5 rejection candles. |
//| Educational/backtesting version.                                 |
//+------------------------------------------------------------------+
#property strict
#property version   "1.00"

#include <Trade/Trade.mqh>

CTrade trade;

//--------------------------- Inputs ---------------------------------
input ulong  MagicNumber              = 26072701;
input double RiskPercent              = 0.25;   // Equity risk per trade
input double RewardRiskRatio          = 1.50;   // Desired TP / SL ratio
input double MinimumAcceptedRR        = 1.20;   // Skip if opposite range edge caps TP below this RR

input int    RangeLookbackM15          = 24;     // Completed M15 candles
input int    MinimumTouchesPerSide     = 2;
input double TouchTolerancePips        = 4.0;
input double MinimumRangePips          = 18.0;
input double MaximumRangePips          = 80.0;

input int    ADXPeriod                 = 14;
input double MaximumADX               = 22.0;
input int    EMAPeriod                 = 50;
input int    EMASlopeLookbackBars      = 4;
input double MaximumEMASlopePips       = 5.0;

input double EntryZonePips             = 4.0;
input double StopBufferPips            = 3.0;
input double TargetEdgeBufferPips      = 3.0;
input double BreakoutExitBufferPips    = 3.0;
input double MinimumWickBodyRatio      = 1.20;
input double MaximumSpreadPips         = 2.5;

input bool   AllowBuy                  = true;
input bool   AllowSell                 = true;
input bool   CloseOnRangeBreak         = true;
input bool   UseTradingHours           = false;
input int    StartHourServer           = 6;
input int    EndHourServer             = 20;

//------------------------- Global state ------------------------------
int      adxHandle = INVALID_HANDLE;
int      emaHandle = INVALID_HANDLE;
datetime lastM5BarTime = 0;

double activeTradeSupport    = 0.0;
double activeTradeResistance = 0.0;

//+------------------------------------------------------------------+
//| Pip size for 3/5-digit and 2/4-digit symbols                      |
//+------------------------------------------------------------------+
double PipSize()
{
   if(_Digits == 3 || _Digits == 5)
      return 10.0 * _Point;
   return _Point;
}

//+------------------------------------------------------------------+
//| Normalize price to symbol digits                                 |
//+------------------------------------------------------------------+
double NormalizePrice(double price)
{
   return NormalizeDouble(price, _Digits);
}

//+------------------------------------------------------------------+
//| Check permitted server-hour window                               |
//+------------------------------------------------------------------+
bool IsInsideTradingHours()
{
   if(!UseTradingHours)
      return true;

   MqlDateTime now;
   TimeToStruct(TimeCurrent(), now);

   if(StartHourServer == EndHourServer)
      return true;

   if(StartHourServer < EndHourServer)
      return (now.hour >= StartHourServer && now.hour < EndHourServer);

   // Overnight window, e.g. 22:00 to 06:00
   return (now.hour >= StartHourServer || now.hour < EndHourServer);
}

//+------------------------------------------------------------------+
//| Detect a new M5 candle                                            |
//+------------------------------------------------------------------+
bool IsNewM5Bar()
{
   datetime currentBar = iTime(_Symbol, PERIOD_M5, 0);
   if(currentBar <= 0)
      return false;

   if(currentBar != lastM5BarTime)
   {
      lastM5BarTime = currentBar;
      return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Current spread in pips                                            |
//+------------------------------------------------------------------+
double CurrentSpreadPips()
{
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return DBL_MAX;

   return (tick.ask - tick.bid) / PipSize();
}

//+------------------------------------------------------------------+
//| Read a single indicator-buffer value                              |
//+------------------------------------------------------------------+
bool ReadBufferValue(int handle, int buffer, int shift, double &value)
{
   double data[1];
   if(CopyBuffer(handle, buffer, shift, 1, data) != 1)
      return false;

   value = data[0];
   return true;
}

//+------------------------------------------------------------------+
//| Count range touches and validate M15 sideways conditions          |
//+------------------------------------------------------------------+
bool DetectM15Range(double &support, double &resistance,
                    int &supportTouches, int &resistanceTouches)
{
   MqlRates bars[];
   ArraySetAsSeries(bars, true);

   int copied = CopyRates(_Symbol, PERIOD_M15, 1, RangeLookbackM15, bars);
   if(copied < RangeLookbackM15)
      return false;

   support = bars[0].low;
   resistance = bars[0].high;

   for(int i = 1; i < copied; i++)
   {
      if(bars[i].low < support)
         support = bars[i].low;
      if(bars[i].high > resistance)
         resistance = bars[i].high;
   }

   double pip = PipSize();
   double rangePips = (resistance - support) / pip;

   if(rangePips < MinimumRangePips || rangePips > MaximumRangePips)
      return false;

   double tolerance = TouchTolerancePips * pip;
   supportTouches = 0;
   resistanceTouches = 0;

   for(int i = 0; i < copied; i++)
   {
      if(MathAbs(bars[i].low - support) <= tolerance)
         supportTouches++;

      if(MathAbs(bars[i].high - resistance) <= tolerance)
         resistanceTouches++;
   }

   if(supportTouches < MinimumTouchesPerSide ||
      resistanceTouches < MinimumTouchesPerSide)
      return false;

   // ADX buffer 0 is the main ADX line.
   double adxValue = 0.0;
   if(!ReadBufferValue(adxHandle, 0, 1, adxValue))
      return false;

   if(adxValue > MaximumADX)
      return false;

   // Flat EMA test: compare completed M15 EMA values.
   double emaRecent = 0.0;
   double emaPast = 0.0;

   if(!ReadBufferValue(emaHandle, 0, 1, emaRecent))
      return false;
   if(!ReadBufferValue(emaHandle, 0, 1 + EMASlopeLookbackBars, emaPast))
      return false;

   double emaSlopePips = MathAbs(emaRecent - emaPast) / pip;
   if(emaSlopePips > MaximumEMASlopePips)
      return false;

   // Avoid classifying a range when the latest completed M15 close escaped it.
   double latestClose = bars[0].close;
   if(latestClose < support || latestClose > resistance)
      return false;

   return true;
}

//+------------------------------------------------------------------+
//| M5 bullish rejection near M15 support                             |
//+------------------------------------------------------------------+
bool BullishM5Confirmation(double support)
{
   MqlRates bar[1];
   if(CopyRates(_Symbol, PERIOD_M5, 1, 1, bar) != 1)
      return false;

   double pip = PipSize();
   double body = MathAbs(bar[0].close - bar[0].open);
   double lowerWick = MathMin(bar[0].open, bar[0].close) - bar[0].low;
   double zone = EntryZonePips * pip;

   bool nearSupport = (bar[0].low <= support + zone);
   bool bullishClose = (bar[0].close > bar[0].open);
   bool closedInside = (bar[0].close > support);
   bool rejection = (body > 0.0 && lowerWick >= body * MinimumWickBodyRatio);

   return nearSupport && bullishClose && closedInside && rejection;
}

//+------------------------------------------------------------------+
//| M5 bearish rejection near M15 resistance                          |
//+------------------------------------------------------------------+
bool BearishM5Confirmation(double resistance)
{
   MqlRates bar[1];
   if(CopyRates(_Symbol, PERIOD_M5, 1, 1, bar) != 1)
      return false;

   double pip = PipSize();
   double body = MathAbs(bar[0].close - bar[0].open);
   double upperWick = bar[0].high - MathMax(bar[0].open, bar[0].close);
   double zone = EntryZonePips * pip;

   bool nearResistance = (bar[0].high >= resistance - zone);
   bool bearishClose = (bar[0].close < bar[0].open);
   bool closedInside = (bar[0].close < resistance);
   bool rejection = (body > 0.0 && upperWick >= body * MinimumWickBodyRatio);

   return nearResistance && bearishClose && closedInside && rejection;
}

//+------------------------------------------------------------------+
//| Normalize volume to broker constraints                            |
//+------------------------------------------------------------------+
double NormalizeVolume(double lots)
{
   double minimum = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maximum = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step    = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(step <= 0.0)
      return 0.0;

   lots = MathMax(minimum, MathMin(maximum, lots));
   lots = MathFloor(lots / step) * step;

   int volumeDigits = 2;
   if(step == 1.0)       volumeDigits = 0;
   else if(step == 0.1)  volumeDigits = 1;
   else if(step == 0.01) volumeDigits = 2;
   else if(step == 0.001)volumeDigits = 3;

   return NormalizeDouble(lots, volumeDigits);
}

//+------------------------------------------------------------------+
//| Risk-based position sizing                                        |
//+------------------------------------------------------------------+
double CalculateLots(double entry, double stopLoss)
{
   double distance = MathAbs(entry - stopLoss);
   if(distance <= 0.0)
      return 0.0;

   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double equity    = AccountInfoDouble(ACCOUNT_EQUITY);

   if(tickSize <= 0.0 || tickValue <= 0.0 || equity <= 0.0)
      return 0.0;

   double riskMoney = equity * (RiskPercent / 100.0);
   double lossPerLot = (distance / tickSize) * tickValue;

   if(lossPerLot <= 0.0)
      return 0.0;

   return NormalizeVolume(riskMoney / lossPerLot);
}

//+------------------------------------------------------------------+
//| Verify broker stop-distance rules                                 |
//+------------------------------------------------------------------+
bool StopsAreValid(double entry, double sl, double tp)
{
   long stopsLevelPoints = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   double minimumDistance = stopsLevelPoints * _Point;

   if(MathAbs(entry - sl) < minimumDistance)
      return false;
   if(MathAbs(tp - entry) < minimumDistance)
      return false;

   return true;
}

//+------------------------------------------------------------------+
//| Open buy from M15 support                                         |
//+------------------------------------------------------------------+
void TryOpenBuy(double support, double resistance)
{
   if(!AllowBuy || PositionSelect(_Symbol))
      return;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return;

   double pip = PipSize();
   double entry = tick.ask;
   double sl = NormalizePrice(support - StopBufferPips * pip);

   if(sl >= entry)
      return;

   double riskDistance = entry - sl;
   double desiredTP = entry + RewardRiskRatio * riskDistance;
   double edgeTP = resistance - TargetEdgeBufferPips * pip;
   double tp = NormalizePrice(MathMin(desiredTP, edgeTP));

   if(tp <= entry)
      return;

   double achievedRR = (tp - entry) / riskDistance;
   if(achievedRR < MinimumAcceptedRR)
      return;

   if(!StopsAreValid(entry, sl, tp))
      return;

   double lots = CalculateLots(entry, sl);
   if(lots <= 0.0)
      return;

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(20);

   if(trade.Buy(lots, _Symbol, 0.0, sl, tp, "M15 range M5 buy"))
   {
      activeTradeSupport = support;
      activeTradeResistance = resistance;
      Print("BUY opened. Lots=", lots, " SL=", sl, " TP=", tp,
            " Range=", support, "-", resistance);
   }
   else
   {
      Print("BUY failed. Retcode=", trade.ResultRetcode(),
            " ", trade.ResultRetcodeDescription());
   }
}

//+------------------------------------------------------------------+
//| Open sell from M15 resistance                                     |
//+------------------------------------------------------------------+
void TryOpenSell(double support, double resistance)
{
   if(!AllowSell || PositionSelect(_Symbol))
      return;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return;

   double pip = PipSize();
   double entry = tick.bid;
   double sl = NormalizePrice(resistance + StopBufferPips * pip);

   if(sl <= entry)
      return;

   double riskDistance = sl - entry;
   double desiredTP = entry - RewardRiskRatio * riskDistance;
   double edgeTP = support + TargetEdgeBufferPips * pip;
   double tp = NormalizePrice(MathMax(desiredTP, edgeTP));

   if(tp >= entry)
      return;

   double achievedRR = (entry - tp) / riskDistance;
   if(achievedRR < MinimumAcceptedRR)
      return;

   if(!StopsAreValid(entry, sl, tp))
      return;

   double lots = CalculateLots(entry, sl);
   if(lots <= 0.0)
      return;

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(20);

   if(trade.Sell(lots, _Symbol, 0.0, sl, tp, "M15 range M5 sell"))
   {
      activeTradeSupport = support;
      activeTradeResistance = resistance;
      Print("SELL opened. Lots=", lots, " SL=", sl, " TP=", tp,
            " Range=", support, "-", resistance);
   }
   else
   {
      Print("SELL failed. Retcode=", trade.ResultRetcode(),
            " ", trade.ResultRetcodeDescription());
   }
}

//+------------------------------------------------------------------+
//| Close an EA position after a confirmed M15 range break            |
//+------------------------------------------------------------------+
void ManageRangeBreakExit()
{
   if(!CloseOnRangeBreak || !PositionSelect(_Symbol))
      return;

   long positionMagic = PositionGetInteger(POSITION_MAGIC);
   if((ulong)positionMagic != MagicNumber)
      return;

   if(activeTradeSupport <= 0.0 || activeTradeResistance <= 0.0)
      return;

   double lastM15Close = iClose(_Symbol, PERIOD_M15, 1);
   if(lastM15Close <= 0.0)
      return;

   double buffer = BreakoutExitBufferPips * PipSize();

   bool brokeBelow = lastM15Close < activeTradeSupport - buffer;
   bool brokeAbove = lastM15Close > activeTradeResistance + buffer;

   if(brokeBelow || brokeAbove)
   {
      trade.SetExpertMagicNumber(MagicNumber);
      if(trade.PositionClose(_Symbol))
      {
         Print("Position closed after confirmed M15 range break.");
         activeTradeSupport = 0.0;
         activeTradeResistance = 0.0;
      }
   }
}

//+------------------------------------------------------------------+
//| Initialization                                                    |
//+------------------------------------------------------------------+
int OnInit()
{
   if(RangeLookbackM15 < 5 ||
      MinimumTouchesPerSide < 1 ||
      RiskPercent <= 0.0 ||
      RewardRiskRatio <= 0.0)
   {
      Print("Invalid input settings.");
      return INIT_PARAMETERS_INCORRECT;
   }

   adxHandle = iADX(_Symbol, PERIOD_M15, ADXPeriod);
   emaHandle = iMA(_Symbol, PERIOD_M15, EMAPeriod, 0, MODE_EMA, PRICE_CLOSE);

   if(adxHandle == INVALID_HANDLE || emaHandle == INVALID_HANDLE)
   {
      Print("Failed to create indicator handles. Error=", GetLastError());
      return INIT_FAILED;
   }

   trade.SetExpertMagicNumber(MagicNumber);
   lastM5BarTime = iTime(_Symbol, PERIOD_M5, 0);

   Print("M15 Sideways / M5 Reversal EA initialized on ", _Symbol);
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//| Cleanup                                                           |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(adxHandle != INVALID_HANDLE)
      IndicatorRelease(adxHandle);

   if(emaHandle != INVALID_HANDLE)
      IndicatorRelease(emaHandle);
}

//+------------------------------------------------------------------+
//| Main event                                                        |
//+------------------------------------------------------------------+
void OnTick()
{
   ManageRangeBreakExit();

   if(!IsNewM5Bar())
      return;

   if(PositionSelect(_Symbol))
      return;

   if(!IsInsideTradingHours())
      return;

   if(CurrentSpreadPips() > MaximumSpreadPips)
      return;

   double support = 0.0;
   double resistance = 0.0;
   int supportTouches = 0;
   int resistanceTouches = 0;

   if(!DetectM15Range(support, resistance, supportTouches, resistanceTouches))
      return;

   // Entry is evaluated only after the previous M5 candle has closed.
   if(BullishM5Confirmation(support))
   {
      TryOpenBuy(support, resistance);
      return;
   }

   if(BearishM5Confirmation(resistance))
   {
      TryOpenSell(support, resistance);
      return;
   }
}
//+------------------------------------------------------------------+

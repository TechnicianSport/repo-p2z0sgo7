//+------------------------------------------------------------------+
//|                                          DCA_Basket_Manager.mq4   |
//|   DCA Basket Manager with Synchronized Weighted-Average TP        |
//|                                                                   |
//|   Manual forex EA for MetaTrader 4 (cent-lot accounts, 5-digit    |
//|   pricing supported). Builds a one-shot DCA "basket" of orders,   |
//|   fires it with one click, then continuously maintains a single   |
//|   shared Take-Profit derived from the lot-weighted average entry  |
//|   (breakeven) of all currently-open positions in the basket, plus |
//|   a single FIXED Stop-Loss that is set once at fire-time and is    |
//|   NEVER recalculated afterwards.                                   |
//|                                                                   |
//|   CORE DIFFERENTIATOR (see RecomputeAndSyncTP):                    |
//|     Every time a layer fills, the shared TP is recomputed from    |
//|     the weighted-average breakeven of ALL open positions in the   |
//|     basket (including the order that just filled) and pushed to    |
//|     every open position so they all close together at one price.  |
//|     The fixed SL is re-passed unchanged on every modify.          |
//+------------------------------------------------------------------+
#property strict
#property copyright "TechnicianSport"
#property description "DCA Basket Manager with Synchronized Weighted-Average TP (cent-lot, 5-digit aware)"

//+------------------------------------------------------------------+
//| INPUTS                                                            |
//+------------------------------------------------------------------+
extern int    MagicBase     = 20260001; // Base magic. SHORT=MagicBase+1, LONG=MagicBase+2
extern int    Slippage      = 5;        // Max slippage (points) for market orders / closes
extern int    MaxLayers     = 8;        // Max layer rows in the builder (<=20)
extern int    SendRetries   = 5;        // Bounded retries on transient OrderSend/Modify errors
extern int    PanelCorner   = 0;        // 0=top-left,1=top-right,2=bottom-left,3=bottom-right
extern int    PanelX        = 16;       // Panel X offset (pixels)
extern int    PanelY        = 16;       // Panel Y offset (pixels)

//+------------------------------------------------------------------+
//| CONSTANTS                                                         |
//+------------------------------------------------------------------+
#define DIR_SHORT 0
#define DIR_LONG  1
#define HARD_MAX_LAYERS 20

string PREFIX = "DCAB_";

//+------------------------------------------------------------------+
//| STATE STRUCTS                                                     |
//+------------------------------------------------------------------+
struct DirConfig
{
   int    count;                    // number of layers configured (>=1)
   double dist[HARD_MAX_LAYERS];    // distance from previous layer, in pips (index 0 unused = market anchor)
   double lots[HARD_MAX_LAYERS];    // lot size per layer (native account units, passed straight through)
   int    type[HARD_MAX_LAYERS];    // order type per layer (index 0 = market type)
   double tpTargetPips;             // desired net profit beyond breakeven (pips)
   double spreadBufferPips;         // spread buffer added on top of profit target (pips)
   double fixedSL;                  // fixed Stop-Loss ABSOLUTE price (applied identically to whole basket)
};

struct BasketState
{
   bool   fired;                    // builder locked (orders sent)
   bool   active;                   // has any pending order or open position
   bool   partialWarn;             // partial-fire warning raised during fire
   string status;                   // BUILDING / ACTIVE / STANDBY / COMPLETE
   string lastLog;                  // last fill/sync log line
   double fixedSL;                  // the one unchanging SL for this basket
   double tpTargetPips;
   double spreadBufferPips;
};

DirConfig   cfg[2];                  // builder config per direction
BasketState basket[2];               // runtime basket state per direction

// Per-direction live tracking of basket order tickets.
// trkType holds the LAST seen OrderType() for each ticket so we can detect
// the pending->market transition that signals a fill (see DetectFillsAndSync).
int sTrkTicket[]; int sTrkType[];
int lTrkTicket[]; int lTrkType[];

int curDir = DIR_SHORT;              // direction the builder panel is currently editing
int PanelW = 470;                    // panel width (px)

//+------------------------------------------------------------------+
//| PIP / MONEY MATH (broker-agnostic, cent-lot safe)                 |
//|                                                                   |
//| Lots are passed STRAIGHT THROUGH to OrderSend/OrderModify; the    |
//| broker/server already scales the cent-lot definition, so we never |
//| multiply or divide the trader's lot input. The only place real    |
//| unit awareness matters is the pip value, which is derived purely  |
//| from broker tick data and therefore correct on any account type.  |
//+------------------------------------------------------------------+
double PipSize()
{
   // 3/5-digit brokers quote a fractional pip in the last digit.
   if(Digits == 3 || Digits == 5)
      return(Point * 10.0);
   return(Point);
}

double PipValuePerLot()
{
   double tickValue = MarketInfo(Symbol(), MODE_TICKVALUE);
   double tickSize  = MarketInfo(Symbol(), MODE_TICKSIZE);
   if(tickSize <= 0.0)
      return(0.0);
   // $ per pip, per 1.0 lot, in account currency (lot unit handled by broker).
   return((tickValue / tickSize) * PipSize());
}

int DirMagic(int dir)
{
   return(MagicBase + (dir == DIR_SHORT ? 1 : 2));
}

string DirName(int dir)
{
   return(dir == DIR_SHORT ? "SHORT" : "LONG");
}

//+------------------------------------------------------------------+
//| INIT / DEINIT                                                     |
//+------------------------------------------------------------------+
int OnInit()
{
   if(MaxLayers < 1)            MaxLayers = 1;
   if(MaxLayers > HARD_MAX_LAYERS) MaxLayers = HARD_MAX_LAYERS;
   if(SendRetries < 1)          SendRetries = 1;

   InitDefaultConfig(DIR_SHORT);
   InitDefaultConfig(DIR_LONG);

   ArrayResize(sTrkTicket, 0); ArrayResize(sTrkType, 0);
   ArrayResize(lTrkTicket, 0); ArrayResize(lTrkType, 0);

   basket[DIR_SHORT].fired = false; basket[DIR_SHORT].active = false; basket[DIR_SHORT].status = "BUILDING";
   basket[DIR_LONG].fired  = false; basket[DIR_LONG].active  = false; basket[DIR_LONG].status  = "BUILDING";
   basket[DIR_SHORT].lastLog = "---"; basket[DIR_LONG].lastLog = "---";

   // Re-derive any baskets that already exist (survive terminal restart).
   RederiveBasket(DIR_SHORT);
   RederiveBasket(DIR_LONG);

   // Builder edits whichever direction currently has a free slot.
   if(basket[DIR_SHORT].fired && !basket[DIR_LONG].fired) curDir = DIR_LONG;
   else                                                   curDir = DIR_SHORT;

   CreatePanel();
   LoadConfigToFields(curDir);
   UpdatePanel();

   Print("DCA Basket Manager started on ", Symbol(),
         " | ShortMagic=", DirMagic(DIR_SHORT), " LongMagic=", DirMagic(DIR_LONG),
         " | PipSize=", DoubleToString(PipSize(), Digits),
         " PipValue/lot=", DoubleToString(PipValuePerLot(), 2));
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   DeletePanel();
}

void InitDefaultConfig(int dir)
{
   cfg[dir].count            = 1;
   cfg[dir].tpTargetPips     = 4.0;
   cfg[dir].spreadBufferPips = 2.5;
   cfg[dir].fixedSL          = 0.0;
   for(int i = 0; i < HARD_MAX_LAYERS; i++)
   {
      cfg[dir].dist[i] = (i == 0 ? 0.0 : 10.0);
      cfg[dir].lots[i] = 0.01;
      cfg[dir].type[i] = DefaultLayerType(dir, i);
   }
}

int DefaultLayerType(int dir, int layerIndex)
{
   if(layerIndex == 0)
      return(dir == DIR_SHORT ? OP_SELL : OP_BUY);
   // SHORT walks price UP -> SellLimit above market; LONG walks price DOWN -> BuyLimit below market.
   return(dir == DIR_SHORT ? OP_SELLLIMIT : OP_BUYLIMIT);
}

//+------------------------------------------------------------------+
//| MAIN TICK                                                         |
//+------------------------------------------------------------------+
void OnTick()
{
   // Live fill-detection + weighted-average TP sync for both active baskets.
   ManageBasket(DIR_SHORT);
   ManageBasket(DIR_LONG);

   UpdatePanel();
}

//+------------------------------------------------------------------+
//| LIVE BASKET MANAGEMENT                                            |
//+------------------------------------------------------------------+
void ManageBasket(int dir)
{
   if(!basket[dir].active)
      return;

   DetectFillsAndSync(dir);
   CheckBasketComplete(dir);
}

//+------------------------------------------------------------------+
//| FILL DETECTION + RECOMPUTE-AND-SYNC                              |
//|                                                                   |
//| For every tracked ticket: a pending->market type transition with |
//| OrderCloseTime()==0 is a FILL. A ticket that vanishes or shows    |
//| OrderCloseTime()>0 without ever becoming a market position is a   |
//| CANCEL and is dropped from tracking (excluded from breakeven).    |
//+------------------------------------------------------------------+
void DetectFillsAndSync(int dir)
{
   bool fillHappened = false;

   if(dir == DIR_SHORT) fillHappened = ScanTracked(sTrkTicket, sTrkType, dir);
   else                 fillHappened = ScanTracked(lTrkTicket, lTrkType, dir);

   if(fillHappened)
      RecomputeAndSyncTP(dir);
}

// Returns true if at least one fill transition was detected this pass.
bool ScanTracked(int &tickets[], int &lastType[], int dir)
{
   bool fill = false;
   for(int i = ArraySize(tickets) - 1; i >= 0; i--)
   {
      int tk = tickets[i];

      if(!OrderSelect(tk, SELECT_BY_TICKET))
      {
         // Ticket no longer resolvable -> stop tracking it.
         TrkRemove(tickets, lastType, i);
         continue;
      }

      int      otype     = OrderType();
      datetime closeTime = OrderCloseTime();

      // Closed/cancelled -> drop from tracking. If it was an OPEN position that
      // closed (TP/SL/manual), CheckBasketComplete handles lifecycle end.
      if(closeTime > 0)
      {
         TrkRemove(tickets, lastType, i);
         continue;
      }

      bool wasPending = IsPendingType(lastType[i]);
      bool isMarket   = (otype == OP_BUY || otype == OP_SELL);

      if(wasPending && isMarket)
      {
         // FILL EVENT confirmed for this layer.
         fill = true;
         basket[dir].lastLog = StringConcatenate(DirName(dir), " fill: #", IntegerToString(tk),
                               " @ ", DoubleToString(OrderOpenPrice(), Digits));
         Print(basket[dir].lastLog);
      }

      lastType[i] = otype; // remember current state for next-tick transition checks
   }
   return(fill);
}

bool IsPendingType(int t)
{
   return(t == OP_BUYLIMIT || t == OP_BUYSTOP || t == OP_SELLLIMIT || t == OP_SELLSTOP);
}

//+------------------------------------------------------------------+
//| RECOMPUTE WEIGHTED-AVERAGE BREAKEVEN AND SYNC SHARED TP           |
//|                                                                   |
//|   BreakEven = Sum(Price_i * Lots_i) / Sum(Lots_i)  over all       |
//|              currently-OPEN positions in the basket.              |
//|                                                                   |
//|   SHORT: NewTP = BreakEven - (TPTarget + SpreadBuffer) * PipSize  |
//|   LONG : NewTP = BreakEven + (TPTarget + SpreadBuffer) * PipSize  |
//|                                                                   |
//| The new TP is applied to EVERY open position in the basket (incl. |
//| the one that just filled). The fixed SL is ALWAYS re-passed       |
//| unchanged -- it is never recalculated.                            |
//+------------------------------------------------------------------+
void RecomputeAndSyncTP(int dir)
{
   int    magic  = DirMagic(dir);
   int    opType = (dir == DIR_SHORT ? OP_SELL : OP_BUY);
   double sumPxL = 0.0;
   double sumL   = 0.0;

   for(int i = 0; i < OrdersTotal(); i++)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      if(OrderType() != opType)                        continue;
      sumPxL += OrderOpenPrice() * OrderLots();
      sumL   += OrderLots();
   }

   if(sumL <= 0.0)
      return; // no open positions yet

   double breakEven = sumPxL / sumL;
   double offset    = (basket[dir].tpTargetPips + basket[dir].spreadBufferPips) * PipSize();
   double newTP     = (dir == DIR_SHORT ? breakEven - offset : breakEven + offset);
   newTP = NormalizeDouble(newTP, Digits);

   int changed = 0, skipped = 0, failed = 0;
   for(int j = 0; j < OrdersTotal(); j++)
   {
      if(!OrderSelect(j, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      if(OrderType() != opType)                        continue;

      double curTP = OrderTakeProfit();
      if(MathAbs(curTP - newTP) < Point)
      {
         skipped++;
         continue;
      }

      // Freeze-level guard: skip modifies that are too close to market this tick.
      if(InsideFreezeLevel(OrderOpenPrice()))
      {
         skipped++;
         continue;
      }

      int    ticket   = OrderTicket();
      double openPrice = OrderOpenPrice();
      double oldTP     = curTP;

      if(ModifyWithRetry(ticket, openPrice, basket[dir].fixedSL, newTP))
      {
         changed++;
         Print(DirName(dir), " TP sync #", ticket,
               " | ", DoubleToString(oldTP, Digits), " -> ", DoubleToString(newTP, Digits),
               " | SL=", DoubleToString(basket[dir].fixedSL, Digits));
      }
      else
      {
         failed++;
         Print(DirName(dir), " TP sync FAILED #", ticket, " err=", GetLastError(),
               " target=", DoubleToString(newTP, Digits));
      }
   }

   basket[dir].lastLog = StringConcatenate(DirName(dir),
                          " SYNC BE=", DoubleToString(breakEven, Digits),
                          " TP=", DoubleToString(newTP, Digits),
                          " | chg=", changed, " skp=", skipped, " fail=", failed);
   Print(basket[dir].lastLog);
}

//+------------------------------------------------------------------+
//| BASKET COMPLETION / LIFECYCLE END                                |
//+------------------------------------------------------------------+
void CheckBasketComplete(int dir)
{
   if(!basket[dir].active)
      return;

   if(CountBasketOrders(dir, true) > 0 || CountBasketOrders(dir, false) > 0)
      return; // still has open positions or pendings

   // Nothing left -> free the slot for this direction.
   basket[dir].active  = false;
   basket[dir].fired   = false;
   basket[dir].status  = "COMPLETE";
   ClearTracking(dir);
   DelPersist(dir);
   Print(">>> ", DirName(dir), " BASKET COMPLETE on ", Symbol(), " - slot freed.");

   // Make the builder available again for this direction if both are now free.
   LoadConfigToFields(curDir);
}

// openOnly=true counts OP_BUY/OP_SELL; false counts pending orders.
int CountBasketOrders(int dir, bool openOnly)
{
   int magic = DirMagic(dir);
   int cnt   = 0;
   for(int i = 0; i < OrdersTotal(); i++)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      int t = OrderType();
      bool isOpen = (t == OP_BUY || t == OP_SELL);
      if(openOnly && isOpen)  cnt++;
      if(!openOnly && !isOpen) cnt++;
   }
   return(cnt);
}

//+------------------------------------------------------------------+
//| FIRE: validate -> send layer1 market + layers2..N pendings        |
//+------------------------------------------------------------------+
void FireBasket(int dir)
{
   SaveFieldsToConfig(dir);

   string err = "";
   if(!ValidateBasket(dir, err))
   {
      basket[dir].lastLog = "FIRE BLOCKED: " + err;
      Print(basket[dir].lastLog);
      return;
   }

   int magic = DirMagic(dir);
   basket[dir].fixedSL          = cfg[dir].fixedSL;
   basket[dir].tpTargetPips     = cfg[dir].tpTargetPips;
   basket[dir].spreadBufferPips = cfg[dir].spreadBufferPips;
   basket[dir].partialWarn      = false;

   double offset = (cfg[dir].tpTargetPips + cfg[dir].spreadBufferPips) * PipSize();

   double prices[HARD_MAX_LAYERS];
   ComputeLayerPrices(dir, prices);

   ClearTracking(dir);
   basket[dir].fired  = true;
   basket[dir].active = true;
   basket[dir].status = "ACTIVE";

   bool partial = false;
   for(int i = 0; i < cfg[dir].count; i++)
   {
      double lots  = cfg[dir].lots[i];
      int    otype = (i == 0 ? (dir == DIR_SHORT ? OP_SELL : OP_BUY) : cfg[dir].type[i]);
      double px    = prices[i];

      // Provisional TP from the layer's own price (overwritten on first fill-sync).
      double provTP = (dir == DIR_SHORT ? px - offset : px + offset);
      provTP = NormalizeDouble(provTP, Digits);

      int ticket = -1;
      if(i == 0)
         ticket = SendMarket(dir, otype, lots, cfg[dir].fixedSL, provTP);
      else
         ticket = SendPending(dir, otype, lots, px, cfg[dir].fixedSL, provTP);

      if(ticket > 0)
      {
         AddTracking(dir, ticket, otype);
         Print(DirName(dir), " layer ", (i + 1), " sent #", ticket,
               " ", OrderTypeName(otype), " @ ", DoubleToString(px, Digits),
               " lots=", DoubleToString(lots, 2));
      }
      else
      {
         // Stop firing further layers; leave sent orders for manual decision.
         partial = true;
         basket[dir].partialWarn = true;
         basket[dir].status = "STANDBY";
         basket[dir].lastLog = StringConcatenate("PARTIAL FIRE: layer ", (i + 1),
                                " failed err=", GetLastError(), ". Use Delete Basket.");
         Print(basket[dir].lastLog);
         break;
      }
   }

   PersistBasket(dir);

   if(!partial)
   {
      basket[dir].lastLog = StringConcatenate(DirName(dir), " basket fired: ",
                             cfg[dir].count, " layers, fixed SL=",
                             DoubleToString(cfg[dir].fixedSL, Digits));
      Print(basket[dir].lastLog);
      // Run an immediate sync so the layer-1 market position carries the
      // correct breakeven-based TP straight away.
      RecomputeAndSyncTP(dir);
   }

   // Switch the builder to the other direction if that slot is still free.
   if(!basket[1 - dir].fired)
   {
      curDir = 1 - dir;
      LoadConfigToFields(curDir);
   }
}

//+------------------------------------------------------------------+
//| VALIDATION (runs before any OrderSend)                            |
//+------------------------------------------------------------------+
bool ValidateBasket(int dir, string &err)
{
   // 1) Direction slot must be free.
   if(basket[dir].active || CountBasketOrders(dir, true) > 0 || CountBasketOrders(dir, false) > 0)
   {
      err = DirName(dir) + " basket already active on " + Symbol();
      return(false);
   }

   if(cfg[dir].count < 1)
   {
      err = "need at least 1 layer";
      return(false);
   }

   // 2) Lots positive everywhere; distances positive for layers >=2.
   for(int i = 0; i < cfg[dir].count; i++)
   {
      if(cfg[dir].lots[i] <= 0.0)
      {
         err = "layer " + IntegerToString(i + 1) + " lot must be > 0";
         return(false);
      }
      if(i >= 1 && cfg[dir].dist[i] <= 0.0)
      {
         err = "layer " + IntegerToString(i + 1) + " distance must be > 0";
         return(false);
      }
   }

   if(cfg[dir].fixedSL <= 0.0)
   {
      err = "fixed SL price must be set";
      return(false);
   }
   if(cfg[dir].tpTargetPips <= 0.0)
   {
      err = "TP target pips must be > 0";
      return(false);
   }

   double prices[HARD_MAX_LAYERS];
   ComputeLayerPrices(dir, prices);

   double stopLevel = MarketInfo(Symbol(), MODE_STOPLEVEL) * Point;
   double ask = MarketInfo(Symbol(), MODE_ASK);
   double bid = MarketInfo(Symbol(), MODE_BID);

   for(int j = 0; j < cfg[dir].count; j++)
   {
      double px    = prices[j];
      int    otype = (j == 0 ? (dir == DIR_SHORT ? OP_SELL : OP_BUY) : cfg[dir].type[j]);

      // 3) Fixed SL must be on the correct side of every order's price.
      if(dir == DIR_SHORT && cfg[dir].fixedSL <= px)
      {
         err = "SL must be ABOVE every SHORT order (layer " + IntegerToString(j + 1) + ")";
         return(false);
      }
      if(dir == DIR_LONG && cfg[dir].fixedSL >= px)
      {
         err = "SL must be BELOW every LONG order (layer " + IntegerToString(j + 1) + ")";
         return(false);
      }

      // 4) Pending orders must respect broker stop level and legal side.
      if(j >= 1 && stopLevel > 0.0)
      {
         double ref = 0.0;
         bool   ok  = true;
         if(otype == OP_SELLLIMIT) { ref = bid; ok = (px - ref) >= stopLevel; }      // above bid
         else if(otype == OP_SELLSTOP)  { ref = bid; ok = (ref - px) >= stopLevel; } // below bid
         else if(otype == OP_BUYLIMIT)  { ref = ask; ok = (ref - px) >= stopLevel; } // below ask
         else if(otype == OP_BUYSTOP)   { ref = ask; ok = (px - ref) >= stopLevel; } // above ask
         if(!ok)
         {
            err = StringConcatenate("layer ", (j + 1), " ", OrderTypeName(otype),
                   " price ", DoubleToString(px, Digits), " violates stop level/side");
            return(false);
         }
      }
   }
   return(true);
}

//+------------------------------------------------------------------+
//| Compute absolute price per layer from distances.                 |
//| Layer 1 anchor = current market (Bid for SHORT, Ask for LONG).   |
//| SHORT walks price UP per layer; LONG walks price DOWN per layer. |
//+------------------------------------------------------------------+
void ComputeLayerPrices(int dir, double &out[])
{
   double pip = PipSize();
   double anchor = (dir == DIR_SHORT ? MarketInfo(Symbol(), MODE_BID)
                                     : MarketInfo(Symbol(), MODE_ASK));
   out[0] = NormalizeDouble(anchor, Digits);
   double prev = anchor;
   for(int i = 1; i < cfg[dir].count; i++)
   {
      double px = (dir == DIR_SHORT ? prev + cfg[dir].dist[i] * pip
                                    : prev - cfg[dir].dist[i] * pip);
      out[i] = NormalizeDouble(px, Digits);
      prev   = px;
   }
   for(int k = cfg[dir].count; k < HARD_MAX_LAYERS; k++)
      out[k] = 0.0;
}

//+------------------------------------------------------------------+
//| ORDER SEND / MODIFY WITH BOUNDED RETRY                            |
//+------------------------------------------------------------------+
int SendMarket(int dir, int otype, double lots, double sl, double tp)
{
   for(int attempt = 0; attempt < SendRetries; attempt++)
   {
      RefreshRates();
      double price = (otype == OP_SELL ? MarketInfo(Symbol(), MODE_BID)
                                       : MarketInfo(Symbol(), MODE_ASK));
      price = NormalizeDouble(price, Digits);
      int ticket = OrderSend(Symbol(), otype, lots, price, Slippage,
                             NormalizeDouble(sl, Digits), NormalizeDouble(tp, Digits),
                             "DCAB_" + DirName(dir), DirMagic(dir), 0,
                             (otype == OP_SELL ? clrRed : clrBlue));
      if(ticket > 0)
         return(ticket);

      int err = GetLastError();
      Print("SendMarket attempt ", (attempt + 1), " failed err=", err);
      if(!IsTransientError(err))
         break;
      Sleep(200);
   }
   return(-1);
}

int SendPending(int dir, int otype, double lots, double price, double sl, double tp)
{
   for(int attempt = 0; attempt < SendRetries; attempt++)
   {
      RefreshRates();
      int ticket = OrderSend(Symbol(), otype, lots, NormalizeDouble(price, Digits), Slippage,
                             NormalizeDouble(sl, Digits), NormalizeDouble(tp, Digits),
                             "DCAB_" + DirName(dir), DirMagic(dir), 0, clrGray);
      if(ticket > 0)
         return(ticket);

      int err = GetLastError();
      Print("SendPending attempt ", (attempt + 1), " failed err=", err,
            " px=", DoubleToString(price, Digits));
      if(!IsTransientError(err))
         break;
      Sleep(200);
   }
   return(-1);
}

bool ModifyWithRetry(int ticket, double openPrice, double sl, double tp)
{
   for(int attempt = 0; attempt < SendRetries; attempt++)
   {
      if(OrderModify(ticket, NormalizeDouble(openPrice, Digits),
                     NormalizeDouble(sl, Digits), NormalizeDouble(tp, Digits), 0, clrYellow))
         return(true);

      int err = GetLastError();
      if(err == 1)        // ERR_NO_RESULT: nothing to change -> treat as success
         return(true);
      if(!IsTransientError(err))
         return(false);
      Sleep(150);
   }
   return(false);
}

bool IsTransientError(int err)
{
   // requote, off-quotes, price changed, busy, broker timeout, context busy.
   return(err == 4   || err == 6   || err == 128 || err == 129 ||
          err == 135 || err == 136 || err == 137 || err == 138 ||
          err == 146);
}

bool InsideFreezeLevel(double orderPrice)
{
   double freeze = MarketInfo(Symbol(), MODE_FREEZELEVEL) * Point;
   if(freeze <= 0.0)
      return(false);
   double ask = MarketInfo(Symbol(), MODE_ASK);
   double bid = MarketInfo(Symbol(), MODE_BID);
   return(MathAbs(orderPrice - ask) < freeze || MathAbs(orderPrice - bid) < freeze);
}

//+------------------------------------------------------------------+
//| DELETE BASKET: cancel pendings + close open positions            |
//+------------------------------------------------------------------+
void DeleteBasket(int dir)
{
   int magic = DirMagic(dir);

   // Several passes because OrdersTotal() shifts as we close/delete.
   for(int pass = 0; pass < 10; pass++)
   {
      bool didSomething = false;
      for(int i = OrdersTotal() - 1; i >= 0; i--)
      {
         if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
         if(OrderSymbol() != Symbol())                   continue;
         if(OrderMagicNumber() != magic)                 continue;

         int t = OrderType();
         if(t == OP_BUY)
         {
            if(OrderClose(OrderTicket(), OrderLots(),
                          NormalizeDouble(MarketInfo(Symbol(), MODE_BID), Digits), Slippage, clrAqua))
               didSomething = true;
         }
         else if(t == OP_SELL)
         {
            if(OrderClose(OrderTicket(), OrderLots(),
                          NormalizeDouble(MarketInfo(Symbol(), MODE_ASK), Digits), Slippage, clrAqua))
               didSomething = true;
         }
         else
         {
            if(OrderDelete(OrderTicket()))
               didSomething = true;
         }
      }
      if(!didSomething)
         break;
   }

   ClearTracking(dir);
   DelPersist(dir);
   basket[dir].active  = false;
   basket[dir].fired   = false;
   basket[dir].status  = "BUILDING";
   basket[dir].lastLog = DirName(dir) + " basket deleted - slot freed.";
   Print(basket[dir].lastLog);

   curDir = dir;
   LoadConfigToFields(curDir);
}

//+------------------------------------------------------------------+
//| RE-DERIVE basket membership from magic on init / restart         |
//+------------------------------------------------------------------+
void RederiveBasket(int dir)
{
   int magic = DirMagic(dir);
   ClearTracking(dir);

   bool any = false;
   for(int i = 0; i < OrdersTotal(); i++)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      AddTracking(dir, OrderTicket(), OrderType());
      any = true;
   }

   if(any)
   {
      basket[dir].fired  = true;
      basket[dir].active = true;
      basket[dir].status = "ACTIVE";
      RestoreBasket(dir); // pull persisted SL / TP params
      Print(DirName(dir), " basket re-derived from open orders on ", Symbol());
   }
}

//+------------------------------------------------------------------+
//| STATE PERSISTENCE (survive terminal restart)                     |
//+------------------------------------------------------------------+
string GVKey(int dir, string field)
{
   return(StringConcatenate("DCAB_", Symbol(), "_", DirMagic(dir), "_", field));
}

void PersistBasket(int dir)
{
   GlobalVariableSet(GVKey(dir, "SL"),  basket[dir].fixedSL);
   GlobalVariableSet(GVKey(dir, "TP"),  basket[dir].tpTargetPips);
   GlobalVariableSet(GVKey(dir, "SPB"), basket[dir].spreadBufferPips);
}

void DelPersist(int dir)
{
   if(GlobalVariableCheck(GVKey(dir, "SL")))  GlobalVariableDel(GVKey(dir, "SL"));
   if(GlobalVariableCheck(GVKey(dir, "TP")))  GlobalVariableDel(GVKey(dir, "TP"));
   if(GlobalVariableCheck(GVKey(dir, "SPB"))) GlobalVariableDel(GVKey(dir, "SPB"));
}

void RestoreBasket(int dir)
{
   if(GlobalVariableCheck(GVKey(dir, "SL")))
   {
      basket[dir].fixedSL          = GlobalVariableGet(GVKey(dir, "SL"));
      basket[dir].tpTargetPips     = GlobalVariableGet(GVKey(dir, "TP"));
      basket[dir].spreadBufferPips = GlobalVariableGet(GVKey(dir, "SPB"));
   }
   else
   {
      // Fall back to current builder config so sync can still run.
      basket[dir].fixedSL          = cfg[dir].fixedSL;
      basket[dir].tpTargetPips     = cfg[dir].tpTargetPips;
      basket[dir].spreadBufferPips = cfg[dir].spreadBufferPips;
   }
}

//+------------------------------------------------------------------+
//| TRACKING ARRAY HELPERS                                            |
//+------------------------------------------------------------------+
void AddTracking(int dir, int ticket, int otype)
{
   if(dir == DIR_SHORT) TrkAdd(sTrkTicket, sTrkType, ticket, otype);
   else                 TrkAdd(lTrkTicket, lTrkType, ticket, otype);
}

void ClearTracking(int dir)
{
   if(dir == DIR_SHORT) { ArrayResize(sTrkTicket, 0); ArrayResize(sTrkType, 0); }
   else                 { ArrayResize(lTrkTicket, 0); ArrayResize(lTrkType, 0); }
}

void TrkAdd(int &tickets[], int &types[], int ticket, int otype)
{
   int sz = ArraySize(tickets);
   ArrayResize(tickets, sz + 1);
   ArrayResize(types,   sz + 1);
   tickets[sz] = ticket;
   types[sz]   = otype;
}

void TrkRemove(int &tickets[], int &types[], int index)
{
   int sz = ArraySize(tickets);
   for(int i = index; i < sz - 1; i++)
   {
      tickets[i] = tickets[i + 1];
      types[i]   = types[i + 1];
   }
   ArrayResize(tickets, sz - 1);
   ArrayResize(types,   sz - 1);
}

//+------------------------------------------------------------------+
//| AGGREGATE HELPERS FOR PANEL                                       |
//+------------------------------------------------------------------+
double BasketBreakEven(int dir)
{
   int    magic  = DirMagic(dir);
   int    opType = (dir == DIR_SHORT ? OP_SELL : OP_BUY);
   double sumPxL = 0.0, sumL = 0.0;
   for(int i = 0; i < OrdersTotal(); i++)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      if(OrderType() != opType)                        continue;
      sumPxL += OrderOpenPrice() * OrderLots();
      sumL   += OrderLots();
   }
   if(sumL <= 0.0) return(0.0);
   return(sumPxL / sumL);
}

double BasketLots(int dir, bool openOnly)
{
   int    magic = DirMagic(dir);
   double sum   = 0.0;
   for(int i = 0; i < OrdersTotal(); i++)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      int t = OrderType();
      bool isOpen = (t == OP_BUY || t == OP_SELL);
      if(openOnly && isOpen)   sum += OrderLots();
      if(!openOnly && !isOpen) sum += OrderLots();
   }
   return(sum);
}

double BasketFloatingPL(int dir)
{
   int    magic = DirMagic(dir);
   double pl    = 0.0;
   for(int i = 0; i < OrdersTotal(); i++)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      int t = OrderType();
      if(t == OP_BUY || t == OP_SELL)
         pl += OrderProfit() + OrderSwap() + OrderCommission();
   }
   return(pl);
}

double CurrentSharedTP(int dir)
{
   int    magic  = DirMagic(dir);
   int    opType = (dir == DIR_SHORT ? OP_SELL : OP_BUY);
   for(int i = 0; i < OrdersTotal(); i++)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol() != Symbol())                   continue;
      if(OrderMagicNumber() != magic)                 continue;
      if(OrderType() != opType)                        continue;
      return(OrderTakeProfit());
   }
   return(0.0);
}

//+------------------------------------------------------------------+
//| CONFIG <-> PANEL FIELD SYNC                                       |
//+------------------------------------------------------------------+
void SaveFieldsToConfig(int dir)
{
   cfg[dir].tpTargetPips     = ReadEditDouble(PREFIX + "TP",  cfg[dir].tpTargetPips);
   cfg[dir].spreadBufferPips = ReadEditDouble(PREFIX + "SPB", cfg[dir].spreadBufferPips);
   cfg[dir].fixedSL          = ReadEditDouble(PREFIX + "SL",  cfg[dir].fixedSL);

   for(int i = 0; i < cfg[dir].count; i++)
   {
      if(i >= 1)
         cfg[dir].dist[i] = ReadEditDouble(PREFIX + "DIST" + IntegerToString(i), cfg[dir].dist[i]);
      cfg[dir].lots[i] = ReadEditDouble(PREFIX + "LOTS" + IntegerToString(i), cfg[dir].lots[i]);
   }
}

void LoadConfigToFields(int dir)
{
   SetEditText(PREFIX + "TP",  DoubleToString(cfg[dir].tpTargetPips, 2));
   SetEditText(PREFIX + "SPB", DoubleToString(cfg[dir].spreadBufferPips, 2));
   SetEditText(PREFIX + "SL",  cfg[dir].fixedSL > 0 ? DoubleToString(cfg[dir].fixedSL, Digits) : "");

   for(int i = 0; i < MaxLayers; i++)
   {
      bool used = (i < cfg[dir].count);
      if(i == 0)
         SetEditText(PREFIX + "DIST" + IntegerToString(i), "MKT");
      else
         SetEditText(PREFIX + "DIST" + IntegerToString(i), used ? DoubleToString(cfg[dir].dist[i], 1) : "");
      SetEditText(PREFIX + "LOTS" + IntegerToString(i), used ? DoubleToString(cfg[dir].lots[i], 2) : "");
      SetButtonText(PREFIX + "TYPE" + IntegerToString(i),
                    i == 0 ? "MARKET " + (dir == DIR_SHORT ? "SELL" : "BUY")
                           : OrderTypeName(cfg[dir].type[i]));
   }
}

double ReadEditDouble(string name, double fallback)
{
   string s = ObjectGetString(0, name, OBJPROP_TEXT);
   StringTrimLeft(s); StringTrimRight(s);
   if(s == "" || s == "MKT")
      return(fallback);
   double v = StringToDouble(s);
   return(v);
}

//+------------------------------------------------------------------+
//| ORDER-TYPE NAMING / CYCLING                                       |
//+------------------------------------------------------------------+
string OrderTypeName(int t)
{
   switch(t)
   {
      case OP_BUY:       return("BUY");
      case OP_SELL:      return("SELL");
      case OP_BUYLIMIT:  return("BUYLIMIT");
      case OP_SELLLIMIT: return("SELLLIMIT");
      case OP_BUYSTOP:   return("BUYSTOP");
      case OP_SELLSTOP:  return("SELLSTOP");
   }
   return("?");
}

int CyclePendingType(int t)
{
   // Order: SELLLIMIT -> SELLSTOP -> BUYLIMIT -> BUYSTOP -> (loop)
   switch(t)
   {
      case OP_SELLLIMIT: return(OP_SELLSTOP);
      case OP_SELLSTOP:  return(OP_BUYLIMIT);
      case OP_BUYLIMIT:  return(OP_BUYSTOP);
      case OP_BUYSTOP:   return(OP_SELLLIMIT);
   }
   return(OP_SELLLIMIT);
}

//+------------------------------------------------------------------+
//| CHART EVENTS                                                      |
//+------------------------------------------------------------------+
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
{
   if(id == CHARTEVENT_OBJECT_ENDEDIT)
   {
      // Persist edits into config for the direction being built and refresh preview.
      SaveFieldsToConfig(curDir);
      UpdatePanel();
      return;
   }

   if(id != CHARTEVENT_OBJECT_CLICK)
      return;

   // Direction toggle (only to a non-fired slot).
   if(sparam == PREFIX + "BTN_SHORT" || sparam == PREFIX + "BTN_LONG")
   {
      int want = (sparam == PREFIX + "BTN_SHORT") ? DIR_SHORT : DIR_LONG;
      ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      if(!basket[want].fired)
      {
         SaveFieldsToConfig(curDir);
         curDir = want;
         LoadConfigToFields(curDir);
      }
      else
      {
         basket[curDir].lastLog = DirName(want) + " slot is locked (basket active).";
      }
      UpdatePanel();
      return;
   }

   // Add / Remove layer (for the direction currently being built).
   if(sparam == PREFIX + "BTN_ADD")
   {
      ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      if(!basket[curDir].fired && cfg[curDir].count < MaxLayers)
      {
         SaveFieldsToConfig(curDir);
         int n = cfg[curDir].count;
         cfg[curDir].dist[n] = 10.0;
         cfg[curDir].lots[n] = 0.01;
         cfg[curDir].type[n] = DefaultLayerType(curDir, n);
         cfg[curDir].count++;
         LoadConfigToFields(curDir);
      }
      UpdatePanel();
      return;
   }
   if(sparam == PREFIX + "BTN_REM")
   {
      ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      if(!basket[curDir].fired && cfg[curDir].count > 1)
      {
         SaveFieldsToConfig(curDir);
         cfg[curDir].count--;
         LoadConfigToFields(curDir);
      }
      UpdatePanel();
      return;
   }

   // Per-layer order-type cycle buttons.
   for(int i = 1; i < MaxLayers; i++)
   {
      if(sparam == PREFIX + "TYPE" + IntegerToString(i))
      {
         ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
         if(!basket[curDir].fired && i < cfg[curDir].count)
         {
            SaveFieldsToConfig(curDir);
            cfg[curDir].type[i] = CyclePendingType(cfg[curDir].type[i]);
            LoadConfigToFields(curDir);
         }
         UpdatePanel();
         return;
      }
   }

   // FIRE.
   if(sparam == PREFIX + "BTN_FIRE")
   {
      ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      FireBasket(curDir);
      UpdatePanel();
      return;
   }

   // Delete baskets (per direction).
   if(sparam == PREFIX + "BTN_DELS")
   {
      ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      DeleteBasket(DIR_SHORT);
      UpdatePanel();
      return;
   }
   if(sparam == PREFIX + "BTN_DELL")
   {
      ObjectSetInteger(0, sparam, OBJPROP_STATE, false);
      DeleteBasket(DIR_LONG);
      UpdatePanel();
      return;
   }
}

//+------------------------------------------------------------------+
//| PANEL RENDERING                                                  |
//+------------------------------------------------------------------+
void CreatePanel()
{
   int rowH   = 22;
   int top    = 10;
   int height = top + 150 + MaxLayers * rowH + 180;

   MakeRect(PREFIX + "BG", 0, 0, PanelW, height, C'12,16,22', C'40,55,75');

   MakeLabel(PREFIX + "TITLE", "DCA BASKET MANAGER  -  Synced Weighted-Avg TP", 12, top, clrGold, 10);
   MakeLabel(PREFIX + "SYM", "", 12, top + 16, clrSilver, 8);

   // Direction toggle
   int dy = top + 34;
   MakeButton(PREFIX + "BTN_SHORT", "SHORT", 12,  dy, 100, 20, C'90,30,40');
   MakeButton(PREFIX + "BTN_LONG",  "LONG",  118, dy, 100, 20, C'30,70,45');
   MakeLabel(PREFIX + "BUILDLBL", "Building:", 230, dy + 3, clrSilver, 8);

   // Basket-level settings
   int sy = dy + 26;
   MakeLabel(PREFIX + "LTP",  "TP pips",     12,  sy, clrSilver, 8);
   MakeEdit (PREFIX + "TP",   "4",           70,  sy - 2, 50, 18);
   MakeLabel(PREFIX + "LSPB", "Spread buf",  130, sy, clrSilver, 8);
   MakeEdit (PREFIX + "SPB",  "2.5",         205, sy - 2, 50, 18);
   MakeLabel(PREFIX + "LSL",  "Fixed SL",    265, sy, clrSilver, 8);
   MakeEdit (PREFIX + "SL",   "",            325, sy - 2, 90, 18);

   // Layer table header
   int hy = sy + 24;
   MakeLabel(PREFIX + "H_L",   "Layer",    12,  hy, clrGray, 8);
   MakeLabel(PREFIX + "H_D",   "Dist(pip)",60,  hy, clrGray, 8);
   MakeLabel(PREFIX + "H_LOT", "Lots",     130, hy, clrGray, 8);
   MakeLabel(PREFIX + "H_T",   "Type",     185, hy, clrGray, 8);
   MakeLabel(PREFIX + "H_P",   "Price",    300, hy, clrGray, 8);

   int rowTop = hy + 16;
   for(int i = 0; i < MaxLayers; i++)
   {
      int y = rowTop + i * rowH;
      MakeLabel (PREFIX + "ROW" + IntegerToString(i), IntegerToString(i + 1), 16, y + 2, clrWhite, 8);
      MakeEdit  (PREFIX + "DIST" + IntegerToString(i), "", 60, y, 60, 18);
      MakeEdit  (PREFIX + "LOTS" + IntegerToString(i), "", 128, y, 50, 18);
      MakeButton(PREFIX + "TYPE" + IntegerToString(i), "", 184, y, 108, 18, C'40,40,70');
      MakeLabel (PREFIX + "PRV" + IntegerToString(i), "-", 300, y + 2, clrAqua, 8);
   }

   int by = rowTop + MaxLayers * rowH + 4;
   MakeButton(PREFIX + "BTN_ADD",  "+ Layer", 12,  by, 70, 20, C'30,50,80');
   MakeButton(PREFIX + "BTN_REM",  "- Layer", 86,  by, 70, 20, C'60,40,40');
   MakeButton(PREFIX + "BTN_FIRE", "FIRE",    300, by, 110, 22, C'150,90,0');

   int my = by + 28;
   MakeLabel(PREFIX + "MON_S", "", 12, my,      clrTomato, 8);
   MakeLabel(PREFIX + "MON_S2","", 12, my + 14, clrTomato, 8);
   MakeLabel(PREFIX + "MON_L", "", 12, my + 32, clrLightGreen, 8);
   MakeLabel(PREFIX + "MON_L2","", 12, my + 46, clrLightGreen, 8);
   MakeLabel(PREFIX + "LOG",   "", 12, my + 64, C'200,200,140', 8);
   MakeLabel(PREFIX + "PIPV",  "", 12, my + 78, clrSilver, 8);

   MakeButton(PREFIX + "BTN_DELS", "Del SHORT", 300, my,      110, 18, C'90,30,40');
   MakeButton(PREFIX + "BTN_DELL", "Del LONG",  300, my + 22, 110, 18, C'30,70,45');
}

void UpdatePanel()
{
   SetLabelText(PREFIX + "SYM", StringConcatenate(Symbol(), "  Digits=", Digits,
                " PipSize=", DoubleToString(PipSize(), Digits)));

   // Direction toggle highlight.
   ObjectSetInteger(0, PREFIX + "BTN_SHORT", OBJPROP_BGCOLOR,
                    curDir == DIR_SHORT ? C'150,40,55' : C'70,30,38');
   ObjectSetInteger(0, PREFIX + "BTN_LONG", OBJPROP_BGCOLOR,
                    curDir == DIR_LONG ? C'40,110,70' : C'30,60,42');
   SetLabelText(PREFIX + "BUILDLBL", "Building: " + DirName(curDir) +
                (basket[curDir].fired ? " (locked)" : ""));

   // Live price previews for the direction being built.
   double prices[HARD_MAX_LAYERS];
   ComputeLayerPrices(curDir, prices);
   for(int i = 0; i < MaxLayers; i++)
   {
      bool used = (i < cfg[curDir].count);
      SetLabelText(PREFIX + "PRV" + IntegerToString(i),
                   used ? DoubleToString(prices[i], Digits) : "-");
      // dim unused rows
      color rc = used ? clrAqua : C'60,60,60';
      ObjectSetInteger(0, PREFIX + "PRV" + IntegerToString(i), OBJPROP_COLOR, rc);
   }

   UpdateMonitorLine(DIR_SHORT, PREFIX + "MON_S", PREFIX + "MON_S2");
   UpdateMonitorLine(DIR_LONG,  PREFIX + "MON_L", PREFIX + "MON_L2");

   string log = "S: " + basket[DIR_SHORT].lastLog + "   |   L: " + basket[DIR_LONG].lastLog;
   if(StringLen(log) > 90) log = StringSubstr(log, 0, 90);
   SetLabelText(PREFIX + "LOG", log);

   SetLabelText(PREFIX + "PIPV", StringConcatenate("Pip value/lot = ",
                DoubleToString(PipValuePerLot(), 2), " ", AccountCurrency(),
                "   (cent-lot safe; lots passed through)"));
}

void UpdateMonitorLine(int dir, string line1, string line2)
{
   if(!basket[dir].active)
   {
      SetLabelText(line1, DirName(dir) + ": " + (basket[dir].status == "" ? "BUILDING" : basket[dir].status)
                   + " (slot free)");
      SetLabelText(line2, "");
      return;
   }

   double be   = BasketBreakEven(dir);
   double tp   = CurrentSharedTP(dir);
   double flot = BasketLots(dir, true);
   double plot = BasketLots(dir, false);
   double pl   = BasketFloatingPL(dir);

   SetLabelText(line1, StringConcatenate(DirName(dir), " ", basket[dir].status,
                " | filled ", DoubleToString(flot, 2), " lot  pending ", DoubleToString(plot, 2), " lot"));
   SetLabelText(line2, StringConcatenate("  BE=", be > 0 ? DoubleToString(be, Digits) : "-",
                " TP=", tp > 0 ? DoubleToString(tp, Digits) : "-",
                " SL=", DoubleToString(basket[dir].fixedSL, Digits),
                " P/L=", DoubleToString(pl, 2), " ", AccountCurrency()));
}

//+------------------------------------------------------------------+
//| LOW-LEVEL OBJECT HELPERS                                          |
//+------------------------------------------------------------------+
void MakeRect(string nm, int x, int y, int w, int h, color bg, color brd)
{
   if(ObjectFind(0, nm) < 0)
      ObjectCreate(0, nm, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, nm, OBJPROP_CORNER,    PanelCorner);
   ObjectSetInteger(0, nm, OBJPROP_XDISTANCE, PanelX + x);
   ObjectSetInteger(0, nm, OBJPROP_YDISTANCE, PanelY + y);
   ObjectSetInteger(0, nm, OBJPROP_XSIZE,     w);
   ObjectSetInteger(0, nm, OBJPROP_YSIZE,     h);
   ObjectSetInteger(0, nm, OBJPROP_BGCOLOR,   bg);
   ObjectSetInteger(0, nm, OBJPROP_COLOR,     brd);
   ObjectSetInteger(0, nm, OBJPROP_BACK,      false);
   ObjectSetInteger(0, nm, OBJPROP_SELECTABLE,false);
}

void MakeLabel(string nm, string txt, int x, int y, color c, int sz)
{
   if(ObjectFind(0, nm) < 0)
      ObjectCreate(0, nm, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, nm, OBJPROP_CORNER,    PanelCorner);
   ObjectSetInteger(0, nm, OBJPROP_XDISTANCE, PanelX + x);
   ObjectSetInteger(0, nm, OBJPROP_YDISTANCE, PanelY + y);
   ObjectSetString (0, nm, OBJPROP_TEXT,      txt);
   ObjectSetInteger(0, nm, OBJPROP_COLOR,     c);
   ObjectSetInteger(0, nm, OBJPROP_FONTSIZE,  sz);
   ObjectSetInteger(0, nm, OBJPROP_SELECTABLE,false);
}

void MakeEdit(string nm, string txt, int x, int y, int w, int h)
{
   if(ObjectFind(0, nm) < 0)
      ObjectCreate(0, nm, OBJ_EDIT, 0, 0, 0);
   ObjectSetInteger(0, nm, OBJPROP_CORNER,     PanelCorner);
   ObjectSetInteger(0, nm, OBJPROP_XDISTANCE,  PanelX + x);
   ObjectSetInteger(0, nm, OBJPROP_YDISTANCE,  PanelY + y);
   ObjectSetInteger(0, nm, OBJPROP_XSIZE,      w);
   ObjectSetInteger(0, nm, OBJPROP_YSIZE,      h);
   ObjectSetString (0, nm, OBJPROP_TEXT,       txt);
   ObjectSetInteger(0, nm, OBJPROP_COLOR,      clrWhite);
   ObjectSetInteger(0, nm, OBJPROP_BGCOLOR,    C'20,26,34');
   ObjectSetInteger(0, nm, OBJPROP_BORDER_COLOR, C'60,75,95');
   ObjectSetInteger(0, nm, OBJPROP_FONTSIZE,   8);
   ObjectSetInteger(0, nm, OBJPROP_ALIGN,      ALIGN_LEFT);
}

void MakeButton(string nm, string txt, int x, int y, int w, int h, color bg)
{
   if(ObjectFind(0, nm) < 0)
      ObjectCreate(0, nm, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, nm, OBJPROP_CORNER,       PanelCorner);
   ObjectSetInteger(0, nm, OBJPROP_XDISTANCE,    PanelX + x);
   ObjectSetInteger(0, nm, OBJPROP_YDISTANCE,    PanelY + y);
   ObjectSetInteger(0, nm, OBJPROP_XSIZE,        w);
   ObjectSetInteger(0, nm, OBJPROP_YSIZE,        h);
   ObjectSetString (0, nm, OBJPROP_TEXT,         txt);
   ObjectSetInteger(0, nm, OBJPROP_COLOR,        clrWhite);
   ObjectSetInteger(0, nm, OBJPROP_BGCOLOR,      bg);
   ObjectSetInteger(0, nm, OBJPROP_BORDER_COLOR, C'80,80,90');
   ObjectSetInteger(0, nm, OBJPROP_FONTSIZE,     8);
}

void SetLabelText(string nm, string txt)
{
   if(ObjectFind(0, nm) >= 0)
      ObjectSetString(0, nm, OBJPROP_TEXT, txt);
}

void SetEditText(string nm, string txt)
{
   if(ObjectFind(0, nm) >= 0)
      ObjectSetString(0, nm, OBJPROP_TEXT, txt);
}

void SetButtonText(string nm, string txt)
{
   if(ObjectFind(0, nm) >= 0)
      ObjectSetString(0, nm, OBJPROP_TEXT, txt);
}

void DeletePanel()
{
   ObjectsDeleteAll(0, PREFIX);
}
//+------------------------------------------------------------------+

//+------------------------------------------------------------------+
//|                                            SignalBridge_v1.0.mq5 |
//|  Phase 2 bridge: Supertrend flip alerts -> Telegram (background) |
//|  Optional: live account+price JSON push -> Firebase (Step 2)     |
//|  Attach to ANY one chart (e.g. XAUUSD H1). Timer-based.          |
//+------------------------------------------------------------------+
#property copyright "Ankush / SignalBridge"
#property version   "1.00"
#property strict

//=== INPUTS =========================================================
input group "--- Symbols & Signal ---"
input string  Inp_Symbols        = "XAUUSD,EURUSD,GBPUSD,USDJPY,AUDUSD,USDCAD"; // Symbols (comma separated, broker names)
input ENUM_TIMEFRAMES Inp_TF     = PERIOD_H1;   // Signal timeframe
input int     Inp_ATR_Period     = 10;          // Supertrend ATR period
input double  Inp_ATR_Mult       = 3.0;         // Supertrend multiplier

input group "--- Telegram ---"
input string  Inp_TG_Token       = "";          // Bot token (from @BotFather)
input string  Inp_TG_ChatID      = "";          // Your chat ID
input bool    Inp_TG_StartupMsg  = true;        // Send test message on start
input bool    Inp_AccountSummary = true;        // Periodic account summary
input int     Inp_SummaryHours   = 4;           // Summary every X hours

input group "--- Firebase (Step 2, optional) ---"
input string  Inp_FB_URL         = "";          // e.g. https://xxxx-default-rtdb.firebaseio.com (blank = off)
input int     Inp_FB_PushSec     = 10;          // Push interval seconds

input group "--- Engine ---"
input int     Inp_TimerSec       = 10;          // Check interval seconds

//=== STATE ==========================================================
string   g_syms[];
int      g_lastDir[];        // +1 / -1 / 0 unknown
datetime g_lastSummary = 0;
datetime g_lastPush    = 0;

//=== HELPERS ========================================================
void SplitSymbols()
{
   string s = Inp_Symbols;
   StringReplace(s, " ", "");
   int cnt = StringSplit(s, ',', g_syms);
   ArrayResize(g_lastDir, cnt);
   for(int i=0;i<cnt;i++) g_lastDir[i]=0;
}

//--- Supertrend on CLOSED bars (Wilder ATR) -------------------------
bool CalcST(const string sym, int &dir, double &line, int &flipAgo, double &lastClose)
{
   MqlRates r[];
   ArraySetAsSeries(r, false);                    // r[0] = oldest
   int n = CopyRates(sym, Inp_TF, 0, 320, r);
   if(n < Inp_ATR_Period + 10) return false;
   n = n - 1;                                     // drop forming bar -> use closed bars only

   double tr[], atr[], up[], dn[];
   int dirA[];
   ArrayResize(tr,n); ArrayResize(atr,n); ArrayResize(up,n); ArrayResize(dn,n); ArrayResize(dirA,n);

   for(int i=1;i<n;i++)
   {
      double hl = r[i].high - r[i].low;
      double hc = MathAbs(r[i].high - r[i-1].close);
      double lc = MathAbs(r[i].low  - r[i-1].close);
      tr[i] = MathMax(hl, MathMax(hc, lc));
   }
   double s=0; for(int i=1;i<=Inp_ATR_Period;i++) s+=tr[i];
   atr[Inp_ATR_Period] = s/Inp_ATR_Period;
   for(int i=Inp_ATR_Period+1;i<n;i++)
      atr[i] = (atr[i-1]*(Inp_ATR_Period-1)+tr[i])/Inp_ATR_Period;

   for(int i=Inp_ATR_Period;i<n;i++)
   {
      double mid=(r[i].high+r[i].low)/2.0;
      double bu = mid + Inp_ATR_Mult*atr[i];
      double bl = mid - Inp_ATR_Mult*atr[i];
      if(i>Inp_ATR_Period)
      {
         up[i] = (bu<up[i-1] || r[i-1].close>up[i-1]) ? bu : up[i-1];
         dn[i] = (bl>dn[i-1] || r[i-1].close<dn[i-1]) ? bl : dn[i-1];
         if(r[i].close > up[i-1])      dirA[i]= 1;
         else if(r[i].close < dn[i-1]) dirA[i]=-1;
         else                          dirA[i]=dirA[i-1];
      }
      else { up[i]=bu; dn[i]=bl; dirA[i]=1; }
   }
   int last=n-1;
   flipAgo=0;
   for(int i=last;i>Inp_ATR_Period;i--){ if(dirA[i]!=dirA[i-1]) break; flipAgo++; }
   dir       = dirA[last];
   line      = (dir==1) ? dn[last] : up[last];
   lastClose = r[last].close;
   return true;
}

//--- Telegram --------------------------------------------------------
string JsonEscape(string t)
{
   StringReplace(t,"\\","\\\\"); StringReplace(t,"\"","\\\"");
   StringReplace(t,"\n","\\n");
   return t;
}
bool HttpPost(const string url, const string body)
{
   char data[], result[]; string rh;
   int len = StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8) - 1;
   if(len<0) len=0;
   ArrayResize(data, len);
   ResetLastError();
   int code = WebRequest("POST", url, "Content-Type: application/json\r\n", 8000, data, result, rh);
   if(code==-1){ Print("WebRequest error ", GetLastError(), " -> URL allowlist check karo (Tools>Options>Expert Advisors)"); return false; }
   if(code<200 || code>299){ Print("HTTP ", code, ": ", CharArrayToString(result)); return false; }
   return true;
}
bool HttpPut(const string url, const string body)
{
   char data[], result[]; string rh;
   int len = StringToCharArray(body, data, 0, WHOLE_ARRAY, CP_UTF8) - 1;
   if(len<0) len=0;
   ArrayResize(data, len);
   ResetLastError();
   int code = WebRequest("PUT", url, "Content-Type: application/json\r\n", 8000, data, result, rh);
   if(code==-1){ Print("WebRequest error ", GetLastError()); return false; }
   return (code>=200 && code<=299);
}
bool SendTelegram(string text)
{
   if(Inp_TG_Token=="" || Inp_TG_ChatID=="") return false;
   string url  = "https://api.telegram.org/bot"+Inp_TG_Token+"/sendMessage";
   string body = "{\"chat_id\":\""+Inp_TG_ChatID+"\",\"text\":\""+JsonEscape(text)+"\"}";
   return HttpPost(url, body);
}

//--- Account summary -------------------------------------------------
string AccountText()
{
   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   double eq  = AccountInfoDouble(ACCOUNT_EQUITY);
   double pnl = eq - bal;
   int pos = PositionsTotal();
   return StringFormat("💼 Account\nBalance: %.2f\nEquity: %.2f\nFloating: %+.2f\nPositions: %d", bal, eq, pnl, pos);
}

//=== LIFECYCLE ======================================================
int OnInit()
{
   SplitSymbols();
   // init directions WITHOUT alert (no spam on restart)
   for(int i=0;i<ArraySize(g_syms);i++)
   {
      int d; double l; int f; double c;
      if(CalcST(g_syms[i], d, l, f, c)) g_lastDir[i]=d;
   }
   EventSetTimer(MathMax(5, Inp_TimerSec));
   if(Inp_TG_StartupMsg)
      SendTelegram("✅ SignalBridge v1.0 online\n"+IntegerToString(ArraySize(g_syms))+" symbols · "+EnumToString(Inp_TF)+"\n"+AccountText());
   Print("SignalBridge started: ", ArraySize(g_syms), " symbols");
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason){ EventKillTimer(); }

void OnTimer()
{
   //--- flip detection
   for(int i=0;i<ArraySize(g_syms);i++)
   {
      int d; double line; int flip; double cl;
      if(!CalcST(g_syms[i], d, line, flip, cl)) continue;
      if(g_lastDir[i]!=0 && d!=g_lastDir[i])
      {
         double px = SymbolInfoDouble(g_syms[i], SYMBOL_BID);
         string dirTxt = (d==1) ? "BUY ▲" : "SELL ▼";
         SendTelegram("🔔 "+g_syms[i]+" "+EnumToString(Inp_TF)+" flip\n→ "+dirTxt+
                      "\nPrice: "+DoubleToString(px,(int)SymbolInfoInteger(g_syms[i],SYMBOL_DIGITS))+
                      "\nST line: "+DoubleToString(line,(int)SymbolInfoInteger(g_syms[i],SYMBOL_DIGITS)));
      }
      g_lastDir[i]=d;
   }
   //--- periodic account summary
   if(Inp_AccountSummary && Inp_SummaryHours>0 &&
      TimeCurrent()-g_lastSummary >= Inp_SummaryHours*3600)
   {
      g_lastSummary = TimeCurrent();
      SendTelegram(AccountText());
   }
   //--- Firebase push (Step 2)
   if(Inp_FB_URL!="" && TimeCurrent()-g_lastPush >= Inp_FB_PushSec)
   {
      g_lastPush = TimeCurrent();
      PushFirebase();
   }
}

//--- Firebase JSON push ----------------------------------------------
void PushFirebase()
{
   string j = "{\"ts\":"+IntegerToString((long)TimeCurrent())+",";
   j += "\"account\":{\"bal\":"+DoubleToString(AccountInfoDouble(ACCOUNT_BALANCE),2)+
        ",\"eq\":"+DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY),2)+
        ",\"pos\":"+IntegerToString(PositionsTotal())+"},";
   j += "\"symbols\":{";
   for(int i=0;i<ArraySize(g_syms);i++)
   {
      int d; double line; int flip; double cl;
      if(!CalcST(g_syms[i], d, line, flip, cl)) continue;
      int dg = (int)SymbolInfoInteger(g_syms[i],SYMBOL_DIGITS);
      if(i>0) j += ",";
      j += "\""+g_syms[i]+"\":{\"bid\":"+DoubleToString(SymbolInfoDouble(g_syms[i],SYMBOL_BID),dg)+
           ",\"ask\":"+DoubleToString(SymbolInfoDouble(g_syms[i],SYMBOL_ASK),dg)+
           ",\"dir\":"+IntegerToString(d)+
           ",\"line\":"+DoubleToString(line,dg)+
           ",\"flip\":"+IntegerToString(flip)+"}";
   }
   j += "}}";
   HttpPut(Inp_FB_URL+"/bridge.json", j);
}
//+------------------------------------------------------------------+

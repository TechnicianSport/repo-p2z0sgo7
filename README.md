# repo-p2z0sgo7

## DCA Basket Manager (MT4 Expert Advisor)

`Experts/DCA_Basket_Manager.mq4` — a production-ready MetaTrader 4 EA that manages
one-shot **DCA baskets** with a dynamically recalculated, **synchronized
weighted-average Take-Profit** shared across all open positions in a basket, plus a
single **fixed Stop-Loss** set once at fire-time and never recalculated.

Built for manual forex trading on **cent-lot accounts**, 5-digit (and 3-digit)
pricing aware. Pip value and money math are derived from broker data
(`MODE_TICKVALUE` / `MODE_TICKSIZE` / `Digits` / `Point`) — nothing is hardcoded.

### Install
1. Copy `Experts/DCA_Basket_Manager.mq4` into your terminal's
   `MQL4/Experts/` folder.
2. Open it in **MetaEditor** and press **Compile** (F7) — it targets `#property strict`.
3. Drag the EA onto a chart and enable AutoTrading.

### Key behaviour
- **Builder panel** (per direction): SHORT/LONG toggle, add/remove layers,
  per-layer distance (pips), lot size, order type (Market for layer 1; Limit/Stop
  for layers 2..N), and live absolute-price preview.
- **Basket settings**: TP target (pips), spread buffer (pips), fixed SL (absolute price).
- **FIRE**: validates, sends layer 1 as a market order and layers 2..N as pending
  orders, applies the fixed SL to every order, and locks the builder.
- **Synchronized TP**: on every fill the shared TP is recomputed from the
  lot-weighted breakeven of all open positions in the basket and pushed to each one.
- **One SHORT + one LONG basket per symbol**; **Delete Basket** cancels pendings and
  closes positions, freeing the slot.

### Inputs
| Input | Default | Meaning |
|-------|---------|---------|
| `MagicBase` | 20260001 | SHORT magic = `MagicBase+1`, LONG magic = `MagicBase+2` |
| `Slippage` | 5 | Max slippage (points) for market orders / closes |
| `MaxLayers` | 8 | Max layer rows in the builder (≤ 20) |
| `SendRetries` | 5 | Bounded retries on transient send/modify errors |
| `PanelCorner` / `PanelX` / `PanelY` | 0 / 16 / 16 | Panel placement |

> Note: this `.mq4` must be compiled inside MetaEditor (MT4). It cannot be compiled
> on Linux/CI — there is no Linux MQL4 compiler.

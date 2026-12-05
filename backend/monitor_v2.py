"""Scheduled Firebase/FCM monitor for Smart Alert Hunter V2.

The ICT Bullish OB calculation below is a direct Python port of
lib/main.dart::_ScanPageState.findBullishOb. Keep the Dart and Python
implementations in sync when that algorithm is intentionally changed.
"""

import hashlib
import json
import os
import sys
import time
import urllib.parse
import urllib.request

import firebase_admin
from firebase_admin import credentials, firestore, messaging

BINANCE = "https://data-api.binance.vision"
SWING_LOOKBACK = 10
CANDLE_LIMIT = 1000
HTTP_TIMEOUT = 20

# Stablecoin base assets excluded from scanner and background alerts.
STABLECOIN_BASE_ASSETS = {
    "U", "USDT", "USDC", "BUSD", "FDUSD", "TUSD", "USDP", "DAI", "USDE",
    "USDS", "USDD", "PYUSD", "USD1", "UST", "USTC", "BFUSD", "RLUSD",
    "EURI", "AEUR", "EURC", "EURT", "GUSD", "SUSD", "LUSD", "FRAX",
    "MIM", "USDX", "USDK", "USDN", "USN", "USDJ", "XUSD", "USDB",
    "USDL", "USDF", "USD0", "USDA", "USYC", "USDTB",
}


def is_stablecoin_symbol(symbol):
    normalized = str(symbol or "").strip().upper()
    if not normalized.endswith("USDT") or len(normalized) <= 4:
        return False
    return normalized[:-4] in STABLECOIN_BASE_ASSETS



def log(message):
    print(message, flush=True)


def api_get(path, params=None):
    query = urllib.parse.urlencode(params or {})
    url = BINANCE + path + (("?" + query) if query else "")
    request = urllib.request.Request(
        url, headers={"User-Agent": "SmartAlertHunterV2/2.0"}
    )
    with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT) as response:
        return json.loads(response.read().decode("utf-8"))


def find_bullish_ob(candles, current_price, allow_touched=False):
    """Port of the V2 ICT algorithm; optionally return the latest zone after touch."""
    if len(candles) < SWING_LOOKBACK + 5:
        return None

    os_state = 0
    swing_top = None
    swing_top_index = None
    swing_top_crossed = False
    bullish_obs = []

    for i, candle in enumerate(candles):
        if i >= SWING_LOOKBACK:
            pivot_index = i - SWING_LOOKBACK
            window_start = i - SWING_LOOKBACK + 1
            upper = candles[window_start]["high"]
            lower = candles[window_start]["low"]

            for j in range(window_start + 1, i + 1):
                upper = max(upper, candles[j]["high"])
                lower = min(lower, candles[j]["low"])

            new_os = os_state
            if candles[pivot_index]["high"] > upper:
                new_os = 0
            elif candles[pivot_index]["low"] < lower:
                new_os = 1

            if new_os == 0 and os_state != 0:
                swing_top = candles[pivot_index]["high"]
                swing_top_index = pivot_index
                swing_top_crossed = False

            os_state = new_os

        if (swing_top is not None and swing_top_index is not None
                and not swing_top_crossed and candle["close"] > swing_top):
            swing_top_crossed = True
            previous_index = i - 1
            minimum_body = min(
                candles[previous_index]["open"], candles[previous_index]["close"]
            )
            maximum_body = max(
                candles[previous_index]["open"], candles[previous_index]["close"]
            )

            for j in range(previous_index, swing_top_index, -1):
                body_low = min(candles[j]["open"], candles[j]["close"])
                body_high = max(candles[j]["open"], candles[j]["close"])
                if body_low <= minimum_body:
                    minimum_body = body_low
                    maximum_body = body_high

            bullish_obs.insert(0, {
                "top": maximum_body,
                "bottom": minimum_body,
                "breaker": False,
            })

        for j in range(len(bullish_obs) - 1, -1, -1):
            element = bullish_obs[j]
            if not element["breaker"]:
                body_low = min(candle["close"], candle["open"])
                if body_low < element["bottom"]:
                    element["breaker"] = True
            elif candle["close"] > element["top"]:
                bullish_obs.pop(j)

    if not bullish_obs:
        return None

    latest = bullish_obs[0]
    if current_price <= latest["top"] and not allow_touched:
        return None

    distance = ((current_price - latest["top"]) / current_price) * 100.0
    return {
        "low": latest["bottom"],
        "high": latest["top"],
        "distance": distance,
        "breaker": latest["breaker"],
    }


def parse_klines(rows):
    # Binance kline columns: open time, open, high, low, close, base volume, ...
    return [{
        "openTime": int(row[0]),
        "open": float(row[1]),
        "high": float(row[2]),
        "low": float(row[3]),
        "close": float(row[4]),
        "volume": float(row[5]),
    } for row in rows]


def initialize_firebase():
    raw = os.environ.get("FIREBASE_SERVICE_ACCOUNT_JSON")
    if not raw:
        raise RuntimeError(
            "Missing FIREBASE_SERVICE_ACCOUNT_JSON GitHub Actions secret."
        )
    service_account = json.loads(raw)
    if not firebase_admin._apps:
        firebase_admin.initialize_app(credentials.Certificate(service_account))
    return firestore.client(database_id="default")


def has_spot_permission(symbol_info):
    """Honor Binance permissionSets/permissions when present."""
    permission_sets = symbol_info.get("permissionSets")
    if isinstance(permission_sets, list) and permission_sets:
        return any(
            isinstance(group, list)
            and any(str(permission).upper() == "SPOT" for permission in group)
            for group in permission_sets
        )

    permissions = symbol_info.get("permissions")
    if isinstance(permissions, list) and permissions:
        return any(str(permission).upper() == "SPOT" for permission in permissions)

    # Binance also exposes this explicit capability flag; older responses
    # may omit the permission arrays entirely.
    return symbol_info.get("isSpotTradingAllowed") is True


def is_spot_usdt_trading_symbol(symbol_info):
    """True only for currently tradable Binance Spot USDT markets."""
    return (
        symbol_info.get("status") == "TRADING"
        and symbol_info.get("quoteAsset") == "USDT"
        and symbol_info.get("isSpotTradingAllowed") is True
        and has_spot_permission(symbol_info)
    )


def load_market_snapshot():
    # Exchange metadata is the authoritative allow-list. Ticker presence by
    # itself is not proof that a pair is still tradable on Spot.
    exchange_info = api_get("/api/v3/exchangeInfo")
    allowed_symbols = {
        item.get("symbol")
        for item in exchange_info.get("symbols", [])
        if is_spot_usdt_trading_symbol(item)
    }
    if not allowed_symbols:
        raise RuntimeError("Binance returned no tradable USDT Spot symbols.")

    tickers = api_get("/api/v3/ticker/24hr")
    return {
        row["symbol"]: {
            "price": float(row.get("lastPrice") or 0),
            "volume": float(row.get("quoteVolume") or 0),
        }
        for row in tickers
        if row.get("symbol") in allowed_symbols
        and not is_stablecoin_symbol(row.get("symbol"))
    }


def should_scan_symbol(symbol, market, filters):
    if is_stablecoin_symbol(symbol) or not symbol.endswith("USDT") or symbol not in market:
        return False
    row = market[symbol]
    price = row["price"]
    if price <= 0:
        return False

    pair_mode = filters.get("pairMode", "usdt")
    custom_symbol = str(filters.get("customSymbol", "")).strip().upper()
    if pair_mode == "custom" and symbol.upper() != custom_symbol:
        return False

    max_price = filters.get("maxPrice", 2.0)
    min_volume = filters.get("minVolume", 500000)
    if max_price is not None and price > float(max_price):
        return False
    # The approved V2 liquidity rule is a 24-hour quote-volume floor.
    if min_volume is not None and row["volume"] < float(min_volume):
        return False
    return True


def configured_strategies(filters):
    """Return enabled zone strategies and their independent timeframes."""
    selected = filters.get("strategyEnabled")
    analysis_mode = filters.get("analysisMode", "both")
    if not isinstance(selected, dict):
        # Backward compatibility for installations with pre-strategy settings.
        if analysis_mode == "both":
            return [("ob", "1d"), ("ob", "4h")]
        if analysis_mode in ("1d", "4h"):
            return [("ob", analysis_mode)]
        return [("ob", "1d")]

    configured = []
    if selected.get("ob1d", True) and analysis_mode != "4h":
        configured.append(("ob", "1d"))
    if selected.get("ob4h", True) and analysis_mode != "1d":
        configured.append(("ob", "4h"))

    timeframes = filters.get("strategyTimeframes") or {}
    if selected.get("fvg", False):
        frames = timeframes.get("fvg", ["1h"])
        for timeframe in frames if isinstance(frames, list) else ["1h"]:
            if timeframe in ("15m", "1h", "4h", "1d"):
                configured.append(("fvg", timeframe))
    return configured


def configured_timeframes(filters):
    """Backward-compatible OB-only timeframe selector used by older tests."""
    return tuple(
        timeframe for strategy, timeframe in configured_strategies(filters)
        if strategy == "ob"
    )


def find_bullish_fvg(candles, current_price):
    """Find the newest unfilled bullish three-candle fair-value gap."""
    for index in range(len(candles) - 1, 1, -1):
        lower = candles[index - 2]["high"]
        upper = candles[index]["low"]
        if upper <= lower or current_price <= upper:
            continue
        fully_filled = any(
            later["low"] <= lower for later in candles[index + 1:]
        )
        if fully_filled:
            continue
        return {
            "low": lower,
            "high": upper,
            "distance": ((current_price - upper) / current_price) * 100.0,
            "breaker": False,
        }
    return None


def scan_symbol(symbol, market, filters):
    price = market[symbol]["price"]
    zones = []
    for strategy, timeframe in configured_strategies(filters):
        rows = api_get("/api/v3/klines", {
            "symbol": symbol, "interval": timeframe, "limit": str(CANDLE_LIMIT)
        })
        candles = parse_klines(rows)
        if strategy == "ob":
            zone = find_bullish_ob(candles, price, allow_touched=True)
        elif strategy == "fvg":
            # Ignore the currently forming candle for FVG detection.
            zone = find_bullish_fvg(candles[:-1], price)
        else:
            continue
        if zone and not zone.get("breaker", False):
            zones.append((strategy, timeframe, zone))

    if not zones:
        return []

    minute_rows = api_get("/api/v3/klines", {
        "symbol": symbol, "interval": "1m", "limit": "30"
    })
    closed_minute_rows = parse_klines(minute_rows[:-1])
    return [{
        "strategy": strategy,
        "timeframe": timeframe,
        "price": price,
        "zoneLow": zone["low"],
        "zoneHigh": zone["high"],
        "touchCandles": closed_minute_rows,
    } for strategy, timeframe, zone in zones]


def state_id(symbol, timeframe, strategy="ob"):
    # Preserve the historical ICT OB document IDs so existing alert state
    # and pending notifications continue working after this update.
    key = f"{symbol}:{timeframe}" if strategy == "ob" else f"{symbol}:{timeframe}:{strategy}"
    return hashlib.sha256(key.encode()).hexdigest()[:40]

def evaluate_zone_touch(minute_candles, zone_low, zone_high, previous_state=None):
    """Process minute wicks once; re-arm only after a full candle above the zone."""
    previous_state = previous_state or {}
    zone_key = f"{zone_low:.12g}:{zone_high:.12g}"
    same_zone = previous_state.get("zoneKey") == zone_key
    if same_zone:
        armed = previous_state.get("armed", True)
        invalidated = previous_state.get("invalidated", False)
        last_processed = int(previous_state.get("lastProcessedMinute", -1))
        candles = [c for c in minute_candles if int(c.get("openTime", 0)) > last_processed]
    else:
        armed = True
        invalidated = False
        last_processed = -1
        # Inspect the full retained minute window on first observation to avoid
        # skipping a touch that occurred earlier between scheduled monitor runs.
        candles = minute_candles

    touched = False
    touch_minute = None
    for candle in candles:
        candle_time = int(candle.get("openTime", 0))
        if invalidated:
            last_processed = max(last_processed, candle_time)
            continue
        overlaps_zone = candle["low"] <= zone_high and candle["high"] >= zone_low
        if armed and overlaps_zone:
            touched = True
            if touch_minute is None:
                touch_minute = candle_time
            armed = False
        elif not armed and candle["low"] > zone_high:
            armed = True
        if candle["close"] < zone_low:
            invalidated = True
            armed = False
        last_processed = max(last_processed, candle_time)

    return touched, {
        "zoneKey": zone_key,
        "armed": armed,
        "invalidated": invalidated,
        "lastProcessedMinute": last_processed,
        "touchMinute": touch_minute,
    }





def is_invalid_registration_token_error(error):
    """Only retire a token when FCM explicitly reports it as unregistered."""
    code = str(getattr(error, "code", "")).upper()
    response = getattr(error, "http_response", None)
    status = getattr(response, "status_code", None)
    return code == "UNREGISTERED" or (code == "NOT_FOUND" and status == 404)


def device_ids_from_tokens(device_tokens):
    """Return device IDs from (device_id, token, document_reference) tuples."""
    return {device_id for device_id, _, _ in device_tokens}


def deliver_pending_alert(state_ref, pending, symbol, device_tokens):
    delivered_ids = set(pending.get("deliveredDeviceIds") or [])
    unsent_devices = [
        (device_id, token, device_ref) for device_id, token, device_ref in device_tokens
        if device_id not in delivered_ids
    ]
    if not unsent_devices:
        state_ref.set({
            "pendingAlert": firestore.DELETE_FIELD,
            "lastSentAt": firestore.SERVER_TIMESTAMP,
        }, merge=True)
        return 0

    title = f"تنبيه تداول · {symbol}"
    strategy = pending.get("strategy", "ob")
    strategy_label = "Bullish FVG" if strategy == "fvg" else "ICT Bullish OB"
    body = (
        f'{strategy_label} {pending["timeframe"].upper()} | '
        f'اقترب السعر من منطقة الطلب | '
        f'{pending["priceAtDetection"]:.8g} USDT'
    )
    message = messaging.MulticastMessage(
        tokens=[token for _, token, _ in unsent_devices],
        notification=messaging.Notification(title=title, body=body),
        data={
            "screen": "alerts",
            "symbol": symbol,
            "timeframe": pending["timeframe"],
            "zoneLow": str(pending["zoneLow"]),
            "zoneHigh": str(pending["zoneHigh"]),
            "alertType": "fair_value_gap_first_touch" if strategy == "fvg" else "order_block_first_touch",
        },
        android=messaging.AndroidConfig(
            priority="high",
            notification=messaging.AndroidNotification(
                channel_id="smart_alert_hunter_alerts"
            ),
        ),
    )
    response = messaging.send_each_for_multicast(message)
    successful_ids = {
        unsent_devices[index][0]
        for index, item in enumerate(response.responses) if item.success
    }
    delivered_ids.update(successful_ids)
    all_device_ids = device_ids_from_tokens(device_tokens)
    if all_device_ids.issubset(delivered_ids):
        state_ref.set({
            "pendingAlert": firestore.DELETE_FIELD,
            "lastSentAt": firestore.SERVER_TIMESTAMP,
        }, merge=True)
    else:
        state_ref.set({
            "pendingAlert": {
                **pending,
                "deliveredDeviceIds": sorted(delivered_ids),
            },
        }, merge=True)
    failed = []
    retired = 0
    for index, item in enumerate(response.responses):
        if item.success:
            continue
        error = item.exception
        code = str(getattr(error, "code", "unknown")) if error else "unknown"
        failed.append(code)
        if error and is_invalid_registration_token_error(error):
            device_ref = unsent_devices[index][2]
            device_ref.set({
                "active": False,
                "fcmToken": firestore.DELETE_FIELD,
                "tokenInvalidAt": firestore.SERVER_TIMESTAMP,
                "tokenErrorCode": code,
            }, merge=True)
            retired += 1
    log(f"{symbol} {pending['timeframe']}: "
        f"{response.success_count}/{len(unsent_devices)} first-touch push sent")
    if failed:
        log(f"{symbol} {pending['timeframe']}: FCM delivery failures: {', '.join(failed)}")
    if retired:
        log(f"{symbol} {pending['timeframe']}: retired {retired} confirmed invalid FCM token(s)")
    return response.success_count


def send_user_alerts(db, user_ref, symbols, market, filters):
    devices = list(user_ref.collection("devices").where("active", "==", True).stream())
    device_tokens = [
        (device.id, device.to_dict().get("fcmToken"), device.reference)
        for device in devices if device.to_dict().get("fcmToken")
    ]
    if not device_tokens:
        log(f"{user_ref.id}: no active FCM device tokens")
        return 0

    log(f"User monitoring: {len(set(symbols))} selected symbols; "
        f"{len(device_tokens)} active FCM device tokens; "
        f"timeframe target={filters.get('proximityTarget', '1d')}")
    sent = 0
    for symbol in sorted(set(symbols)):
        if is_stablecoin_symbol(symbol):
            log(f"{symbol}: skipped stablecoin pair")
            continue
        if not should_scan_symbol(symbol, market, filters):
            continue
        try:
            log(f"{symbol}: starting market/OB/touch evaluation")
            # Retry previously saved events even if the OB has since become
            # invalid or is no longer returned by the current market scan.
            existing_states = user_ref.collection("alert_states").where(
                "symbol", "==", symbol
            ).stream()
            for state_doc in existing_states:
                state_data = state_doc.to_dict() or {}
                pending = state_data.get("pendingAlert")
                if pending:
                    sent += deliver_pending_alert(
                        state_doc.reference, pending, symbol, device_tokens
                    )

            results = scan_symbol(symbol, market, filters)
            if not results:
                log(f"{symbol}: no valid active OB/FVG zone in the selected strategy timeframes")
                continue

            for result in results:
                strategy = result.get("strategy", "ob")
                timeframe = result["timeframe"]
                label = "FVG" if strategy == "fvg" else "ICT OB"
                log(f"{symbol} {timeframe}: valid {label} "
                    f"{result['zoneLow']:.8g}-{result['zoneHigh']:.8g}; "
                    f"{len(result['touchCandles'])} closed 1m candles available")

                sid = state_id(symbol, timeframe, strategy)
                state_ref = user_ref.collection("alert_states").document(sid)
                previous = state_ref.get()
                previous_data = previous.to_dict() or {}
                touched, next_state = evaluate_zone_touch(
                    result["touchCandles"], result["zoneLow"], result["zoneHigh"],
                    previous_data,
                )

                log(f"{symbol} {timeframe}: touch={touched}; "
                    f"processed_through={next_state['lastProcessedMinute']}; "
                    f"touch_minute={next_state['touchMinute']}; "
                    f"zone_invalidated={next_state['invalidated']}")
                pending = previous_data.get("pendingAlert")
                if touched and not pending:
                    pending = {
                        "zoneKey": next_state["zoneKey"],
                        "touchMinute": next_state["touchMinute"],
                        "priceAtDetection": result["price"],
                        "zoneLow": result["zoneLow"],
                        "zoneHigh": result["zoneHigh"],
                        "timeframe": timeframe,
                        "strategy": strategy,
                        "deliveredDeviceIds": [],
                    }
                state_ref.set({
                    "symbol": symbol,
                    "timeframe": timeframe,
                    "strategy": strategy,
                    **next_state,
                    "pendingAlert": pending,
                    "lastCheckedAt": firestore.SERVER_TIMESTAMP,
                }, merge=True)

                if pending:
                    sent += deliver_pending_alert(
                        state_ref, pending, symbol, device_tokens
                    )
        except Exception as error:
            log(f"Skipped {symbol}: {error}")
        time.sleep(0.15)
    return sent


def main():
    db = initialize_firebase()
    market = load_market_snapshot()
    users = db.collection("users").where(
        "continuousObMonitoringEnabled", "==", True
    ).stream()

    total_users = 0
    total_sent = 0
    for user_index, user_doc in enumerate(users, start=1):
        data = user_doc.to_dict() or {}
        symbols = data.get("enabledAlertSymbols") or []
        if not symbols:
            log(f"User {user_index}: monitoring enabled but no symbols selected")
            continue
        total_users += 1
        log(f"User {user_index}: {len(symbols)} selected symbols; "
            f"monitoring enabled; filters={json.dumps(data.get('filters') or {}, sort_keys=True)}")
        filters = data.get("filters") or {}
        total_sent += send_user_alerts(
            db, user_doc.reference, symbols, market, filters
        )

    log(f"Monitor finished: {total_users} active users, {total_sent} push notifications sent.")


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        log(f"Monitor failed: {error}")
        sys.exit(1)

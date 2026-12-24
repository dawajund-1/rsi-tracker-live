# Pre-close trade alerts: BUY/SELL pushed WHILE the market is still open.
#
# WHY
# The rule decides on the daily CLOSE, which only exists after 16:00 New York
# (23:00 / 00:00 Riyadh). The user wants the buy/sell alert during market
# hours so he can act on it, and the summary after the close.
#
# HOW
# A dispatch about 30 minutes before the close runs Get-Signals.ps1 inside the
# "pre-close window". In that window it does NOT trade: it reads today's
# still-forming bar, treats the current price as if it were the close, runs the
# exact same decision (exit the held name if RSI > exit level, then enter the
# first watchlist name with RSI < buy level), and pushes what it would do.
#
# WHAT IT NEVER DOES
# It never touches state.json, the ledger or the bar guard. The paper account
# still trades only on the real closing price, in the post-close run. Because
# the price can still move in the last half hour, a pre-close alert can be
# wrong; the post-close run sends an immediate alert for any trade that was NOT
# warned, and the summary lists warnings that did not happen.
#
# Dot-sourced by Get-Signals.ps1 and the tests, after TrackerLib, OutboxLib and
# RealAccountLib. In this copy the alerts are about the owner's REAL account.

function Test-InPreCloseWindow {
    # True when $NowUtc is within $MinutesBefore of today's New York close,
    # on a weekday. Holidays are caught later: Yahoo has no bar for today.
    param([datetime]$NowUtc, [string]$TimeZoneId = "America/New_York",
          [string]$CloseLocal = "16:00", [int]$MinutesBefore = 60)
    $u = $NowUtc.ToUniversalTime()
    $tz = $null
    foreach ($id in @($TimeZoneId, "Eastern Standard Time")) {
        try { $tz = [TimeZoneInfo]::FindSystemTimeZoneById($id); break } catch { }
    }
    $nyDate = [TimeZoneInfo]::ConvertTimeFromUtc($u, $tz).Date
    if ($nyDate.DayOfWeek -eq 'Saturday' -or $nyDate.DayOfWeek -eq 'Sunday') { return $false }
    $close = Get-SessionCloseUtc -SessionDate $nyDate -TimeZoneId $TimeZoneId -CloseLocal $CloseLocal
    return ($u -ge $close.AddMinutes(-$MinutesBefore) -and $u -lt $close)
}

function Get-PreCloseDecision {
    # Pure: mirrors the two legs of the post-close cycle in Get-Signals.ps1.
    #   $HeldTicker  - ticker currently held, or $null
    #   $Rsi         - hashtable ticker -> provisional RSI (missing = no data)
    #   $Watchlist   - order decides which BUY wins, exactly as post-close
    # Returns @{ Sell = <ticker or $null>; Buy = <ticker or $null> }.
    param([string]$HeldTicker, [hashtable]$Rsi, [string[]]$Watchlist,
          [double]$BuyBelow, [double]$ExitAbove)
    $sell = $null; $buy = $null
    $flat = -not $HeldTicker
    if ($HeldTicker -and $Rsi.ContainsKey($HeldTicker) -and $Rsi[$HeldTicker] -gt $ExitAbove) {
        $sell = $HeldTicker; $flat = $true
    }
    if ($flat) {
        foreach ($t in $Watchlist) {
            if ($t -eq $HeldTicker) { continue }   # never re-enter a name exited on this bar
            if ($Rsi.ContainsKey($t) -and $Rsi[$t] -lt $BuyBelow) { $buy = $t; break }
        }
    }
    return @{ Sell = $sell; Buy = $buy }
}

function Get-RiyadhClock {
    # "23:00" style label for a UTC instant. Riyadh is UTC+3 all year.
    param([datetime]$Utc)
    return $Utc.ToUniversalTime().AddHours(3).ToString("HH:mm")
}

function Get-RealAlertText {
    # The message body for one REAL-account action, sized to the owner's balance.
    param([string]$Action, [string]$Ticker, [double]$Price, [double]$Rsi, $Real, $Cfg, [string]$When,
          [double]$Cash = -1, [switch]$TestMode)
    $who  = if ($TestMode) { "the practice account's" } else { "your" }
    $tail = if ($TestMode) { " PRACTICE ONLY, not for real money. No reply needed." }
    $sarRate = [double]$Cfg.sar_per_usd
    if ($Action -eq "SELL") {
        $pos = $Real.position
        $pl  = ($Price - [double]$pos.entry_price) * [double]$pos.shares
        return ("Sell $who $($pos.shares) shares of $Ticker $When. Price now `$$([math]::Round($Price,2)), " +
                "bought @ `$$($pos.entry_price): P/L about `$$([math]::Round($pl,2)) (SAR $([math]::Round($pl*$sarRate,2))). " +
                "RSI $([math]::Round($Rsi,1)) (sell level $($Cfg.live.rsi_exit_above))." +
                $(if ($TestMode) { $tail } else { " Reply 'done' or 'sold <price>' when sold, or 'skip'." }))
    }
    # $Cash: what will be available once any same-evening SELL is done.
    $cash = if ($Cash -ge 0) { $Cash } else { [double]$Real.cash_usd }
    $shares = if ($Price -gt 0) { [math]::Round($cash / $Price, 4) } else { 0 }
    return ("Buy $Ticker $When. Price now `$$([math]::Round($Price,2)). $(if ($TestMode) { "Practice money" } else { "Your money" }) `$$([math]::Round($cash,2)) " +
            "(SAR $([math]::Round($cash*$sarRate,2))) = about $shares shares. " +
            "RSI $([math]::Round($Rsi,1)) (buy level $($Cfg.live.rsi_buy_below))." +
            $(if ($TestMode) { $tail } else { " Reply 'done' or 'bought <price>' when bought, or 'skip'." }))
}

function Get-LiveMarket {
    # Live price and RSI per watchlist ticker, INCLUDING today's still-forming
    # bar. For display and the pre-close preview only - never for trading.
    # A stock with incomplete prices is left out: its RSI would be wrong.
    param($Cfg, $State, [int]$Attempts = 1)
    $live = $Cfg.live
    $rsi = @{}; $px = @{}; $barId = @{}
    $watch = Get-WatchlistBars -Tickers @($Cfg.watchlist) -Interval $live.interval -Range $live.range `
                -LastDecided (Get-LastDecidedDay -State $State) -Attempts $Attempts
    foreach ($t in $Cfg.watchlist) {
        try {
            if ($watch.Missing.ContainsKey($t)) { continue }
            $bars = $watch.Series[$t]
            if (-not $bars -or $bars.Count -lt ([int]$live.rsi_period + 2)) { continue }
            $r = Get-RsiLast -Closes $bars.close -Period ([int]$live.rsi_period)
            if ($null -ne $r) { $rsi[$t] = $r; $px[$t] = $bars[-1].close; $barId[$t] = Get-BarId -Bars $bars }
        } catch {
            Write-Warning "live: $t failed - $($_.Exception.Message)"
        }
    }
    return @{ Rsi = $rsi; Px = $px; BarId = $barId; Watch = $watch }
}

function Write-LiveSnapshot {
    # Dashboard refresh with live prices. Touches only latest_snapshot.json.
    param($Cfg, $State, [hashtable]$Rsi, [hashtable]$Px)
    $buy = [double]$Cfg.live.rsi_buy_below; $sell = [double]$Cfg.live.rsi_exit_above
    $rows = @(foreach ($t in $Cfg.watchlist) {
        if (-not $Px.ContainsKey($t)) { Get-PreviousRow -Ticker $t; continue }
        $zone = if ($Rsi[$t] -lt $buy) { "BUY ZONE" } elseif ($Rsi[$t] -gt $sell) { "SELL ZONE" } else { "NONE" }
        [pscustomobject]@{ ticker = $t; strategy = "rsi_revert"; price = [math]::Round($Px[$t], 4)
            rsi = [math]::Round($Rsi[$t], 2); ema9 = $null; ema21 = $null
            trend = $State.ticker_state.$t; signal = $zone; early_warning = "NONE" }
    })
    Write-Snapshot -Tickers $rows -State $State -Cfg $Cfg -Live
}

function Send-PreCloseDataNotice {
    # Prices incomplete before the close: no BUY/SELL alert (it could be false),
    # one honest message instead.
    param($Cfg, [string]$TodayId, [string]$Reason)
    Write-Warning "preclose: no alert today - $Reason."
    Add-OutboxEvent -Id "PRECLOSE-DATA:$TodayId" -Title "No BUY or SELL check today" `
        -Message "I could not check before the close: $Reason. A signal on incomplete prices could be false, so none was sent. The decision after the close waits for complete prices." | Out-Null
    if (Publish-DataCommit "Pre-close: prices incomplete $TodayId") { Invoke-OutboxDrain -Cfg $Cfg }
}

function Invoke-PreClosePreview {
    # Runs the preview end to end for the owner's REAL account (the practice
    # account needs no alert - it trades by itself after the close).
    param($Cfg, $State, [datetime]$NowUtc)
    $live     = $Cfg.live
    $tzId     = if ($live.market_timezone) { $live.market_timezone } else { "America/New_York" }
    $closeLoc = if ($live.market_close_local) { $live.market_close_local } else { "16:00" }
    $nyDate   = [TimeZoneInfo]::ConvertTimeFromUtc($NowUtc.ToUniversalTime(),
                    [TimeZoneInfo]::FindSystemTimeZoneById($tzId)).Date
    $todayId  = $nyDate.ToString("yyyy-MM-dd")
    $closeUtc = Get-SessionCloseUtc -SessionDate $nyDate -TimeZoneId $tzId -CloseLocal $closeLoc
    $closeRiyadh = Get-RiyadhClock -Utc $closeUtc

    $m = Get-LiveMarket -Cfg $Cfg -State $State -Attempts 4
    if ($m.Watch.Waiting -and (-not $m.Watch.Newest -or $m.Watch.Newest -eq $todayId)) {
        Send-PreCloseDataNotice -Cfg $Cfg -TodayId $todayId -Reason $m.Watch.Reason
        return
    }
    # Today's bar must exist and still be forming. No bar for today means a
    # market holiday: say nothing.
    $rsi = @{}; $px = @{}
    foreach ($t in $m.Rsi.Keys) { if ($m.BarId[$t] -eq $todayId) { $rsi[$t] = $m.Rsi[$t]; $px[$t] = $m.Px[$t] } }
    if ($rsi.Count -eq 0) { Write-Host "preclose: no bar for today ($todayId); market closed or data missing."; return }
    Write-LiveSnapshot -Cfg $Cfg -State $State -Rsi $rsi -Px $px

    $test = Test-RealTestMode -Cfg $Cfg
    $real = if ($test) { Get-PracticeAsAccount -State $State } else { Read-RealState -Cfg $Cfg }
    $held = if ($real.position) { [string]$real.position.ticker } else { $null }
    $d = Get-PreCloseDecision -HeldTicker $held -Rsi $rsi -Watchlist @($Cfg.watchlist) `
            -BuyBelow ([double]$live.rsi_buy_below) -ExitAbove ([double]$live.rsi_exit_above)
    if (-not $d.Sell -and -not $d.Buy) {
        Write-Host "preclose: no trade expected at today's close; nothing sent."
        Publish-DataCommit "Live prices $todayId" | Out-Null
        return
    }
    $when = "before the close at $closeRiyadh Riyadh time"
    $cashAfter = [double]$real.cash_usd
    if ($d.Sell -and $real.position) { $cashAfter += [double]$real.position.shares * $px[$d.Sell] }
    foreach ($a in @(@("SELL", $d.Sell), @("BUY", $d.Buy))) {
        $act, $t = $a
        if (-not $t) { continue }
        $title = if ($test) { "PRACTICE $act signal: $t" } else { "$act signal: $t" }
        Add-OutboxEvent -Id "PRECLOSE:${act}:${t}:${todayId}" -Title $title `
            -Message (Get-RealAlertText -Action $act -Ticker $t -Price $px[$t] -Rsi $rsi[$t] -Real $real -Cfg $Cfg -When $when -Cash $cashAfter -TestMode:$test) | Out-Null
        if (-not $test) { Add-RealPending -State $real -Action $act -Ticker $t -Price $px[$t] -BarId $todayId }
    }
    if (-not $test) { Save-RealState $real }

    if (Publish-DataCommit "Pre-close alert $todayId") { Invoke-OutboxDrain -Cfg $Cfg }
    else { Write-Warning "preclose: data commit did not land; alert left undelivered on purpose." }
}

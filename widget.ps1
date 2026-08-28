$dpiSrc = @"
using System;
using System.Runtime.InteropServices;
public static class DpiHelper {
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);
    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();
}
"@
Add-Type -TypeDefinition $dpiSrc -Language CSharp
$perMonitorV2 = [IntPtr]::new(-4)
$dpiOk = $false
try { $dpiOk = [DpiHelper]::SetProcessDpiAwarenessContext($perMonitorV2) } catch { $dpiOk = $false }
if (-not $dpiOk) { try { [DpiHelper]::SetProcessDPIAware() | Out-Null } catch {} }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Security

# Single instance: autostart + a manual launch would otherwise stack two identical widgets
$script:Mutex = New-Object System.Threading.Mutex($false, "Local\OrbitTokenWidget")
if (-not $script:Mutex.WaitOne(0, $false)) { exit }

$Root = $PSScriptRoot
$AuthPath = Join-Path $Root "auth.dat"
$PosPath  = Join-Path $Root "position.json"
$LogPath  = Join-Path $Root "widget.log"
# Endpoint of the token-usage API. Point ORBIT_WIDGET_BASE_URL at your own instance.
$BaseUrl = if ($env:ORBIT_WIDGET_BASE_URL) { $env:ORBIT_WIDGET_BASE_URL.TrimEnd("/") } else { "https://token-api.example.com" }
$ApiUrl       = "$BaseUrl/api/v1"
$DashboardUrl = "$BaseUrl/dashboard"
$BaseOrigin   = ([Uri]$BaseUrl).GetLeftPart([System.UriPartial]::Authority)
$BaseHost     = ([Uri]$BaseUrl).Host

function Write-Log($line) {
    try { Add-Content -Path $LogPath -Value ("[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $line) -Encoding UTF8 } catch {}
}

function Protect-Str($plain) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($plain)
    $enc = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Convert]::ToBase64String($enc)
}
function Unprotect-Str($b64) {
    $enc = [Convert]::FromBase64String($b64)
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect($enc, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function Save-Auth($state) {
    $json = $state | ConvertTo-Json -Compress
    $enc = Protect-Str $json
    Set-Content -Path $AuthPath -Value $enc -Encoding ASCII -NoNewline
}
function Load-Auth() {
    if (-not (Test-Path $AuthPath)) { return $null }
    try {
        $enc = Get-Content -Path $AuthPath -Raw
        $json = Unprotect-Str $enc
        return $json | ConvertFrom-Json
    } catch {
        Write-Log "Load-Auth failed: $_"
        return $null
    }
}

function Save-Position($x, $y) {
    @{ x = $x; y = $y } | ConvertTo-Json -Compress | Set-Content -Path $PosPath -Encoding UTF8
}
function Load-Position() {
    if (-not (Test-Path $PosPath)) { return $null }
    try { return Get-Content $PosPath -Raw | ConvertFrom-Json } catch { return $null }
}

# ---- Browser automation (CDP) ----
# Reads refresh_token straight out of the site's localStorage after the user logs in.
# Uses a dedicated browser profile under the install dir: the main browser holds an
# exclusive lock on its own profile, and attaching to an already-running browser is
# impossible unless it was started with --remote-debugging-port.
$BrowserProfileDir = Join-Path $Root "browser-profile"

function Get-ChromiumExe {
    $cands = @(
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
        "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
        "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe"
    )
    return ($cands | Where-Object { Test-Path $_ } | Select-Object -First 1)
}

function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $l.Start()
    $p = $l.LocalEndpoint.Port
    $l.Stop()
    return $p
}

function Start-CdpBrowser($exe, $port, $url) {
    if (-not (Test-Path $BrowserProfileDir)) {
        New-Item -ItemType Directory -Path $BrowserProfileDir -Force | Out-Null
    }
    # --disable-extensions matters: without it the fresh profile lets every synced
    # extension open its own welcome tab, burying the login page we want the user on.
    $argList = @(
        "--remote-debugging-port=$port",
        "--user-data-dir=`"$BrowserProfileDir`"",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-extensions",
        "--disable-sync",
        "--disable-popup-blocking",
        "--new-window",
        $url
    )
    return Start-Process -FilePath $exe -ArgumentList $argList -PassThru
}

function Get-CdpPageTarget($port, $urlLike) {
    try {
        $list = Invoke-RestMethod "http://127.0.0.1:$port/json/list" -TimeoutSec 3
        return ($list | Where-Object { $_.type -eq 'page' -and $_.url -like $urlLike } | Select-Object -First 1)
    } catch { return $null }
}

# One short-lived WebSocket per call: simpler than holding a session, and the poll
# interval makes the connect cost irrelevant.
function Get-CdpLocalStorage($wsUrl, $origin) {
    $ws = $null
    try {
        $ws = New-Object System.Net.WebSockets.ClientWebSocket
        $cts = New-Object System.Threading.CancellationTokenSource
        if (-not $ws.ConnectAsync([Uri]$wsUrl, $cts.Token).Wait(5000)) { return $null }
        if ($ws.State -ne 'Open') { return $null }

        $cmds = @(
            @{ id = 1; method = 'DOMStorage.enable' },
            @{ id = 2; method = 'DOMStorage.getDOMStorageItems'; params = @{
                   storageId = @{ securityOrigin = $origin; isLocalStorage = $true } } }
        )
        $result = $null
        foreach ($cmd in $cmds) {
            $json = $cmd | ConvertTo-Json -Depth 6 -Compress
            $seg = New-Object System.ArraySegment[byte] (, [Text.Encoding]::UTF8.GetBytes($json))
            if (-not $ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).Wait(5000)) { return $null }

            $deadline = [DateTime]::UtcNow.AddSeconds(8)
            while ([DateTime]::UtcNow -lt $deadline) {
                $buf = New-Object byte[] 262144
                $rseg = New-Object System.ArraySegment[byte] (, $buf)
                $sb = New-Object Text.StringBuilder
                $r = $null
                do {
                    $t = $ws.ReceiveAsync($rseg, $cts.Token)
                    if (-not $t.Wait(8000)) { break }
                    $r = $t.Result
                    [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count))
                } while ($r -and -not $r.EndOfMessage)

                $txt = $sb.ToString()
                if (-not $txt) { break }
                try { $obj = $txt | ConvertFrom-Json } catch { continue }
                if ($obj.id -eq $cmd.id) { $result = $obj; break }   # else: an event, keep reading
            }
        }
        if ($result -and -not $result.error) { return $result.result.entries }
        return $null
    } catch {
        return $null
    } finally {
        if ($ws) { try { $ws.Dispose() } catch {} }
    }
}

# ---- HTTP helpers ----
function Invoke-RefreshToken($refreshToken) {
    $body = @{ refresh_token = $refreshToken } | ConvertTo-Json -Compress
    $resp = Invoke-RestMethod -Method Post -Uri "$ApiUrl/auth/refresh" -ContentType "application/json" -Body $body -TimeoutSec 10
    if ($resp.code -ne 0) { throw "refresh failed: $($resp.message)" }
    return $resp.data
}

function Get-UsageStats($accessToken, $dateStr) {
    $headers = @{ Authorization = "Bearer $accessToken" }
    $uri = "$ApiUrl/usage/stats?start_date=$dateStr&end_date=$dateStr"
    $resp = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -TimeoutSec 10
    if ($resp.code -ne 0) { throw "usage stats fetch failed: $($resp.message)" }
    return $resp.data
}

function Get-LatestUsageItem($accessToken) {
    $headers = @{ Authorization = "Bearer $accessToken" }
    $resp = Invoke-RestMethod -Method Get -Uri "$ApiUrl/usage?page_size=1&page=1" -Headers $headers -TimeoutSec 10
    if ($resp.code -ne 0) { throw "usage fetch failed: $($resp.message)" }
    if ($resp.data.items.Count -eq 0) { return $null }
    return $resp.data.items[0]
}

# ---- Number formatting ----
# Decimals on the K/M-suffixed token counts. The continuous climb below advances by
# fractions of a percent between polls, so it only reads as motion with enough digits;
# $CardW below has to keep up with the extra width.
$TokenDecimals = 4

function Format-TokenCount($n) {
    $n = [double]$n
    if ($n -ge 1000000) { return ("{0:N$TokenDecimals}M" -f ($n / 1000000)) }
    elseif ($n -ge 1000) { return ("{0:N$TokenDecimals}K" -f ($n / 1000)) }
    else { return ("{0:N0}" -f $n) }
}
function Format-Money($n) {
    return ("¥{0:N2}" -f [double]$n)
}

# ---- App state ----
$script:AuthState = Load-Auth
$script:NotifiedAuthFailure = $false

function Ensure-ValidAccessToken() {
    if (-not $script:AuthState -or -not $script:AuthState.refresh_token) {
        throw "no refresh token available"
    }
    $needsRefresh = $true
    if ($script:AuthState.access_token -and $script:AuthState.expires_at) {
        $expiresAt = [DateTimeOffset]::Parse($script:AuthState.expires_at)
        if ($expiresAt -gt [DateTimeOffset]::UtcNow.AddMinutes(10)) { $needsRefresh = $false }
    }
    if ($needsRefresh) {
        $data = Invoke-RefreshToken $script:AuthState.refresh_token
        $expiresAt = [DateTimeOffset]::UtcNow.AddSeconds([double]$data.expires_in).ToString("o")
        $script:AuthState = [pscustomobject]@{
            refresh_token = $data.refresh_token
            access_token  = $data.access_token
            expires_at    = $expiresAt
        }
        Save-Auth $script:AuthState
        Write-Log "Token refreshed, new expiry $expiresAt"
    }
    return $script:AuthState.access_token
}

# ---- Palette (neubrutalist: paper + hard ink shadow + candy accents) ----
$colInk     = [System.Drawing.Color]::FromArgb(255, 23, 23, 23)
$colPaper   = [System.Drawing.Color]::FromArgb(255, 255, 253, 245)
$colMuted   = [System.Drawing.Color]::FromArgb(255, 95, 90, 79)
$colDim     = [System.Drawing.Color]::FromArgb(255, 117, 111, 98)
$colBlue    = [System.Drawing.Color]::FromArgb(255, 131, 202, 255)
$colMint    = [System.Drawing.Color]::FromArgb(255, 184, 243, 106)
$colPink    = [System.Drawing.Color]::FromArgb(255, 255, 155, 207)
$colOk      = [System.Drawing.Color]::FromArgb(255, 46, 163, 84)
$colWarn    = [System.Drawing.Color]::FromArgb(255, 214, 158, 15)
$colErr     = [System.Drawing.Color]::FromArgb(255, 214, 60, 60)

# Fire palette for the burn animation, ordered the way an ember actually cools
$colEmberHot  = [System.Drawing.Color]::FromArgb(255, 255, 214, 41)
$colEmberMid  = [System.Drawing.Color]::FromArgb(255, 255, 138, 20)
$colEmberCold = [System.Drawing.Color]::FromArgb(255, 234, 55, 31)
$colSmoke     = [System.Drawing.Color]::FromArgb(255, 150, 144, 132)

$SHADOW = 4

# Generic 2px hard-border paint handler; reads color from control.Tag
$borderPaintHandler = {
    param($sender, $e)
    $pen = New-Object System.Drawing.Pen($sender.Tag, 2)
    $rect = New-Object System.Drawing.Rectangle(0, 0, ($sender.Width - 1), ($sender.Height - 1))
    $e.Graphics.DrawRectangle($pen, $rect)
    $pen.Dispose()
}

# ---- Form setup ----
$CardW = 352
$CardH = 118

$form = New-Object System.Windows.Forms.Form
$form.FormBorderStyle = 'None'
$form.TopMost = $true
$form.ShowInTaskbar = $false
$form.StartPosition = 'Manual'
$form.Size = New-Object System.Drawing.Size(($CardW + $SHADOW), ($CardH + $SHADOW))
$form.BackColor = $colInk

function Set-InitialPosition {
    $pos = Load-Position
    $placed = $false
    # A position saved on a since-disconnected monitor lands outside every screen. The widget
    # then runs invisibly and looks like autostart never fired, so only honour it if a decent
    # slice of the card would actually be on a connected display.
    if ($pos -and $null -ne $pos.x -and $null -ne $pos.y) {
        $want = New-Object System.Drawing.Rectangle ([int]$pos.x), ([int]$pos.y), $form.Width, $form.Height
        foreach ($sc in [System.Windows.Forms.Screen]::AllScreens) {
            $hit = [System.Drawing.Rectangle]::Intersect($sc.WorkingArea, $want)
            if (($hit.Width * $hit.Height) -ge (0.5 * $form.Width * $form.Height)) { $placed = $true; break }
        }
        if ($placed) { $form.Location = $want.Location }
    }
    if (-not $placed) {
        $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
        $form.Location = New-Object System.Drawing.Point(($wa.Right - $form.Width - 16), ($wa.Bottom - $form.Height - 16))
    }
}

$fontHeader = New-Object System.Drawing.Font("Microsoft YaHei UI", 7.5, [System.Drawing.FontStyle]::Bold)
$fontBig    = New-Object System.Drawing.Font("Microsoft YaHei UI", 15, [System.Drawing.FontStyle]::Bold)
$fontBadge  = New-Object System.Drawing.Font("Microsoft YaHei UI", 11, [System.Drawing.FontStyle]::Bold)
$fontSmall  = New-Object System.Drawing.Font("Microsoft YaHei UI", 7.5)

# Card = paper panel offset (0,0), leaving a hard ink shadow strip at right/bottom
$card = New-Object System.Windows.Forms.Panel
$card.Location = New-Object System.Drawing.Point(0, 0)
$card.Size = New-Object System.Drawing.Size($CardW, $CardH)
$card.BackColor = $colPaper
$card.Tag = $colInk
$card.Add_Paint($borderPaintHandler)
$form.Controls.Add($card)

# The count-up below rewrites an AutoSize label ~60x/s; without double buffering on
# the parent that reads as flicker. DoubleBuffered is protected, hence the reflection.
$dbProp = [System.Windows.Forms.Control].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance, NonPublic')
if ($dbProp) { $dbProp.SetValue($card, $true, $null) }

# Header tag: small bordered blue pill, like the reference site's .topic tag
$tagHeader = New-Object System.Windows.Forms.Panel
$tagHeader.Location = New-Object System.Drawing.Point(10, 9)
$tagHeader.BackColor = $colBlue
$tagHeader.Tag = $colInk
$tagHeader.Add_Paint($borderPaintHandler)
$card.Controls.Add($tagHeader)

$lblTag = New-Object System.Windows.Forms.Label
$lblTag.Text = "TOKEN"
$lblTag.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 7, [System.Drawing.FontStyle]::Bold)
$lblTag.ForeColor = $colInk
$lblTag.AutoSize = $true
$lblTag.BackColor = $colBlue
$tagHeader.Controls.Add($lblTag)
$tagPadX = 6; $tagPadY = 3
$tagSz = $lblTag.PreferredSize
$tagHeader.Size = New-Object System.Drawing.Size(($tagSz.Width + $tagPadX * 2), ($tagSz.Height + $tagPadY * 2))
$lblTag.Location = New-Object System.Drawing.Point($tagPadX, $tagPadY)

$lblHeader = New-Object System.Windows.Forms.Label
$lblHeader.Text = "今日"
$lblHeader.Font = $fontHeader
$lblHeader.ForeColor = $colMuted
$lblHeader.Location = New-Object System.Drawing.Point(($tagHeader.Location.X + $tagHeader.Width + 6), 11)
$lblHeader.AutoSize = $true
$lblHeader.BackColor = $colPaper
$card.Controls.Add($lblHeader)

$dot = New-Object System.Windows.Forms.Label
$dot.Text = "●"
$dot.ForeColor = [System.Drawing.Color]::Gray
$dot.Font = New-Object System.Drawing.Font("Segoe UI", 8)
$dot.Location = New-Object System.Drawing.Point(($CardW - 20), 7)
$dot.AutoSize = $true
$dot.BackColor = $colPaper
$card.Controls.Add($dot)

# ---- The burner: the token count sitting on a bed of flames ----
# Own-drawn rather than composed from controls because the embers have to pass in
# front of the digits. WinForms transparency only ever shows the *parent's* paint,
# never a sibling's, so a Label floating over a flame Panel would just show flat
# paper. One Paint handler owning both text and fire sidesteps that entirely.
$BigTextH      = [System.Windows.Forms.TextRenderer]::MeasureText("0M tok", $fontBig).Height
$FlameHeadroom = 18     # room above the digits for embers to rise into and burn out
$FlameBandH    = 6      # room below the baseline for the flame roots
# The fire has to sit on the glyph baseline, not on the bottom of the text box -- the
# box carries descender space these digits never use, and anchoring there left the
# flames floating a clear few pixels under the number like an underline.
$BaseLineY     = $FlameHeadroom + [int]($BigTextH * 0.80)

$burner = New-Object System.Windows.Forms.Panel
$burner.Location = New-Object System.Drawing.Point(12, 24)
$burner.Size = New-Object System.Drawing.Size(220, ($BaseLineY + $FlameBandH))
$burner.BackColor = $colPaper
$card.Controls.Add($burner)
# Repainted ~30x/s, so it gets the same reflection double-buffering trick as the card
if ($dbProp) { $dbProp.SetValue($burner, $true, $null) }

# GenericTypographic drops the padding GDI+ otherwise wraps around a drawn string,
# so the digits line up with the labels above and below instead of sitting inset.
$sfBig = New-Object System.Drawing.StringFormat([System.Drawing.StringFormat]::GenericTypographic)
$sfBig.FormatFlags = $sfBig.FormatFlags -bor [System.Drawing.StringFormatFlags]::NoWrap

$script:BigText    = "-- tok"
$script:BurnWidth  = 120    # measured width of the digits; where embers may spawn
$script:Heat       = 0.0    # 0 = cold, 1 = burning as hard as the scale goes
$script:HeatTarget = 0.0
$script:Particles  = New-Object System.Collections.ArrayList
$script:SpawnCarry = 0.0    # fractional ember spawns carried between frames
$script:FlamePhase = 0.0
$script:Rand       = New-Object System.Random
$script:MeasuredLen = -1    # caches for the paint loop; see the burner's Paint handler
$script:MeasuredW   = 120
$script:GradBrush   = $null
$script:GradHeat    = -1
$script:GradW       = -1

function Blend-Color($a, $b, $t) {
    if ($t -lt 0) { $t = 0.0 } elseif ($t -gt 1) { $t = 1.0 }
    return [System.Drawing.Color]::FromArgb(
        255,
        [int]($a.R + ($b.R - $a.R) * $t),
        [int]($a.G + ($b.G - $a.G) * $t),
        [int]($a.B + ($b.B - $a.B) * $t))
}

# Where an ember is on its yellow -> orange -> red -> smoke journey, by age 0..1
function Get-EmberColor($age) {
    if ($age -lt 0.45) { return Blend-Color $colEmberHot $colEmberMid ($age / 0.45) }
    if ($age -lt 0.75) { return Blend-Color $colEmberMid $colEmberCold (($age - 0.45) / 0.30) }
    return Blend-Color $colEmberCold $colSmoke (($age - 0.75) / 0.25)
}

# The paint loop runs 30x/s in interpreted PowerShell, where allocation and arithmetic
# both cost real CPU -- the first cut of this ran at a third of a core. So the whole
# ember ramp is baked into brushes up front and indexed: opaque ones for the flame
# band, and a second alpha-stepped set for the airborne sparks.
$EmberSteps = 24
$SparkAlphas = 7
$script:EmberBrushes = @()
$script:SparkBrushes = @()
for ($i = 0; $i -le $EmberSteps; $i++) {
    $c = Get-EmberColor ($i / [double]$EmberSteps)
    $script:EmberBrushes += New-Object System.Drawing.SolidBrush $c
    $row = @()
    for ($a = 0; $a -le $SparkAlphas; $a++) {
        $row += New-Object System.Drawing.SolidBrush (
            [System.Drawing.Color]::FromArgb([int](255 * $a / [double]$SparkAlphas), $c.R, $c.G, $c.B))
    }
    $script:SparkBrushes += , $row
}

# Taper for the ends of the flame band. Only depends on the column count, so it is
# rebuilt when the number changes width rather than recomputed 70x per frame.
$script:EnvCols = -1
$script:EnvTable = $null
function Get-FlameEnvelope($cols) {
    if ($cols -ne $script:EnvCols) {
        $t = New-Object 'double[]' $cols
        for ($i = 0; $i -lt $cols; $i++) {
            $t[$i] = [Math]::Pow([Math]::Sin([Math]::PI * ($i + 0.5) / $cols), 0.35)
        }
        $script:EnvTable = $t
        $script:EnvCols = $cols
    }
    return $script:EnvTable
}

function Add-Ember($boost = 1.0) {
    $spread = [Math]::Max(20, $script:BurnWidth)
    [void]$script:Particles.Add(@{
        X    = $script:Rand.NextDouble() * $spread
        Y    = [double]$BaseLineY
        VX   = ($script:Rand.NextDouble() - 0.5) * 14
        VY   = -(18 + $script:Rand.NextDouble() * 26) * $boost
        Size = 2 + $script:Rand.Next(0, 3)
        Life = 0.6 + $script:Rand.NextDouble() * 0.7
        Age  = 0.0
    })
}

# Tokens/sec mapped onto 0..1. Log scale because a busy stretch runs two orders of
# magnitude above an idle one, and a linear map would leave the fire either dead or
# pinned at maximum with nothing readable in between.
function Set-HeatFromRate($tokensPerSec) {
    if ($tokensPerSec -le 0) { $script:HeatTarget = 0.0; return }
    $h = ([Math]::Log10($tokensPerSec + 1) - 2) / 3.0
    if ($h -lt 0) { $h = 0.0 } elseif ($h -gt 1) { $h = 1.0 }
    $script:HeatTarget = $h
}

function Update-Flames($dtMs) {
    $dt = $dtMs / 1000.0
    $script:FlamePhase += $dt * 3.0

    for ($i = $script:Particles.Count - 1; $i -ge 0; $i--) {
        $p = $script:Particles[$i]
        $p.Age += $dt / $p.Life
        if ($p.Age -ge 1 -or $p.Y -lt -3) { $script:Particles.RemoveAt($i); continue }
        $p.X += $p.VX * $dt
        $p.Y += $p.VY * $dt
        $p.VX += ($script:Rand.NextDouble() - 0.5) * 20 * $dt   # wander, like real sparks
    }

    $script:SpawnCarry += ($script:Heat * 34) * $dt
    while ($script:SpawnCarry -ge 1) {
        $script:SpawnCarry -= 1
        if ($script:Particles.Count -lt 34) { Add-Ember }       # cap: 30fps in PowerShell
    }
}

$burner.Add_Paint({
    param($sender, $e)
    $g = $e.Graphics
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::None   # hard edges, like the borders
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit

    $textTop = $FlameHeadroom

    # The counter rewrites itself every frame but only ever changes digits, so the
    # measured width can be cached until the string actually changes length.
    if ($script:BigText.Length -ne $script:MeasuredLen) {
        $mw = [int]$g.MeasureString($script:BigText, $fontBig, [System.Drawing.PointF]::new(0, 0), $sfBig).Width
        if ($mw -lt 1) { $mw = 1 }
        $script:MeasuredW = $mw
        $script:MeasuredLen = $script:BigText.Length
    }
    $w = $script:MeasuredW
    $script:BurnWidth = $w

    # Flames licking up under the digits. Drawn before the text on purpose: the number
    # then reads as standing *in* the fire rather than hovering above a bar chart.
    if ($script:Heat -gt 0.015) {
        $colW = 5
        $cols = [int][Math]::Ceiling($w / $colW)
        $envT = Get-FlameEnvelope $cols
        $bottom = $BaseLineY + 3
        $reach = 6 + $script:Heat * 15
        for ($i = 0; $i -lt $cols; $i++) {
            # Two out-of-phase waves, because a single sine reads as a meter sweeping
            # left to right rather than as fire.
            $wave = 0.35 + 0.65 *
                    (0.5 + 0.5 * [Math]::Sin($script:FlamePhase * 2.3 + $i * 1.37)) *
                    (0.5 + 0.5 * [Math]::Sin($script:FlamePhase * 4.1 + $i * 0.61))
            # Capped short of the digits' full height on purpose: this is a widget you
            # read at a glance, and flames tall enough to cross the glyph waists cost
            # more legibility than the extra drama is worth.
            $h = [int]($reach * $wave * $envT[$i])
            if ($h -lt 2) { continue }
            $cool = 1 - $wave
            $core = [int]($h * 0.55)
            $x = $i * $colW
            # Cooler tip above, hot core at the base. Brush indices are inlined rather
            # than wrapped in a helper: a PowerShell function call costs more than the
            # arithmetic, and this runs ~2400 times a second.
            $g.FillRectangle($script:EmberBrushes[[int]((0.45 + 0.35 * $cool) * $EmberSteps)], $x, ($bottom - $h), 4, ($h - $core))
            $g.FillRectangle($script:EmberBrushes[[int]((0.05 + 0.20 * $cool) * $EmberSteps)], $x, ($bottom - $core), 4, $core)
        }
    }

    # Digits: ink down to about mid-height, then heated through to ember at the burn
    # line. Held flat for the top half so the number stays readable at a glance.
    # Heat is quantised so the brush is rebuilt a handful of times per poll instead of
    # 30 times a second -- building a ColorBlend per frame was the single most
    # expensive thing in this handler.
    $hq = [int]($script:Heat * 12)
    if ($hq -ne $script:GradHeat -or $w -ne $script:GradW) {
        if ($script:GradBrush) { $script:GradBrush.Dispose() }
        $rect = New-Object System.Drawing.Rectangle(0, ($textTop - 1), $w, ($BigTextH + 2))
        $lg = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            $rect, $colInk, $colInk, [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
        if ($script:Heat -gt 0.015) {
            $cb = New-Object System.Drawing.Drawing2D.ColorBlend(3)
            $cb.Colors    = @($colInk, $colInk, (Blend-Color $colInk $colEmberMid ([Math]::Min(1.0, $script:Heat * 1.15))))
            $cb.Positions = @(0.0, 0.42, 1.0)
            $lg.InterpolationColors = $cb
        }
        $script:GradBrush = $lg
        $script:GradHeat = $hq
        $script:GradW = $w
    }
    $g.DrawString($script:BigText, $fontBig, $script:GradBrush, 0, $textTop, $sfBig)

    # Embers last, so they drift in front of the number
    foreach ($p in $script:Particles) {
        $ai = [int]($SparkAlphas * [Math]::Pow((1 - $p.Age), 1.4))
        if ($ai -lt 1) { continue }
        $g.FillRectangle($script:SparkBrushes[[int]($p.Age * $EmberSteps)][$ai], [int]$p.X, [int]$p.Y, $p.Size, $p.Size)
    }
})

# Cost badge: bordered mint pill, sized to fit its text (cost grows through the day)
$BadgePadX = 10
$BadgePadY = 4

$badge = New-Object System.Windows.Forms.Panel
$badge.Location = New-Object System.Drawing.Point(10, 62)
$badge.Size = New-Object System.Drawing.Size(60, 24)
$badge.BackColor = $colMint
$badge.Tag = $colInk
$badge.Add_Paint($borderPaintHandler)
$card.Controls.Add($badge)

$lblCost = New-Object System.Windows.Forms.Label
$lblCost.Text = "--"
$lblCost.Font = $fontBadge
$lblCost.ForeColor = $colInk
$lblCost.AutoSize = $true
$lblCost.Location = New-Object System.Drawing.Point($BadgePadX, $BadgePadY)
$lblCost.BackColor = $colMint
$badge.Controls.Add($lblCost)

# Cost badge pulses pink when the number moves, then settles back to mint
$BadgeFlashMs = 700
$script:BadgeFlash = 0.0

function Set-BadgeText($text) {
    if ($lblCost.Text -ne "--" -and $lblCost.Text -ne $text) { $script:BadgeFlash = 1.0 }
    $lblCost.Text = $text
    $sz = $lblCost.PreferredSize
    $badge.Size = New-Object System.Drawing.Size(($sz.Width + $BadgePadX * 2), ($sz.Height + $BadgePadY * 2))
    Update-Layout
    $card.Refresh()
}

$lblMeta = New-Object System.Windows.Forms.Label
$lblMeta.Text = ""
$lblMeta.Font = $fontSmall
$lblMeta.ForeColor = $colDim
$lblMeta.Location = New-Object System.Drawing.Point(10, 96)
$lblMeta.Size = New-Object System.Drawing.Size(($CardW - 20), 16)
$lblMeta.AutoEllipsis = $true
$lblMeta.BackColor = $colPaper
$card.Controls.Add($lblMeta)

# ---- Dynamic layout: positions are derived from measured control sizes, so rows can never overlap ----
$PadX = 12
$PadTop = 10
$PadBottom = 12
$RowGap = 10

function Update-Layout {
    # Row 1: [TOKEN pill] 今日 ............ status dot
    $y = $PadTop
    $tagHeader.Location = New-Object System.Drawing.Point($PadX, $y)
    $row1H = [Math]::Max($tagHeader.Height, $lblHeader.PreferredSize.Height)
    $lblHeader.Location = New-Object System.Drawing.Point(
        ($PadX + $tagHeader.Width + 7),
        ($y + [int](($tagHeader.Height - $lblHeader.PreferredSize.Height) / 2))
    )
    $dot.Location = New-Object System.Drawing.Point(
        ($CardW - $PadX - $dot.PreferredSize.Width),
        ($y + [int](($row1H - $dot.PreferredSize.Height) / 2))
    )

    # Row 2: burning token count (left) + cost badge (right)
    # The burner carries empty headroom for the embers, so the row is pulled up into
    # the gap above it -- otherwise the digits would visibly sink and the card grow a
    # fat blank band where the sparks live.
    $y += $row1H + $RowGap - $FlameHeadroom
    $row2H = [Math]::Max($burner.Height, $badge.Height)
    # Badge is centred on the digits, not on the burner box, so the headroom above the
    # flames does not drag it off the number's optical centre line.
    $badge.Location = New-Object System.Drawing.Point(
        ($CardW - $PadX - $badge.Width),
        ($y + $FlameHeadroom + [int](($BigTextH - $badge.Height) / 2))
    )
    $burner.Location = New-Object System.Drawing.Point($PadX, $y)
    $burner.Size = New-Object System.Drawing.Size(
        ([Math]::Max(60, ($badge.Location.X - $PadX - 8))),
        $burner.Height
    )

    # Row 3: latest-request line
    $y += $row2H + $RowGap
    $metaH = $lblMeta.PreferredSize.Height
    $lblMeta.Location = New-Object System.Drawing.Point($PadX, $y)
    $lblMeta.Size = New-Object System.Drawing.Size((($CardW - $PadX * 2)), $metaH)

    # Fit card + form to content
    $y += $metaH + $PadBottom
    $card.Size = New-Object System.Drawing.Size($CardW, $y)
    $form.Size = New-Object System.Drawing.Size(($CardW + $SHADOW), ($y + $SHADOW))
}

$tooltip = New-Object System.Windows.Forms.ToolTip
$tooltip.SetToolTip($lblMeta, "")

# ---- Continuous count-up on the big token number ----
# A short tween would land in under a second and then leave the number frozen for the
# rest of the poll gap. So the climb is stretched to span the whole gap instead, with
# a little overrun so it never stalls waiting on the next response, and the easing is
# linear on purpose — constant speed is what makes one poll's tween hand off to the
# next as a single unbroken climb rather than a series of visible lurches.
# The trade-off: the label trails the server by roughly one poll. That is what the
# extra decimals buy back — the crawl stays readable instead of looking static.
# Layout is untouched per frame: the label is left-anchored and its height is fixed,
# so Update-Layout does not need to re-run at frame rate.
$RefreshIntervalMs = 15000
$AnimDurationMs  = [int]($RefreshIntervalMs * 1.1)
$IntroDurationMs = 900          # first paint only — don't crawl up from zero for 16s

$script:ShownTokens = $null     # what the counter currently reads; $null until first paint
$script:LastTarget  = $null     # last value the server reported, to spot a real increase
$script:AnimFrom = 0.0
$script:AnimTo = 0.0
$script:AnimDur = $AnimDurationMs
$script:AnimWatch = New-Object System.Diagnostics.Stopwatch

function Set-BigNumber($tokens) {
    $script:BigText = "$(Format-TokenCount $tokens) tok"
}

$animTimer = New-Object System.Windows.Forms.Timer
$animTimer.Interval = 33        # 30fps: smooth enough for a counter, half the repaints of 60
$animTimer.Add_Tick({
    $elapsed = $AnimWatch.Elapsed.TotalMilliseconds

    $t = $elapsed / $script:AnimDur
    if ($t -ge 1) { $t = 1.0 }
    $script:ShownTokens = $AnimFrom + ($AnimTo - $AnimFrom) * $t
    Set-BigNumber $script:ShownTokens

    # Heat eases toward the rate this tween is burning at, so the fire swells and dies
    # down over a second or so instead of snapping between polls.
    $script:Heat += ($script:HeatTarget - $script:Heat) * 0.12
    Update-Flames $animTimer.Interval

    if ($script:BadgeFlash -gt 0) {
        $script:BadgeFlash -= $animTimer.Interval / $BadgeFlashMs
        if ($script:BadgeFlash -lt 0) { $script:BadgeFlash = 0.0 }
        $tint = Blend-Color $colMint $colPink $script:BadgeFlash
        $badge.BackColor = $tint
        $lblCost.BackColor = $tint
    }

    $burner.Invalidate()

    if ($t -ge 1) {
        $script:ShownTokens = $AnimTo
        Set-BigNumber $script:ShownTokens
        # The climb has run dry and nothing new has landed, so let the fire go out —
        # but keep ticking until it actually has, or the last embers freeze mid-air.
        $script:HeatTarget = 0.0
        if ($script:Heat -lt 0.02 -and $script:Particles.Count -eq 0 -and $script:BadgeFlash -le 0) {
            $script:Heat = 0.0
            $burner.Invalidate()
            $animTimer.Stop()
            $AnimWatch.Stop()
        }
    }
})

function Update-TokenDisplay($tokens) {
    $tokens = [double]$tokens

    # A drop means the daily counter rolled over — snap, never count backwards.
    if ($null -ne $script:ShownTokens -and $tokens -lt [double]$script:ShownTokens) {
        $animTimer.Stop()
        $AnimWatch.Stop()
        $script:ShownTokens = $tokens
        $script:LastTarget = $tokens
        $script:Heat = 0.0
        $script:HeatTarget = 0.0
        $script:Particles.Clear()
        Set-BigNumber $tokens
        $burner.Invalidate()
        return
    }

    # Flare only when the server actually reported more tokens. A quiet interval still
    # glides on, closing the gap the trailing climb left behind, just without the burst.
    $gained = ($null -eq $script:LastTarget) -or ($tokens -gt [double]$script:LastTarget)
    $script:LastTarget = $tokens

    # Pick up from whatever is on screen, so consecutive tweens read as one climb.
    if ($null -eq $script:ShownTokens) {
        $script:AnimFrom = 0.0
        $script:AnimDur = $IntroDurationMs
    } else {
        $script:AnimFrom = [double]$script:ShownTokens
        $script:AnimDur = $AnimDurationMs
    }
    $script:AnimTo = $tokens

    # How hard the fire burns is how fast this tween has to climb: a busy stretch
    # roars, an idle one barely smoulders.
    Set-HeatFromRate (($script:AnimTo - $script:AnimFrom) / ([Math]::Max(1, $script:AnimDur) / 1000.0))
    if ($gained) {
        # Kick the fire ahead of the easing so the moment of arrival actually reads
        $script:Heat = [Math]::Max([double]$script:Heat, [Math]::Min(1.0, $script:HeatTarget + 0.25))
        for ($i = 0; $i -lt 14; $i++) { Add-Ember 1.7 }
    }

    $AnimWatch.Restart()
    $animTimer.Start()
}

# ---- Drag to move ----
$script:dragging = $false
$script:dragStart = New-Object System.Drawing.Point 0, 0

$dragDown = {
    param($sender, $e)
    $script:dragging = $true
    $script:dragStart = [System.Windows.Forms.Cursor]::Position
    $script:formStart = $form.Location
}
$dragMove = {
    param($sender, $e)
    if ($script:dragging) {
        $cur = [System.Windows.Forms.Cursor]::Position
        $dx = $cur.X - $script:dragStart.X
        $dy = $cur.Y - $script:dragStart.Y
        $form.Location = New-Object System.Drawing.Point(($script:formStart.X + $dx), ($script:formStart.Y + $dy))
    }
}
$dragUp = {
    param($sender, $e)
    if ($script:dragging) {
        $script:dragging = $false
        Save-Position $form.Location.X $form.Location.Y
    }
}

foreach ($ctrl in @($form, $card, $lblHeader, $burner, $lblMeta, $tagHeader, $lblTag)) {
    $ctrl.Add_MouseDown($dragDown)
    $ctrl.Add_MouseMove($dragMove)
    $ctrl.Add_MouseUp($dragUp)
}

# ---- Context menu ----
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miRefresh = $menu.Items.Add("立即刷新")
$miOpen = $menu.Items.Add("打开控制台")
$menu.Items.Add("-") | Out-Null
$miToken = $menu.Items.Add("配置 Token…")
$menu.Items.Add("-") | Out-Null
$miExit = $menu.Items.Add("退出")
foreach ($ctrl in @($form, $card, $lblHeader, $burner, $lblMeta, $lblCost, $badge, $tagHeader, $lblTag)) { $ctrl.ContextMenuStrip = $menu }

$miOpen.Add_Click({ Start-Process $DashboardUrl })
$miExit.Add_Click({ $form.Close() })

# ---- Refresh logic ----
function Do-Refresh() {
    try {
        $dot.ForeColor = $colWarn
        $token = Ensure-ValidAccessToken
        $todayStr = (Get-Date).ToString("yyyy-MM-dd")
        $stats = Get-UsageStats $token $todayStr
        $latest = Get-LatestUsageItem $token

        $todayTokens = [double]$stats.total_tokens
        $todayCost = [double]$stats.total_cost

        Update-TokenDisplay $todayTokens
        Set-BadgeText (Format-Money $todayCost)

        if ($latest) {
            $latestTokens = [double]$latest.input_tokens + [double]$latest.output_tokens + [double]$latest.cache_creation_tokens + [double]$latest.cache_read_tokens
            $latestTime = [DateTimeOffset]::Parse($latest.created_at).LocalDateTime.ToString("HH:mm")
            $lblMeta.Text = "最新 $(Format-TokenCount $latestTokens) tok · $latestTime"
            $tooltip.SetToolTip($lblMeta, "$($latest.model)  ·  ¥$('{0:N4}' -f $latest.total_cost)  ·  $([DateTimeOffset]::Parse($latest.created_at).LocalDateTime.ToString('HH:mm:ss'))")
        } else {
            $lblMeta.Text = "今日暂无请求 · $($stats.total_requests) 次"
        }

        $dot.ForeColor = $colOk
        $script:NotifiedAuthFailure = $false
    } catch {
        Write-Log "Do-Refresh error: $_"
        $dot.ForeColor = $colErr
        if ($_.ToString() -match "no refresh token") {
            $lblMeta.Text = "未配置 Token · 右键 → 配置 Token"
        } else {
            $lblMeta.Text = "刷新失败,稍后重试"
        }

        if ($_.ToString() -match "refresh failed" -and -not $script:NotifiedAuthFailure) {
            $script:NotifiedAuthFailure = $true
            try {
                Import-Module BurntToast -ErrorAction SilentlyContinue
                New-BurntToastNotification -Text "Token 用量插件", "授权已失效,需要重新提供 refresh_token" -Sound Default
            } catch {}
        }
    }
}

# Validates a refresh_token against the server and persists the rotated pair.
# Note the token is single-use: validating consumes it, which is why we always
# save what the server hands back rather than what we were given.
function Save-ValidatedToken($token) {
    $data = Invoke-RefreshToken $token
    $expiresAt = [DateTimeOffset]::UtcNow.AddSeconds([double]$data.expires_in).ToString("o")
    $script:AuthState = [pscustomobject]@{
        refresh_token = $data.refresh_token
        access_token  = $data.access_token
        expires_at    = $expiresAt
    }
    Save-Auth $script:AuthState
    $script:NotifiedAuthFailure = $false
    return $expiresAt
}

function Show-TokenDialog {
    $script:AutoCancel = $false
    $script:AutoBrowser = $null

    # The refresh timer must not fire while we are configuring: refresh_token is
    # single-use, so a background rotation racing the dialog's own save would
    # invalidate whichever token loses and break the chain.
    $timerWasOn = $false
    if ($timer) { $timerWasOn = $timer.Enabled; $timer.Stop() }

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "配置 Token"
    $dlg.Size = New-Object System.Drawing.Size(540, 330)
    $dlg.StartPosition = 'CenterScreen'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.BackColor = $colPaper
    $dlg.TopMost = $true

    $fontDlg   = New-Object System.Drawing.Font("Microsoft YaHei UI", 9)
    $fontDlgB  = New-Object System.Drawing.Font("Microsoft YaHei UI", 9, [System.Drawing.FontStyle]::Bold)

    # --- auto path ---
    $lblAuto = New-Object System.Windows.Forms.Label
    $lblAuto.Text = "推荐:自动获取"
    $lblAuto.Font = $fontDlgB
    $lblAuto.ForeColor = $colInk
    $lblAuto.Location = New-Object System.Drawing.Point(16, 14)
    $lblAuto.AutoSize = $true
    $dlg.Controls.Add($lblAuto)

    $btnAuto = New-Object System.Windows.Forms.Button
    $btnAuto.Text = "打开浏览器并自动获取"
    $btnAuto.Font = $fontDlg
    $btnAuto.Location = New-Object System.Drawing.Point(16, 38)
    $btnAuto.Size = New-Object System.Drawing.Size(180, 34)
    $dlg.Controls.Add($btnAuto)

    $lblAutoHint = New-Object System.Windows.Forms.Label
    $lblAutoHint.Text = "在打开的窗口里登录即可," + [Environment]::NewLine + "登录后自动读取,无需手动复制。"
    $lblAutoHint.Font = $fontDlg
    $lblAutoHint.ForeColor = $colMuted
    $lblAutoHint.Location = New-Object System.Drawing.Point(206, 40)
    $lblAutoHint.Size = New-Object System.Drawing.Size(300, 40)
    $dlg.Controls.Add($lblAutoHint)

    $sep = New-Object System.Windows.Forms.Label
    $sep.BorderStyle = 'Fixed3D'
    $sep.Location = New-Object System.Drawing.Point(16, 86)
    $sep.Size = New-Object System.Drawing.Size(492, 2)
    $dlg.Controls.Add($sep)

    # --- manual path ---
    $lblHelp = New-Object System.Windows.Forms.Label
    $lblHelp.Text = "或手动粘贴:浏览器登录后按 F12 → Application → Local Storage" + [Environment]::NewLine +
                    "→ 复制 refresh_token 的值"
    $lblHelp.Font = $fontDlg
    $lblHelp.ForeColor = $colMuted
    $lblHelp.Location = New-Object System.Drawing.Point(16, 98)
    $lblHelp.Size = New-Object System.Drawing.Size(492, 40)
    $dlg.Controls.Add($lblHelp)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Font = New-Object System.Drawing.Font("Consolas", 9)
    $txt.Location = New-Object System.Drawing.Point(16, 140)
    $txt.Size = New-Object System.Drawing.Size(492, 26)
    $dlg.Controls.Add($txt)

    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Text = ""
    $lblStatus.Font = $fontDlg
    $lblStatus.ForeColor = $colDim
    $lblStatus.Location = New-Object System.Drawing.Point(16, 176)
    $lblStatus.Size = New-Object System.Drawing.Size(492, 56)
    $dlg.Controls.Add($lblStatus)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "验证并保存"
    $btnOk.Font = $fontDlg
    $btnOk.Location = New-Object System.Drawing.Point(306, 240)
    $btnOk.Size = New-Object System.Drawing.Size(100, 32)
    $dlg.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "取消"
    $btnCancel.Font = $fontDlg
    $btnCancel.Location = New-Object System.Drawing.Point(416, 240)
    $btnCancel.Size = New-Object System.Drawing.Size(92, 32)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $dlg.Controls.Add($btnCancel)
    $dlg.CancelButton = $btnCancel

    # Closing mid-poll must stop the loop, or it keeps running against a dead form
    $dlg.Add_FormClosing({ $script:AutoCancel = $true })

    $showError = {
        param($msg)
        $lblStatus.ForeColor = $colErr
        if ($msg -match '401|Invalid token|INVALID_TOKEN') {
            $lblStatus.Text = "Token 无效或已被使用过。refresh_token 是一次性的," + [Environment]::NewLine +
                              "请刷新页面重新复制,或直接用上面的『自动获取』。"
        } else {
            $lblStatus.Text = "验证失败:$msg"
        }
    }

    $btnOk.Add_Click({
        $token = $txt.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($token)) {
            $lblStatus.ForeColor = $colErr
            $lblStatus.Text = "请先粘贴 refresh_token,或点上面的『自动获取』"
            return
        }
        $btnOk.Enabled = $false
        $lblStatus.ForeColor = $colDim
        $lblStatus.Text = "正在验证…"
        $dlg.Refresh()
        try {
            $exp = Save-ValidatedToken $token
            Write-Log "refresh_token set manually, expiry $exp"
            $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dlg.Close()
        } catch {
            & $showError $_.Exception.Message
            $btnOk.Enabled = $true
        }
    })

    $btnAuto.Add_Click({
        $exe = Get-ChromiumExe
        if (-not $exe) {
            $lblStatus.ForeColor = $colErr
            $lblStatus.Text = "没找到 Edge / Chrome,请改用下面的手动粘贴。"
            return
        }

        $btnAuto.Enabled = $false
        $btnOk.Enabled = $false
        $script:AutoCancel = $false
        $lblStatus.ForeColor = $colDim
        $lblStatus.Text = "正在打开浏览器…"
        $dlg.Refresh()

        try {
            $port = Get-FreePort
            $script:AutoBrowser = Start-CdpBrowser $exe $port "$DashboardUrl"
            Write-Log "auto-fetch: browser pid=$($script:AutoBrowser.Id) port=$port"

            $lblStatus.Text = "请在打开的浏览器窗口里登录…" + [Environment]::NewLine + "登录完成后会自动读取,这个窗口不用关。"
            $dlg.Refresh()

            $origin = $BaseOrigin
            $deadline = [DateTime]::UtcNow.AddMinutes(4)
            $token = $null

            while ([DateTime]::UtcNow -lt $deadline -and -not $script:AutoCancel) {
                # keep the dialog responsive instead of freezing during the wait
                for ($w = 0; $w -lt 15; $w++) {
                    [System.Windows.Forms.Application]::DoEvents()
                    Start-Sleep -Milliseconds 100
                    if ($script:AutoCancel) { break }
                }
                if ($script:AutoCancel) { break }

                if ($script:AutoBrowser.HasExited) {
                    $lblStatus.ForeColor = $colErr
                    $lblStatus.Text = "浏览器被关闭了,自动获取已中止。"
                    $btnAuto.Enabled = $true; $btnOk.Enabled = $true
                    return
                }

                $target = Get-CdpPageTarget $port "*$BaseHost*"
                if (-not $target) { continue }

                $entries = Get-CdpLocalStorage $target.webSocketDebuggerUrl $origin
                if (-not $entries) { continue }

                foreach ($e in $entries) {
                    if ($e[0] -eq 'refresh_token' -and $e[1]) { $token = $e[1]; break }
                }
                if ($token) { break }
            }

            if ($script:AutoCancel) { return }

            if (-not $token) {
                $lblStatus.ForeColor = $colErr
                $lblStatus.Text = "等待超时,没读到 Token。请确认已登录成功,或改用手动粘贴。"
                $btnAuto.Enabled = $true; $btnOk.Enabled = $true
                return
            }

            $lblStatus.ForeColor = $colDim
            $lblStatus.Text = "已读到 Token,正在验证…"
            $dlg.Refresh()

            $exp = Save-ValidatedToken $token
            Write-Log "refresh_token auto-fetched via browser, expiry $exp"

            try { if (-not $script:AutoBrowser.HasExited) { $script:AutoBrowser.CloseMainWindow() | Out-Null } } catch {}

            $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $dlg.Close()
        } catch {
            & $showError $_.Exception.Message
            $btnAuto.Enabled = $true
            $btnOk.Enabled = $true
        }
    })

    $result = $dlg.ShowDialog()
    $script:AutoCancel = $true
    $dlg.Dispose()
    if ($timer -and $timerWasOn) { $timer.Start() }
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) { Do-Refresh }
}

$miToken.Add_Click({ Show-TokenDialog })
$miRefresh.Add_Click({ Do-Refresh })

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = $RefreshIntervalMs   # the count-up tween is sized off this too
$timer.Add_Tick({ Do-Refresh })
$timer.Start()

Update-Layout
Set-InitialPosition
if (($args -contains '--configure') -or (-not (Test-Path $AuthPath))) {
    # First run (or explicit request): ask for the token instead of showing a bare error
    $form.Add_Shown({ Show-TokenDialog })
} else {
    $form.Add_Shown({ Do-Refresh })
}
[System.Windows.Forms.Application]::Run($form)

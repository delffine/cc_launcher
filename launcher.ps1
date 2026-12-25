#requires -version 5.1
<#
  Universal Claude Code launcher (ASCII-only source; UI strings live in launcher.config.json
  so that Windows PowerShell 5.1 codepage quirks cannot corrupt Cyrillic text).
  Fetches live model list + prices from the AI gateway, ranks coding models
  (tier-aware, cache-aware) and launches `claude` in the current folder.
#>
[CmdletBinding()]
param(
    [switch]$List,
    [switch]$Refresh,
    [switch]$ProbeTop,
    [int]$Ctx = 0,
    [int]$Top = 0,
    [string]$Model
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$OutputEncoding = New-Object System.Text.UTF8Encoding $false

# ---------------------------------------------------------------- config ----
$script:Root = $PSScriptRoot
if (-not $script:Root) { $script:Root = Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:CfgPath = Join-Path $script:Root 'launcher.config.json'
if (-not (Test-Path $script:CfgPath)) { Write-Host "Config not found: $($script:CfgPath)"; exit 1 }
$script:Cfg = Get-Content -Raw -Encoding UTF8 $script:CfgPath | ConvertFrom-Json
$script:UI  = $script:Cfg.ui
$script:TopN = [int]$script:Cfg.topN
if ($Top -gt 0) { $script:TopN = [int]$Top }

function U  { param([string]$k) return [string]$script:UI.$k }
function UF { param([string]$k, [object[]]$a) return ([string]$script:UI.$k -f $a) }

# ------------------------------------------------------------- gateway ------
$script:BaseUrl = ''
if ($script:Cfg.baseUrl) { $script:BaseUrl = [string]$script:Cfg.baseUrl }
if ($script:Cfg.baseUrlEnv) {
    $v = [Environment]::GetEnvironmentVariable([string]$script:Cfg.baseUrlEnv)
    if ($v) { $script:BaseUrl = $v }
}
$script:Token = ''
if ($script:Cfg.tokenEnv) { $script:Token = [Environment]::GetEnvironmentVariable([string]$script:Cfg.tokenEnv) }
$script:BaseUrl = $script:BaseUrl.TrimEnd('/')

$script:CacheDir = Join-Path $env:LOCALAPPDATA 'claude-launcher\cache'
if (-not (Test-Path $script:CacheDir)) { New-Item -ItemType Directory -Force -Path $script:CacheDir | Out-Null }
$script:ProbeFile = Join-Path $script:CacheDir 'probe.json'
$script:ForceRefresh = [bool]$Refresh

if ($Ctx -le 0) { $Ctx = [int]$script:Cfg.targetContextTokens }

function Invoke-GwGet {
    param([string]$Path)
    # IMPORTANT: only Bearer here. Adding x-api-key/anthropic-version makes the gateway
    # serve the anthropic-style 100-model list and ignore ?all=true (no metadata/tiers).
    $headers = @{ 'Authorization' = "Bearer $($script:Token)"; 'Accept' = 'application/json' }
    Invoke-RestMethod -Uri ($script:BaseUrl + $Path) -Headers $headers -Method Get -TimeoutSec 90
}

function Get-CachedData {
    param([string]$Name, [string]$Path, [int]$TtlMin)
    $file = Join-Path $script:CacheDir ($Name + '.json')
    $data = $null; $fresh = $false
    if (Test-Path $file) {
        try {
            $c = Get-Content -Raw -Encoding UTF8 $file | ConvertFrom-Json
            if ($null -ne $c.data) {
                $data = $c.data
                if ($c.fetchedAt) {
                    $age = ((Get-Date) - [datetime]$c.fetchedAt).TotalMinutes
                    if (-not $script:ForceRefresh -and $age -lt $TtlMin) { $fresh = $true }
                }
            }
        } catch { }
    }
    if (-not $fresh) {
        try {
            $resp = Invoke-GwGet $Path
            $data = $resp.data
            $obj = [pscustomobject]@{ fetchedAt = (Get-Date).ToString('o'); data = $data }
            $obj | ConvertTo-Json -Depth 40 | Set-Content -Encoding UTF8 $file
        } catch {
            if ($null -eq $data) { throw }
            $script:UsedStale = $true
        }
    }
    return $data
}

# ------------------------------------------------------------- helpers ------
function NormName {
    param([string]$s)
    if ([string]::IsNullOrEmpty($s)) { return '' }
    return ($s.ToLower() -replace '[^a-z0-9.]', '')
}
function ToD {
    param($v)
    if ($null -eq $v) { return $null }
    try { return [double]$v } catch { return $null }
}
function Trunc {
    param([string]$s, [int]$n)
    if ($null -eq $s) { return '' }
    if ($s.Length -gt $n) { return $s.Substring(0, $n - 1) + '~' }
    return $s
}
function FmtCtx {
    param($c)
    if ($null -eq $c) { return '-' }
    if ($c -ge 1000000) { return ('{0:0.##}M' -f ($c / 1000000)) }
    return ('{0:0}k' -f ($c / 1000))
}

function Get-EffPrice {
    param($Variant, [double]$C)
    $tier = $null
    if ($Variant.contextTiers) {
        foreach ($t in ($Variant.contextTiers | Sort-Object { [double]$_.minContextTokens })) {
            if ($C -ge [double]$t.minContextTokens) { $tier = $t }
        }
    }
    if ($tier) {
        $inp = ToD $tier.inputRub; $out = ToD $tier.outputRub; $cr = ToD $tier.cachedInputRub
    } else {
        $inp = ToD $Variant.inputRub; $out = ToD $Variant.outputRub; $cr = ToD $Variant.cacheReadRub
    }
    if ($null -eq $cr) { $cr = $inp }
    return [pscustomobject]@{ inp = $inp; out = $out; cr = $cr; tiered = ($null -ne $tier) }
}

function Get-Ranking {
    param($Pricing, $Models, [double]$C)

    $minCtx = ToD $script:Cfg.filters.minContextWindow
    $minUp  = ToD $script:Cfg.filters.minUptime24
    $exFree = [bool]$script:Cfg.filters.excludeFree
    $wIn  = ToD $script:Cfg.weights.input
    $wCr  = ToD $script:Cfg.weights.cacheRead
    $wOut = ToD $script:Cfg.weights.output
    $excl = @(); if ($script:Cfg.exclude) { $excl = @($script:Cfg.exclude) }

    $byId = @{}; $byNorm = @{}
    foreach ($x in $Models) {
        if ($x.type -ne 'chat') { continue }
        if ($null -eq $x.architecture -or $null -eq $x.architecture.output_modalities) { continue }
        if (-not (@($x.architecture.output_modalities) -contains 'text')) { continue }
        $cw = ToD $x.context_window
        if ($null -eq $cw -or $cw -lt $minCtx) { continue }
        $byId[[string]$x.id] = $x
        $k = NormName ([string]$x.display_name)
        if (-not $byNorm.ContainsKey($k)) { $byNorm[$k] = $x }
    }

    $rows = @()
    foreach ($m in $Pricing) {
        $name = [string]$m.model
        $skip = $false
        foreach ($e in $excl) {
            if ($e -and $name.ToLower().Contains(([string]$e).ToLower())) { $skip = $true; break }
        }
        if ($skip) { continue }

        $meta = $null
        if ($byId.ContainsKey($name)) { $meta = $byId[$name] }
        if ($null -eq $meta) {
            $n = NormName $name
            if ($byNorm.ContainsKey($n)) { $meta = $byNorm[$n] }
        }
        if ($null -eq $meta) {
            $n = NormName $name
            foreach ($k in $byId.Keys) {
                $kn = NormName $k
                if ($kn -eq $n -or $kn.EndsWith($n)) { $meta = $byId[$k]; break }
            }
        }
        if ($null -eq $meta) { continue }

        $up = $null
        try { if ($meta.uptime_pct) { $up = ToD $meta.uptime_pct.'24h' } } catch { $up = $null }
        if ($null -ne $up -and $null -ne $minUp -and $up -lt $minUp) { continue }

        $best = $null
        foreach ($v in $m.variants) {
            $ep = Get-EffPrice $v $C
            if ($null -eq $ep.inp -or $null -eq $ep.out) { continue }
            if ($exFree -and $ep.inp -eq 0 -and $ep.out -eq 0) { continue }
            $score = $wIn * $ep.inp + $wCr * $ep.cr + $wOut * $ep.out
            if ($null -eq $best -or $score -lt $best.score) {
                $best = [pscustomobject]@{
                    score = $score; alias = [string]$v.addressAs
                    inp = $ep.inp; out = $ep.out; cr = $ep.cr
                    tiered = $ep.tiered; provider = [string]$v.providerAlias
                }
            }
        }
        if ($null -eq $best) { continue }

        $rows += [pscustomobject]@{
            score   = [math]::Round($best.score, 3)
            model   = $name
            display = [string]$meta.display_name
            alias   = $best.alias
            provider= $best.provider
            inp     = [math]::Round($best.inp, 2)
            out     = [math]::Round($best.out, 2)
            cr      = [math]::Round($best.cr, 2)
            ctx     = (ToD $meta.context_window)
            uptime  = $up
            tiered  = $best.tiered
        }
    }
    return @($rows | Sort-Object score)
}

# ------------------------------------------------------------- probe --------
function Load-Probe {
    $h = @{}
    if (Test-Path $script:ProbeFile) {
        try {
            $o = Get-Content -Raw -Encoding UTF8 $script:ProbeFile | ConvertFrom-Json
            foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }
        } catch { }
    }
    return $h
}
function Save-Probe { param($h) $h | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 $script:ProbeFile }

function Invoke-ToolProbe {
    param([string]$Alias, [int]$TimeoutSec)
    $payload = @{
        model      = $Alias
        max_tokens = 256
        messages   = @(@{ role = 'user'; content = 'Call the ping tool with x=1.' })
        tools      = @(@{
                name        = 'ping'
                description = 'ping tool'
                input_schema = @{ type = 'object'; properties = @{ x = @{ type = 'string' } }; required = @('x') }
            })
    }
    $body = $payload | ConvertTo-Json -Depth 12
    $headers = @{ 'x-api-key' = $script:Token; 'anthropic-version' = '2023-06-01'; 'content-type' = 'application/json' }
    try {
        $r = Invoke-RestMethod -Uri ($script:BaseUrl + '/v1/messages') -Method Post -Headers $headers `
            -Body $body -ContentType 'application/json' -TimeoutSec $TimeoutSec
        if ($r.content) {
            foreach ($c in $r.content) { if ($c.type -eq 'tool_use') { return 'yes' } }
        }
        return 'no'
    } catch { return 'error' }
}

function Get-ToolMark {
    param([string]$Alias, $Probe)
    if ($Probe.ContainsKey($Alias)) {
        $rec = $Probe[$Alias]
        $age = 999.0
        try { $age = ((Get-Date) - [datetime]$rec.ts).TotalDays } catch { }
        if ($age -le [double]$script:Cfg.probe.cacheDays) {
            switch ([string]$rec.result) {
                'yes' { return (U 'toolYes') }
                'no'  { return (U 'toolNo') }
                default { return (U 'toolErr') }
            }
        }
    }
    return (U 'toolUnknown')
}

# ------------------------------------------------------------- display ------
function Get-ProjectInfo {
    $cwd = (Get-Location).Path
    $tags = @()
    foreach ($f in @('.git', 'CLAUDE.md', 'package.json', 'pyproject.toml', 'requirements.txt', 'composer.json', 'go.mod', 'Cargo.toml')) {
        if (Test-Path (Join-Path $cwd $f)) { $tags += $f }
    }
    return [pscustomobject]@{ path = $cwd; name = (Split-Path -Leaf $cwd); tags = $tags }
}

function Show-Header {
    $p = Get-ProjectInfo
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
    Write-Host ('  ' + (U 'title')) -ForegroundColor Cyan
    Write-Host ('  ' + (UF 'project' @($p.name)) + '   ' + $p.path) -ForegroundColor Gray
    if ($p.tags.Count -gt 0) { Write-Host ('  ' + (UF 'projectTags' @(($p.tags -join ', ')))) -ForegroundColor DarkGray }
    Write-Host ('  ' + (UF 'priceNote' @([math]::Round($Ctx / 1000)))) -ForegroundColor DarkGray
    Write-Host ('=' * 78) -ForegroundColor DarkCyan
}

function Show-Rows {
    param($Rows, $Probe)
    Write-Host (U 'colHead') -ForegroundColor Yellow
    $i = 0
    foreach ($r in $Rows) {
        $i++
        $line = '{0,3}  {1,-30}  {2,-28}  {3,7}  {4,7}  {5,6}  {6,4}' -f `
            $i, (Trunc $r.display 30), (Trunc $r.alias 28), $r.inp, $r.out, (FmtCtx $r.ctx), (Get-ToolMark $r.alias $Probe)
        Write-Host $line
    }
    Write-Host ''
}

# ------------------------------------------------------------- launch -------
function Invoke-Launch {
    param($Row, [string]$Mode)
    $env:ANTHROPIC_BASE_URL = $script:BaseUrl
    if ($script:Token) { $env:ANTHROPIC_AUTH_TOKEN = $script:Token }
    if ($script:Cfg.setSmallFastModel -and $script:CheapestAlias) {
        $env:ANTHROPIC_SMALL_FAST_MODEL = [string]$script:CheapestAlias
    }
    # Give Claude Code the real context window of the (unrecognized) gateway model
    # so auto-compact uses the right size instead of assuming 1M.
    if ($Row.ctx -and [double]$Row.ctx -gt 0) {
        $env:CLAUDE_CODE_MAX_CONTEXT_TOKENS = [string][int]$Row.ctx
    } else {
        Remove-Item Env:\CLAUDE_CODE_MAX_CONTEXT_TOKENS -ErrorAction SilentlyContinue
    }
    $args = @('--model', $Row.alias)
    if ($Mode -eq 'continue') { $args += '-c' }
    elseif ($Mode -eq 'resume') { $args += '--resume' }

    Write-Host ''
    Write-Host (UF 'launching' @($Row.display, $Row.alias)) -ForegroundColor Green
    & claude @args
    $code = $LASTEXITCODE
    Write-Host ''
    Write-Host (UF 'exited' @($code)) -ForegroundColor DarkGray
    Read-Host (U 'pressEnter') | Out-Null
}

function Ask-SessionMode {
    param($Row)
    Write-Host ''
    Write-Host (UF 'sessionHeader' @($Row.display)) -ForegroundColor Cyan
    Write-Host (U 'sessionNew')
    Write-Host (U 'sessionContinue')
    Write-Host (U 'sessionResume')
    $a = (Read-Host (U 'sessionPrompt')).Trim()
    switch ($a) {
        '2' { return 'continue' }
        '3' { return 'resume' }
        default { return 'new' }
    }
}

# ------------------------------------------------------------- main ---------
if (-not $script:Token) {
    Write-Host (U 'tokenMissing') -ForegroundColor Red
    exit 2
}

$script:UsedStale = $false
$ttl = [int]$script:Cfg.cacheTtlMinutes
try {
    $pricing = Get-CachedData 'pricing' '/v1/pricing' $ttl
    $models  = Get-CachedData 'models'  '/v1/models?all=true' $ttl
} catch {
    Write-Host (U 'fetchFail') -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor DarkRed
    exit 3
}

$ranking = Get-Ranking $pricing $models ([double]$Ctx)
$script:CheapestAlias = if ($ranking.Count -gt 0) { $ranking[0].alias } else { $null }
$probe = Load-Probe

if ($script:UsedStale) { Write-Host (U 'fetchFail') -ForegroundColor Yellow }

# ---------- list mode ----------
if ($List) {
    Show-Header
    if ($ranking.Count -eq 0) { Write-Host (U 'noModels') -ForegroundColor Red; exit 0 }
    $viewTop = @($ranking | Select-Object -First ([int]$script:TopN))
    Show-Rows $viewTop $probe
    exit 0
}

# ---------- probe top ----------
if ($ProbeTop) {
    $probeRows = @($ranking | Select-Object -First ([int]$script:TopN))
    Write-Host (UF 'probeStart' @($probeRows.Count)) -ForegroundColor Cyan
    foreach ($r in $probeRows) {
        $res = Invoke-ToolProbe $r.alias ([int]$script:Cfg.probe.timeoutSeconds)
        $probe[$r.alias] = [pscustomobject]@{ result = $res; ts = (Get-Date).ToString('o') }
        Write-Host (UF 'probeItem' @($r.display, $res))
    }
    Save-Probe $probe
    Write-Host (U 'probeDone') -ForegroundColor Green
    Show-Header; Show-Rows $probeRows $probe
    exit 0
}

# ---------- single model ----------
if ($Model) {
    $row = $ranking | Where-Object { $_.alias -eq $Model -or $_.model -eq $Model -or $_.display -eq $Model } | Select-Object -First 1
    if ($null -eq $row) { Write-Host "Model not found: $Model" -ForegroundColor Red; exit 4 }
    Invoke-Launch $row 'new'
    exit 0
}

# ---------- interactive loop ----------
$showAll = $false
while ($true) {
    Show-Header
    if ($script:ForceRefresh) {
        Write-Host (U 'refresh') -ForegroundColor DarkGray
        try {
            $pricing = Get-CachedData 'pricing' '/v1/pricing' 0
            $models  = Get-CachedData 'models'  '/v1/models?all=true' 0
            $ranking = Get-Ranking $pricing $models ([double]$Ctx)
            $script:CheapestAlias = if ($ranking.Count -gt 0) { $ranking[0].alias } else { $null }
            $script:UsedStale = $false
        } catch { Write-Host (U 'fetchFail') -ForegroundColor Red }
        $script:ForceRefresh = $false
    }
    if ($script:UsedStale) { Write-Host (U 'fetchFail') -ForegroundColor Yellow }

    if ($ranking.Count -eq 0) { Write-Host (U 'noModels') -ForegroundColor Red; Read-Host (U 'pressEnter') | Out-Null; break }

    if ($showAll) {
        Write-Host (UF 'allTitle' @([math]::Min(30, $ranking.Count))) -ForegroundColor Yellow
        $view = $ranking | Select-Object -First 30
    } else {
        $view = $ranking | Select-Object -First $script:TopN
    }
    Show-Rows $view $probe
    Write-Host (U 'menu') -ForegroundColor DarkGray

    $sel = (Read-Host (U 'prompt')).Trim()
    if ($sel -eq '' ) { continue }
    if ($sel -eq '0' -or $sel -eq 'q' -or $sel -eq 'Q') { break }
    if ($sel -eq 'r' -or $sel -eq 'R') { $script:ForceRefresh = $true; continue }
    if ($sel -eq 'a' -or $sel -eq 'A') { $showAll = -not $showAll; continue }
    if ($sel -eq 'p' -or $sel -eq 'P') {
        Write-Host (UF 'probeStart' @($view.Count)) -ForegroundColor Cyan
        foreach ($r in $view) {
            $res = Invoke-ToolProbe $r.alias ([int]$script:Cfg.probe.timeoutSeconds)
            $probe[$r.alias] = [pscustomobject]@{ result = $res; ts = (Get-Date).ToString('o') }
            Write-Host (UF 'probeItem' @($r.display, $res))
        }
        Save-Probe $probe
        Write-Host (U 'probeDone') -ForegroundColor Green
        continue
    }

    $idx = 0
    if ([int]::TryParse($sel, [ref]$idx)) {
        if ($idx -ge 1 -and $idx -le $view.Count) {
            $row = $view[$idx - 1]
            $mode = Ask-SessionMode $row
            Invoke-Launch $row $mode
            continue
        }
    }
    Write-Host (U 'invalid') -ForegroundColor Red
}

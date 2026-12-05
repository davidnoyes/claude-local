#Requires -Version 5.1
<#
.SYNOPSIS
    Sets up the local Qwen3.6-35B-A3B coding model with llama.cpp's llama-server and the `claude-local` command for Claude Code.

.DESCRIPTION
    Run Setup.cmd from this folder (or: powershell -ExecutionPolicy Bypass -File Setup-LocalQwen.ps1)
    as your normal user, NOT as administrator. Keep the other files of this folder next to it:
        qwen36-template-fixed.jinja   Qwen chat template that accepts the mid-conversation system messages Claude Code sends
        local-qwen.ps1                claude-local / Start-LocalQwen / Stop-LocalQwen, added to your PowerShell profile

    Steps (each is skipped if already done, so the script is safe to re-run; no manual steps):
      1. Checks hardware, disk space and the PowerShell script policy
      2. Installs Claude Code if missing (nothing else is installed beyond what running the model needs)
      3. Downloads llama.cpp (pinned, tested build, Vulkan) and checks its SHA-256
      4. Downloads the model (~21 GB) with Windows' built-in curl (or aria2, much faster, if you have it), or reuses an existing copy (e.g. from LM Studio)
      5. Writes the server settings to ~\llama.cpp\local-qwen.json
      6. Adds claude-local to your Windows PowerShell profile
      7. Starts llama-server and tests it end to end

.PARAMETER ContextLength  Context window in tokens (default 32768; lower it on PCs with less than 16 GB VRAM / 32 GB RAM).
.PARAMETER Port           Local port for llama-server (default 8080).
.PARAMETER ModelDir       Where to download the model if no copy exists (default ~\models\Qwen3.6-35B-A3B-GGUF).
#>
param(
    [int]$ContextLength = 32768,
    [int]$Port = 8080,
    [string]$ModelDir = (Join-Path $env:USERPROFILE 'models\Qwen3.6-35B-A3B-GGUF')
)

$ErrorActionPreference = 'Stop'
$Here        = $PSScriptRoot
$LlamaRoot   = Join-Path $env:USERPROFILE 'llama.cpp'
# Pinned llama.cpp build: b12977 is the stable v1.1.1 release, tested with this setup on 2026-12-05.
$LlamaBuild  = 'b12977'
$LlamaZip    = "llama-$LlamaBuild-bin-win-vulkan-x64.zip"
$LlamaUrl    = "https://github.com/ggml-org/llama.cpp/releases/download/$LlamaBuild/$LlamaZip"
$LlamaSha256 = '7eb25d19b6279242eadcd6bca45a1ffb2660b7de7fe074014ae6e2dc739c511f'
$LlamaDir    = Join-Path $LlamaRoot "$LlamaBuild-vulkan"
$ServerExe   = Join-Path $LlamaDir 'llama-server.exe'
$Alias       = 'qwen3.6-35b-a3b'
$ModelName   = 'Qwen3.6-35B-A3B-Q4_K_M.gguf'
$ModelSize   = 21166757728
$ModelUrl    = "https://huggingface.co/lmstudio-community/Qwen3.6-35B-A3B-GGUF/resolve/main/$ModelName"
$Template    = Join-Path $LlamaRoot 'qwen36-template-fixed.jinja'
$ConfigFile  = Join-Path $LlamaRoot 'local-qwen.json'
$ProfileFile = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1'
$BlockStart  = '# >>> local-qwen (LocalQwenSetup) >>>'
$BlockEnd    = '# <<< local-qwen (LocalQwenSetup) <<<'

function Write-Step([string]$Text) { Write-Host "`n=== $Text" -ForegroundColor Cyan }
function Write-Note([string]$Text) { Write-Host "    $Text" -ForegroundColor Gray }
function Write-Ok([string]$Text)   { Write-Host "    OK: $Text" -ForegroundColor Green }
function Write-Caution([string]$Text) { Write-Host "    ! $Text" -ForegroundColor Yellow }

function Confirm-Continue([string]$Question) {
    $a = Read-Host "    $Question [y/N]"
    if ($a -notmatch '^(y|yes)$') { throw 'Stopped by user.' }
}

function Update-SessionPath {
    $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
}

function Find-ExistingModel {
    $candidates = @(
        (Join-Path $ModelDir $ModelName),
        (Join-Path $env:USERPROFILE ".lmstudio\models\lmstudio-community\Qwen3.6-35B-A3B-GGUF\$ModelName")
    )
    foreach ($p in $candidates) {
        if ((Test-Path $p) -and (Get-Item $p).Length -eq $ModelSize -and -not (Test-Path "$p.aria2")) { return $p }
    }
    return $null
}

# ---------------------------------------------------------------------------
Write-Step '1/7  Checking this PC'
foreach ($f in 'qwen36-template-fixed.jinja', 'local-qwen.ps1') {
    if (-not (Test-Path (Join-Path $Here $f))) { throw "Missing $f next to this script. Copy the whole LocalQwenSetup folder." }
}
Get-ChildItem $Here -File | Unblock-File   # files copied from another PC/USB/OneDrive may be marked as downloaded

$identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if ($identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Caution 'Running as administrator: per-user installs and the profile could end up in the wrong place.'
    Confirm-Continue 'Continue anyway?'
}

$ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
# WMI caps AdapterRAM at 4 GB, so read the real VRAM size from the display driver's registry keys.
$vramBytes = 0
Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -ErrorAction SilentlyContinue |
    ForEach-Object {
        $v = $_.'HardwareInformation.qwMemorySize'
        if ($v -is [long] -or $v -is [int] -or $v -is [uint64]) { if ([int64]$v -gt $vramBytes) { $vramBytes = [int64]$v } }
    }
$vramGB = [math]::Round($vramBytes / 1GB, 1)
$gpuName = (Get-CimInstance Win32_VideoController | Sort-Object AdapterRAM -Descending | Select-Object -First 1).Name
Write-Note "GPU: $gpuName ($vramGB GB VRAM)   RAM: $ramGB GB"
if ($ramGB -lt 30 -or ($vramGB -gt 0 -and $vramGB -lt 15)) {
    Write-Caution 'The original setup has 16 GB VRAM and 32 GB RAM. With less, the 21 GB model may not load at 32K or may run much slower.'
    Write-Caution 'If loading fails, run this again with a smaller context, e.g.  Setup.cmd -ContextLength 16384'
    Confirm-Continue 'Continue anyway?'
}

$existingModel = Find-ExistingModel
$drive = Get-PSDrive -Name $ModelDir.Substring(0, 1)
$freeGB = [math]::Round($drive.Free / 1GB, 1)
Write-Note "Free space on $($drive.Name): $freeGB GB"
if (-not $existingModel -and $freeGB -lt 26) {
    throw "Only $freeGB GB free on $($drive.Name):. The model needs ~21 GB plus room for llama.cpp (26 GB recommended)."
}

# The profile that defines claude-local is a script, so script execution must be allowed for your user.
$cu = Get-ExecutionPolicy -Scope CurrentUser
$lm = Get-ExecutionPolicy -Scope LocalMachine
$effective = if ($cu -ne 'Undefined') { $cu } else { $lm }
if ($effective -in 'Restricted', 'AllSigned', 'Undefined') {
    Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned -Force
    Write-Ok 'PowerShell script policy for your user set to RemoteSigned (needed to load your profile)'
} else {
    Write-Ok "PowerShell script policy: $effective"
}

# ---------------------------------------------------------------------------
Write-Step '2/7  Claude Code'
Update-SessionPath

if (Get-Command claude -ErrorAction SilentlyContinue) {
    Write-Ok 'Claude Code already installed'
} else {
    Write-Note 'Installing Claude Code (official installer from claude.ai) ...'
    Invoke-RestMethod 'https://claude.ai/install.ps1' | Invoke-Expression
    Update-SessionPath
    $localBin = Join-Path $env:USERPROFILE '.local\bin'
    if (-not (Get-Command claude -ErrorAction SilentlyContinue) -and (Test-Path (Join-Path $localBin 'claude.exe'))) {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        if ($userPath -notlike "*$localBin*") { [Environment]::SetEnvironmentVariable('Path', ($userPath.TrimEnd(';') + ";$localBin"), 'User') }
        Update-SessionPath
    }
    if (-not (Get-Command claude -ErrorAction SilentlyContinue)) { throw 'Claude Code did not install. See https://code.claude.com/docs for manual install.' }
    Write-Ok 'Claude Code installed'
}

# ---------------------------------------------------------------------------
Write-Step "3/7  llama.cpp $LlamaBuild (Vulkan)"
if (Test-Path $ServerExe) {
    Write-Ok "already at $LlamaDir"
} else {
    $dlDir = Join-Path $LlamaRoot 'download'
    New-Item -ItemType Directory -Force $dlDir | Out-Null
    $zip = Join-Path $dlDir $LlamaZip
    Write-Note "Downloading $LlamaUrl ..."
    $ProgressPreference = 'SilentlyContinue'   # the progress bar makes Invoke-WebRequest very slow in Windows PowerShell
    Invoke-WebRequest $LlamaUrl -OutFile $zip -UseBasicParsing
    $ProgressPreference = 'Continue'
    $hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne $LlamaSha256) { Remove-Item $zip -Force; throw "llama.cpp download has the wrong SHA-256 ($hash). Not installing it." }
    New-Item -ItemType Directory -Force $LlamaDir | Out-Null
    Expand-Archive $zip $LlamaDir -Force
    if (-not (Test-Path $ServerExe)) { throw "llama-server.exe not found in $LlamaDir after extracting." }
    Write-Ok "installed to $LlamaDir (checksum verified)"
}

# ---------------------------------------------------------------------------
Write-Step '4/7  Model (lmstudio-community Qwen3.6-35B-A3B Q4_K_M)'
if ($existingModel) {
    $modelPath = $existingModel
    Write-Ok "using existing copy: $modelPath"
} else {
    $aria = Get-Command aria2c -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    if (-not $aria) {
        $aria = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet') -Recurse -Filter aria2c.exe -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    $curl = Join-Path $env:WINDIR 'System32\curl.exe'   # built into Windows 10 (1803+) and 11
    if (-not $aria -and -not (Test-Path $curl)) { throw "Neither aria2c nor $curl found to download the model." }
    New-Item -ItemType Directory -Force $ModelDir | Out-Null
    $modelPath = Join-Path $ModelDir $ModelName
    # A partial file from aria2 is written in scattered pieces, so curl can't resume it: start over.
    if (-not $aria -and (Test-Path "$modelPath.aria2")) { Remove-Item $modelPath, "$modelPath.aria2" -Force -ErrorAction SilentlyContinue }
    if (-not $aria) {
        Write-Note 'Using Windows'' built-in curl (one connection). If it is slow, you can stop it (Ctrl+C), install aria2'
        Write-Note 'yourself (winget install aria2.aria2) for 16 connections, and run the setup again: it resumes the download.'
    }
    for ($try = 1; $try -le 3; $try++) {
        Write-Note "Downloading $ModelName ($([math]::Round($ModelSize / 1GB, 1)) GB), attempt $try ..."
        if ($aria) {
            # 16 connections; IPv6 off because it failed with "unreachable network" on the original PC's network.
            & $aria -c -x 16 -s 16 -k 20M --file-allocation=none --disable-ipv6=true --auto-file-renaming=false `
                --console-log-level=warn --summary-interval=15 -d $ModelDir -o $ModelName $ModelUrl
        } else {
            # -C - resumes a partial download; --fail stops on HTTP errors instead of saving an error page.
            & $curl -L --fail -C - --retry 5 --retry-delay 5 -o $modelPath $ModelUrl
        }
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Seconds 5
    }
    if (-not ((Test-Path $modelPath) -and (Get-Item $modelPath).Length -eq $ModelSize)) {
        throw "Download of $ModelName failed or is incomplete. Run the script again to resume."
    }
    Write-Ok "downloaded to $modelPath"
}

# ---------------------------------------------------------------------------
Write-Step '5/7  Server settings'
Copy-Item (Join-Path $Here 'qwen36-template-fixed.jinja') $Template -Force
$extraArgs = @()
if (Test-Path $ConfigFile) {   # keep any extra llama-server options added by hand
    $old = Get-Content $ConfigFile -Raw | ConvertFrom-Json
    if ($old.ExtraArgs) { $extraArgs = @($old.ExtraArgs) }
}
$config = [ordered]@{
    Server        = $ServerExe
    Model         = $modelPath
    Template      = $Template
    Alias         = $Alias
    ContextLength = $ContextLength
    Port          = $Port
    ExtraArgs     = $extraArgs
}
[IO.File]::WriteAllText($ConfigFile, ($config | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
Write-Ok "written to $ConfigFile"

# ---------------------------------------------------------------------------
Write-Step '6/7  claude-local in your PowerShell profile'
$block = [IO.File]::ReadAllText((Join-Path $Here 'local-qwen.ps1')).Trim()
New-Item -ItemType Directory -Force (Split-Path $ProfileFile) | Out-Null
$prof = if (Test-Path $ProfileFile) { [IO.File]::ReadAllText($ProfileFile) } else { '' }
$blockRe = [regex]::Escape($BlockStart) + '[\s\S]*?' + [regex]::Escape($BlockEnd)
if ([regex]::IsMatch($prof, $blockRe)) {
    $newProf = [regex]::Replace($prof, $blockRe, { param($m) $block })
} else {
    $newProf = ($prof.TrimEnd() + "`r`n`r`n" + $block + "`r`n").TrimStart()
}
# An older LM Studio version of claude-local outside the block (e.g. synced by OneDrive) would clash: rename it.
$parts = [regex]::Split($newProf, "($blockRe)")
for ($i = 0; $i -lt $parts.Count; $i++) {
    if ($parts[$i] -notmatch "^$([regex]::Escape($BlockStart))" -and $parts[$i] -match 'function\s+claude-local\b') {
        $parts[$i] = [regex]::Replace($parts[$i], 'function\s+claude-local\b', 'function claude-lmstudio')
        Write-Caution 'Renamed an older claude-local (LM Studio version) in your profile to claude-lmstudio.'
    }
}
$newProf = -join $parts
if ($newProf -ne $prof) {
    if (Test-Path $ProfileFile) { Copy-Item $ProfileFile "$ProfileFile.bak" -Force }
    [IO.File]::WriteAllText($ProfileFile, $newProf, (New-Object Text.UTF8Encoding($true)))
    Write-Ok "written to $ProfileFile"
} else {
    Write-Ok 'already up to date'
}

# ---------------------------------------------------------------------------
Write-Step '7/7  Starting llama-server and testing'
. ([scriptblock]::Create($block))   # load Start-LocalQwen etc. into this session
$listener = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
if ($listener) {
    $owner = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
    if (-not $owner -or $owner.Path -ne $ServerExe) {
        throw "Port $Port is already used by $($owner.Name). Run this again with another port, e.g.  Setup.cmd -Port 8091"
    }
    Write-Note 'llama-server is already running; restarting it so the new settings apply ...'
    Stop-LocalQwen
    Start-Sleep -Seconds 2
}
Start-LocalQwen

$headers = @{ 'x-api-key' = 'local'; 'anthropic-version' = '2023-06-01' }
$body = @{
    model      = $Alias
    max_tokens = 1500
    system     = 'You are a helpful assistant.'
    messages   = @(
        @{ role = 'user'; content = ('Background notes: ' + ('the quick brown fox jumps over the lazy dog. ' * 60) + 'Say OK.') },
        @{ role = 'assistant'; content = 'OK.' },
        @{ role = 'user'; content = 'Now reply with just the word: WORKS' },
        @{ role = 'system'; content = 'Keep replies very short.' }   # what Qwen's stock template rejects
    )
} | ConvertTo-Json -Depth 6
$passed = $false
try {
    $r1 = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/messages" -Method Post -ContentType 'application/json' -Headers $headers -Body $body -TimeoutSec 300
    $reply = (($r1.content | Where-Object type -eq 'text').text -join ' ').Trim()
    Write-Ok "model replied: $reply"
    # The same request again is served from the prompt cache: input_tokens must then count only the new tokens.
    $r2 = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/messages" -Method Post -ContentType 'application/json' -Headers $headers -Body $body -TimeoutSec 300
    $u = $r2.usage
    Write-Note ("repeat request usage: input {0}, cache read {1}" -f $u.input_tokens, $u.cache_read_input_tokens)
    if ($u.cache_read_input_tokens -gt 0 -and $u.input_tokens -ge $u.cache_read_input_tokens) {
        Write-Caution 'Cached tokens are counted twice, so Claude Code would compact far too early. This build of llama.cpp behaves differently from the tested one.'
    } else {
        Write-Ok 'token counts are reported correctly'
        $passed = $true
    }
} catch {
    $msg = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
    Write-Caution "Test request failed: $msg"
}

Write-Host ''
if ($passed) { Write-Host 'Setup complete.' -ForegroundColor Green }
else { Write-Host 'Setup finished, but the final test failed (see above).' -ForegroundColor Yellow }
Write-Host @"

Next:
  * Open a NEW PowerShell window (so the profile and PATH changes load), go to a project folder and run:  claude-local
    It starts llama-server automatically if it isn't running (about 30 s).
  * llama-server is running now and holds ~15 GB of VRAM and RAM. To free that:  Stop-LocalQwen
  * Plain 'claude' still uses your normal Claude login.
  * Server log: $LlamaRoot\llama-server.log
"@

#Requires -Version 5.1
<#
.SYNOPSIS
    Sets up a local coding model (Qwen4 35B-A3B by default) with llama.cpp's llama-server and the `claude-local` command for Claude Code.

.DESCRIPTION
    Run Setup.cmd from this folder (or: powershell -ExecutionPolicy Bypass -File Setup-LocalQwen.ps1)
    as your normal user, NOT as administrator. Keep the other files of this folder next to it:
        qwen36-template-fixed.jinja   Qwen3.6 chat template that accepts the mid-conversation system messages Claude Code sends
        local-qwen.ps1                claude-local / Start-LocalQwen / Stop-LocalQwen, added to your PowerShell profile

    Models to choose from (the script asks, or pass -Model):
      1  Qwen4 35B-A3B, unsloth UD-IQ4_XS (32 GB, 2 files)             default
      2  Qwen3.6 35B-A3B, lmstudio-community Q4_K_M (21 GB)
      3  Qwen4 35B-A3B Uncensored, AtomicChat AD-IQ4_XS (35 GB)
      4  any other public GGUF model on Hugging Face: give its name and pick a file from its list
    Run the script again to switch models; downloaded models are kept, so switching back needs no new download.
    The model's vision projector (mmproj, about 0.9 GB) is downloaded too, so Claude Code can show the model screenshots
    and images. It runs on the CPU, keeping all VRAM for the model, and costs about 1-3 GB of RAM. Skip it with -NoVision.

    Steps (each is skipped if already done, so the script is safe to re-run):
      1. Checks hardware, asks which model, checks disk space and the PowerShell script policy
      2. Installs Claude Code if missing (nothing else is installed beyond what running the model needs)
      3. Downloads llama.cpp (pinned, tested build, Vulkan) and checks its SHA-256
      4. Downloads the model with Windows' built-in curl (or aria2, much faster, if you have it) and checks its SHA-256,
         or reuses an existing copy (e.g. from LM Studio)
      5. Writes the server settings to ~\llama.cpp\local-qwen.json
      6. Adds claude-local to your Windows PowerShell profile
      7. Starts llama-server and tests it end to end

.PARAMETER Model          1, 2 or 3 for the models above, or another Hugging Face model: owner/name, owner/name:QUANT or its URL. Asked if left out.
.PARAMETER Quant          With another model: the quant to use, e.g. Q4_K_M. Asked if left out and the model has several.
.PARAMETER ContextLength  Context window in tokens. Default: 131072 for Qwen4 on 16 GB cards (benchmarked), 32768 otherwise.
.PARAMETER Port           Local port for llama-server (default 8080).
.PARAMETER ModelDir       Where to download the model if no copy exists (default ~\models\<owner>\<name>).
.PARAMETER NoVision       Don't download or load the vision projector (mmproj): saves about 1 GB of disk and 1-3 GB of RAM.
#>
param(
    [string]$Model = '',
    [string]$Quant = '',
    [int]$ContextLength = 0,
    [int]$Port = 8080,
    [string]$ModelDir = '',
    [switch]$NoVision
)

$ErrorActionPreference = 'Stop'
$Here        = $PSScriptRoot
$LlamaRoot   = Join-Path $env:USERPROFILE 'llama.cpp'
# Pinned llama.cpp build: b12977 is the stable v1.1.1 release, tested with this setup on 2026-12-05.
# Qwen4 needs a recent build: Qwen4 GGUFs are reported to run on b12973, so b12977 should support them.
$LlamaBuild  = 'b12977'
$LlamaZip    = "llama-$LlamaBuild-bin-win-vulkan-x64.zip"
$LlamaUrl    = "https://github.com/ggml-org/llama.cpp/releases/download/$LlamaBuild/$LlamaZip"
$LlamaSha256 = '7eb25d19b6279242eadcd6bca45a1ffb2660b7de7fe074014ae6e2dc739c511f'
$LlamaDir    = Join-Path $LlamaRoot "$LlamaBuild-vulkan"
$ServerExe   = Join-Path $LlamaDir 'llama-server.exe'
$ModelsRoot  = Join-Path $env:USERPROFILE 'models'
$ConfigFile  = Join-Path $LlamaRoot 'local-qwen.json'
$ProfileFile = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'WindowsPowerShell\Microsoft.PowerShell_profile.ps1'
$BlockStart  = '# >>> local-qwen (LocalQwenSetup) >>>'
$BlockEnd    = '# <<< local-qwen (LocalQwenSetup) <<<'

function New-ModelFile([string]$Path, [int64]$Size, [string]$Sha256) {
    [pscustomobject]@{ Path = $Path; Size = $Size; Sha256 = $Sha256 }
}

# llama-server settings per model family (a preset's Tuning). Benchmarked on 2026-12-11 with Qwen4 Uncensored on an
# RX 9070 XT (16 GB VRAM), 32 GB RAM and the Vulkan build above: output went from 27 to 52 tokens/s and prompt
# reading from 317 to 2,038 tokens/s, with the same answers. Written to the config's TunedArgs on every run; your
# own ExtraArgs come after them on the command line, so they override these.
$TunedCommon = @('-fa', 'on', '-b', '2048', '-ub', '2048', '-ctk', 'q8_0', '-ctv', 'q8_0')
$TunedQwen4 = @(
    # Qwen4 GGUFs carry a built-in draft head (MTP); on its own it took output from 36 to 52 tokens/s.
    # The draft gets a small batch and an 8-bit cache so it fits next to the model.
    '--spec-type', 'draft-mtp', '--spec-draft-n-max', '3', '--spec-draft-n-ubatch', '512', '-ctkd', 'q8_0', '-ctvd', 'q8_0',
    # Per-layer token embeddings stay in RAM and are read on demand, leaving VRAM for the experts.
    '-ot', 'per_layer-token_embd=CPU', '--load-mode', 'none', '--lazy-mode', 'on',
    # Qwen's recommended sampling.
    '--temp', '1.0', '--top-p', '0.95', '--top-k', '20', '--min-p', '0.0'
)
# Where the MoE experts go, measured on a 16 GB card only. On other cards llama.cpp's automatic fitting decides.
$Tuned16GB = @('-ngl', '99', '-ncmoe', '32', '--moe-cache-mib', '2000', '--moe-cache-cpu-share', '0.5')

function Get-TunedSettings($M) {
    $s = [pscustomobject]@{ Args = @(); Context = 32768; Note = 'llama.cpp defaults (no tuned settings for this model)' }
    if ($M.Tuning -eq 'qwen4') {
        if ($vramGB -ge 15 -and $vramGB -lt 20) {
            $s.Args = $Tuned16GB + $TunedCommon + $TunedQwen4; $s.Context = 131072
            $s.Note = 'tuned for Qwen4 on 16 GB cards (benchmarked)'
        } else {
            $s.Args = $TunedCommon + $TunedQwen4
            $s.Note = 'Qwen4 speed settings; llama.cpp splits it between GPU and RAM itself (only benchmarked on 16 GB cards)'
        }
    } elseif ($M.Tuning -eq 'qwen36') {
        $s.Args = $TunedCommon
        $s.Note = 'general speed settings (not benchmarked on this model)'
    }
    $s
}

# Earlier versions kept these settings in ExtraArgs: drop the flags TunedArgs now sets (each with its value).
function Remove-TunedFlags([string[]]$Have, [string[]]$Tuned) {
    $flags = @($Tuned | Where-Object { $_ -match '^-' -and $_ -notmatch '^-\d' })
    $out = @(); $i = 0
    while ($i -lt $Have.Count) {
        if ($flags -contains $Have[$i]) {
            $i++
            if ($i -lt $Have.Count -and ($Have[$i] -notmatch '^-' -or $Have[$i] -match '^-\d')) { $i++ }
            continue
        }
        $out += $Have[$i]; $i++
    }
    $out   # callers wrap the result in @()
}

# The built-in choices. Downloads are pinned to the repo commit (Revision) the sizes and SHA-256s below were read from
# on 2026-12-06, so a later re-upload on Hugging Face cannot change what gets installed.
# Template: only Qwen3.6 needs the fixed template; Qwen4's own template (inside the GGUF) already accepts
# system messages in the middle of a conversation.
# Mmproj: the vision projector from the same repo and revision; F16 where offered, as BF16 is less well supported on some backends.
$Presets = @(
    [pscustomobject]@{
        Name = 'Qwen4 35B-A3B'; Detail = 'unsloth UD-IQ4_XS'; Note = 'recommended'
        Repo = 'unsloth/Qwen4-35B-A3B-GGUF'; Revision = '85a51187d937d87d799be9a10fa30732ee31432c'
        Alias = 'qwen4-35b-a3b'; Template = $null; Dir = $null; Tuning = 'qwen4'
        Files = @(
            (New-ModelFile 'UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf' 20516282464 '513d029c8c267ee07c9d6742dd9958629bb73d4046604524ce3a6734b813120c'),
            (New-ModelFile 'UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00002-of-00002.gguf' 11520258240 '419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4')
        )
        Mmproj = (New-ModelFile 'mmproj-F16.gguf' 899283200 '3805de49141d2695d7d399ec67766b9f9d9b5f7b00050c1f3e78b3793be77ac6')
    },
    [pscustomobject]@{
        Name = 'Qwen3.6 35B-A3B'; Detail = 'lmstudio-community Q4_K_M'; Note = ''
        Repo = 'lmstudio-community/Qwen3.6-35B-A3B-GGUF'; Revision = '68a34855558af61cbef0324d31f411be8a506b08'
        Alias = 'qwen3.6-35b-a3b'; Template = 'qwen36-template-fixed.jinja'; Tuning = 'qwen36'
        Dir = (Join-Path $ModelsRoot 'Qwen3.6-35B-A3B-GGUF')   # where earlier versions of this script downloaded it
        Files = @(
            (New-ModelFile 'Qwen3.6-35B-A3B-Q4_K_M.gguf' 21166757728 '4ac6a06bce551257267f49ad2226f8671a22519ccc1a4dde9d5b433d1f2a410d')
        )
        Mmproj = (New-ModelFile 'mmproj-Qwen3.6-35B-A3B-BF16.gguf' 902822016 'e5c205cec2fd28f66c3895e4040021ab994b860323c3db8531640305ff49b322')
    },
    [pscustomobject]@{
        Name = 'Qwen4 35B-A3B Uncensored'; Detail = 'AtomicChat AD-IQ4_XS'; Note = 'refusals removed; third-party edit'
        Repo = 'AtomicChat/Qwen4-35B-A3B-Uncensored-GGUF'; Revision = 'ba0c5c9d155d34392e68273e50d182deee651f1d'
        Alias = 'qwen4-35b-a3b-uncensored'; Template = $null; Dir = $null; Tuning = 'qwen4'
        Files = @(
            (New-ModelFile 'Qwen4-35B-A3B-Uncensored-AD-IQ4_XS.gguf' 35430220064 'b67d10ea4ec58280bf634092cd95f41dd3ae76c2cafde725998525240286f30b')
        )
        Mmproj = (New-ModelFile 'mmproj-Qwen4-35B-A3B-F16.gguf' 899283104 '2cbab98319622627295d8bc182e79e504e5417c868633119fe1c0037561f1855')
    }
)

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

# Decimal GB, as Hugging Face and model cards give file sizes.
function Format-GB([int64]$Bytes) { '{0:N1} GB' -f ($Bytes / 1e9) }

function Get-ModelBytes($M) { [int64](($M.Files | Measure-Object -Property Size -Sum).Sum) }

function Get-ModelDir($M) {
    if ($ModelDir) { return $ModelDir }
    if ($M.Dir) { return $M.Dir }
    $owner, $name = $M.Repo -split '/', 2
    Join-Path (Join-Path $ModelsRoot $owner) $name
}

function Get-LocalPath([string]$Base, [string]$RelPath) { Join-Path $Base ($RelPath -replace '/', '\') }

# A complete copy of a model file can already be in the download folder or in LM Studio's models folder.
function Find-ModelFile($M, $F) {
    $owner, $name = $M.Repo -split '/', 2
    $lms  = Join-Path $env:USERPROFILE ".lmstudio\models\$owner\$name"
    $leaf = ($F.Path -split '/')[-1]
    foreach ($p in @((Get-LocalPath (Get-ModelDir $M) $F.Path), (Get-LocalPath $lms $F.Path), (Join-Path $lms $leaf))) {
        if ((Test-Path -LiteralPath $p) -and (Get-Item -LiteralPath $p).Length -eq $F.Size -and -not (Test-Path -LiteralPath "$p.aria2")) { return $p }
    }
    return $null
}

function Test-ModelDownloaded($M) { -not @($M.Files | Where-Object { -not (Find-ModelFile $M $_) }) }

# How a model of this size is likely to run here (the GPU holds what fits, llama.cpp keeps the rest in RAM).
function Get-FitHint([int64]$Bytes) {
    $gb = $Bytes / 1GB
    if ($vramGB -gt 0 -and $gb -le $vramGB - 2) { 'fits in GPU memory' }
    elseif ($gb -le $vramGB + $ramGB - 8) { 'fits in GPU + RAM' }
    else { 'probably too big for this PC' }
}

function Invoke-HfApi([string]$Path) {
    try { Invoke-RestMethod "https://huggingface.co/api/$Path" -TimeoutSec 60 -UseBasicParsing }
    catch {
        $code = $null
        if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
        if ($code -in 401, 403, 404) {
            throw "Hugging Face has no public model by that name (HTTP $code). Check the spelling; private and gated models are not supported."
        }
        throw "Could not reach Hugging Face: $($_.Exception.Message)"
    }
}

# Another model from Hugging Face: list the repo's GGUF files (split files grouped into one choice) and let the user pick one.
function Select-CustomModel([string]$Spec, [string]$QuantWanted) {
    while (-not $Spec) { $Spec = (Read-Host '    Hugging Face model (e.g. bartowski/Some-Model-GGUF, or paste its URL)').Trim() }
    $s = $Spec.Trim() -replace '^(https?://)?(www\.)?(huggingface\.co|hf\.co)/', ''
    if (-not ($s -match '^([\w.-]+/[\w.-]+)(:([\w.-]+))?')) { throw "'$Spec' is not a Hugging Face model name (owner/name)." }
    $repo = $Matches[1]
    if ($Matches[3] -and -not $QuantWanted) { $QuantWanted = $Matches[3] }

    Write-Note "Reading the file list of $repo ..."
    $info = Invoke-HfApi "models/$repo"
    if ($info.id) { $repo = $info.id }
    $tree = Invoke-HfApi "models/$repo/tree/$($info.sha)?recursive=true"

    $groups = @{}
    $projectors = @()
    foreach ($e in @($tree)) {
        if ($e.type -ne 'file' -or $e.path -notmatch '\.gguf$') { continue }
        $leaf = ($e.path -split '/')[-1]
        if ($leaf -match '^mmproj') {
            $rank = if ($leaf -match '(?i)f16') { if ($leaf -match '(?i)bf16') { 1 } else { 0 } } elseif ($leaf -match '(?i)f32') { 2 } else { 3 }
            $projectors += [pscustomobject]@{ Rank = $rank; File = (New-ModelFile $e.path ([int64]$e.size) $(if ($e.lfs) { $e.lfs.oid } else { $null })) }
        }
        if ($leaf -match '^(mmproj|mtp-|imatrix)' -or $leaf -match '(?i)lora') { continue }   # vision, speculative-decoding, calibration and adapter side files
        $key = $e.path -replace '-\d{5}-of-\d{5}\.gguf$', ''
        if (-not $groups.ContainsKey($key)) { $groups[$key] = New-Object System.Collections.ArrayList }
        $sha = if ($e.lfs) { $e.lfs.oid } else { $null }
        [void]$groups[$key].Add((New-ModelFile $e.path ([int64]$e.size) $sha))
    }
    $choices = @(foreach ($k in $groups.Keys) {
        $files = @($groups[$k] | Sort-Object Path)
        if ($files[0].Path -match '-of-(\d{5})\.gguf$' -and $files.Count -ne [int]$Matches[1]) { continue }   # incomplete split set
        [pscustomobject]@{ Name = (($k -split '/')[-1] -replace '\.gguf$', ''); Files = $files; Size = [int64](($files | Measure-Object -Property Size -Sum).Sum) }
    }) | Sort-Object Size
    $choices = @($choices)
    if (-not $choices) { throw "$repo has no GGUF model files. This script needs a GGUF repo (their names usually end in -GGUF)." }

    if ($QuantWanted) {
        $q = [regex]::Escape($QuantWanted)
        $hit = @($choices | Where-Object { $_.Name -match "(^|[-_.])$q$" })
        if (-not $hit) { $hit = @($choices | Where-Object { $_.Name -match $q }) }
        if (-not $hit) { throw "No GGUF file in $repo matches '$QuantWanted'. Its files: $(($choices | ForEach-Object Name) -join ', ')" }
        $choices = $hit
    }
    if ($choices.Count -eq 1) {
        $pick = $choices[0]
    } else {
        Write-Host "    GGUF files in ${repo}:"
        for ($i = 0; $i -lt $choices.Count; $i++) {
            $c = $choices[$i]
            Write-Host ('    {0,3}) {1,-48} {2,9}  {3}' -f ($i + 1), $c.Name, (Format-GB $c.Size), (Get-FitHint $c.Size))
        }
        do { $a = Read-Host "    Which one? [1-$($choices.Count)]" } until ($a -match '^\d+$' -and [int]$a -ge 1 -and [int]$a -le $choices.Count)
        $pick = $choices[[int]$a - 1]
    }
    $name = ($repo -split '/', 2)[1]
    [pscustomobject]@{
        Name = $pick.Name; Detail = $repo; Note = ''
        Repo = $repo; Revision = $info.sha
        Alias = ($name -replace '(?i)[-_.]gguf$', '').ToLower(); Template = $null; Dir = $null; Tuning = $null
        Files = $pick.Files
        # Prefer F16, then BF16, then F32 (smaller, and BF16 is less well supported on some backends).
        Mmproj = ($projectors | Sort-Object Rank, { $_.File.Size } | Select-Object -First 1 -ExpandProperty File)
    }
}

function Select-Model {
    if ($Model -match '^[1-3]$') { return $Presets[[int]$Model - 1] }
    if ($Model -and $Model -ne '4') { return Select-CustomModel $Model $Quant }
    if (-not $Model) {
        Write-Host ''
        Write-Host '    Which model?'
        for ($i = 0; $i -lt $Presets.Count; $i++) {
            $p = $Presets[$i]
            $bytes = Get-ModelBytes $p
            $extra = @($p.Note, (Get-FitHint $bytes))
            if (Test-ModelDownloaded $p) { $extra += 'already downloaded' }
            Write-Host ('      {0}) {1,-26} {2,-27} {3,8}   {4}' -f ($i + 1), $p.Name, $p.Detail, (Format-GB $bytes), (($extra | Where-Object { $_ }) -join ', '))
        }
        Write-Host '      4) Another GGUF model from Hugging Face'
        do { $a = Read-Host '    Choice [1]'; if (-not $a) { $a = '1' } } until ($a -match '^[1-4]$')
        if ($a -ne '4') { return $Presets[[int]$a - 1] }
    }
    Select-CustomModel '' $Quant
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

$Choice = Select-Model
$modelBytes = Get-ModelBytes $Choice
$modelDirFinal = Get-ModelDir $Choice
Write-Ok "model: $($Choice.Name) ($($Choice.Detail), $(Format-GB $modelBytes))"
$Tuned = Get-TunedSettings $Choice
if ($ContextLength -le 0) { $ContextLength = $Tuned.Context }
Write-Note "server settings: $($Tuned.Note); context $ContextLength tokens"

if ($vramGB -gt 0 -and ($modelBytes / 1GB) -gt ($vramGB + $ramGB - 8)) {
    Write-Caution "This model ($(Format-GB $modelBytes)) is close to or above this PC's $vramGB GB VRAM + $ramGB GB RAM. It may not load at $ContextLength tokens of context, or may run very slowly."
    Write-Caution 'If loading fails, pick a smaller model or run this again with a smaller context, e.g.  Setup.cmd -ContextLength 16384'
    Confirm-Continue 'Continue anyway?'
}

# Which files are already here, and which still need downloading.
$planFiles = @($Choice.Files)
if (-not $NoVision -and $Choice.Mmproj) { $planFiles += $Choice.Mmproj }   # last, so $plan[0] stays the model's first file
$plan = @(foreach ($f in $planFiles) {
    [pscustomobject]@{ File = $f; Existing = (Find-ModelFile $Choice $f); Dest = (Get-LocalPath $modelDirFinal $f.Path); IsMmproj = ($f -eq $Choice.Mmproj) }
})
if ($NoVision) { Write-Note 'Vision: off (-NoVision)' }
elseif ($Choice.Mmproj) { Write-Note "Vision: on, with $(($Choice.Mmproj.Path -split '/')[-1]) ($(Format-GB $Choice.Mmproj.Size)); skip it with -NoVision" }
else { Write-Note 'Vision: this model repo has no vision projector (mmproj), so images are not supported' }
$toDownload = @($plan | Where-Object { -not $_.Existing })
$downloadBytes = [int64](($toDownload | ForEach-Object { $_.File.Size } | Measure-Object -Sum).Sum)

$drive = Get-PSDrive -Name $modelDirFinal.Substring(0, 1)
$freeGB = [math]::Round($drive.Free / 1GB, 1)
Write-Note "Free space on $($drive.Name): $freeGB GB"
if ($toDownload -and $drive.Free -lt ($downloadBytes + 5GB)) {
    throw "Only $freeGB GB free on $($drive.Name):. The model needs $(Format-GB $downloadBytes) plus about 5 GB for llama.cpp. Free some space, or pass -ModelDir to download to another drive."
}

# The profile that defines claude-local is a script, so script execution must be allowed for your user.
$cu = Get-ExecutionPolicy -Scope CurrentUser
$lm = Get-ExecutionPolicy -Scope LocalMachine
$effective = if ($cu -ne 'Undefined') { $cu } else { $lm }
if ($effective -in 'Restricted', 'AllSigned', 'Undefined') {
    # When this script itself runs with -ExecutionPolicy Bypass (as install.ps1 and Setup.cmd start it), the new
    # setting is saved but PowerShell then throws a SecurityException saying it is overridden for this process. So
    # ignore that and check what was actually saved.
    try { Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned -Force -ErrorAction Stop }
    catch [System.Security.SecurityException] { }
    if ((Get-ExecutionPolicy -Scope CurrentUser) -ne 'RemoteSigned') {
        throw 'Could not set the PowerShell script policy for your user to RemoteSigned (a Group Policy may block it). claude-local is loaded from your PowerShell profile, which needs it.'
    }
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
Write-Step "4/7  Model: $($Choice.Name) ($($Choice.Detail))"
if ($toDownload) {
    $aria = Get-Command aria2c -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
    if (-not $aria) {
        $aria = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet') -Recurse -Filter aria2c.exe -ErrorAction SilentlyContinue |
            Select-Object -First 1 -ExpandProperty FullName
    }
    $curl = Join-Path $env:WINDIR 'System32\curl.exe'   # built into Windows 10 (1803+) and 11
    if (-not $aria -and -not (Test-Path $curl)) { throw "Neither aria2c nor $curl found to download the model." }
    if (-not $aria) {
        Write-Note 'Using Windows'' built-in curl (one connection). If it is slow, you can stop it (Ctrl+C), install aria2'
        Write-Note 'yourself (winget install aria2.aria2) for 16 connections, and run the setup again: it resumes the download.'
    }
}
foreach ($item in $plan) {
    $f = $item.File
    if ($item.Existing) { Write-Ok "using existing copy: $($item.Existing)"; continue }
    $dest = $item.Dest
    $dir  = Split-Path $dest
    $leaf = Split-Path $dest -Leaf
    New-Item -ItemType Directory -Force $dir | Out-Null
    # A partial file from aria2 is written in scattered pieces, so curl can't resume it: start over.
    if (-not $aria -and (Test-Path -LiteralPath "$dest.aria2")) { Remove-Item -LiteralPath $dest, "$dest.aria2" -Force -ErrorAction SilentlyContinue }
    $url = "https://huggingface.co/$($Choice.Repo)/resolve/$($Choice.Revision)/" + (($f.Path -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')
    for ($try = 1; $try -le 3; $try++) {
        Write-Note "Downloading $leaf ($(Format-GB $f.Size)), attempt $try ..."
        if ($aria) {
            # 16 connections; IPv6 off because it failed with "unreachable network" on the original PC's network.
            & $aria -c -x 16 -s 16 -k 20M --file-allocation=none --disable-ipv6=true --auto-file-renaming=false `
                --console-log-level=warn --summary-interval=15 -d $dir -o $leaf $url
        } else {
            # -C - resumes a partial download; --fail stops on HTTP errors instead of saving an error page.
            & $curl -L --fail -C - --retry 5 --retry-delay 5 -o $dest $url
        }
        if ($LASTEXITCODE -eq 0) { break }
        Start-Sleep -Seconds 5
    }
    if (-not ((Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -eq $f.Size)) {
        throw "Download of $leaf failed or is incomplete. Run the script again to resume."
    }
    if ($f.Sha256) {
        Write-Note "Checking the SHA-256 of $leaf (about a minute) ..."
        $h = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLower()
        if ($h -ne $f.Sha256) {
            Remove-Item -LiteralPath $dest -Force
            throw "$leaf has the wrong SHA-256, so it was deleted. Run the script again to download it again."
        }
    }
    Write-Ok "downloaded to $dest"
    $item.Existing = $dest
}
$modelPath = $plan[0].Existing   # for a model split into several files, llama.cpp is given the first and loads the rest

# ---------------------------------------------------------------------------
Write-Step '5/7  Server settings'
$templatePath = ''
if ($Choice.Template) {
    $templatePath = Join-Path $LlamaRoot $Choice.Template
    Copy-Item (Join-Path $Here $Choice.Template) $templatePath -Force
}
$extraArgs = @()
$mmproj = ''
$mmprojItem = $plan | Where-Object IsMmproj | Select-Object -First 1
if ($mmprojItem) { $mmproj = $mmprojItem.Existing }
if (Test-Path $ConfigFile) {   # keep any extra llama-server options added by hand
    $old = Get-Content $ConfigFile -Raw | ConvertFrom-Json
    if ($old.ExtraArgs) { $extraArgs = @($old.ExtraArgs) }
    if (-not $old.PSObject.Properties['TunedArgs'] -and $Tuned.Args -and $extraArgs) {
        $before = $extraArgs.Count
        $extraArgs = @(Remove-TunedFlags $extraArgs $Tuned.Args)
        if ($extraArgs.Count -lt $before) { Write-Note 'moved the settings that are now built in out of your extra llama-server options' }
    }
    # Keep a vision projector set up by hand for a model whose repo has none, but only for the same model
    # (a projector belongs to one model) and not with -NoVision.
    if (-not $mmproj -and -not $NoVision -and $old.PSObject.Properties['Mmproj'] -and $old.Mmproj -and
        $old.Model -eq $modelPath -and (Test-Path -LiteralPath $old.Mmproj)) { $mmproj = $old.Mmproj }
}
$config = [ordered]@{
    Server        = $ServerExe
    ModelName     = "$($Choice.Name) ($($Choice.Detail))"
    Repo          = $Choice.Repo
    Model         = $modelPath
    Template      = $templatePath   # empty: use the chat template inside the GGUF
    Mmproj        = $mmproj         # vision projector; empty: no vision (saves RAM)
    Alias         = $Choice.Alias
    ContextLength = $ContextLength
    Port          = $Port
    TunedArgs     = @($Tuned.Args)   # rewritten on every run of this script
    ExtraArgs     = $extraArgs       # yours: kept, and passed after TunedArgs so they override them
}
New-Item -ItemType Directory -Force $LlamaRoot | Out-Null
[IO.File]::WriteAllText($ConfigFile, ($config | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
Write-Ok "written to $ConfigFile"
if ($extraArgs) { Write-Note "kept your extra llama-server options: $($extraArgs -join ' ')" }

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
    model      = $Choice.Alias
    max_tokens = 1500
    system     = 'You are a helpful assistant.'
    messages   = @(
        @{ role = 'user'; content = ('Background notes: ' + ('the quick brown fox jumps over the lazy dog. ' * 60) + 'Say OK.') },
        @{ role = 'assistant'; content = 'OK.' },
        @{ role = 'user'; content = 'Now reply with just the word: WORKS' },
        @{ role = 'system'; content = 'Keep replies very short.' }   # what some models' stock templates reject (e.g. Qwen3.6's)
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
    if ($msg -match 'template|system') {
        Write-Caution "This model's chat template may not accept the system messages Claude Code sends mid-conversation."
    }
}

if ($passed -and $mmproj) {
    # A small picture with a word on it: the model must read it back. Image processing runs on the CPU, so allow time.
    try {
        Add-Type -AssemblyName System.Drawing
        $bmp = New-Object Drawing.Bitmap 320, 120
        $g = [Drawing.Graphics]::FromImage($bmp)
        $g.Clear([Drawing.Color]::White)
        $g.DrawString('PELICAN', (New-Object Drawing.Font 'Arial', 32, ([Drawing.FontStyle]::Bold)), [Drawing.Brushes]::Black, 20, 30)
        $ms = New-Object IO.MemoryStream
        $bmp.Save($ms, [Drawing.Imaging.ImageFormat]::Png); $g.Dispose(); $bmp.Dispose()
        $imgBody = @{
            model = $Choice.Alias; max_tokens = 1500
            messages = @(@{ role = 'user'; content = @(
                @{ type = 'image'; source = @{ type = 'base64'; media_type = 'image/png'; data = [Convert]::ToBase64String($ms.ToArray()) } },
                @{ type = 'text'; text = 'What word is written in this image? Reply with just the word.' }) })
        } | ConvertTo-Json -Depth 8
        $r3 = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/v1/messages" -Method Post -ContentType 'application/json' -Headers $headers -Body $imgBody -TimeoutSec 300
        $seen = (($r3.content | Where-Object type -eq 'text').text -join ' ').Trim()
        if ($seen -match '(?i)pelican') { Write-Ok "vision works: the model read '$seen' from a test image" }
        else { Write-Caution "Vision test: the model answered '$seen' instead of PELICAN. Images may not be read reliably." }
    } catch {
        $msg = if ($_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        Write-Caution "Vision test failed: $msg. Text still works; to turn vision off, run the setup again with -NoVision."
    }
}

Write-Host ''
if ($passed) { Write-Host "Setup complete: $($Choice.Name) ($($Choice.Detail))." -ForegroundColor Green }
else { Write-Host 'Setup finished, but the final test failed (see above).' -ForegroundColor Yellow }
Write-Host @"

Next:
  * Open a NEW PowerShell window (so the profile and PATH changes load), go to a project folder and run:  claude-local
    It starts llama-server automatically if it isn't running (loading the model takes 30 s or more).
  * llama-server is running now and holds the model in VRAM and RAM. To free that:  Stop-LocalQwen
  * To switch models, run Setup.cmd again. Downloaded models stay in $ModelsRoot, so switching back is quick.
  * Plain 'claude' still uses your normal Claude login.
  * Vision: $(if ($mmproj) { 'on. Paste screenshots into claude-local; a full-screen one takes about 25 s on the CPU, so crop when you can.' } else { 'off.' })
  * Server log: $LlamaRoot\llama-server.log (the previous run's is llama-server.prev.log; after a crash, the cause is at its end)
"@

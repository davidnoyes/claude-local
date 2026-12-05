# One-line installer for claude-local. Paste into Windows Terminal (PowerShell), as your normal user:
#   irm https://raw.githubusercontent.com/davidnoyes/claude-local/main/install.ps1 | iex
# To pass options to the setup (e.g. a smaller context for PCs with less memory):
#   & ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidnoyes/claude-local/main/install.ps1))) -ContextLength 16384
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$SetupArgs)

& {
    $ErrorActionPreference = 'Stop'
    $base = 'https://raw.githubusercontent.com/davidnoyes/claude-local/main'
    $dest = Join-Path $env:USERPROFILE 'claude-local-setup'
    New-Item -ItemType Directory -Force $dest | Out-Null
    Write-Host "Downloading the setup files to $dest ..."
    foreach ($f in 'Setup-LocalQwen.ps1', 'local-qwen.ps1', 'qwen36-template-fixed.jinja', 'Setup.cmd') {
        Invoke-WebRequest "$base/$f" -OutFile (Join-Path $dest $f) -UseBasicParsing
    }
    # Run the setup in its own Windows PowerShell process so this window's settings are untouched.
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dest 'Setup-LocalQwen.ps1') @SetupArgs
}

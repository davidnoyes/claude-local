# >>> local-qwen (LocalQwenSetup) >>>
# Local Qwen model for Claude Code, served by llama.cpp's llama-server. Settings: ~\llama.cpp\local-qwen.json
#   claude-local [claude args]   start the server if needed, then run Claude Code against it
#   Start-LocalQwen              start the server (loading the model takes 30 s or more)
#   Stop-LocalQwen               stop it and free the VRAM and RAM the model holds
# Plain `claude` keeps using your normal login. To switch models, run the LocalQwenSetup script again.
function Get-LocalQwenConfig {
    $f = Join-Path $env:USERPROFILE 'llama.cpp\local-qwen.json'
    if (-not (Test-Path $f)) { throw "Missing $f. Run the LocalQwenSetup script first." }
    Get-Content $f -Raw | ConvertFrom-Json
}

function Test-LocalQwen {
    $c = Get-LocalQwenConfig
    try { (Invoke-RestMethod "http://127.0.0.1:$($c.Port)/health" -TimeoutSec 3).status -eq 'ok' } catch { $false }
}

function Start-LocalQwen {
    $c = Get-LocalQwenConfig
    if (Test-LocalQwen) { return }
    $log = Join-Path $env:USERPROFILE 'llama.cpp\llama-server.log'
    $p = $null
    if (-not (Get-NetTCPConnection -LocalPort $c.Port -State Listen -ErrorAction SilentlyContinue)) {
        $argList = @('-m', "`"$($c.Model)`"", '--no-mmproj', '-c', $c.ContextLength, '-np', '1', '-a', $c.Alias,
            '--host', '127.0.0.1', '--port', $c.Port, '--log-file', "`"$log`"")
        # No template file means the model's own chat template (inside the GGUF) is used.
        if ($c.Template) { $argList += @('--chat-template-file', "`"$($c.Template)`"") }
        $argList += @($c.ExtraArgs | Where-Object { $_ })
        $name = if ($c.ModelName) { $c.ModelName } else { $c.Alias }
        Write-Host "Starting llama-server with $name (loading the model takes 30 s or more) ..."
        Remove-Item $log, "$log.out" -ErrorAction SilentlyContinue
        # Started through WMI so it is fully detached: it keeps running after this window closes and
        # never holds on to the caller's console or output pipe.
        $startup = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
        $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
            CommandLine = "`"$($c.Server)`" " + ($argList -join ' ')
            CurrentDirectory = (Split-Path $c.Server)
            ProcessStartupInformation = $startup
        }
        if ($r.ReturnValue -ne 0) { throw "Could not start llama-server (Win32_Process.Create returned $($r.ReturnValue))." }
        $p = Get-Process -Id $r.ProcessId -ErrorAction SilentlyContinue
    } else {
        Write-Host "Waiting for the server on port $($c.Port) to finish loading ..."
    }
    $deadline = (Get-Date).AddSeconds(300)
    while (-not (Test-LocalQwen)) {
        if ($p -and $p.HasExited) { Get-Content $log -Tail 15 -ErrorAction SilentlyContinue; throw "llama-server stopped while loading. Log: $log" }
        if ((Get-Date) -gt $deadline) { throw "llama-server not ready after 5 minutes. Log: $log" }
        Start-Sleep -Seconds 2
    }
    Write-Host "llama-server ready on port $($c.Port)."
}

function Stop-LocalQwen {
    $c = Get-LocalQwenConfig
    $procs = Get-Process llama-server -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $c.Server }
    if ($procs) {
        $procs | Stop-Process -Force -Confirm:$false
        # The process lingers ~2 s after being killed while its GPU memory is released; wait until it is gone.
        $deadline = (Get-Date).AddSeconds(30)
        while ((Get-Process -Id $procs.Id -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
        Write-Host 'llama-server stopped.'
    }
    else { Write-Host 'llama-server is not running.' }
}

function claude-local {
    $c = Get-LocalQwenConfig
    Start-LocalQwen
    # No token-count relay needed: llama-server reports cached tokens the way Claude Code expects.
    $vars = [ordered]@{
        ANTHROPIC_BASE_URL             = "http://127.0.0.1:$($c.Port)"
        ANTHROPIC_AUTH_TOKEN           = "local"
        ANTHROPIC_MODEL                = $c.Alias
        ANTHROPIC_DEFAULT_OPUS_MODEL   = $c.Alias
        ANTHROPIC_DEFAULT_SONNET_MODEL = $c.Alias
        ANTHROPIC_DEFAULT_HAIKU_MODEL  = $c.Alias
        CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = "1"
        # Must match the server's context size; unknown models are otherwise assumed to have 1M and never compact in time.
        CLAUDE_CODE_MAX_CONTEXT_TOKENS = "$($c.ContextLength)"
        # The autocompact buffer is ~13K + this value, so keep it small (Qwen's thinking counts toward it).
        CLAUDE_CODE_MAX_OUTPUT_TOKENS  = "4096"
        # Bundled skills cost ~2K tokens of the small window.
        CLAUDE_CODE_DISABLE_BUNDLED_SKILLS = "1"
    }
    foreach ($k in $vars.Keys) { Set-Item "Env:$k" $vars[$k] }

    # Only the core coding tools and no MCP servers: cuts ~17K tokens of tool definitions down to ~7K.
    # The Windows shell tool is Bash (Git Bash) when Git for Windows is installed and PowerShell otherwise; names that
    # don't exist on this PC are ignored, so both are listed. TaskStop stops commands run in the background (e.g. a dev
    # server); WebFetch reads web pages and summarises them with the local model. WebSearch is left out: it runs on
    # Anthropic's servers, so it can't work against llama-server.
    $extra = @('--strict-mcp-config', '--tools', 'Bash,PowerShell,Read,Edit,Write,Glob,Grep,TaskStop,WebFetch')
    # Auto mode needs a Claude classifier, so default to acceptEdits unless a mode is passed explicitly.
    if (-not ($args -match '^--permission-mode' -or $args -contains '--dangerously-skip-permissions')) {
        $extra += @('--permission-mode', 'acceptEdits')
    }
    try { claude @extra @args }
    finally { foreach ($k in $vars.Keys) { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } }
}
# <<< local-qwen (LocalQwenSetup) <<<

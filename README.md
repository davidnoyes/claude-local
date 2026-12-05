# claude-local

Run [Claude Code](https://code.claude.com/docs) against a local coding model on Windows: **Qwen3.6-35B-A3B** served by
[llama.cpp](https://github.com/ggml-org/llama.cpp)'s `llama-server`, started with one command, `claude-local`.

Everything stays on your PC: no API key, no usage costs. Plain `claude` keeps using your normal Claude login.

The setup installs only what running the model needs: llama.cpp, the model and, if missing, Claude Code. If you want
Claude Code to run the code it writes, install that language yourself (for example Python: `winget install Python.Python.3.14`).

## Install

Open **Windows Terminal** (PowerShell, as your normal user, not as administrator) and paste:

```powershell
irm https://raw.githubusercontent.com/davidnoyes/claude-local/main/install.ps1 | iex
```

It downloads the setup files to `%USERPROFILE%\claude-local-setup` and runs them. There are no manual steps; it may ask a
question only if your PC is below the recommended specs. Running it again is safe: finished steps are skipped.

When it says **Setup complete**, open a new terminal window, go to a project folder and run:

```powershell
claude-local
```

## Requirements

|                 | Tested with                          | Should also work (untested)               |
|-----------------|--------------------------------------|-------------------------------------------|
| GPU             | AMD Radeon RX 9070 XT, 16 GB VRAM    | any GPU with Vulkan drivers, 12-16 GB VRAM |
| RAM             | 32 GB                                | 32 GB (less: use a smaller context)        |
| Disk            | -                                    | ~26 GB free                                |
| OS              | Windows 11                           | Windows 10 (1803 or later)                 |

Speed on the tested PC: about 38 tokens/s, a ~30 s model load.

## What the setup does

1. Checks GPU memory, RAM, disk space and the PowerShell script policy (sets it to `RemoteSigned` for your user if scripts are blocked).
2. Installs Claude Code with its official installer, if missing. Nothing else is installed beyond what running the model needs.
3. Downloads llama.cpp build `b12977` (release v1.1.1, Vulkan, x64) and verifies its SHA-256.
4. Downloads the model, [`lmstudio-community/Qwen3.6-35B-A3B-GGUF`](https://huggingface.co/lmstudio-community/Qwen3.6-35B-A3B-GGUF) `Q4_K_M` (~21 GB), to `%USERPROFILE%\models\Qwen3.6-35B-A3B-GGUF`. An existing copy, including one downloaded by LM Studio, is reused. It uses Windows' built-in `curl`, or [aria2](https://aria2.github.io/) with 16 connections if you have it installed (`winget install aria2.aria2`), which can be much faster on some connections. An interrupted download resumes when you run the setup again.
5. Writes the server settings to `%USERPROFILE%\llama.cpp\local-qwen.json`.
6. Adds the commands below to your Windows PowerShell profile (between `# >>> local-qwen` / `# <<< local-qwen` markers).
7. Starts `llama-server` and tests it end to end.

## Commands

| Command          | What it does                                                                                  |
|------------------|-----------------------------------------------------------------------------------------------|
| `claude-local`   | Starts the server if it isn't running, then opens Claude Code on the local model. Takes any `claude` arguments. |
| `Start-LocalQwen`| Starts the server only (it keeps running after the window closes).                            |
| `Stop-LocalQwen` | Stops the server and frees the ~15 GB of VRAM and RAM it holds.                               |

The server log is `%USERPROFILE%\llama.cpp\llama-server.log`.

## How Claude Code is tuned for a 32K window

A local model has a far smaller context window than Claude, so `claude-local` sets:

- `CLAUDE_CODE_MAX_CONTEXT_TOKENS=32768`: otherwise Claude Code assumes 1M tokens for an unknown model and never compacts in time.
- `CLAUDE_CODE_MAX_OUTPUT_TOKENS=4096`: the auto-compact reserve is about 13K plus this value.
- `CLAUDE_CODE_DISABLE_BUNDLED_SKILLS=1`, `--strict-mcp-config` and `--tools PowerShell,Read,Edit,Write,Glob,Grep`: cuts ~16K of tool definitions to ~5K, leaving room for the actual work.
- `--permission-mode acceptEdits` by default: auto mode needs a Claude model as its safety classifier. Pass your own `--permission-mode` to override.

### The chat template fix

Qwen's built-in chat template rejects a system message anywhere but at the start
(`System message must be at the beginning.`), and Claude Code sends some mid-conversation. `qwen36-template-fixed.jinja`
is the model's own template with that check replaced: later system messages are passed through. It is loaded with
`--chat-template-file`.

### Why llama-server and not LM Studio

LM Studio works too, but its Anthropic-compatible endpoint counts cached prompt tokens twice (in both `input_tokens`
and `cache_read_input_tokens`; see [#2535](https://github.com/lmstudio-ai/lmstudio-bug-tracker/issues/2535),
[#2569](https://github.com/lmstudio-ai/lmstudio-bug-tracker/issues/2569)), so Claude Code thinks the context is about
twice as full and compacts constantly. llama-server reports the counts correctly, and the setup's final test checks this.

## Options

Pass options to the setup like this:

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/davidnoyes/claude-local/main/install.ps1))) -ContextLength 16384
```

| Option             | Default                                  | Use                                                    |
|--------------------|------------------------------------------|--------------------------------------------------------|
| `-ContextLength N` | `32768`                                  | Smaller if the model fails to load on a PC with less memory |
| `-Port N`          | `8080`                                   | If something else already uses port 8080               |
| `-ModelDir PATH`   | `%USERPROFILE%\models\Qwen3.6-35B-A3B-GGUF` | Download the model to another drive                  |

Extra `llama-server` options can be added to `ExtraArgs` in `%USERPROFILE%\llama.cpp\local-qwen.json`; re-running the setup keeps them.

## Uninstall

1. `Stop-LocalQwen`
2. Delete the block between `# >>> local-qwen (LocalQwenSetup) >>>` and `# <<< local-qwen (LocalQwenSetup) <<<` in your profile (`notepad $PROFILE`).
3. Delete `%USERPROFILE%\llama.cpp`, `%USERPROFILE%\models\Qwen3.6-35B-A3B-GGUF` and `%USERPROFILE%\claude-local-setup`.
4. Optionally uninstall Claude Code, if the setup installed it and you don't use it otherwise.

## Files

| File                          | Purpose                                              |
|-------------------------------|------------------------------------------------------|
| `install.ps1`                 | The one-line installer: downloads the files below and runs the setup |
| `Setup-LocalQwen.ps1`         | The setup script                                     |
| `Setup.cmd`                   | Double-click alternative if you download the repo as a ZIP |
| `local-qwen.ps1`              | `claude-local`, `Start-LocalQwen`, `Stop-LocalQwen` (copied into your profile) |
| `qwen36-template-fixed.jinja` | Qwen3.6's chat template with the system-message fix  |

The chat template comes from the Qwen3.6 model, released by the Qwen team under the Apache 2.0 licence.
